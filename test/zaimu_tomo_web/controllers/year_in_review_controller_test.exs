defmodule ZaimuTomoWeb.YearInReviewControllerTest do
  use ZaimuTomoWeb.ConnCase

  import ZaimuTomo.AccountsFixtures
  import ZaimuTomo.FinancialAccountsFixtures
  import ZaimuTomo.ReviewFixtures

  alias ZaimuTomo.Notifications
  alias ZaimuTomo.YearInReview

  setup :register_and_log_in_user

  defp purchase(scope, date, cents, issuer, currency \\ "CHF") do
    journal_entry_fixture(scope, %{
      invoice_date: Date.to_iso8601(date),
      issuer: issuer,
      currency: currency,
      amount_to_pay_cents: cents
    })
  end

  test "the archive only includes the owner's posted purchases in the selected year and currency",
       %{conn: conn, scope: scope} do
    purchase(scope, ~D[2024-01-01], 1200, "Market")
    purchase(scope, ~D[2024-02-29], 1200, "market")
    purchase(scope, ~D[2024-08-01], 2300, "Books")
    purchase(scope, ~D[2024-08-02], 1800, "Travel")
    largest = purchase(scope, ~D[2024-12-31], 3001, "Station")
    purchase(scope, ~D[2024-06-01], 9900, "Other currency", "EUR")
    purchase(scope, ~D[2025-01-01], 2000, "Next year")
    purchase(user_scope_fixture(), ~D[2024-06-01], 100_000, "Private")
    journal_entry_fixture(scope, %{invoice_date: "2024-12-10", currency: "CHF"}, post: false)

    review = YearInReview.build(scope, ~D[2024-12-31], nil)
    assert review.total == 9501
    assert review.categories == [{"Office", 9501}]
    assert review.peak == 8
    assert review.merchant.count == 2
    assert review.small.total == 2400
    assert review.largest.id == largest.id

    account =
      financial_account_fixture(scope, %{
        recorded_on: ~D[2023-12-20],
        currency: "CHF",
        amount_cents: 40_000
      })

    balance_snapshot_fixture(scope, account, %{recorded_on: ~D[2024-12-31], amount_cents: 38_753})
    balance_snapshot_fixture(scope, account, %{recorded_on: ~D[2025-01-01], amount_cents: 99_000})
    html = conn |> get(~p"/year-in-review?year=2024") |> html_response(200)
    assert html =~ "CHF 95.01"
    assert html =~ "CHF 12.47 lower"
    assert html =~ ~p"/journal_entries/#{largest.id}"
    refute html =~ "Private"
    refute html =~ "Other currency"

    euro = conn |> get(~p"/year-in-review?year=2024&currency=EUR") |> html_response(200)
    assert euro =~ "EUR 99.00"
    refute euro =~ "Small habits"
    refute euro =~ "The bigger picture"
    refute euro =~ "Old friends"
  end

  test "the current year is private to the admin's own preview and stops today", %{
    conn: conn,
    scope: scope
  } do
    today = Date.utc_today()
    purchase(scope, today, 9123, "Current")
    purchase(scope, Date.add(today, 1), 9999, "Future")
    purchase(user_scope_fixture(), today, 100_000, "Private")
    assert conn |> get(~p"/admin/year-in-review") |> response(403)
    assert conn |> get(~p"/year-in-review?year=#{today.year}") |> html_response(200) =~ "yr-empty"

    previous = Application.fetch_env!(:zaimu_tomo, :admin_emails)
    on_exit(fn -> Application.put_env(:zaimu_tomo, :admin_emails, previous) end)
    Application.put_env(:zaimu_tomo, :admin_emails, [scope.user.email])
    html = conn |> get(~p"/admin/year-in-review") |> html_response(200)
    assert html =~ "Admin preview"
    assert html =~ "CHF 91.23"
    refute html =~ "Future"
    refute html =~ "Private"
    assert Notifications.unread_count(scope) == 0
  end
end
