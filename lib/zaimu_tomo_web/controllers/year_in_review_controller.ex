defmodule ZaimuTomoWeb.YearInReviewController do
  use ZaimuTomoWeb, :controller

  alias ZaimuTomo.Accounting
  alias ZaimuTomo.FinancialAccounts
  alias ZaimuTomo.Notifications
  alias ZaimuTomo.YearInReview
  alias ZaimuTomoWeb.FinancialAccountHistory

  def show(conn, params), do: review(conn, params, false)
  def preview(conn, params), do: review(conn, params, true)

  def notify(conn, params) do
    year = Date.utc_today().year - 1

    if params["review_year"] == to_string(year) do
      count = Notifications.send_review_invitations(year)
      preview = Map.take(params, ["year", "currency"])

      conn
      |> put_flash(:review_delivery, "New notifications sent: #{count}")
      |> redirect(to: ~p"/admin/year-in-review?#{preview}")
    else
      send_resp(conn, 422, "Only the most recently completed year can be sent.")
    end
  end

  defp review(conn, params, preview) do
    today = Date.utc_today()
    scope = conn.assigns.current_scope
    past = Accounting.posted_journal_entry_years(scope.user.id) |> Enum.filter(&(&1 < today.year))
    years = if preview, do: [today.year | past], else: past
    year = Enum.find(years, List.first(years), &(to_string(&1) == params["year"]))
    through = if year && year != today.year, do: Date.new!(year, 12, 31), else: today
    review = year && YearInReview.build(scope, through, params["currency"])

    conn
    |> put_resp_header("cache-control", "private, no-store")
    |> assign(:standalone, true)
    |> render(:show,
      page_title: "Year in Review",
      preview: preview,
      delivery: preview && Notifications.review_delivery(today.year - 1),
      years: years,
      year: year,
      through: through,
      review: review,
      balance: review && balance(scope, through, review.currency)
    )
  end

  defp balance(scope, through, currency) do
    start = Date.new!(through.year, 1, 1)
    baseline = FinancialAccounts.list_balance_history_baseline(scope, start)
    history = FinancialAccounts.list_balance_history(scope, start, through)
    snapshots = baseline ++ history
    ids = MapSet.new(snapshots, & &1.financial_account_id)

    accounts =
      scope
      |> FinancialAccounts.list_financial_accounts()
      |> Enum.filter(&(&1.currency == currency and MapSet.member?(ids, &1.id)))

    last =
      history
      |> Enum.filter(fn s -> Enum.any?(accounts, &(&1.id == s.financial_account_id)) end)
      |> Enum.map(& &1.recorded_on)
      |> Enum.max(Date, fn -> nil end)

    if last do
      [%{points: points}] = FinancialAccountHistory.total_series(accounts, snapshots, start, last)
      if length(points) > 1, do: points
    end
  end
end
