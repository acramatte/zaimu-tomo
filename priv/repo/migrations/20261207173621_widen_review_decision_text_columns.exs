defmodule ZaimuTomo.Repo.Migrations.WidenReviewDecisionTextColumns do
  use Ecto.Migration

  def change do
    alter table(:review_decisions) do
      modify :review_notes, :string, size: 1000, from: {:string, size: 255}
      modify :rejection_reason, :string, size: 1000, from: {:string, size: 255}
    end
  end
end
