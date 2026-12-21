defmodule ZaimuTomo.Datasets.ThresholdPolicy do
  @moduledoc """
  Threshold calibration constraints, candidate selection, and benchmark ranking
  policies for decision models.

  Both `:f2` and `:cost` calibration require positive calibration examples so
  recall and escaped errors are actually measurable. Under `:cost`, candidate
  thresholds without a defined, fully-priced `cost_per_correctly_automated`
  (either `TN == 0` or incomplete verification/partial extraction pricing) are
  excluded rather than picked arbitrarily.
  """

  alias ZaimuTomo.Datasets.AutomationEconomics
  alias ZaimuTomo.Datasets.CostModel

  @doc """
  Selects the best threshold from evaluated threshold rows under `config`.

  Returns `nil` when:
    * `rows` is empty or `positive_count == 0`,
    * no candidate satisfies `:min_recall` / `:max_escaped_error_rate`, or
    * under `calibrate_by: :cost`, no remaining candidate has a defined
      `cost_per_correctly_automated` (requires `TN > 0` and complete pricing).
  """
  @spec choose_threshold([map()], non_neg_integer(), CostModel.config()) :: float() | nil
  def choose_threshold([], _positive_count, _config), do: nil
  def choose_threshold(_rows, 0, _config), do: nil

  def choose_threshold(rows, _positive_count, %{calibrate_by: :f2} = config) do
    rows |> filter_constraints(config) |> pick_best_f2()
  end

  def choose_threshold(rows, _positive_count, %{calibrate_by: :cost} = config) do
    rows
    |> filter_constraints(config)
    |> Enum.filter(&defined_cost_row?/1)
    |> pick_min_cost()
  end

  @doc """
  Sorts benchmark entries by either `:f2` (held-out F2, recall, label) or
  `:cost` (lowest defined, complete-pricing `cost_per_correctly_automated`,
  placing unranked/incomplete entries strictly after ranked entries).
  """
  @spec rank_entries([map()], :f2 | :cost, :test | :combined) :: [map()]
  def rank_entries(entries, :f2, _split_key) do
    Enum.sort_by(entries, &{-(&1.test.f2 || -1), -(&1.test.recall || -1), &1.label})
  end

  def rank_entries(entries, :cost, split_key) do
    Enum.sort_by(entries, &cost_sort_key(&1[split_key].economics, &1.label))
  end

  @doc "Sort key for ranking entries by lowest defined, complete-pricing `$/Auto`."
  @spec cost_sort_key(AutomationEconomics.economics() | nil, String.t()) :: tuple()
  def cost_sort_key(nil, label), do: {2, 0.0, 0.0, label}

  def cost_sort_key(econ, label) do
    cpa = econ.cost_per_correctly_automated

    if is_number(cpa) and econ.pricing_complete? do
      tier = if econ.cost_coverage.extraction_complete?, do: 0, else: 1
      {tier, cpa, econ.total_cost, label}
    else
      {2, 0.0, econ.total_cost, label}
    end
  end

  defp filter_constraints(rows, config) do
    Enum.filter(rows, fn row ->
      recall_ok?(row.recall, config.min_recall) and
        escaped_ok?(
          row.economics && row.economics.escaped_error_rate,
          config.max_escaped_error_rate
        )
    end)
  end

  defp defined_cost_row?(%{
         economics: %{cost_per_correctly_automated: cpa, pricing_complete?: true}
       })
       when is_number(cpa),
       do: true

  defp defined_cost_row?(_row), do: false

  defp pick_best_f2([]), do: nil

  defp pick_best_f2(candidates) do
    candidates
    |> Enum.max_by(&f2_threshold_key/1)
    |> Map.fetch!(:threshold)
  end

  defp f2_threshold_key(row),
    do: {row.f2 || -1.0, row.recall || -1.0, -(row.fpr || 1.0), row.threshold}

  defp pick_min_cost([]), do: nil

  defp pick_min_cost(candidates) do
    candidates
    |> Enum.min_by(&cost_threshold_key/1)
    |> Map.fetch!(:threshold)
  end

  defp cost_threshold_key(row) do
    econ = row.economics

    {
      econ.cost_per_correctly_automated,
      econ.total_cost,
      -(row.recall || 0.0),
      -row.threshold
    }
  end

  defp recall_ok?(_recall, nil), do: true
  defp recall_ok?(nil, _min_recall), do: false
  defp recall_ok?(recall, min_recall), do: recall + 1.0e-9 >= min_recall

  defp escaped_ok?(_rate, nil), do: true
  defp escaped_ok?(nil, _max_rate), do: false
  defp escaped_ok?(rate, max_rate), do: rate - 1.0e-9 <= max_rate
end
