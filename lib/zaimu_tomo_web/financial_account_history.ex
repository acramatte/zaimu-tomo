defmodule ZaimuTomoWeb.FinancialAccountHistory do
  @moduledoc """
  Builds the twelve-month balance series used by financial-account charts.

  Account series hold one point per day with a recorded snapshot; the chart
  places each on a date axis and connects them across gaps. Currency totals
  carry each account's latest known balance forward and remain unknown until
  every account in that currency has a recorded balance.
  """

  alias ZaimuTomoWeb.Spending

  @months_per_year 12
  @series_colors [
    "oklch(0.55 0.08 240)",
    "oklch(0.55 0.10 145)",
    "oklch(0.55 0.13 35)",
    "oklch(0.55 0.13 320)",
    "oklch(0.55 0.10 200)",
    "oklch(0.55 0.07 75)",
    "oklch(0.55 0.10 15)",
    "oklch(0.55 0.10 280)"
  ]

  @doc "Returns the first day of the twelve-month period ending in `reference_date`."
  def first_month(%Date{} = reference_date) do
    reference_date
    |> Spending.month_starts(@months_per_year)
    |> List.first()
  end

  @doc "Returns every day a balance chart spans: the twelve whole months ending in `reference_date`."
  def period(%Date{} = reference_date) do
    Date.range(first_month(reference_date), Date.end_of_month(reference_date))
  end

  @doc "Formats the inclusive month range used by an account balance chart."
  def period_label(%Date{} = reference_date) do
    start_label = Calendar.strftime(first_month(reference_date), "%b %Y")
    end_label = Calendar.strftime(reference_date, "%b %Y")
    "#{start_label} – #{end_label}"
  end

  @doc """
  Builds one balance series per account, oldest point first.

  Each point is a day with a recorded snapshot; a day with several snapshots
  uses its latest.
  """
  def series(accounts, snapshots, %Date{} = reference_date)
      when is_list(accounts) and is_list(snapshots) do
    start_date = first_month(reference_date)

    points_by_account =
      snapshots
      |> Enum.filter(fn snapshot ->
        Date.compare(snapshot.recorded_on, start_date) != :lt and
          Date.compare(snapshot.recorded_on, reference_date) != :gt
      end)
      |> Enum.sort_by(&snapshot_order/1, :desc)
      |> Enum.uniq_by(&{&1.financial_account_id, &1.recorded_on})
      |> Enum.reverse()
      |> Enum.group_by(
        & &1.financial_account_id,
        &%{date: &1.recorded_on, value: &1.amount_cents}
      )

    accounts
    |> Enum.sort_by(&{&1.name, &1.id})
    |> Enum.with_index()
    |> Enum.map(fn {account, index} ->
      %{
        account_id: account.id,
        name: account.name,
        currency: account.currency,
        color: Enum.at(@series_colors, rem(index, length(@series_colors))),
        points: Map.get(points_by_account, account.id, [])
      }
    end)
  end

  @doc """
  Builds currency totals from latest-known balances, including pre-window snapshots.

  A total has a point at the start of the period, on every day one of its
  accounts changes, and on `reference_date`, each as of the end of that day.
  """
  def total_series(accounts, snapshots, %Date{} = reference_date) do
    total_series(accounts, snapshots, first_month(reference_date), reference_date)
  end

  def total_series(accounts, snapshots, %Date{} = first_month, %Date{} = reference_date) do
    {baseline, history} =
      snapshots
      |> Enum.filter(&(Date.compare(&1.recorded_on, reference_date) != :gt))
      |> Enum.sort_by(&snapshot_order/1)
      |> Enum.split_with(&(Date.compare(&1.recorded_on, first_month) == :lt))

    baseline_by_account = Map.new(baseline, &{&1.financial_account_id, &1})

    accounts
    |> Enum.group_by(& &1.currency)
    |> Enum.sort_by(&elem(&1, 0))
    |> Enum.map(fn {currency, currency_accounts} ->
      account_ids = MapSet.new(currency_accounts, & &1.id)
      changes = Enum.filter(history, &MapSet.member?(account_ids, &1.financial_account_id))

      %{
        account_id: "total-#{currency}",
        name: "Total wealth",
        currency: currency,
        color: "var(--ink)",
        kind: :total,
        points:
          total_points(
            currency_accounts,
            baseline_by_account,
            changes,
            first_month,
            reference_date
          )
      }
    end)
  end

  defp total_points(accounts, baseline_by_account, changes, first_date, last_date) do
    changes_by_date = Enum.group_by(changes, & &1.recorded_on)

    [first_date | Enum.map(changes, & &1.recorded_on)]
    |> Enum.concat([last_date])
    |> Enum.uniq()
    |> Enum.map_reduce(baseline_by_account, fn date, latest ->
      updated =
        changes_by_date
        |> Map.get(date, [])
        |> Enum.reduce(latest, &Map.put(&2, &1.financial_account_id, &1))

      snapshots = Enum.map(accounts, &Map.get(updated, &1.id))

      point =
        if Enum.all?(snapshots, &(not is_nil(&1))),
          do: %{date: date, value: Enum.sum_by(snapshots, & &1.amount_cents)}

      {point, updated}
    end)
    |> elem(0)
    |> Enum.reject(&is_nil/1)
  end

  defp snapshot_order(snapshot) do
    {Date.to_gregorian_days(snapshot.recorded_on), DateTime.to_unix(snapshot.inserted_at),
     snapshot.id}
  end
end
