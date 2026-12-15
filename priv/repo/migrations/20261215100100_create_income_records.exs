defmodule ZaimuTomo.Repo.Migrations.CreateIncomeRecords do
  use Ecto.Migration

  def change do
    create table(:income_records) do
      add :user_id, references(:users, on_delete: :delete_all), null: false
      add :month, :date, null: false
      add :source, :string, null: false
      add :currency, :string, size: 3, null: false
      add :gross_cents, :integer, null: false
      add :social_contributions_cents, :integer, null: false, default: 0
      add :withholding_tax_cents, :integer, null: false, default: 0

      timestamps(type: :utc_datetime)
    end

    create unique_index(:income_records, ["user_id", "month", "lower(btrim(source))"],
             name: :income_records_user_month_source_index
           )

    create constraint(:income_records, :income_records_month_check,
             check: "month = date_trunc('month', month)::date"
           )

    create constraint(:income_records, :income_records_amounts_check,
             check:
               "gross_cents >= 0 AND social_contributions_cents >= 0 AND withholding_tax_cents >= 0 " <>
                 "AND social_contributions_cents + withholding_tax_cents <= gross_cents"
           )
  end
end
