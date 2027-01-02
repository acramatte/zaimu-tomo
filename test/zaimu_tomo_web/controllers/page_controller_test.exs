defmodule ZaimuTomoWeb.PageControllerTest do
  use ZaimuTomoWeb.ConnCase

  import ZaimuTomo.DocumentsFixtures
  import ZaimuTomo.ReviewFixtures
  import ZaimuTomo.FinancialAccountsFixtures

  alias ZaimuTomo.Accounting
  alias ZaimuTomo.Accounts
  alias ZaimuTomo.Documents.Document
  alias ZaimuTomo.Repo

  setup :register_and_log_in_user

  test "GET / greets the user by display name when set", %{conn: conn, user: user} do
    {:ok, _user} =
      Accounts.update_user_profile(user, %{display_name: "Sora", base_currency: "CHF"})

    html =
      conn
      |> get(~p"/")
      |> html_response(200)
      |> LazyHTML.from_document()
      |> LazyHTML.to_html()

    assert html =~ "Good morning, Sora"
  end

  test "GET / greets with a generic fallback without a display name", %{conn: conn} do
    html =
      conn
      |> get(~p"/")
      |> html_response(200)
      |> LazyHTML.from_document()
      |> LazyHTML.to_html()

    assert html =~ "Good morning, there"
  end

  test "GET / omits the review prompt when the user has no pending reviews", %{conn: conn} do
    html =
      conn
      |> get(~p"/")
      |> html_response(200)
      |> LazyHTML.from_document()
      |> LazyHTML.to_html()

    assert html =~ "the books are quiet today."
    refute html =~ "needs action"
    refute html =~ "need action"
    assert html =~ "All caught up. Nothing is waiting on you."
  end

  test "GET / shows only the authenticated user's pending-review documents", %{
    conn: conn,
    scope: scope,
    user: user
  } do
    review_document = document_fixture(scope)
    review_document |> extracted_content_fixture(user) |> pending_review_fixture()

    other_scope = ZaimuTomo.AccountsFixtures.user_scope_fixture()
    other_document = document_fixture(other_scope)
    other_document |> extracted_content_fixture(other_scope.user) |> pending_review_fixture()

    html =
      conn
      |> get(~p"/")
      |> html_response(200)
      |> LazyHTML.from_document()
      |> LazyHTML.to_html()

    assert html =~ "here&#39;s what needs action."
    refute html =~ "quiet today"
    assert html =~ "1 document needs action"
    refute html =~ "2 documents need action"
    assert html =~ "id=\"dashboard-needs-action\""
  end

  test "GET / renders current-month spending for the authenticated user", %{
    conn: conn,
    scope: scope,
    user: user
  } do
    today = Date.utc_today()

    entry = create_entry(scope, user)

    entry
    |> Ecto.Changeset.change(date: today, amount_cents: 12_345, currency: "USD")
    |> Repo.update!()
    |> Accounting.post_entry(user.id, "Software", "need")

    previous_entry = create_entry(scope, user)

    previous_entry
    |> Ecto.Changeset.change(
      date: today |> Date.beginning_of_month() |> Date.add(-1),
      amount_cents: 10_000,
      currency: "CHF"
    )
    |> Repo.update!()
    |> Accounting.post_entry(user.id, "Software", "need")

    previous_only_entry = create_entry(scope, user)

    previous_only_entry
    |> Ecto.Changeset.change(
      date: today |> Date.beginning_of_month() |> Date.add(-1),
      amount_cents: 5_000,
      currency: "CHF"
    )
    |> Repo.update!()
    |> Accounting.post_entry(user.id, "Transportation", "need")

    conn = get(conn, ~p"/")
    document = conn |> html_response(200) |> LazyHTML.from_document()
    html = LazyHTML.to_html(document)

    assert has_element?(document, ".spending-period-summary")
    assert html =~ "#{Calendar.strftime(today, "%B")} spending"

    assert html =~
             "Compared with #{Calendar.strftime(Date.add(Date.beginning_of_month(today), -1), "%B")}"

    assert has_element?(document, "#spending-categories")
    assert has_element?(document, ".spending-row-labels")
    assert html =~ "Change"

    # This month's USD 123.45 against last month's 150.00, summed as the
    # base currency like the rest of the spending view.
    month_card = document |> LazyHTML.query("#dashboard-month-spending") |> LazyHTML.text()
    previous_month = Calendar.strftime(Date.add(Date.beginning_of_month(today), -1), "%B")
    assert month_card =~ ~r/You spent\s+CHF 26.55\s+less than all of #{previous_month}/

    # Only this month's posted entry counts, not last month's two.
    posted = document |> LazyHTML.query("#dashboard-posted-count") |> LazyHTML.text()
    assert posted =~ ~r/This month:\s+1\s+entry posted/

    # Figures with no data behind them stay off the dashboard.
    for fake <- ["Projected EoM", "47,640", "3.1s OCR", "Upcoming this month"] do
      refute html =~ fake
    end

    assert has_element?(
             document,
             "[data-category='Software'][data-total-cents='12345'][data-previous-total-cents='10000'][data-delta-cents='2345']"
           )

    assert has_element?(
             document,
             "[data-category='Transportation'][data-total-cents='0'][data-previous-total-cents='5000'][data-delta-cents='-5000']"
           )

    assert has_element?(document, "#spending-chart")

    # Bars share one scale, the largest amount in either month (Software's
    # 123.45 here); the dot sits at last month's amount on that scale.
    assert has_element?(
             document,
             "#spending-chart [data-category='Software'] .category-bar-fill[style='width:100.0%']"
           )

    assert has_element?(
             document,
             "#spending-chart [data-category='Software'] .category-bar-previous[style='left:81.0%']"
           )

    assert has_element?(
             document,
             "#spending-chart [data-category='Transportation'] .category-bar-fill[style='width:0.0%']"
           )

    assert has_element?(
             document,
             "#spending-chart [data-category='Transportation'] .category-bar-previous[style='left:40.5%']"
           )

    assert has_element?(
             document,
             "#spending-chart [aria-label='Transportation: CHF 0.00 in #{Calendar.strftime(today, "%B")}, CHF 50.00 in #{previous_month}']"
           )
  end

  test "GET / renders an empty spending state", %{conn: conn} do
    document = conn |> get(~p"/") |> html_response(200) |> LazyHTML.from_document()

    assert has_element?(document, "#spending-empty")
    assert has_element?(document, "#spending-chart-empty")
  end

  test "GET / renders the live recent-activity feed from document records", %{
    conn: conn,
    scope: scope,
    user: user
  } do
    document = document_fixture(scope, %{filename: "server-invoice.pdf"})
    content = extracted_content_fixture(document, user)
    pending_review_fixture(content)

    html = conn |> get(~p"/") |> html_response(200)

    assert html =~ "Recent activity"
    assert html =~ "server-invoice.pdf"
    assert html =~ "ACME Corp"
    assert html =~ "Needs review"
    assert html =~ ~p"/documents/#{document}"
  end

  test "GET / shows a document with no OCR run as stalled, with a way to open it", %{
    conn: conn,
    scope: scope
  } do
    document = document_fixture(scope, %{filename: "lost-upload.pdf"})

    item =
      conn
      |> get(~p"/")
      |> html_response(200)
      |> LazyHTML.from_document()
      |> LazyHTML.query("#recent-activity-document-#{document.id}")

    assert LazyHTML.text(item) =~ "Processing stalled"
    refute LazyHTML.text(item) =~ "Scanning"
    assert has_element?(item, ~s|a[href="/documents/#{document.id}"]|)
  end

  test "GET / renders an empty state when there is no recent activity", %{conn: conn} do
    document = conn |> get(~p"/") |> html_response(200) |> LazyHTML.from_document()

    assert has_element?(document, "#dashboard-recent-activity-empty")
  end

  test "GET / renders the latest savings account balance in its source currency", %{
    conn: conn,
    scope: scope
  } do
    account =
      financial_account_fixture(scope, %{
        name: "Emergency fund",
        currency: "USD",
        amount_cents: 12_345
      })

    document = conn |> get(~p"/") |> html_response(200) |> LazyHTML.from_document()
    html = LazyHTML.to_html(document)

    assert has_element?(document, "#dashboard-savings-#{account.id}")
    assert html =~ "USD 123.45"
    assert html =~ "Emergency fund"
  end

  test "GET / renders the latest cash account balance in its source currency", %{
    conn: conn,
    scope: scope
  } do
    account =
      financial_account_fixture(scope, %{
        name: "Travel wallet",
        account_type: :cash,
        currency: "CHF",
        amount_cents: 9_876
      })

    document = conn |> get(~p"/") |> html_response(200) |> LazyHTML.from_document()
    html = LazyHTML.to_html(document)

    assert has_element?(document, "#dashboard-cash-#{account.id}")
    assert html =~ "CHF 98.76"
    assert html =~ "Travel wallet"
  end

  test "GET / renders the latest investment account balance in its source currency", %{
    conn: conn,
    scope: scope
  } do
    account =
      financial_account_fixture(scope, %{
        name: "Brokerage",
        account_type: :investment,
        currency: "USD",
        amount_cents: 12_345
      })

    document = conn |> get(~p"/") |> html_response(200) |> LazyHTML.from_document()
    html = LazyHTML.to_html(document)

    assert has_element?(document, "#dashboard-investments-#{account.id}")
    assert html =~ "USD 123.45"
    assert html =~ "Brokerage"
  end

  test "GET / shows current accounts first, only when the user has one", %{
    conn: conn,
    scope: scope
  } do
    document = conn |> get(~p"/") |> html_response(200) |> LazyHTML.from_document()
    refute LazyHTML.to_html(document) =~ "Current accounts"

    account =
      financial_account_fixture(scope, %{
        name: "PostFinance Private",
        account_type: :current,
        currency: "CHF",
        amount_cents: 512_340
      })

    document = conn |> get(~p"/") |> html_response(200) |> LazyHTML.from_document()
    html = LazyHTML.to_html(document)

    assert has_element?(document, "#dashboard-current-#{account.id}")

    assert has_element?(
             document,
             ".hero-row > .hero-stat:first-child #dashboard-current-#{account.id}"
           )

    assert html =~ "CHF 5,123.40"
    assert html =~ "PostFinance Private"
  end

  test "GET / shows credit cards only when the user has one, with the debt negative", %{
    conn: conn,
    scope: scope
  } do
    document = conn |> get(~p"/") |> html_response(200) |> LazyHTML.from_document()
    refute LazyHTML.to_html(document) =~ "Credit cards"

    account =
      financial_account_fixture(scope, %{
        name: "Visa",
        account_type: :credit_card,
        currency: "CHF",
        amount_cents: -45_000
      })

    document = conn |> get(~p"/") |> html_response(200) |> LazyHTML.from_document()
    html = LazyHTML.to_html(document)

    assert has_element?(document, "#dashboard-credit-cards-#{account.id}")
    assert html =~ "Credit cards"
    assert html =~ "CHF −450.00"
  end

  test "GET / renders net worth grouped by source currency", %{conn: conn, scope: scope} do
    financial_account_fixture(scope, %{name: "Savings", amount_cents: 12_345})
    financial_account_fixture(scope, %{name: "Wallet", account_type: :cash, amount_cents: 10_000})

    financial_account_fixture(scope, %{
      name: "Brokerage",
      account_type: :investment,
      currency: "USD",
      amount_cents: 5_000
    })

    financial_account_fixture(scope, %{name: "London", currency: "GBP", amount_cents: 100})

    document = conn |> get(~p"/") |> html_response(200) |> LazyHTML.from_document()
    html = LazyHTML.to_html(document)

    assert has_element?(document, "#dashboard-net-worth-EUR")
    assert has_element?(document, "#dashboard-net-worth-USD")
    assert html =~ "EUR 223.45"
    assert html =~ "USD 50.00"

    card_text =
      document
      |> LazyHTML.query("#dashboard-net-worth .kpi-sentence")
      |> LazyHTML.text()
      |> String.replace(~r/\s+/, " ")

    assert card_text =~ "2 EUR accounts."
    assert card_text =~ "Also GBP 1.00 and USD 50.00, not converted."
  end

  test "GET / renders a zero-total state instead of category bars for offsetting entries", %{
    conn: conn,
    scope: scope,
    user: user
  } do
    today = Date.utc_today()

    for {amount_cents, category} <- [{5_000, "Software"}, {-5_000, "Refund"}] do
      entry = create_entry(scope, user)

      entry
      |> Ecto.Changeset.change(date: today, amount_cents: amount_cents, currency: "CHF")
      |> Repo.update!()
      |> Accounting.post_entry(user.id, category, "need")
    end

    document = conn |> get(~p"/") |> html_response(200) |> LazyHTML.from_document()

    assert has_element?(document, "#spending-categories")
    assert has_element?(document, "#spending-chart-zero-total")
    refute has_element?(document, "#spending-chart")
  end

  test "GET / compares with a previous month whose entries net to zero", %{
    conn: conn,
    scope: scope,
    user: user
  } do
    last_month = Date.utc_today() |> Date.beginning_of_month() |> Date.add(-1)

    for {amount_cents, category} <- [{5_000, "Software"}, {-5_000, "Refund"}] do
      scope
      |> create_entry(user)
      |> Ecto.Changeset.change(date: last_month, amount_cents: amount_cents, currency: "CHF")
      |> Repo.update!()
      |> Accounting.post_entry(user.id, category, "need")
    end

    month_card =
      conn
      |> get(~p"/")
      |> html_response(200)
      |> LazyHTML.from_document()
      |> LazyHTML.query("#dashboard-month-spending")
      |> LazyHTML.text()

    refute month_card =~ "Nothing was booked"
    assert month_card =~ "The same as all of #{Calendar.strftime(last_month, "%B")}"
  end

  test "GET / groups categories beyond the visible limit into Other for both spending views", %{
    conn: conn,
    scope: scope,
    user: user
  } do
    today = Date.utc_today()

    Enum.each(1..7, fn index ->
      entry = create_entry(scope, user)

      entry
      |> Ecto.Changeset.change(
        date: today,
        amount_cents: index * 100,
        currency: "CHF"
      )
      |> Repo.update!()
      |> Accounting.post_entry(user.id, "Category #{index}", "need")
    end)

    document = conn |> get(~p"/") |> html_response(200) |> LazyHTML.from_document()

    assert has_element?(
             document,
             "#spending-categories [data-category='Other'][data-total-cents='300']"
           )

    assert has_element?(document, "#spending-chart [data-category='Other']")
    refute has_element?(document, "[data-category='Category 1']")
  end

  test "GET / renders a YTD spending trend without month links", %{
    conn: conn,
    scope: scope,
    user: user
  } do
    today = Date.utc_today()

    entry = create_entry(scope, user)

    entry
    |> Ecto.Changeset.change(date: today, amount_cents: 12_345, currency: "EUR")
    |> Repo.update!()
    |> Accounting.post_entry(user.id, "Software", "need")

    document = conn |> get(~p"/") |> html_response(200) |> LazyHTML.from_document()
    html = LazyHTML.to_html(document)

    assert has_element?(document, "#trend-chart")
    assert has_element?(document, "#spending-month-chart")
    refute has_element?(document, "#spending-month-chart a")
    assert html =~ "#{today.year} year to date"
    assert html =~ "open history"
  end

  test "GET / renders an empty trend state when there is no spending", %{conn: conn} do
    document = conn |> get(~p"/") |> html_response(200) |> LazyHTML.from_document()

    assert has_element?(document, "#trend-empty")
    refute has_element?(document, "#trend-chart")
  end

  defp create_entry(scope, user) do
    document =
      Repo.insert!(%Document{
        filename: "invoice.pdf",
        object_key: "documents/invoice.pdf",
        user_id: scope.user.id
      })

    extracted_content = extracted_content_fixture(document, user)
    decision = approved_review_fixture(extracted_content, user)
    # Approving posts the journal entry transactionally in the review context.
    {:ok, entry} = Accounting.get_journal_entry_for_decision(decision.id)
    entry
  end

  defp has_element?(document, selector) do
    document
    |> LazyHTML.query(selector)
    |> LazyHTML.to_html()
    |> Kernel.!=("")
  end
end
