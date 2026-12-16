defmodule ZaimuTomo.Income do
  @moduledoc """
  Monthly income entered by hand from payslips, and disposable income
  (revenu disponible): gross income minus social contributions, taxes, and
  basic health insurance premiums.

  Payslips give the gross pay and what the employer withheld. Compulsory
  charges paid separately (tax bills and instalments, LAMal premiums, social
  contributions of the self-employed) are posted journal entries booked with a
  `mandatory_kind`, so the same expense is never counted twice.

  As with spending, amounts in every currency are treated as equivalent and
  shown in the user's base currency until currency conversion exists.
  """

  import Ecto.Query, warn: false

  alias ZaimuTomo.Accounting
  alias ZaimuTomo.Accounts.Scope
  alias ZaimuTomo.Income.IncomeRecord
  alias ZaimuTomo.Repo

  @doc "The scoped user's income records, newest month first."
  @spec list_income_records(Scope.t()) :: [IncomeRecord.t()]
  def list_income_records(%Scope{user: user}) do
    from(r in IncomeRecord,
      where: r.user_id == ^user.id,
      order_by: [desc: r.month, asc: r.source, desc: r.id]
    )
    |> Repo.all()
  end

  @spec get_income_record!(Scope.t(), integer() | String.t()) :: IncomeRecord.t()
  def get_income_record!(%Scope{user: user}, id) do
    Repo.get_by!(IncomeRecord, id: id, user_id: user.id)
  end

  @spec change_income_record(IncomeRecord.t(), map()) :: Ecto.Changeset.t(IncomeRecord.t())
  def change_income_record(%IncomeRecord{} = record, attrs \\ %{}) do
    IncomeRecord.changeset(record, attrs)
  end

  @spec create_income_record(Scope.t(), map()) ::
          {:ok, IncomeRecord.t()} | {:error, Ecto.Changeset.t(IncomeRecord.t())}
  def create_income_record(%Scope{user: user}, attrs) do
    %IncomeRecord{user_id: user.id}
    |> IncomeRecord.changeset(attrs)
    |> Repo.insert()
  end

  @spec update_income_record(Scope.t(), IncomeRecord.t(), map()) ::
          {:ok, IncomeRecord.t()} | {:error, Ecto.Changeset.t(IncomeRecord.t())}
  def update_income_record(%Scope{user: user}, %IncomeRecord{} = record, attrs) do
    true = record.user_id == user.id

    record
    |> IncomeRecord.changeset(attrs)
    |> Repo.update()
  end

  @spec delete_income_record(Scope.t(), IncomeRecord.t()) ::
          {:ok, IncomeRecord.t()} | {:error, Ecto.Changeset.t(IncomeRecord.t())}
  def delete_income_record(%Scope{user: user}, %IncomeRecord{} = record) do
    true = record.user_id == user.id
    Repo.delete(record)
  end

  @doc """
  Disposable income for the months from `first_month` through `last_month`
  (any dates inside them):

      gross income
      − social contributions (payslip deductions + entries booked as `social`)
      − taxes (tax withheld at source + entries booked as `tax`)
      − basic health insurance (entries booked as `health_basic`)
      = disposable income
      − other posted spending
      = savings

  `savings_rate` is savings as a share of disposable income, or `nil` when
  there is no positive disposable income to divide by. `income_records` counts
  the months recorded, so a month without pay still counts as recorded.
  """
  @spec disposable_income(Scope.t(), Date.t(), Date.t()) :: map()
  def disposable_income(%Scope{user: user} = scope, %Date{} = first_month, %Date{} = last_month) do
    first = Date.beginning_of_month(first_month)
    until = last_month |> Date.end_of_month() |> Date.add(1)

    payslips =
      from(r in IncomeRecord,
        where: r.user_id == ^user.id and r.month >= ^first and r.month < ^until,
        select: %{
          count: count(r.id),
          gross: coalesce(sum(r.gross_cents), 0),
          social: coalesce(sum(r.social_contributions_cents), 0),
          tax: coalesce(sum(r.withholding_tax_cents), 0)
        }
      )
      |> Repo.one()

    spending = Accounting.posted_totals_by_mandatory_kind(scope, first, until)

    social = payslips.social + Map.get(spending, "social", 0)
    tax = payslips.tax + Map.get(spending, "tax", 0)
    health = Map.get(spending, "health_basic", 0)
    disposable = payslips.gross - social - tax - health
    other_spending = Map.get(spending, nil, 0)
    savings = disposable - other_spending

    %{
      currency: user.base_currency,
      income_records: payslips.count,
      gross_cents: payslips.gross,
      social_contributions_cents: social,
      taxes_cents: tax,
      health_insurance_cents: health,
      disposable_cents: disposable,
      other_spending_cents: other_spending,
      savings_cents: savings,
      savings_rate: if(disposable > 0, do: savings / disposable)
    }
  end
end
