defmodule ZaimuTomo.Repo.Migrations.CreateMattersAndRelationships do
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

  @relationship_types ~w(
    references
    corrects
    settles
    same_obligation_as
    duplicate_of
    payment_for
    supersedes
  )

  # Guarded state machines:
  #   * `financial_matters.status` (sole writer: `ZaimuTomo.Matters.FinancialMatter`):
  #     starts `open`; transitions between user-controlled lifecycle states
  #     (`open -> settled|archived`, `settled -> open|archived`, `archived -> open`).
  #   * `document_relationships.status` (sole writer: `ZaimuTomo.Matters.DocumentRelationship`):
  #     `machine` rows start `suggested` (`confirmed_at IS NULL`); `user` rows
  #     start `confirmed` (`confirmed_at IS NOT NULL`). Allowed transitions are
  #     `suggested -> confirmed|rejected` and `confirmed -> rejected`; `rejected`
  #     is terminal so rejected edges can never be silently reactivated.
  def change do
    role_list = Enum.map_join(@roles, ", ", &"'#{&1}'")
    rel_list = Enum.map_join(@relationship_types, ", ", &"'#{&1}'")

    create table(:financial_matters) do
      add :user_id, references(:users, on_delete: :delete_all), null: false
      add :kind, :string, null: false
      add :title, :text, null: false
      add :subject_label, :text
      add :issuer, :text
      add :status, :string, null: false, default: "open"

      timestamps(type: :utc_datetime)
    end

    create index(:financial_matters, [:user_id, :status, :updated_at])
    create index(:financial_matters, [:user_id, :kind, :subject_label])

    create constraint(:financial_matters, :financial_matters_kind_check,
             check: "kind IN ('tax', 'insurance', 'utility', 'supplier', 'other')"
           )

    create constraint(:financial_matters, :financial_matters_status_check,
             check: "status IN ('open', 'settled', 'archived')"
           )

    execute(
      """
      CREATE FUNCTION financial_matters_guard_initial_status() RETURNS trigger AS $$
      BEGIN
        RAISE EXCEPTION 'financial matter cannot start as %', NEW.status
          USING ERRCODE = 'check_violation',
                TABLE = 'financial_matters',
                CONSTRAINT = 'financial_matters_initial_status_check';
      END;
      $$ LANGUAGE plpgsql
      """,
      "DROP FUNCTION financial_matters_guard_initial_status()"
    )

    execute(
      """
      CREATE TRIGGER financial_matters_guard_initial_status
      BEFORE INSERT ON financial_matters
      FOR EACH ROW
      WHEN (NEW.status IS DISTINCT FROM 'open')
      EXECUTE FUNCTION financial_matters_guard_initial_status()
      """,
      "DROP TRIGGER financial_matters_guard_initial_status ON financial_matters"
    )

    execute(
      """
      CREATE FUNCTION financial_matters_guard_transition() RETURNS trigger AS $$
      BEGIN
        IF (OLD.status = 'open' AND NEW.status IN ('settled', 'archived'))
           OR (OLD.status = 'settled' AND NEW.status IN ('open', 'archived'))
           OR (OLD.status = 'archived' AND NEW.status = 'open') THEN
          RETURN NEW;
        END IF;

        RAISE EXCEPTION 'financial matter % cannot move from % to %',
          OLD.id, OLD.status, NEW.status
          USING ERRCODE = 'check_violation',
                TABLE = 'financial_matters',
                CONSTRAINT = 'financial_matters_transition_check';
      END;
      $$ LANGUAGE plpgsql
      """,
      "DROP FUNCTION financial_matters_guard_transition()"
    )

    execute(
      """
      CREATE TRIGGER financial_matters_guard_transition
      BEFORE UPDATE ON financial_matters
      FOR EACH ROW
      WHEN (OLD.status IS DISTINCT FROM NEW.status)
      EXECUTE FUNCTION financial_matters_guard_transition()
      """,
      "DROP TRIGGER financial_matters_guard_transition ON financial_matters"
    )

    create table(:matter_documents) do
      add :matter_id, references(:financial_matters, on_delete: :delete_all), null: false
      add :document_id, references(:documents, on_delete: :delete_all), null: false
      add :user_id, references(:users, on_delete: :delete_all), null: false
      add :role, :string, null: false
      add :link_source, :string, null: false
      add :confidence, :float
      add :rationale, :text
      add :confirmed_at, :utc_datetime
      add :rejected_at, :utc_datetime

      timestamps(type: :utc_datetime)
    end

    create unique_index(:matter_documents, [:matter_id, :document_id])
    create index(:matter_documents, [:user_id, :document_id])
    create index(:matter_documents, [:matter_id, :confirmed_at])

    create constraint(:matter_documents, :matter_documents_role_check,
             check: "role IN (#{role_list})"
           )

    create constraint(:matter_documents, :matter_documents_link_source_check,
             check: "link_source IN ('user', 'system_suggestion')"
           )

    create constraint(:matter_documents, :matter_documents_confirmed_rejected_check,
             check: "NOT (confirmed_at IS NOT NULL AND rejected_at IS NOT NULL)"
           )

    create constraint(:matter_documents, :matter_documents_confidence_check,
             check: "confidence IS NULL OR (confidence >= 0 AND confidence <= 1)"
           )

    create table(:document_relationships) do
      add :source_document_id, references(:documents, on_delete: :delete_all), null: false
      add :target_document_id, references(:documents, on_delete: :delete_all), null: false
      add :user_id, references(:users, on_delete: :delete_all), null: false
      add :relationship_type, :string, null: false
      add :source, :string, null: false
      add :status, :string, null: false
      add :confidence, :float
      add :rationale, :text
      add :evidence, :map, null: false, default: %{}
      add :evidence_fingerprint, :string
      add :confirmed_at, :utc_datetime

      timestamps(type: :utc_datetime)
    end

    create constraint(:document_relationships, :document_relationships_no_self_link_check,
             check: "source_document_id <> target_document_id"
           )

    create constraint(:document_relationships, :document_relationships_type_check,
             check: "relationship_type IN (#{rel_list})"
           )

    create constraint(:document_relationships, :document_relationships_source_check,
             check: "source IN ('machine', 'user')"
           )

    create constraint(:document_relationships, :document_relationships_status_check,
             check: "status IN ('suggested', 'confirmed', 'rejected')"
           )

    create constraint(:document_relationships, :document_relationships_confirmed_at_check,
             check: "(status = 'confirmed') = (confirmed_at IS NOT NULL)"
           )

    create constraint(:document_relationships, :document_relationships_confidence_check,
             check: "confidence IS NULL OR (confidence >= 0 AND confidence <= 1)"
           )

    # Bidirectional partial unique index for active rows: at most one active
    # (`suggested` or `confirmed`) relationship of a given type may exist
    # between any pair of documents `{A, B}`, while rejected rows stay for audit.
    execute(
      """
      CREATE UNIQUE INDEX document_relationships_active_unique_index
      ON document_relationships (
        user_id,
        LEAST(source_document_id, target_document_id),
        GREATEST(source_document_id, target_document_id),
        relationship_type
      )
      WHERE status IN ('suggested', 'confirmed')
      """,
      "DROP INDEX IF EXISTS document_relationships_active_unique_index"
    )

    create index(:document_relationships, [:user_id, :source_document_id, :status])
    create index(:document_relationships, [:user_id, :target_document_id, :status])

    execute(
      """
      CREATE FUNCTION document_relationships_guard_initial_status() RETURNS trigger AS $$
      BEGIN
        IF NEW.source = 'machine' AND NEW.status = 'suggested' AND NEW.confirmed_at IS NULL THEN
          RETURN NEW;
        END IF;

        IF NEW.source = 'user' AND NEW.status = 'confirmed' AND NEW.confirmed_at IS NOT NULL THEN
          RETURN NEW;
        END IF;

        RAISE EXCEPTION 'document relationship (%) cannot start as %', NEW.source, NEW.status
          USING ERRCODE = 'check_violation',
                TABLE = 'document_relationships',
                CONSTRAINT = 'document_relationships_initial_status_check';
      END;
      $$ LANGUAGE plpgsql
      """,
      "DROP FUNCTION document_relationships_guard_initial_status()"
    )

    execute(
      """
      CREATE TRIGGER document_relationships_guard_initial_status
      BEFORE INSERT ON document_relationships
      FOR EACH ROW
      EXECUTE FUNCTION document_relationships_guard_initial_status()
      """,
      "DROP TRIGGER document_relationships_guard_initial_status ON document_relationships"
    )

    execute(
      """
      CREATE FUNCTION document_relationships_guard_transition() RETURNS trigger AS $$
      BEGIN
        IF OLD.status = 'suggested' AND NEW.status IN ('confirmed', 'rejected') THEN
          RETURN NEW;
        END IF;

        IF OLD.status = 'confirmed' AND NEW.status = 'rejected' THEN
          RETURN NEW;
        END IF;

        RAISE EXCEPTION 'document relationship % cannot move from % to %',
          OLD.id, OLD.status, NEW.status
          USING ERRCODE = 'check_violation',
                TABLE = 'document_relationships',
                CONSTRAINT = 'document_relationships_transition_check';
      END;
      $$ LANGUAGE plpgsql
      """,
      "DROP FUNCTION document_relationships_guard_transition()"
    )

    execute(
      """
      CREATE TRIGGER document_relationships_guard_transition
      BEFORE UPDATE ON document_relationships
      FOR EACH ROW
      WHEN (OLD.status IS DISTINCT FROM NEW.status)
      EXECUTE FUNCTION document_relationships_guard_transition()
      """,
      "DROP TRIGGER document_relationships_guard_transition ON document_relationships"
    )
  end
end
