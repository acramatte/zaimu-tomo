defmodule ZaimuTomoWeb.PageController do
  use ZaimuTomoWeb, :controller

  alias ZaimuTomo.{Accounting, FinancialAccounts, Income, Review}
  alias ZaimuTomoWeb.Spending

  def dashboard_assigns(scope) do
    today = Date.utc_today()
    previous_month = today |> Date.beginning_of_month() |> Date.add(-1)

    spending = Accounting.monthly_spending(scope, today)
    previous_spending = Accounting.monthly_spending(scope, previous_month)

    accounts_by_type = FinancialAccounts.list_accounts_with_latest_balance_by_type(scope)

    net_worth_by_currency =
      FinancialAccounts.list_net_worth_by_currency(scope)

    spending_categories =
      spending.categories
      |> Spending.merge_categories(previous_spending.categories)
      |> Spending.display_categories()

    donut_segments = Enum.map(spending_categories, &%{value: &1.total_cents, color: &1.color})

    needs_action_count = Review.needs_action_count(scope)
    ytd_spending = Spending.monthly_history(scope, today, today.month)
    ytd_points = Spending.ytd_points(ytd_spending)

    %{
      current_path: "/",
      page_title: "Dashboard",
      current_accounts: accounts_by_type.current,
      cash_accounts: accounts_by_type.cash,
      investment_accounts: accounts_by_type.investment,
      savings_accounts: accounts_by_type.savings,
      credit_card_accounts: accounts_by_type.credit_card,
      net_worth_by_currency: net_worth_by_currency,
      spending: spending,
      previous_spending: previous_spending,
      spending_categories: spending_categories,
      spending_month: Calendar.strftime(spending.month_start, "%B"),
      previous_spending_month: Calendar.strftime(previous_spending.month_start, "%B"),
      month_pct: Spending.month_pct(spending.total_cents, previous_spending.total_cents),
      month_comparison_class:
        Spending.month_comparison_class(spending.total_cents, previous_spending.total_cents),
      donut_segments: donut_segments,
      ytd_spending: ytd_spending,
      ytd_points: ytd_points,
      ytd_year: today.year,
      needs_action_count: needs_action_count,
      disposable_month: Income.disposable_income(scope, today, today),
      disposable_ytd: Income.disposable_income(scope, Date.new!(today.year, 1, 1), today)
    }
  end
end
