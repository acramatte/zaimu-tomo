defmodule ZaimuTomo.Repo.Migrations.CreateDocumentBriefs do
  use Ecto.Migration

  def change do
    create table(:document_briefs) do
      add :document_id, references(:documents, on_delete: :delete_all), null: false
      add :user_id, references(:users, on_delete: :delete_all), null: false
      add :status, :string, null: false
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

    create constraint(:document_briefs, :document_briefs_ready_content_check,
             check: "(status = 'ready' AND content IS NOT NULL) OR status <> 'ready'"
           )
  end
end
