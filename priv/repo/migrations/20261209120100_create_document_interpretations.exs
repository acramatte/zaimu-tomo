defmodule ZaimuTomo.Repo.Migrations.CreateDocumentInterpretations do
  use Ecto.Migration

  @roles ~w(
    tax_assessment
    provisional_tax_bill
    reconciliation
    reminder
    credit_note
    payment_confirmation
    invoice
    correspondence
    other
  )

  # Document interpretations follow a strict single-writer state machine owned
  # by `ZaimuTomo.DocumentIntelligence.DocumentInterpretation`:
  #   * An insert may only start as `ready` or `failed` (`user` rows always
  #     start `ready`).
  #   * The only permitted transition is `ready -> superseded` or
  #     `failed -> superseded` when a newer interpretation for the same
  #     `(document_id, source)` replaces it.
  #   * At most one active (`ready` or `failed`) row may exist per
  #     `(document_id, source)`.
  def change do
    role_list = Enum.map_join(@roles, ", ", &"'#{&1}'")

    create table(:document_interpretations) do
      add :document_id, references(:documents, on_delete: :delete_all), null: false
      add :document_text_id, references(:document_texts, on_delete: :nilify_all)
      add :user_id, references(:users, on_delete: :delete_all), null: false
      add :source, :string, null: false
      add :status, :string, null: false
      add :document_role, :string
      add :document_date, :date
      add :issuer, :text
      add :subject_label, :text
      add :reference_numbers, :jsonb, null: false, default: fragment("'[]'::jsonb")
      add :periods, :jsonb, null: false, default: fragment("'[]'::jsonb")
      add :obligations, :jsonb, null: false, default: fragment("'[]'::jsonb")
      add :confidence, :float
      add :error_details, :map
      add :model_metadata, :map

      timestamps(type: :utc_datetime)
    end

    create index(:document_interpretations, [:user_id, :document_id, :source, :inserted_at],
             name: :document_interpretations_lookup_idx
           )

    create index(:document_interpretations, [:user_id, :document_role])

    create unique_index(:document_interpretations, [:document_id, :source],
             where: "status IN ('ready', 'failed')",
             name: :document_interpretations_active_unique_index
           )

    execute(
      """
      CREATE INDEX document_interpretations_refs_gin_idx
      ON document_interpretations USING GIN (reference_numbers jsonb_path_ops)
      """,
      "DROP INDEX IF EXISTS document_interpretations_refs_gin_idx"
    )

    execute(
      """
      CREATE INDEX document_interpretations_issuer_idx
      ON document_interpretations (user_id, lower(btrim(issuer)))
      WHERE status = 'ready' AND issuer IS NOT NULL
      """,
      "DROP INDEX IF EXISTS document_interpretations_issuer_idx"
    )

    create constraint(:document_interpretations, :document_interpretations_source_check,
             check: "source IN ('machine', 'user')"
           )

    create constraint(:document_interpretations, :document_interpretations_status_check,
             check: "status IN ('ready', 'failed', 'superseded')"
           )

    create constraint(:document_interpretations, :document_interpretations_role_check,
             check: "document_role IS NULL OR document_role IN (#{role_list})"
           )

    create constraint(:document_interpretations, :document_interpretations_confidence_check,
             check: "confidence IS NULL OR (confidence >= 0 AND confidence <= 1)"
           )

    execute(
      """
      CREATE FUNCTION document_interpretations_guard_initial_status() RETURNS trigger AS $$
      BEGIN
        IF NEW.source = 'machine' AND NEW.status IN ('ready', 'failed') THEN
          RETURN NEW;
        END IF;

        IF NEW.source = 'user' AND NEW.status = 'ready' THEN
          RETURN NEW;
        END IF;

        RAISE EXCEPTION 'document interpretation (%) cannot start as %', NEW.source, NEW.status
          USING ERRCODE = 'check_violation',
                TABLE = 'document_interpretations',
                CONSTRAINT = 'document_interpretations_initial_status_check';
      END;
      $$ LANGUAGE plpgsql
      """,
      "DROP FUNCTION document_interpretations_guard_initial_status()"
    )

    execute(
      """
      CREATE TRIGGER document_interpretations_guard_initial_status
      BEFORE INSERT ON document_interpretations
      FOR EACH ROW
      EXECUTE FUNCTION document_interpretations_guard_initial_status()
      """,
      "DROP TRIGGER document_interpretations_guard_initial_status ON document_interpretations"
    )

    execute(
      """
      CREATE FUNCTION document_interpretations_guard_transition() RETURNS trigger AS $$
      BEGIN
        IF OLD.status IN ('ready', 'failed') AND NEW.status = 'superseded' THEN
          RETURN NEW;
        END IF;

        RAISE EXCEPTION 'document interpretation % cannot move from % to %',
          OLD.id, OLD.status, NEW.status
          USING ERRCODE = 'check_violation',
                TABLE = 'document_interpretations',
                CONSTRAINT = 'document_interpretations_transition_check';
      END;
      $$ LANGUAGE plpgsql
      """,
      "DROP FUNCTION document_interpretations_guard_transition()"
    )

    execute(
      """
      CREATE TRIGGER document_interpretations_guard_transition
      BEFORE UPDATE ON document_interpretations
      FOR EACH ROW
      WHEN (OLD.status IS DISTINCT FROM NEW.status)
      EXECUTE FUNCTION document_interpretations_guard_transition()
      """,
      "DROP TRIGGER document_interpretations_guard_transition ON document_interpretations"
    )
  end
end
