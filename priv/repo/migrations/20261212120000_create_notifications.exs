defmodule ZaimuTomo.Repo.Migrations.CreateNotifications do
  use Ecto.Migration

  def change do
    create table(:notifications) do
      add :user_id, references(:users, on_delete: :delete_all), null: false
      add :document_id, references(:documents, on_delete: :delete_all)
      add :kind, :string, null: false
      add :title, :string, null: false
      add :body, :text
      add :read, :boolean, default: false, null: false
      timestamps(type: :utc_datetime, updated_at: false)
    end

    create index(:notifications, [:user_id, :id])
    create unique_index(:notifications, [:document_id])
  end
end
