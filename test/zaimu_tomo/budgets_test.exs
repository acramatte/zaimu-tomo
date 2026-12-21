defmodule ZaimuTomo.BudgetsTest do
  use ZaimuTomo.DataCase, async: true
  use ExUnitProperties

  import ZaimuTomo.AccountsFixtures
  import ZaimuTomo.ReviewFixtures

  alias ZaimuTomo.Budgets
  alias ZaimuTomo.Budgets.CategoryBudget
  alias ZaimuTomo.Budgets.SpendingPlan
  alias ZaimuTomo.Income
  alias ZaimuTomo.Repo

  setup do
    user = user_fixture()
    %{scope: user_scope_fixture(user), user: user}
  end

  defp payslip(scope, month, gross, social \\ "0", tax \\ "0") do
    {:ok, record} =
      Income.create_income_record(scope, %{
        "month" => month,
        "source" => "Acme AG",
        "currency" => "CHF",
        "gross" => gross,
        "social_contributions" => social,
        "withholding_tax" => tax
      })

    record
  end

  defp entry(scope, date, cents, opts) do
    journal_entry_fixture(scope, %{invoice_date: date, amount_to_pay_cents: cents}, opts)
  end

  describe "spending plan" do
    test "returns an unsaved struct until configured, then saves, updates, and clears targets", %{
      scope: scope
    } do
      initial = Budgets.get_spending_plan(scope)
      refute SpendingPlan.configured?(initial)
      assert initial.savings_target_pct == nil
      assert initial.wants_limit_pct == nil

      assert {:ok, saved} =
               Budgets.save_spending_plan(scope, %{
                 "savings_target_pct" => "25",
                 "wants_limit_pct" => "20"
               })

      assert saved.savings_target_pct == 25
      assert saved.wants_limit_pct == 20
      assert SpendingPlan.configured?(saved)

      assert {:ok, updated} =
               Budgets.save_spending_plan(scope, %{
                 "savings_target_pct" => "30",
                 "wants_limit_pct" => ""
               })

      assert updated.id == saved.id
      assert updated.savings_target_pct == 30
      assert updated.wants_limit_pct == nil

      assert {:ok, cleared} =
               Budgets.save_spending_plan(scope, %{
                 "savings_target_pct" => "",
                 "wants_limit_pct" => ""
               })

      refute SpendingPlan.configured?(cleared)
    end

    test "rejects out-of-range percentages and sums above 100%", %{scope: scope} do
      assert {:error, cs} = Budgets.save_spending_plan(scope, %{"savings_target_pct" => "-1"})
      assert %{savings_target_pct: _} = errors_on(cs)

      assert {:error, cs} = Budgets.save_spending_plan(scope, %{"wants_limit_pct" => "101"})
      assert %{wants_limit_pct: _} = errors_on(cs)

      assert {:error, cs} =
               Budgets.save_spending_plan(scope, %{
                 "savings_target_pct" => "60",
                 "wants_limit_pct" => "41"
               })

      assert %{wants_limit_pct: ["plus savings target cannot exceed 100%"]} = errors_on(cs)
    end

    test "enforces spending_plans check constraints in Postgres", %{user: user} do
      for {attrs, constraint} <- [
            {%{savings_target_pct: -1}, ~r/spending_plans_savings_target_pct_check/},
            {%{savings_target_pct: 101}, ~r/spending_plans_savings_target_pct_check/},
            {%{wants_limit_pct: -1}, ~r/spending_plans_wants_limit_pct_check/},
            {%{wants_limit_pct: 101}, ~r/spending_plans_wants_limit_pct_check/},
            {%{savings_target_pct: 70, wants_limit_pct: 40}, ~r/spending_plans_pct_sum_check/}
          ] do
        assert_raise Ecto.ConstraintError, constraint, fn ->
          Repo.insert!(struct(%SpendingPlan{user_id: user.id}, attrs))
        end
      end
    end

    test "enforces category_budgets check constraints and unique index in Postgres", %{
      user: user
    } do
      for {attrs, constraint} <- [
            {%{category: "   ", period: "monthly", limit_cents: 100},
             ~r/category_budgets_category_not_blank_check/},
            {%{category: "Travel", period: "weekly", limit_cents: 100},
             ~r/category_budgets_period_check/},
            {%{category: "Travel", period: "monthly", limit_cents: 0},
             ~r/category_budgets_limit_cents_check/},
            {%{category: "Travel", period: "monthly", limit_cents: -500},
             ~r/category_budgets_limit_cents_check/}
          ] do
        assert_raise Ecto.ConstraintError, constraint, fn ->
          Repo.insert!(struct(%CategoryBudget{user_id: user.id}, attrs))
        end
      end

      Repo.insert!(%CategoryBudget{
        user_id: user.id,
        category: "Groceries",
        period: "monthly",
        limit_cents: 50_000
      })

      assert_raise Ecto.ConstraintError, ~r/category_budgets_user_category_index/, fn ->
        Repo.insert!(%CategoryBudget{
          user_id: user.id,
          category: "  groceries ",
          period: "annual",
          limit_cents: 600_000
        })
      end
    end

    test "isolates plans per user", %{scope: scope} do
      other = user_scope_fixture()

      assert {:ok, _} =
               Budgets.save_spending_plan(other, %{
                 "savings_target_pct" => "50",
                 "wants_limit_pct" => "10"
               })

      refute SpendingPlan.configured?(Budgets.get_spending_plan(scope))
    end
  end

  describe "category budgets" do
    test "creates, updates period without clearing amount, and deletes ceilings", %{scope: scope} do
      assert {:ok, budget} =
               Budgets.create_category_budget(scope, %{
                 "category" => "  Travel ",
                 "period" => "annual",
                 "limit" => "2400.50"
               })

      assert budget.category == "Travel"
      assert budget.period == "annual"
      assert budget.limit_cents == 240_050

      assert {:ok, updated} =
               Budgets.update_category_budget(scope, budget, %{"period" => "monthly"})

      assert updated.period == "monthly"
      assert updated.limit_cents == 240_050

      assert {:error, cs} = Budgets.update_category_budget(scope, updated, %{"limit" => ""})
      assert %{limit: ["can't be blank"]} = errors_on(cs)

      assert {:ok, _} = Budgets.delete_category_budget(scope, updated)
      assert Budgets.list_category_budgets(scope) == []
    end

    test "validates category, period, decimals, and positive bounded amounts", %{scope: scope} do
      for {attrs, field, msg} <- [
            {%{"category" => "   ", "period" => "monthly", "limit" => "100"}, :category,
             "can't be blank"},
            {%{"category" => "Food", "period" => "weekly", "limit" => "100"}, :period,
             "is invalid"},
            {%{"category" => "Food", "period" => "monthly", "limit" => "0"}, :limit,
             "must be greater than 0"},
            {%{"category" => "Food", "period" => "monthly", "limit" => "-10"}, :limit,
             "must be greater than 0"},
            {%{"category" => "Food", "period" => "monthly", "limit" => "10.123"}, :limit,
             "must have at most two decimal places"},
            {%{"category" => "Food", "period" => "monthly", "limit" => "21474836.48"}, :limit,
             "is too large"}
          ] do
        assert {:error, cs} = Budgets.create_category_budget(scope, attrs)
        assert msg in Map.fetch!(errors_on(cs), field)
      end
    end

    test "enforces unique category case-insensitively per user", %{scope: scope} do
      assert {:ok, _} =
               Budgets.create_category_budget(scope, %{
                 "category" => "Groceries",
                 "period" => "monthly",
                 "limit" => "500"
               })

      assert {:error, cs} =
               Budgets.create_category_budget(scope, %{
                 "category" => "  groceries ",
                 "period" => "annual",
                 "limit" => "6000"
               })

      assert %{category: ["already has a budget ceiling"]} = errors_on(cs)

      other = user_scope_fixture()

      assert {:ok, _} =
               Budgets.create_category_budget(other, %{
                 "category" => "groceries",
                 "period" => "monthly",
                 "limit" => "400"
               })
    end

    test "enforces ownership on fetch, update, and delete", %{scope: scope} do
      other = user_scope_fixture()

      {:ok, foreign} =
        Budgets.create_category_budget(other, %{
          "category" => "Travel",
          "period" => "annual",
          "limit" => "1000"
        })

      assert_raise Ecto.NoResultsError, fn -> Budgets.get_category_budget!(scope, foreign.id) end
      assert_raise MatchError, fn -> Budgets.update_category_budget(scope, foreign, %{}) end
      assert_raise MatchError, fn -> Budgets.delete_category_budget(scope, foreign) end
    end
  end

  describe "overview/2" do
    test "evaluates disposable targets, needs/wants split, and excludes mandatory charges", %{
      scope: scope
    } do
      payslip(scope, "2026-03", "6000", "600", "400")
      # March disposable = 6000 - 600 - 400 - 400 (LAMal) = 4600 CHF (460_000 cents)
      entry(scope, "2026-03-01", 40_000,
        category: "Insurance",
        need_or_want: "need",
        mandatory_kind: "health_basic"
      )

      entry(scope, "2026-03-05", 100_000, category: "Groceries", need_or_want: "need")
      entry(scope, "2026-03-10", 90_000, category: "Outings", need_or_want: "want")

      # Unclassified legacy entry counts toward ordinary spending without losing cents.
      legacy = entry(scope, "2026-03-12", 10_000, category: "Misc", need_or_want: "need")
      legacy |> Ecto.Changeset.change(need_or_want: nil) |> Repo.update!()

      # Earlier month feeds YTD only.
      payslip(scope, "2026-02", "5000", "500", "300")
      entry(scope, "2026-02-10", 50_000, category: "Travel", need_or_want: "want")

      # Unposted entry and other user's data never count.
      entry(scope, "2026-03-15", 77_700, post: false)
      other = user_scope_fixture()
      payslip(other, "2026-03", "9000")
      entry(other, "2026-03-15", 88_800, category: "Outings", need_or_want: "want")

      {:ok, _} =
        Budgets.save_spending_plan(scope, %{
          "savings_target_pct" => "60",
          "wants_limit_pct" => "20"
        })

      overview = Budgets.overview(scope, ~D[2026-03-20])

      assert overview.month.disposable_cents == 460_000
      assert overview.month.needs_cents == 100_000
      assert overview.month.wants_cents == 90_000
      assert overview.month.unclassified_cents == 10_000
      assert overview.month.other_spending_cents == 200_000
      assert overview.month.savings_cents == 260_000

      # Savings target: 60% of 460_000 = 276_000; spendable = 184_000; remaining = -16_000.
      assert overview.month.savings_target_cents == 276_000
      assert overview.month.spendable_cents == 184_000
      assert overview.month.remaining_to_spend_cents == -16_000
      assert overview.month.savings_status == :behind

      # Wants guardrail: 20% of 460_000 = 92_000; 90_000 is > 85% => :warn.
      assert overview.month.wants_limit_cents == 92_000
      assert overview.month.wants_remaining_cents == 2_000
      assert overview.month.wants_status == :warn
      assert overview.month.wants_bar_class == "warn"

      # YTD disposable = 460_000 + 420_000 = 880_000; wants = 90_000 + 50_000 = 140_000 (15.9%)
      assert overview.ytd.disposable_cents == 880_000
      assert overview.ytd.wants_cents == 140_000
      assert overview.ytd.wants_status == :ok
      assert overview.ytd.savings_cents == 880_000 - 250_000
      assert overview.ytd.savings_status == :on_track
    end

    test "handles zero/negative disposable income and 0% wants guardrail safely", %{scope: scope} do
      entry(scope, "2026-03-01", 40_000, mandatory_kind: "health_basic")
      entry(scope, "2026-03-05", 5_000, category: "Coffee", need_or_want: "want")

      {:ok, _} =
        Budgets.save_spending_plan(scope, %{
          "savings_target_pct" => "20",
          "wants_limit_pct" => "0"
        })

      no_disposable = Budgets.overview(scope, ~D[2026-03-10])
      assert no_disposable.month.savings_target_cents == nil
      assert no_disposable.month.savings_status == nil
      assert no_disposable.month.wants_limit_cents == nil
      assert no_disposable.month.wants_status == nil

      payslip(scope, "2026-04", "1000")
      entry(scope, "2026-04-05", 100, category: "Coffee", need_or_want: "want")
      zero_wants = Budgets.overview(scope, ~D[2026-04-10])
      assert zero_wants.month.wants_limit_cents == 0
      assert zero_wants.month.wants_pct_used == 100.0
      assert zero_wants.month.wants_status == :over
      assert zero_wants.month.wants_bar_class == "over"

      payslip(scope, "2026-05", "1000")
      zero_wants_clean = Budgets.overview(scope, ~D[2026-05-10])
      assert zero_wants_clean.month.wants_pct_used == 0.0
      assert zero_wants_clean.month.wants_status == :ok
    end

    test "evaluates monthly and annual YTD category ceilings case-insensitively and clamps credits",
         %{scope: scope} do
      {:ok, monthly} =
        Budgets.create_category_budget(scope, %{
          "category" => "Groceries",
          "period" => "monthly",
          "limit" => "100"
        })

      {:ok, annual} =
        Budgets.create_category_budget(scope, %{
          "category" => "Travel",
          "period" => "annual",
          "limit" => "500"
        })

      {:ok, refund_cat} =
        Budgets.create_category_budget(scope, %{
          "category" => "Refunds",
          "period" => "monthly",
          "limit" => "50"
        })

      entry(scope, "2026-01-10", 30_000, category: "  travel ")
      entry(scope, "2026-03-05", 25_000, category: "TRAVEL")
      entry(scope, "2026-02-05", 9_000, category: "groceries")
      entry(scope, "2026-03-05", 9_000, category: "groceries")
      entry(scope, "2026-03-06", -2_000, category: "refunds")
      # April is after the selected March month, so excluded from March YTD.
      entry(scope, "2026-04-01", 99_000, category: "Travel")

      overview = Budgets.overview(scope, ~D[2026-03-15])

      assert overview.over_count == 1
      assert overview.warn_count == 1

      by_id = Map.new(overview.category_budgets, &{&1.budget.id, &1})

      assert %{spent_cents: 9_000, remaining_cents: 1_000, status: :warn, bar_class: "warn"} =
               by_id[monthly.id]

      assert %{spent_cents: 55_000, remaining_cents: -5_000, status: :over, bar_pct: 100.0} =
               by_id[annual.id]

      assert %{spent_cents: -2_000, pct_used: +0.0, bar_pct: +0.0, status: :ok} =
               by_id[refund_cat.id]

      assert %CategoryBudget{} = by_id[monthly.id].budget
    end
  end

  describe "overview/2 properties" do
    property "preserves accounting identities and percentage bounds across arbitrary inputs" do
      check all(
              gross_cents <- integer(0..1_000_000),
              social_ratio <- integer(0..50),
              tax_ratio <- integer(0..50),
              mandatory_cents <- integer(0..300_000),
              need_cents <- integer(-50_000..300_000),
              want_cents <- integer(-50_000..300_000),
              unclassified_cents <- integer(-20_000..100_000),
              savings_pct <- one_of([constant(nil), integer(0..100)]),
              wants_pct <-
                one_of([constant(nil), integer(0..(100 - (savings_pct || 0)))]),
              ceiling_cents <- integer(1..500_000),
              max_runs: 25
            ) do
        run_scope = user_scope_fixture()
        social_cents = div(gross_cents * social_ratio, 100)
        tax_cents = div(gross_cents * tax_ratio, 100)

        payslip(
          run_scope,
          "2026-03",
          cents_str(gross_cents),
          cents_str(social_cents),
          cents_str(tax_cents)
        )

        entry(run_scope, "2026-03-01", mandatory_cents,
          category: "Taxes",
          mandatory_kind: "tax"
        )

        entry(run_scope, "2026-03-05", need_cents, category: "Groceries", need_or_want: "need")
        entry(run_scope, "2026-03-06", want_cents, category: "Outings", need_or_want: "want")

        legacy = entry(run_scope, "2026-03-07", unclassified_cents, category: "Misc")
        legacy |> Ecto.Changeset.change(need_or_want: nil) |> Repo.update!()

        {:ok, _} =
          Budgets.save_spending_plan(run_scope, %{
            "savings_target_pct" => savings_pct,
            "wants_limit_pct" => wants_pct
          })

        {:ok, _} =
          Budgets.create_category_budget(run_scope, %{
            "category" => "Outings",
            "period" => "monthly",
            "limit" => cents_str(ceiling_cents)
          })

        overview = Budgets.overview(run_scope, ~D[2026-03-15])
        month = overview.month

        assert month.needs_cents + month.wants_cents + month.unclassified_cents ==
                 month.other_spending_cents

        assert month.disposable_cents - month.other_spending_cents == month.savings_cents

        if month.disposable_cents > 0 do
          if is_integer(savings_pct) do
            assert month.remaining_to_spend_cents ==
                     month.savings_cents - month.savings_target_cents

            expected_status = if month.remaining_to_spend_cents >= 0, do: :on_track, else: :behind
            assert month.savings_status == expected_status
          end

          if is_integer(wants_pct) do
            assert month.wants_bar_pct >= 0.0 and month.wants_bar_pct <= 100.0
          end
        else
          assert month.savings_target_cents == nil
          assert month.remaining_to_spend_cents == nil
          assert month.wants_limit_cents == nil
        end

        for item <- overview.category_budgets do
          assert item.bar_pct >= 0.0 and item.bar_pct <= 100.0
        end
      end
    end
  end

  defp cents_str(cents) do
    cents |> Decimal.div(100) |> Decimal.round(2) |> Decimal.to_string()
  end
end
