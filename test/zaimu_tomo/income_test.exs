defmodule ZaimuTomo.IncomeTest do
  use ZaimuTomo.DataCase, async: true

  import ZaimuTomo.AccountsFixtures
  import ZaimuTomo.ReviewFixtures

  alias ZaimuTomo.Income
  alias ZaimuTomo.Income.IncomeRecord

  setup do
    user = user_fixture()
    %{scope: user_scope_fixture(user)}
  end

  defp payslip(scope, month, source, gross, social \\ "0", tax \\ "0") do
    {:ok, record} =
      Income.create_income_record(scope, %{
        "month" => month,
        "source" => source,
        "currency" => "CHF",
        "gross" => gross,
        "social_contributions" => social,
        "withholding_tax" => tax
      })

    record
  end

  defp entry(scope, date, cents, opts \\ []) do
    journal_entry_fixture(scope, %{invoice_date: date, amount_to_pay_cents: cents}, opts)
  end

  describe "create_income_record/2" do
    test "stores a month and amounts given in major units", %{scope: scope} do
      record = payslip(scope, "2026-03", "  Acme AG ", "8000.50", "700.25", "500")

      assert record.month == ~D[2026-03-01]
      assert record.source == "Acme AG"
      assert record.gross_cents == 800_050
      assert record.social_contributions_cents == 70_025
      assert record.withholding_tax_cents == 50_000
      assert IncomeRecord.net_cents(record) == 680_025
    end

    test "rejects deductions larger than the gross pay and fractions of a cent", %{scope: scope} do
      assert {:error, changeset} =
               Income.create_income_record(scope, %{
                 "month" => "2026-03",
                 "source" => "Acme AG",
                 "currency" => "CHF",
                 "gross" => "1000",
                 "social_contributions" => "600",
                 "withholding_tax" => "400.01"
               })

      assert %{gross: ["must be at least the contributions and tax withheld"]} =
               errors_on(changeset)

      assert {:error, changeset} =
               Income.create_income_record(scope, %{
                 "month" => "2026-03",
                 "source" => "Acme AG",
                 "currency" => "CHF",
                 "gross" => "1000.005"
               })

      assert %{gross: ["must have at most two decimal places"]} = errors_on(changeset)
    end

    test "allows one record per source and month, ignoring case and spaces", %{scope: scope} do
      payslip(scope, "2026-03", "Acme AG", "1000")

      assert {:error, changeset} =
               Income.create_income_record(scope, %{
                 "month" => "2026-03-15",
                 "source" => " acme ag",
                 "currency" => "CHF",
                 "gross" => "1000"
               })

      assert %{source: ["already has income recorded for this month"]} = errors_on(changeset)
      assert %IncomeRecord{} = payslip(scope, "2026-04", "Acme AG", "1000")
      assert %IncomeRecord{} = payslip(user_scope_fixture(), "2026-03", "Acme AG", "1000")
    end
  end

  describe "disposable_income/3" do
    test "subtracts contributions, taxes, and LAMal from gross pay, then other spending", %{
      scope: scope
    } do
      payslip(scope, "2026-03", "Acme AG", "8000", "700", "500")
      payslip(scope, "2026-03", "Side gig", "1000")
      payslip(scope, "2026-02", "Acme AG", "7000", "600", "400")

      entry(scope, "2026-03-31", 120_000, mandatory_kind: "tax")
      entry(scope, "2026-03-01", 40_000, mandatory_kind: "health_basic")
      entry(scope, "2026-03-10", 15_000, mandatory_kind: "social")
      entry(scope, "2026-03-12", 30_000)
      # Outside March, not booked, or another user's: none of these count.
      entry(scope, "2026-04-01", 99_900, mandatory_kind: "tax")
      entry(scope, "2026-03-15", 77_700, post: false)
      other = user_scope_fixture()
      payslip(other, "2026-03", "Acme AG", "5000")
      entry(other, "2026-03-15", 55_500, mandatory_kind: "health_basic")

      march = Income.disposable_income(scope, ~D[2026-03-20], ~D[2026-03-20])

      assert march.gross_cents == 900_000
      assert march.social_contributions_cents == 70_000 + 15_000
      assert march.taxes_cents == 50_000 + 120_000
      assert march.health_insurance_cents == 40_000
      assert march.disposable_cents == 900_000 - 85_000 - 170_000 - 40_000
      assert march.other_spending_cents == 30_000
      assert march.savings_cents == 605_000 - 30_000
      assert_in_delta march.savings_rate, 575_000 / 605_000, 1.0e-9

      quarter = Income.disposable_income(scope, ~D[2026-01-01], ~D[2026-03-01])
      assert quarter.gross_cents == 1_600_000
      assert quarter.taxes_cents == 50_000 + 40_000 + 120_000
    end

    test "has no savings rate without positive disposable income", %{scope: scope} do
      entry(scope, "2026-03-01", 40_000, mandatory_kind: "health_basic")

      result = Income.disposable_income(scope, ~D[2026-03-01], ~D[2026-03-01])

      assert result.gross_cents == 0
      assert result.disposable_cents == -40_000
      assert result.savings_rate == nil
    end
  end
end
