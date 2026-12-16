defmodule ZaimuTomoWeb.IncomeLiveTest do
  use ZaimuTomoWeb.ConnCase

  import Phoenix.LiveViewTest
  import ZaimuTomo.ReviewFixtures

  alias ZaimuTomo.Income

  setup :register_and_log_in_user

  defp submit(view, params) do
    view |> form("#income-form", income_record: params) |> render_submit()
  end

  test "adds, edits, and deletes a month of income", %{conn: conn, scope: scope} do
    {:ok, view, _html} = live(conn, ~p"/income")
    assert has_element?(view, "#income-empty")

    submit(view, %{
      "month" => "2026-03",
      "source" => "Acme AG",
      "currency" => "CHF",
      "gross" => "8000",
      "social_contributions" => "700.40",
      "withholding_tax" => ""
    })

    assert has_element?(view, "#flash-info", "Income saved.")
    [record] = Income.list_income_records(scope)
    assert record.month == ~D[2026-03-01]
    assert record.withholding_tax_cents == 0
    assert has_element?(view, "#income-#{record.id}", "CHF 7,299.60")

    view |> element("#edit-income-#{record.id}") |> render_click()

    assert has_element?(
             view,
             ~s(#income-form input[name="income_record[month]"][value="2026-03"])
           )

    assert has_element?(
             view,
             ~s(#income-form input[name="income_record[gross]"][value="8000.00"])
           )

    html = view |> form("#income-form", income_record: %{"source" => ""}) |> render_change()
    assert html =~ "can&#39;t be blank"

    # Clearing a deduction removes it, even below the old deductions' total.
    submit(view, %{"source" => "Acme AG", "gross" => "500", "social_contributions" => ""})

    assert [%{id: id, gross_cents: 50_000, social_contributions_cents: 0}] =
             Income.list_income_records(scope)

    assert id == record.id
    assert has_element?(view, "#income-#{record.id}", "CHF 500.00")

    view |> element("#delete-income-#{record.id}") |> render_click()
    assert Income.list_income_records(scope) == []
    assert has_element?(view, "#income-empty")
  end

  test "shows why a month cannot be saved", %{conn: conn} do
    {:ok, view, _html} = live(conn, ~p"/income")

    html =
      submit(view, %{
        "month" => "2026-03",
        "source" => "Acme AG",
        "currency" => "CHF",
        "gross" => "100",
        "social_contributions" => "150"
      })

    assert html =~ "must be at least the contributions and tax withheld"

    html = submit(view, %{"gross" => "21474836.48", "social_contributions" => ""})
    assert html =~ "is too large"
  end

  describe "dashboard card" do
    test "asks for income until some is recorded this year", %{conn: conn, scope: scope} do
      {:ok, view, _html} = live(conn, ~p"/")
      assert has_element?(view, "#disposable-income-empty")

      # A month without pay is still recorded income.
      {:ok, _} =
        Income.create_income_record(scope, %{
          "month" => Date.utc_today(),
          "source" => "Acme AG",
          "currency" => "CHF",
          "gross" => "0"
        })

      {:ok, view, _html} = live(conn, ~p"/")
      refute has_element?(view, "#disposable-income-empty")
      assert has_element?(view, "#disposable-income-month", "CHF 0.00")
    end

    test "shows gross pay after contributions and LAMal", %{conn: conn, scope: scope} do
      today = Date.utc_today()

      {:ok, _} =
        Income.create_income_record(scope, %{
          "month" => today,
          "source" => "Acme AG",
          "currency" => "CHF",
          "gross" => "6000",
          "social_contributions" => "600"
        })

      journal_entry_fixture(
        scope,
        %{invoice_date: Date.to_iso8601(today), amount_to_pay_cents: 40_000},
        mandatory_kind: "health_basic"
      )

      {:ok, view, _html} = live(conn, ~p"/")

      refute has_element?(view, "#disposable-income-empty")
      assert has_element?(view, "#disposable-income-month", "CHF 5,000.00")
      assert has_element?(view, "#disposable-health", "CHF −400.00")
      assert has_element?(view, "#disposable-savings-rate", "100%")
    end
  end
end
