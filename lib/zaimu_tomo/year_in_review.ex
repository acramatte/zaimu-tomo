defmodule ZaimuTomo.YearInReview do
  @moduledoc "Annual highlights from posted invoices, one currency at a time."
  import Ecto.Query

  alias ZaimuTomo.Accounting
  alias ZaimuTomo.Accounts.Scope
  alias ZaimuTomo.Repo
  alias ZaimuTomo.Statements.Statement

  def build(%Scope{user: user}, %Date{} = through, preferred_currency) do
    start = Date.new!(through.year, 1, 1)

    groups =
      user.id
      |> Accounting.list_posted_journal_entries(start, Date.add(through, 1))
      |> Enum.filter(&(&1.amount_cents > 0))
      |> Enum.group_by(& &1.currency)

    currencies = Enum.sort(Map.keys(groups))

    currency =
      Enum.find([preferred_currency, user.base_currency | currencies], &Map.has_key?(groups, &1))

    if currency do
      entries = Map.fetch!(groups, currency)
      monthly = totals(entries, & &1.date.month)
      months = for month <- 1..through.month, do: Map.get(monthly, month, 0)

      statements =
        from s in Statement,
          where:
            s.user_id == ^user.id and s.currency == ^currency and
              not is_nil(s.extracted_at) and is_nil(s.failure_code) and
              s.period_end >= ^start and s.period_end <= ^through

      %{
        currencies: currencies,
        currency: currency,
        total: Enum.sum(months),
        count: length(entries),
        months: months,
        peak: Enum.find_index(months, &(&1 == Enum.max(months))) + 1,
        categories: categories(entries),
        merchant: merchant(entries),
        largest: Enum.max_by(entries, & &1.amount_cents),
        small: small_purchases(entries),
        statements: Repo.aggregate(statements, :count)
      }
    end
  end

  defp totals(entries, key) do
    Enum.reduce(entries, %{}, fn e, acc ->
      Map.update(acc, key.(e), e.amount_cents, &(&1 + e.amount_cents))
    end)
  end

  defp categories(entries) do
    {top, rest} =
      entries
      |> totals(&String.downcase(String.trim(&1.category)))
      |> Enum.sort_by(fn {category, amount} -> {-amount, category} end)
      |> Enum.split(5)

    top = Enum.map(top, fn {label, amount} -> {String.capitalize(label), amount} end)

    if rest == [],
      do: top,
      else: top ++ [{"Remaining categories", Enum.sum_by(rest, &elem(&1, 1))}]
  end

  defp merchant(entries) do
    entries
    |> Enum.group_by(&String.downcase(String.trim(&1.issuer || "")))
    |> Map.delete("")
    |> Enum.sort_by(fn {issuer, rows} -> {-length(rows), issuer} end)
    |> case do
      [{_, [first, _ | _] = rows} | _] ->
        %{
          issuer: String.trim(first.issuer),
          count: length(rows),
          months: Enum.frequencies_by(rows, & &1.date.month)
        }

      _ ->
        nil
    end
  end

  defp small_purchases(entries) do
    # Use the user's own lower quartile instead of a fixed threshold across currencies.
    amounts = Enum.sort(Enum.map(entries, & &1.amount_cents))
    threshold = Enum.at(amounts, div(length(amounts) - 1, 4))
    small = Enum.take_while(amounts, &(&1 <= threshold))

    if length(small) >= 2 and length(small) < length(entries) do
      %{count: length(small), total: Enum.sum(small), threshold: threshold}
    end
  end
end
