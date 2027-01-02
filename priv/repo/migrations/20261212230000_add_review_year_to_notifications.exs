defmodule ZaimuTomo.Repo.Migrations.AddReviewYearToNotifications do
  use Ecto.Migration

  def change do
    alter table(:notifications) do
      add :review_year, :integer
    end

    create unique_index(:notifications, [:user_id, :review_year])
  end
end
