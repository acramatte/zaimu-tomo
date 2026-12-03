defmodule ZaimuTomoWeb.FinancialAccountHistoryTest do
  use ExUnit.Case, async: true

  alias ZaimuTomo.FinancialAccounts.{BalanceSnapshot, FinancialAccount}
  alias ZaimuTomoWeb.FinancialAccountHistory

  describe "first_month/1, period/1 and period_label/1" do
    test "returns the twelve inclusive months ending at the reference month" do
      assert FinancialAccountHistory.first_month(~D[2026-09-30]) == ~D[2025-10-01]

      assert FinancialAccountHistory.period(~D[2026-09-03]) ==
               Date.range(~D[2025-10-01], ~D[2026-09-30])

      assert FinancialAccountHistory.period_label(~D[2026-09-30]) == "Oct 2025 – Sep 2026"
    end
  end

  describe "series/3" do
    test "keeps every snapshot day in the window, using the latest snapshot of a day" do
      account = %FinancialAccount{id: 1, name: "Everyday", currency: "EUR"}

      snapshots = [
        snapshot(1, 1, ~D[2025-09-30], 1_000),
        snapshot(2, 1, ~D[2025-10-08], 2_000),
        snapshot(3, 1, ~D[2025-10-31], 3_000),
        snapshot(4, 1, ~D[2025-10-31], 4_000),
        snapshot(5, 1, ~D[2025-10-15], -500),
        snapshot(6, 1, ~D[2026-09-30], 9_000),
        snapshot(7, 1, ~D[2026-10-01], 10_000)
      ]

      assert [series] =
               FinancialAccountHistory.series([account], Enum.reverse(snapshots), ~D[2026-09-30])

      assert series.account_id == account.id
      assert series.currency == "EUR"

      assert series.points == [
               %{date: ~D[2025-10-08], value: 2_000},
               %{date: ~D[2025-10-15], value: -500},
               %{date: ~D[2025-10-31], value: 4_000},
               %{date: ~D[2026-09-30], value: 9_000}
             ]
    end

    test "keeps each account's currency and assigns distinct colors in stable name order" do
      accounts = [
        %FinancialAccount{id: 2, name: "Travel", currency: "USD"},
        %FinancialAccount{id: 1, name: "Everyday", currency: "EUR"}
      ]

      assert [everyday, travel] = FinancialAccountHistory.series(accounts, [], ~D[2026-09-30])
      assert everyday.name == "Everyday"
      assert everyday.currency == "EUR"
      assert travel.name == "Travel"
      assert travel.currency == "USD"
      refute everyday.color == travel.color
      assert everyday.points == []
    end
  end

  describe "total_series/3" do
    test "carries prior balances and waits until every account has a known balance" do
      accounts = [
        %FinancialAccount{id: 1, name: "Everyday", currency: "EUR"},
        %FinancialAccount{id: 2, name: "Savings", currency: "EUR"},
        %FinancialAccount{id: 3, name: "Dollar", currency: "USD"}
      ]

      snapshots = [
        snapshot(1, 1, ~D[2025-08-01], 500),
        snapshot(2, 1, ~D[2025-09-30], 1_000),
        snapshot(3, 2, ~D[2025-12-10], 2_000),
        snapshot(4, 1, ~D[2026-02-01], 1_500),
        snapshot(5, 3, ~D[2025-09-01], -500),
        snapshot(6, 3, ~D[2026-09-25], 0),
        snapshot(7, 1, ~D[2026-09-30], 99_999),
        snapshot(8, 99, ~D[2025-10-01], 99_999)
      ]

      assert [eur, usd] =
               FinancialAccountHistory.total_series(
                 accounts,
                 Enum.reverse(snapshots),
                 ~D[2026-09-20]
               )

      assert eur.kind == :total
      assert eur.account_id == "total-EUR"
      assert eur.currency == "EUR"

      assert eur.points == [
               %{date: ~D[2025-12-10], value: 3_000},
               %{date: ~D[2026-02-01], value: 3_500},
               %{date: ~D[2026-09-20], value: 3_500}
             ]

      assert usd.points == [
               %{date: ~D[2025-10-01], value: -500},
               %{date: ~D[2026-09-20], value: -500}
             ]

      [_, updated_usd] = FinancialAccountHistory.total_series(accounts, snapshots, ~D[2026-09-30])
      assert List.last(updated_usd.points) == %{date: ~D[2026-09-30], value: 0}
      assert Enum.at(updated_usd.points, -2) == %{date: ~D[2026-09-25], value: 0}
    end

    test "does not turn an account with no snapshots into a zero balance" do
      accounts = [
        %FinancialAccount{id: 1, name: "Known", currency: "CHF"},
        %FinancialAccount{id: 2, name: "Unknown", currency: "CHF"}
      ]

      [total] =
        FinancialAccountHistory.total_series(
          accounts,
          [snapshot(1, 1, ~D[2025-09-01], 0)],
          ~D[2026-09-30]
        )

      assert total.points == []
      assert FinancialAccountHistory.total_series([], [], ~D[2026-09-30]) == []
    end

    test "uses chronological insertion time before ID for same-day corrections" do
      account = %FinancialAccount{id: 1, name: "Savings", currency: "EUR"}
      earlier = %{snapshot(2, 1, ~D[2026-09-01], 1_000) | inserted_at: ~U[2026-12-31 23:59:59Z]}
      later = %{snapshot(1, 1, ~D[2026-09-01], 2_000) | inserted_at: ~U[2027-01-01 00:00:00Z]}

      [individual] = FinancialAccountHistory.series([account], [earlier, later], ~D[2026-09-30])
      [total] = FinancialAccountHistory.total_series([account], [earlier, later], ~D[2026-09-30])
      assert List.last(individual.points).value == 2_000
      assert List.last(total.points).value == 2_000

      tied = %{later | id: 3, amount_cents: 3_000}
      [total] = FinancialAccountHistory.total_series([account], [tied, later], ~D[2026-09-30])
      assert List.last(total.points).value == 3_000
    end
  end

  defp snapshot(id, account_id, recorded_on, amount_cents) do
    %BalanceSnapshot{
      id: id,
      financial_account_id: account_id,
      recorded_on: recorded_on,
      amount_cents: amount_cents,
      inserted_at: DateTime.new!(recorded_on, ~T[00:00:00]) |> DateTime.add(id)
    }
  end
end
