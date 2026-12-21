defmodule ZaimuTomoWeb.BudgetLiveTest do
  use ZaimuTomoWeb.ConnCase

  import Phoenix.LiveViewTest
  import ZaimuTomo.ReviewFixtures

  alias ZaimuTomo.Accounting
  alias ZaimuTomo.AccountsFixtures
  alias ZaimuTomo.Budgets
  alias ZaimuTomo.Income

  setup :register_and_log_in_user

  test "redirects unauthenticated visitors to login" do
    conn = build_conn() |> get(~p"/budgets")
    assert redirected_to(conn) == ~p"/users/log-in"
  end

  test "renders empty states and saves, updates, and clears disposable-income targets", %{
    conn: conn,
    scope: scope
  } do
    {:ok, view, html} = live(conn, ~p"/budgets")

    assert html =~ "Budgets &amp; <span class=\"accent\">plan</span>"
    assert has_element?(view, "#category-budgets-empty")
    assert has_element?(view, "#kpi-savings-rate", "Add income")

    html =
      view
      |> form("#spending-plan-form",
        spending_plan: %{"savings_target_pct" => "25", "wants_limit_pct" => "20"}
      )
      |> render_change()

    assert html =~ "Leaves 55% of disposable income for needs and buffer."

    view
    |> form("#spending-plan-form",
      spending_plan: %{"savings_target_pct" => "70", "wants_limit_pct" => "40"}
    )
    |> render_submit()

    assert render(view) =~ "plus savings target cannot exceed 100%"

    view
    |> form("#spending-plan-form",
      spending_plan: %{"savings_target_pct" => "25", "wants_limit_pct" => "20"}
    )
    |> render_submit()

    assert has_element?(view, "#flash-info", "Plan targets saved.")
    assert %{savings_target_pct: 25, wants_limit_pct: 20} = Budgets.get_spending_plan(scope)
  end

  test "adds, edits, cancels, validates duplicates, and deletes category ceilings", %{
    conn: conn,
    scope: scope
  } do
    today = Date.utc_today()

    journal_entry_fixture(
      scope,
      %{invoice_date: Date.to_iso8601(today), amount_to_pay_cents: 12_000},
      category: "Travel",
      need_or_want: "want"
    )

    {:ok, view, _html} = live(conn, ~p"/budgets")
    assert has_element?(view, "#budget-category-suggestions option[value='Travel']")

    view
    |> form("#category-budget-form",
      category_budget: %{"category" => "Travel", "period" => "annual", "limit" => "1000"}
    )
    |> render_submit()

    assert has_element?(view, "#flash-info", "Category ceiling saved.")
    [budget] = Budgets.list_category_budgets(scope)
    assert has_element?(view, "#category-budget-#{budget.id}", "Travel")
    assert has_element?(view, "#category-budget-#{budget.id}", "CHF 120.00")
    assert has_element?(view, "#category-budget-#{budget.id}", "CHF 880.00 left")

    # Duplicate category differing only in case/whitespace is rejected.
    html =
      view
      |> form("#category-budget-form",
        category_budget: %{"category" => " travel ", "period" => "monthly", "limit" => "200"}
      )
      |> render_submit()

    assert html =~ "already has a budget ceiling"

    # Edit then cancel returns form to add mode.
    view |> element("#edit-category-budget-#{budget.id}") |> render_click()
    assert has_element?(view, "#category-budget-form-card", "Edit ceiling")
    view |> element("button", "Cancel") |> render_click()
    assert has_element?(view, "#category-budget-form-card", "Add a ceiling")

    # Edit and lower ceiling so it reads over budget.
    view |> element("#edit-category-budget-#{budget.id}") |> render_click()

    view
    |> form("#category-budget-form",
      category_budget: %{"period" => "monthly", "limit" => "100"}
    )
    |> render_submit()

    assert has_element?(view, "#category-budget-#{budget.id}", "CHF 20.00 over")
    assert has_element?(view, "#category-budgets", "1 over ceiling")

    view |> element("#delete-category-budget-#{budget.id}") |> render_click()
    assert has_element?(view, "#flash-info", "Category ceiling deleted.")
    assert has_element?(view, "#category-budgets-empty")
  end

  test "shows month and YTD evaluation, navigates months, and clamps future months", %{
    conn: conn,
    scope: scope
  } do
    {:ok, _} =
      Income.create_income_record(scope, %{
        "month" => "2026-03",
        "source" => "Acme AG",
        "currency" => "CHF",
        "gross" => "5000"
      })

    journal_entry_fixture(
      scope,
      %{invoice_date: "2026-03-10", amount_to_pay_cents: 150_000},
      category: "Groceries",
      need_or_want: "need"
    )

    journal_entry_fixture(
      scope,
      %{invoice_date: "2026-03-12", amount_to_pay_cents: 120_000},
      category: "Outings",
      need_or_want: "want"
    )

    {:ok, _} =
      Budgets.save_spending_plan(scope, %{
        "savings_target_pct" => "40",
        "wants_limit_pct" => "20"
      })

    {:ok, view, _html} = live(conn, ~p"/budgets?month=2026-03")
    assert has_element?(view, "#budget-plan-summary", "March 2026")
    assert has_element?(view, "#kpi-savings-rate", "46%")
    assert has_element?(view, "#kpi-savings-rate", "On track")
    assert has_element?(view, "#kpi-wants-share", "24%")
    assert has_element?(view, "#kpi-wants-share", "Over 20% limit")
    assert has_element?(view, "#kpi-left-to-spend", "CHF 300.00")

    current_month = Calendar.strftime(Date.utc_today(), "%B %Y")
    {:ok, future_view, _html} = live(conn, ~p"/budgets?month=2099-01")
    assert has_element?(future_view, "#budget-plan-summary", current_month)
  end

  test "shows Needs positive disposable income when targets are set and month disposable <= 0", %{
    conn: conn,
    scope: scope
  } do
    {:ok, _} =
      Income.create_income_record(scope, %{
        "month" => "2026-02",
        "source" => "Acme AG",
        "currency" => "CHF",
        "gross" => "6000"
      })

    {:ok, _} =
      Income.create_income_record(scope, %{
        "month" => "2026-03",
        "source" => "Acme AG",
        "currency" => "CHF",
        "gross" => "5000"
      })

    journal_entry_fixture(
      scope,
      %{invoice_date: "2026-03-10", amount_to_pay_cents: 650_000},
      category: "Taxes",
      need_or_want: "need",
      mandatory_kind: "tax"
    )

    {:ok, _} =
      Budgets.save_spending_plan(scope, %{
        "savings_target_pct" => "25",
        "wants_limit_pct" => "20"
      })

    {:ok, view, _html} = live(conn, ~p"/budgets?month=2026-03")
    assert has_element?(view, "#kpi-left-to-spend", "Left to spend")
    assert has_element?(view, "#kpi-left-to-spend", "Needs positive disposable income")
    assert has_element?(view, "#kpi-left-to-spend", "2026 YTD: CHF 3,375.00")
    refute has_element?(view, "#kpi-left-to-spend", "Set a savings target to see spendable room")
    assert has_element?(view, "#plan-row-wants", "limit 20%")

    view
    |> form("#spending-plan-form",
      spending_plan: %{"savings_target_pct" => "", "wants_limit_pct" => ""}
    )
    |> render_submit()

    assert %{savings_target_pct: nil, wants_limit_pct: nil} = Budgets.get_spending_plan(scope)
    assert has_element?(view, "#kpi-left-to-spend", "Set a savings target to see spendable room")
  end

  test "updates live when a journal entry is posted and isolates users", %{
    conn: conn,
    scope: scope
  } do
    today = Date.utc_today()

    {:ok, _} =
      Budgets.create_category_budget(scope, %{
        "category" => "Software",
        "period" => "monthly",
        "limit" => "500"
      })

    other_scope = AccountsFixtures.user_scope_fixture()

    {:ok, foreign} =
      Budgets.create_category_budget(other_scope, %{
        "category" => "Secret",
        "period" => "monthly",
        "limit" => "999"
      })

    {:ok, view, _html} = live(conn, ~p"/budgets")
    refute render(view) =~ "Secret"
    assert render(view) =~ "CHF 0.00"

    entry =
      journal_entry_fixture(
        scope,
        %{invoice_date: Date.to_iso8601(today), amount_to_pay_cents: 8_000},
        category: "Software",
        need_or_want: "need"
      )

    Accounting.broadcast_journal_entry_posted(entry)
    assert render(view) =~ "CHF 80.00"

    assert_raise Ecto.NoResultsError, fn ->
      Budgets.get_category_budget!(scope, foreign.id)
    end
  end
end
