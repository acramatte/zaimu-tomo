defmodule ZaimuTomo.Budgets do
  @moduledoc """
  Spending plan targets built on disposable income, plus optional monthly or
  annual (year-to-date) category ceilings.

  All evaluations reuse `ZaimuTomo.Income.disposable_income/3` and
  `ZaimuTomo.Accounting` aggregates so totals agree across the dashboard,
  `/spending`, and `/budgets`. As elsewhere in the app, amounts in every
  source currency are summed as equivalent and shown in the user's base
  currency until currency conversion exists.
  """

  import Ecto.Query, warn: false

  alias ZaimuTomo.Accounting
  alias ZaimuTomo.Accounts.Scope
  alias ZaimuTomo.Budgets.CategoryBudget
  alias ZaimuTomo.Budgets.SpendingPlan
  alias ZaimuTomo.Income
  alias ZaimuTomo.Repo

  @warn_ratio 0.85

  # ---------------------------------------------------------------------------
  # Spending plan (one per user)
  # ---------------------------------------------------------------------------

  @doc "Returns the scoped user's spending plan, or an unsaved struct if none exists."
  @spec get_spending_plan(Scope.t()) :: SpendingPlan.t()
  def get_spending_plan(%Scope{user: user}) do
    Repo.get_by(SpendingPlan, user_id: user.id) || %SpendingPlan{user_id: user.id}
  end

  @spec change_spending_plan(SpendingPlan.t(), map()) :: Ecto.Changeset.t(SpendingPlan.t())
  def change_spending_plan(%SpendingPlan{} = plan, attrs \\ %{}) do
    SpendingPlan.changeset(plan, attrs)
  end

  @doc """
  Saves the scoped user's disposable-income percentage targets. Updates the
  existing row if present, or upserts cleanly on concurrent first saves.
  """
  @spec save_spending_plan(Scope.t(), map()) ::
          {:ok, SpendingPlan.t()} | {:error, Ecto.Changeset.t(SpendingPlan.t())}
  def save_spending_plan(%Scope{user: user} = scope, attrs) do
    plan = get_spending_plan(scope)
    changeset = SpendingPlan.changeset(%{plan | user_id: user.id}, attrs)

    if plan.__meta__.state == :loaded do
      Repo.update(changeset)
    else
      Repo.insert(changeset,
        on_conflict: {:replace, [:savings_target_pct, :wants_limit_pct, :updated_at]},
        conflict_target: :user_id,
        returning: true
      )
    end
  end

  # ---------------------------------------------------------------------------
  # Category ceilings
  # ---------------------------------------------------------------------------

  @doc "The scoped user's category ceilings, sorted case-insensitively by category."
  @spec list_category_budgets(Scope.t()) :: [CategoryBudget.t()]
  def list_category_budgets(%Scope{user: user}) do
    from(cb in CategoryBudget,
      where: cb.user_id == ^user.id,
      order_by: [asc: fragment("lower(btrim(?))", cb.category), asc: cb.id]
    )
    |> Repo.all()
  end

  @spec get_category_budget!(Scope.t(), integer() | String.t()) :: CategoryBudget.t()
  def get_category_budget!(%Scope{user: user}, id) do
    Repo.get_by!(CategoryBudget, id: id, user_id: user.id)
  end

  @spec change_category_budget(CategoryBudget.t(), map()) :: Ecto.Changeset.t(CategoryBudget.t())
  def change_category_budget(%CategoryBudget{} = budget, attrs \\ %{}) do
    CategoryBudget.changeset(budget, attrs)
  end

  @spec create_category_budget(Scope.t(), map()) ::
          {:ok, CategoryBudget.t()} | {:error, Ecto.Changeset.t(CategoryBudget.t())}
  def create_category_budget(%Scope{user: user}, attrs) do
    %CategoryBudget{user_id: user.id}
    |> CategoryBudget.changeset(attrs)
    |> Repo.insert()
  end

  @spec update_category_budget(Scope.t(), CategoryBudget.t(), map()) ::
          {:ok, CategoryBudget.t()} | {:error, Ecto.Changeset.t(CategoryBudget.t())}
  def update_category_budget(%Scope{user: user}, %CategoryBudget{} = budget, attrs) do
    true = budget.user_id == user.id

    budget
    |> CategoryBudget.changeset(attrs)
    |> Repo.update()
  end

  @spec delete_category_budget(Scope.t(), CategoryBudget.t()) ::
          {:ok, CategoryBudget.t()} | {:error, Ecto.Changeset.t(CategoryBudget.t())}
  def delete_category_budget(%Scope{user: user}, %CategoryBudget{} = budget) do
    true = budget.user_id == user.id
    Repo.delete(budget)
  end

  # ---------------------------------------------------------------------------
  # Evaluation
  # ---------------------------------------------------------------------------

  @doc """
  Evaluates the user's spending plan and category ceilings for the month
  containing `reference_date` and its year to date.
  """
  @spec overview(Scope.t(), Date.t()) :: map()
  def overview(%Scope{} = scope, %Date{} = reference_date \\ Date.utc_today()) do
    month_start = Date.beginning_of_month(reference_date)
    next_month_start = Date.shift(month_start, month: 1)
    year_start = Date.new!(month_start.year, 1, 1)

    plan = get_spending_plan(scope)
    budgets = list_category_budgets(scope)

    disposable_month = Income.disposable_income(scope, month_start, month_start)
    disposable_ytd = Income.disposable_income(scope, year_start, month_start)

    split_month =
      Accounting.ordinary_spending_by_need_or_want(scope, month_start, next_month_start)

    split_ytd = Accounting.ordinary_spending_by_need_or_want(scope, year_start, next_month_start)

    month_by_cat = Accounting.category_spending_totals(scope, month_start, next_month_start)
    ytd_by_cat = Accounting.category_spending_totals(scope, year_start, next_month_start)

    currency = disposable_month.currency

    evaluated_budgets =
      Enum.map(budgets, &evaluate_category_budget(&1, month_by_cat, ytd_by_cat, currency))

    %{
      month_start: month_start,
      currency: currency,
      plan: plan,
      disposable_month: disposable_month,
      disposable_ytd: disposable_ytd,
      month: evaluate_period(disposable_month, split_month, plan),
      ytd: evaluate_period(disposable_ytd, split_ytd, plan),
      category_budgets: evaluated_budgets,
      category_budgets_by_key: Map.new(evaluated_budgets, &{&1.key, &1}),
      over_count: Enum.count(evaluated_budgets, &(&1.status == :over)),
      warn_count: Enum.count(evaluated_budgets, &(&1.status == :warn)),
      configured?: SpendingPlan.configured?(plan) or evaluated_budgets != []
    }
  end

  defp evaluate_period(disposable, split, plan) do
    disposable_cents = disposable.disposable_cents
    other_cents = disposable.other_spending_cents

    base = %{
      currency: disposable.currency,
      has_income: disposable.income_records > 0,
      disposable_cents: disposable_cents,
      other_spending_cents: other_cents,
      needs_cents: split.need_cents,
      wants_cents: split.want_cents,
      unclassified_cents: split.unclassified_cents,
      savings_cents: disposable.savings_cents,
      savings_rate: disposable.savings_rate,
      needs_share: share(split.need_cents, disposable_cents),
      wants_share: share(split.want_cents, disposable_cents),
      ordinary_needs_pct: ordinary_pct(split.need_cents, other_cents),
      ordinary_wants_pct: ordinary_pct(split.want_cents, other_cents)
    }

    base
    |> Map.merge(evaluate_savings_target(disposable, plan.savings_target_pct))
    |> Map.merge(
      evaluate_wants_guardrail(disposable_cents, split.want_cents, plan.wants_limit_pct)
    )
  end

  defp evaluate_savings_target(%{disposable_cents: disposable} = info, target_pct)
       when is_integer(target_pct) and disposable > 0 do
    target_cents = round(disposable * target_pct / 100)
    spendable_cents = disposable - target_cents

    %{
      savings_target_pct: target_pct,
      savings_target_cents: target_cents,
      spendable_cents: spendable_cents,
      remaining_to_spend_cents: spendable_cents - info.other_spending_cents,
      savings_status: if(info.savings_cents >= target_cents, do: :on_track, else: :behind)
    }
  end

  defp evaluate_savings_target(_disposable, _target_pct) do
    %{
      savings_target_pct: nil,
      savings_target_cents: nil,
      spendable_cents: nil,
      remaining_to_spend_cents: nil,
      savings_status: nil
    }
  end

  defp evaluate_wants_guardrail(disposable, wants_cents, limit_pct)
       when is_integer(limit_pct) and disposable > 0 do
    limit_cents = round(disposable * limit_pct / 100)
    pct_used = limit_pct_used(wants_cents, limit_cents)
    status = ceiling_status(wants_cents, limit_cents)

    %{
      wants_limit_pct: limit_pct,
      wants_limit_cents: limit_cents,
      wants_remaining_cents: limit_cents - wants_cents,
      wants_pct_used: pct_used,
      wants_bar_pct: min(100.0, pct_used),
      wants_status: status,
      wants_bar_class: bar_class(status)
    }
  end

  defp evaluate_wants_guardrail(_disposable, _wants_cents, _limit_pct) do
    %{
      wants_limit_pct: nil,
      wants_limit_cents: nil,
      wants_remaining_cents: nil,
      wants_pct_used: nil,
      wants_bar_pct: nil,
      wants_status: nil,
      wants_bar_class: nil
    }
  end

  defp evaluate_category_budget(budget, month_by_cat, ytd_by_cat, currency) do
    key = CategoryBudget.normalize_category(budget.category)
    source = if budget.period == "monthly", do: month_by_cat, else: ytd_by_cat
    spent_cents = Map.get(source, key, 0)
    limit_cents = budget.limit_cents
    pct_used = max(0.0, spent_cents / limit_cents * 100)
    status = ceiling_status(spent_cents, limit_cents)

    %{
      budget: budget,
      key: key,
      currency: currency,
      spent_cents: spent_cents,
      limit_cents: limit_cents,
      remaining_cents: limit_cents - spent_cents,
      pct_used: pct_used,
      bar_pct: min(100.0, pct_used),
      status: status,
      bar_class: bar_class(status)
    }
  end

  defp share(amount, denominator) when denominator > 0, do: amount / denominator
  defp share(_amount, _denominator), do: nil

  defp ordinary_pct(amount, total) when total > 0, do: clamp_pct(amount / total * 100)
  defp ordinary_pct(_amount, _total), do: nil

  defp clamp_pct(value), do: value |> max(0.0) |> min(100.0)

  defp limit_pct_used(spent, limit) when limit > 0, do: max(0.0, spent / limit * 100)
  defp limit_pct_used(spent, _limit) when spent > 0, do: 100.0
  defp limit_pct_used(_spent, _limit), do: 0.0

  defp ceiling_status(spent, limit) when spent > limit, do: :over
  defp ceiling_status(spent, limit) when limit > 0 and spent > limit * @warn_ratio, do: :warn
  defp ceiling_status(_spent, _limit), do: :ok

  defp bar_class(:over), do: "over"
  defp bar_class(:warn), do: "warn"
  defp bar_class(:ok), do: ""
end
