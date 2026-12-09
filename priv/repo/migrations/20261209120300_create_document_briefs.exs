defmodule ZaimuTomo.Repo.Migrations.CreateDocumentBriefs do
  use Ecto.Migration

  # Document briefs follow a strict single-writer state machine owned by
  # `ZaimuTomo.DocumentIntelligence.DocumentBrief`:
  #   * Every row inserts in `pending` (`generation = 1`).
  #   * Allowed transitions:
  #       `pending -> ready | failed | stale`
  #       `ready   -> stale | pending`
  #       `failed  -> stale | pending`
  #       `stale   -> pending`
  #   * Direct jumps (`stale -> ready`, `ready -> failed`, `failed -> ready`)
  #     without entering `pending` are rejected at the database.
  def change do
    create table(:document_briefs) do
      add :document_id, references(:documents, on_delete: :delete_all), null: false
      add :user_id, references(:users, on_delete: :delete_all), null: false
      add :status, :string, null: false
      add :generation, :integer, null: false, default: 1
      add :content, :map
      add :retrieval_snapshot, :map, null: false, default: %{}
      add :model_metadata, :map
      add :error_details, :map
      add :generated_at, :utc_datetime
      add :feedback_helpful, :boolean
      add :feedback_recorded_at, :utc_datetime

      timestamps(type: :utc_datetime)
    end

    create unique_index(:document_briefs, [:document_id])
    create index(:document_briefs, [:user_id, :status, :updated_at])

    create constraint(:document_briefs, :document_briefs_status_check,
             check: "status IN ('pending', 'ready', 'failed', 'stale')"
           )

    create constraint(:document_briefs, :document_briefs_generation_check,
             check: "generation >= 1"
           )

    create constraint(:document_briefs, :document_briefs_ready_content_check,
             check: "(status = 'ready' AND content IS NOT NULL) OR status <> 'ready'"
           )

    execute(
      """
      CREATE FUNCTION document_briefs_guard_initial_status() RETURNS trigger AS $$
      BEGIN
        RAISE EXCEPTION 'document brief cannot start as %', NEW.status
          USING ERRCODE = 'check_violation',
                TABLE = 'document_briefs',
                CONSTRAINT = 'document_briefs_initial_status_check';
      END;
      $$ LANGUAGE plpgsql
      """,
      "DROP FUNCTION document_briefs_guard_initial_status()"
    )

    execute(
      """
      CREATE TRIGGER document_briefs_guard_initial_status
      BEFORE INSERT ON document_briefs
      FOR EACH ROW
      WHEN (NEW.status IS DISTINCT FROM 'pending')
      EXECUTE FUNCTION document_briefs_guard_initial_status()
      """,
      "DROP TRIGGER document_briefs_guard_initial_status ON document_briefs"
    )

    execute(
      """
      CREATE FUNCTION document_briefs_guard_transition() RETURNS trigger AS $$
      BEGIN
        IF (OLD.status = 'pending' AND NEW.status IN ('ready', 'failed', 'stale'))
           OR (OLD.status = 'ready' AND NEW.status IN ('stale', 'pending'))
           OR (OLD.status = 'failed' AND NEW.status IN ('stale', 'pending'))
           OR (OLD.status = 'stale' AND NEW.status = 'pending') THEN
          RETURN NEW;
        END IF;

        RAISE EXCEPTION 'document brief % cannot move from % to %',
          OLD.id, OLD.status, NEW.status
          USING ERRCODE = 'check_violation',
                TABLE = 'document_briefs',
                CONSTRAINT = 'document_briefs_transition_check';
      END;
      $$ LANGUAGE plpgsql
      """,
      "DROP FUNCTION document_briefs_guard_transition()"
    )

    execute(
      """
      CREATE TRIGGER document_briefs_guard_transition
      BEFORE UPDATE ON document_briefs
      FOR EACH ROW
      WHEN (OLD.status IS DISTINCT FROM NEW.status)
      EXECUTE FUNCTION document_briefs_guard_transition()
      """,
      "DROP TRIGGER document_briefs_guard_transition ON document_briefs"
    )
  end
end
