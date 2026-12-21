defmodule ZaimuTomoWeb.PageController do
  use ZaimuTomoWeb, :controller

  alias ZaimuTomo.{Accounting, Budgets, FinancialAccounts, Review}
  alias ZaimuTomoWeb.Spending

  @categories [
    %{
      id: "office",
      name: "Office",
      glyph: "o",
      color: "oklch(0.55 0.08 240)",
      spent: 184.20,
      budget: 250.0
    },
    %{
      id: "groceries",
      name: "Groceries",
      glyph: "g",
      color: "oklch(0.55 0.10 145)",
      spent: 412.83,
      budget: 500.0
    },
    %{
      id: "sport",
      name: "Sport",
      glyph: "s",
      color: "oklch(0.55 0.13 35)",
      spent: 89.00,
      budget: 80.0
    },
    %{
      id: "outings",
      name: "Outings",
      glyph: "O",
      color: "oklch(0.55 0.13 320)",
      spent: 268.40,
      budget: 200.0
    },
    %{
      id: "transport",
      name: "Transport",
      glyph: "T",
      color: "oklch(0.55 0.10 200)",
      spent: 142.10,
      budget: 180.0
    },
    %{
      id: "home",
      name: "Home & utilities",
      glyph: "h",
      color: "oklch(0.55 0.07 75)",
      spent: 624.00,
      budget: 700.0
    },
    %{
      id: "health",
      name: "Health",
      glyph: "H",
      color: "oklch(0.55 0.10 15)",
      spent: 38.50,
      budget: 120.0
    },
    %{
      id: "subs",
      name: "Subscriptions",
      glyph: "~",
      color: "oklch(0.55 0.10 280)",
      spent: 87.94,
      budget: 100.0
    },
    %{
      id: "travel",
      name: "Travel",
      glyph: "✈",
      color: "oklch(0.55 0.10 250)",
      spent: 0.0,
      budget: 150.0
    },
    %{
      id: "gifts",
      name: "Gifts & giving",
      glyph: "+",
      color: "oklch(0.55 0.10 350)",
      spent: 45.00,
      budget: 60.0
    },
    %{
      id: "misc",
      name: "Misc",
      glyph: "·",
      color: "oklch(0.55 0.02 60)",
      spent: 22.30,
      budget: 80.0
    },
    %{
      id: "income",
      name: "Income",
      glyph: "↓",
      color: "oklch(0.50 0.09 155)",
      spent: 0.0,
      budget: 0.0
    }
  ]

  @activity [
    %{
      id: "j-021",
      status: "review",
      merchant: "Mediamarkt",
      filename: "IMG_8821.jpg",
      amount: 219.00,
      currency: "EUR",
      date: "2026-05-08",
      category: nil,
      ts: "2026-05-09T09:14:00Z",
      invoice_no: "MM-2410581",
      error: nil
    },
    %{
      id: "j-020",
      status: "processing",
      merchant: "…",
      filename: "scan-2026-05-09.pdf",
      amount: nil,
      currency: nil,
      date: nil,
      category: nil,
      ts: "2026-05-09T09:10:11Z",
      invoice_no: nil,
      error: nil
    },
    %{
      id: "j-019",
      status: "posted",
      merchant: "Carrefour Express",
      filename: "recu-carrefour.pdf",
      amount: 41.62,
      currency: "EUR",
      date: "2026-05-08",
      category: "groceries",
      ts: "2026-05-08T18:42:00Z",
      invoice_no: nil,
      error: nil
    },
    %{
      id: "j-018",
      status: "posted",
      merchant: "STIB-MIVB",
      filename: "mobib-mai.pdf",
      amount: 49.00,
      currency: "EUR",
      date: "2026-05-07",
      category: "transport",
      ts: "2026-05-07T07:11:00Z",
      invoice_no: nil,
      error: nil
    },
    %{
      id: "j-017",
      status: "posted",
      merchant: "Brussels Boulders",
      filename: "climb-pass.pdf",
      amount: 89.00,
      currency: "EUR",
      date: "2026-05-06",
      category: "sport",
      ts: "2026-05-06T20:02:00Z",
      invoice_no: nil,
      error: nil
    },
    %{
      id: "j-016",
      status: "failed",
      merchant: "(unreadable)",
      filename: "IMG_3344.heic",
      amount: nil,
      currency: nil,
      date: nil,
      category: nil,
      ts: "2026-05-06T11:30:00Z",
      invoice_no: nil,
      error: "Image too blurry — confidence 0.18"
    },
    %{
      id: "j-015",
      status: "posted",
      merchant: "Café Belga",
      filename: "cafe-belga.pdf",
      amount: 14.80,
      currency: "EUR",
      date: "2026-05-05",
      category: "outings",
      ts: "2026-05-05T16:20:00Z",
      invoice_no: nil,
      error: nil
    },
    %{
      id: "j-014",
      status: "posted",
      merchant: "Spotify",
      filename: "inv-spotify.pdf",
      amount: 11.99,
      currency: "EUR",
      date: "2026-05-05",
      category: "subs",
      ts: "2026-05-05T03:01:00Z",
      invoice_no: nil,
      error: nil
    },
    %{
      id: "j-013",
      status: "posted",
      merchant: "Delhaize",
      filename: "recu-delhaize.pdf",
      amount: 67.40,
      currency: "EUR",
      date: "2026-05-04",
      category: "groceries",
      ts: "2026-05-04T19:11:00Z",
      invoice_no: nil,
      error: nil
    },
    %{
      id: "j-012",
      status: "posted",
      merchant: "Salary · Acme NV",
      filename: "paystub-04.pdf",
      amount: 4280.00,
      currency: "EUR",
      date: "2026-04-30",
      category: "income",
      ts: "2026-04-30T09:00:00Z",
      invoice_no: nil,
      error: nil
    },
    %{
      id: "j-011",
      status: "posted",
      merchant: "Engie · electricity",
      filename: "engie-apr.pdf",
      amount: 96.40,
      currency: "EUR",
      date: "2026-04-28",
      category: "home",
      ts: "2026-04-28T08:40:00Z",
      invoice_no: nil,
      error: nil
    },
    %{
      id: "j-010",
      status: "posted",
      merchant: "Decathlon",
      filename: "decathlon.pdf",
      amount: 128.99,
      currency: "EUR",
      date: "2026-04-25",
      category: "sport",
      ts: "2026-04-25T14:15:00Z",
      invoice_no: nil,
      error: nil
    }
  ]

  @upcoming [
    %{d: 12, m: "MAY", name: "Rent · Av. Louise", sub: "Recurring · Home", amt: 1180.00},
    %{d: 15, m: "MAY", name: "Proximus mobile", sub: "Recurring · Subs", amt: 24.99},
    %{d: 21, m: "MAY", name: "Climbing membership", sub: "Annual · Sport", amt: 56.00},
    %{d: 28, m: "MAY", name: "Spotify family", sub: "Recurring · Subs", amt: 17.99},
    %{d: 3, m: "JUN", name: "Tax prepayment Q2", sub: "Scheduled", amt: 482.00}
  ]

  @summary %{projection_eom: 47_640.00}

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
    budgets = Budgets.overview(scope, today)

    %{
      current_path: "/",
      page_title: "Dashboard",
      summary: @summary,
      current_accounts: accounts_by_type.current,
      cash_accounts: accounts_by_type.cash,
      investment_accounts: accounts_by_type.investment,
      savings_accounts: accounts_by_type.savings,
      credit_card_accounts: accounts_by_type.credit_card,
      net_worth_by_currency: net_worth_by_currency,
      categories: @categories,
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
      activity: @activity,
      upcoming: @upcoming,
      needs_action_count: needs_action_count,
      disposable_month: budgets.disposable_month,
      disposable_ytd: budgets.disposable_ytd,
      budgets: budgets
    }
  end
end
