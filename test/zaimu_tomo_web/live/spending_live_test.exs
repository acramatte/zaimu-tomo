defmodule ZaimuTomoWeb.SpendingLiveTest do
  use ZaimuTomoWeb.ConnCase

  import Phoenix.LiveViewTest
  import ZaimuTomo.ReviewFixtures

  alias ZaimuTomo.Accounting
  alias ZaimuTomo.Documents.Document
  alias ZaimuTomo.Repo

  setup :register_and_log_in_user

  test "renders current-month spending with comparison and trend", %{
    conn: conn,
    scope: scope,
    user: user
  } do
    today = Date.utc_today()
    current_month = Calendar.strftime(today, "%B %Y")

    create_entry(scope, user, today, 12_345, "EUR", "Software")
    create_entry(scope, user, today, 5_000, "EUR", "Transport")

    {:ok, live, html} = live(conn, ~p"/spending")

    assert html =~ "Spending history"
    assert html =~ "#{current_month} spending"
    assert html =~ "Compared with"
    assert html =~ "CHF 173.45"
    assert html =~ "Software"
    assert html =~ "Transport"
    assert html =~ "#{today.year} year to date"
    assert html =~ "spending-line-chart"

    assert has_element?(
             live,
             "#spending-line-chart .line-point[aria-label='#{current_month}: CHF 173.45']"
           )

    assert has_element?(
             live,
             "#spending-line-chart .line-tooltip",
             "#{current_month} · CHF 173.45"
           )

    refute has_element?(live, "#spending-line-chart a")
  end

  test "uses compact Y-axis values while keeping exact point values accessible", %{
    conn: conn,
    scope: scope,
    user: user
  } do
    today = Date.utc_today()
    current_month = Calendar.strftime(today, "%B %Y")
    create_entry(scope, user, today, 123_456, "CHF", "Software")

    {:ok, live, _html} = live(conn, ~p"/spending")

    assert has_element?(live, "#spending-line-chart .line-axis-label", "CHF 1.2k")

    assert has_element?(
             live,
             "#spending-line-chart .line-point[aria-label='#{current_month}: CHF 1,234.56']"
           )
  end

  test "shows the requested month via the month query param", %{
    conn: conn,
    scope: scope,
    user: user
  } do
    create_entry(scope, user, ~D[2026-03-15], 9_999, "EUR", "Software")

    {:ok, _live, html} = live(conn, ~p"/spending?month=2026-03")

    assert html =~ "March 2026 spending"
    assert html =~ "2026 year to date"
    assert html =~ "CHF 99.99"
    assert length(Regex.scan(~r/class="line-point/, html)) == 3
  end

  test "falls back to the current month for an invalid month param", %{conn: conn} do
    current_month = Calendar.strftime(Date.utc_today(), "%B %Y")

    {:ok, _live, html} = live(conn, ~p"/spending?month=not-a-month")

    assert html =~ "#{current_month} spending"
  end

  test "clamps a future month to the current month", %{conn: conn} do
    current_month = Calendar.strftime(Date.utc_today(), "%B %Y")

    {:ok, _live, html} = live(conn, ~p"/spending?month=2099-01")

    assert html =~ "#{current_month} spending"
  end

  test "navigates between months with prev/next patch links", %{
    conn: conn,
    scope: scope,
    user: user
  } do
    create_entry(scope, user, ~D[2026-03-15], 9_999, "EUR", "Software")

    {:ok, _live, html} = live(conn, ~p"/spending?month=2026-04")

    assert html =~ "April 2026 spending"

    # previous month link goes back to March
    prev_href = href_for(html, "Previous month")
    assert prev_href =~ "month=2026-03"

    {:ok, _live, html} = live(conn, prev_href)
    assert html =~ "March 2026 spending"
    assert html =~ "CHF 99.99"

    # next month link comes back forward
    next_href = href_for(html, "Next month")
    assert next_href =~ "month=2026-04"
  end

  test "hides next-month navigation on the current month", %{conn: conn} do
    {:ok, live, html} = live(conn, ~p"/spending")

    assert html =~ "→ next"
    refute html =~ "Next month"
    assert has_element?(live, "span.btn.disabled")
  end

  test "shows an empty state when the month has no categorized spending", %{
    conn: conn
  } do
    {:ok, _live, html} = live(conn, ~p"/spending?month=2026-01")

    assert html =~ "No categorized spending in January 2026"
  end

  test "shows a YTD empty state when no spending exists in the selected year", %{
    conn: conn,
    scope: scope,
    user: user
  } do
    create_entry(scope, user, Date.utc_today(), 12_345, "EUR", "Software")

    {:ok, _live, html} = live(conn, ~p"/spending?month=2020-01")

    assert html =~ "No spending recorded yet"
    refute html =~ "ytd-chart"
  end

  test "shows inline ceiling chips and the Needs vs. Wants card with guardrail status", %{
    conn: conn,
    scope: scope,
    user: user
  } do
    today = Date.utc_today()

    {:ok, _} =
      ZaimuTomo.Income.create_income_record(scope, %{
        "month" => today,
        "source" => "Acme AG",
        "currency" => "CHF",
        "gross" => "1000"
      })

    {:ok, _} =
      ZaimuTomo.Budgets.save_spending_plan(scope, %{"wants_limit_pct" => "15"})

    {:ok, _} =
      ZaimuTomo.Budgets.create_category_budget(scope, %{
        "category" => "Software",
        "period" => "monthly",
        "limit" => "100"
      })

    create_entry(scope, user, today, 12_000, "CHF", "Software")

    journal_entry_fixture(
      scope,
      %{invoice_date: Date.to_iso8601(today), amount_to_pay_cents: 25_000},
      category: "Outings",
      need_or_want: "want"
    )

    {:ok, live, _html} = live(conn, ~p"/spending")

    assert has_element?(live, "[data-category='Software'] .budget-chip.over", "CHF 100.00/mo")
    assert has_element?(live, "#spending-need-want", "Needs vs. wants")
    assert has_element?(live, "#spending-need-want", "Over 15% guardrail by CHF 100.00")
  end

  test "does not attach a real Other category ceiling to the rolled-up synthetic Other row", %{
    conn: conn,
    scope: scope,
    user: user
  } do
    today = Date.utc_today()

    {:ok, _} =
      ZaimuTomo.Budgets.create_category_budget(scope, %{
        "category" => "Other",
        "period" => "monthly",
        "limit" => "50"
      })

    Enum.each(1..7, fn index ->
      create_entry(scope, user, today, index * 1_000, "CHF", "Category #{index}")
    end)

    {:ok, live, _html} = live(conn, ~p"/spending")

    assert has_element?(live, "[data-category='Other'][data-total-cents='3000']")
    refute has_element?(live, "[data-category='Other'] .budget-chip")
  end

  defp href_for(html, aria_label) do
    tag =
      Regex.run(~r/<a[^>]*aria-label="#{aria_label}"[^>]*>/, html)
      |> List.first()

    Regex.run(~r/href="([^"]+)"/, tag, capture: :all_but_first)
    |> List.first()
  end

  defp create_entry(scope, user, date, amount_cents, currency, category) do
    document =
      Repo.insert!(%Document{
        filename: "invoice.pdf",
        object_key: "documents/invoice.pdf",
        user_id: scope.user.id
      })

    extracted_content = extracted_content_fixture(document, user)
    decision = approved_review_fixture(extracted_content, user)
    {:ok, entry} = Accounting.get_journal_entry_for_decision(decision.id)

    entry =
      entry
      |> Ecto.Changeset.change(
        date: date,
        amount_cents: amount_cents,
        currency: currency
      )
      |> Repo.update!()

    {:ok, entry} = Accounting.post_entry(entry, user.id, category, "need")
    entry
  end
end
