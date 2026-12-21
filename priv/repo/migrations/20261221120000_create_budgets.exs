defmodule ZaimuTomo.Repo.Migrations.CreateBudgets do
  use Ecto.Migration

  def change do
    create table(:spending_plans) do
      add :user_id, references(:users, on_delete: :delete_all), null: false
      add :savings_target_pct, :integer
      add :wants_limit_pct, :integer

      timestamps(type: :utc_datetime)
    end

    create unique_index(:spending_plans, [:user_id])

    create constraint(:spending_plans, :spending_plans_savings_target_pct_check,
             check:
               "savings_target_pct IS NULL OR (savings_target_pct >= 0 AND savings_target_pct <= 100)"
           )

    create constraint(:spending_plans, :spending_plans_wants_limit_pct_check,
             check: "wants_limit_pct IS NULL OR (wants_limit_pct >= 0 AND wants_limit_pct <= 100)"
           )

    create constraint(:spending_plans, :spending_plans_pct_sum_check,
             check:
               "savings_target_pct IS NULL OR wants_limit_pct IS NULL OR savings_target_pct + wants_limit_pct <= 100"
           )

    create table(:category_budgets) do
      add :user_id, references(:users, on_delete: :delete_all), null: false
      add :category, :string, null: false
      add :period, :string, null: false
      add :limit_cents, :integer, null: false

      timestamps(type: :utc_datetime)
    end

    create unique_index(:category_budgets, ["user_id", "lower(btrim(category))"],
             name: :category_budgets_user_category_index
           )

    create constraint(:category_budgets, :category_budgets_category_not_blank_check,
             check: "btrim(category) <> ''"
           )

    create constraint(:category_budgets, :category_budgets_period_check,
             check: "period IN ('monthly', 'annual')"
           )

    create constraint(:category_budgets, :category_budgets_limit_cents_check,
             check: "limit_cents > 0"
           )
  end
end
