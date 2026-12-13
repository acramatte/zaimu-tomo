defmodule ZaimuTomo.Datasets.ClairicCalibration do
  @moduledoc """
  Offline calibration sweeps and harness-impact reporting for
  `ZaimuTomo.Datasets.ClairicEval`.

  Computes three dataset-driven views from succeeded Clairic evaluation rows
  without issuing any additional API calls:

    * **Harness impact** — counts how often each deterministic
      `ZaimuTomo.ClairicClient.Harness` rule fired and how often the resulting
      field matched `ground_truth`.
    * **Confidence-gated cascade sweep** — simulates routing high-confidence,
      non-truncated extractions straight through while escalating lower-confidence
      extractions to a fallback LLM or human review.
    * **`invoice_number` `p_null` recovery sweep** — simulates recovering
      Clairic's `guess` when `value` is `nil` across candidate `p_null` cutoffs
      using `ZaimuTomo.ClairicClient.Harness.recover_invoice_number_guess?/6`.
  """

  alias ZaimuTomo.ClairicClient.Harness

  @core_fields ~w(amount_to_pay_cents invoice_date invoice_number currency issuer)
  @confidence_thresholds [0.70, 0.80, 0.85, 0.90, 0.95, 0.98]
  @p_null_thresholds [0.50, 0.60, 0.70, 0.80, 0.90, 0.95]

  @intervention_field %{
    "currency:hint_fallback" => "currency",
    "currency:hint_tiebreak" => "currency",
    "invoice_date:dd_mm_dot_fix" => "invoice_date",
    "invoice_number:p_null_guess_recovery" => "invoice_number"
  }

  @doc "Default min-core-field confidence thresholds swept for cascade calibration."
  @spec confidence_thresholds() :: [float()]
  def confidence_thresholds, do: @confidence_thresholds

  @doc "Default `invoice_number` `p_null` recovery thresholds swept."
  @spec p_null_thresholds() :: [float()]
  def p_null_thresholds, do: @p_null_thresholds

  @doc """
  Builds the non-PII `invoice_number_eval` calibration record stored alongside
  each succeeded evaluation row so `p_null` thresholds can be swept offline.
  """
  @spec build_invoice_number_eval(map(), map(), map(), map(), [String.t()]) :: map()
  def build_invoice_number_eval(clairic_map, ground_truth, fields_meta, guesses, interventions) do
    recovered_live? = "invoice_number:p_null_guess_recovery" in interventions
    raw_value_nil? = recovered_live? or is_nil(clairic_map["invoice_number"])
    gt_value = ground_truth["invoice_number"]
    guess = Map.get(guesses, "invoice_number")
    field_meta = Map.get(fields_meta, "invoice_number", %{})

    %{
      "raw_value_nil" => raw_value_nil?,
      "gt_present" => not is_nil(gt_value) and gt_value != "",
      "has_guess" => is_binary(guess) and String.trim(guess) != "",
      "guess_matches_gt" => normalized_equal?(guess, gt_value),
      "p_null" => Map.get(field_meta, "p_null"),
      "confidence" => Map.get(field_meta, "confidence")
    }
  end

  @doc """
  Computes harness intervention counts and accuracy from succeeded rows.
  """
  @spec compute_harness_stats([map()]) :: %{
          String.t() => %{fired: non_neg_integer(), correct: non_neg_integer()}
        }
  def compute_harness_stats(succeeded) do
    Enum.reduce(succeeded, %{}, &record_row_interventions/2)
  end

  defp record_row_interventions(row, acc) do
    diffs = MapSet.new(row["clairic_diffs"] || [])

    Enum.reduce(row["harness_interventions"] || [], acc, fn intervention, inner ->
      record_intervention(inner, intervention, diffs)
    end)
  end

  defp record_intervention(acc, intervention, diffs) do
    field = Map.get(@intervention_field, intervention)
    delta = if is_binary(field) and not MapSet.member?(diffs, field), do: 1, else: 0

    Map.update(acc, intervention, %{fired: 1, correct: delta}, fn stats ->
      %{fired: stats.fired + 1, correct: stats.correct + delta}
    end)
  end

  @doc """
  Sweeps min-core-field confidence thresholds for a Clairic-first extraction
  cascade over succeeded rows.
  """
  @spec compute_confidence_sweep([map()], [float()]) :: [map()]
  def compute_confidence_sweep(succeeded, thresholds \\ @confidence_thresholds) do
    total = length(succeeded)
    total_errors = Enum.count(succeeded, &(&1["clairic_core_exact"] != true))

    Enum.map(thresholds, fn threshold ->
      {accepted, escalated} = Enum.split_with(succeeded, &passes_confidence_gate?(&1, threshold))
      accepted_count = length(accepted)
      accepted_exact = Enum.count(accepted, &(&1["clairic_core_exact"] == true))
      escaped_errors = accepted_count - accepted_exact
      escalated_errors = Enum.count(escalated, &(&1["clairic_core_exact"] != true))

      %{
        threshold: threshold,
        total: total,
        auto_accept: accepted_count,
        auto_accept_rate: safe_ratio(accepted_count, total),
        auto_accept_exact: accepted_exact,
        auto_accept_precision: safe_ratio(accepted_exact, accepted_count),
        escaped_errors: escaped_errors,
        escalated: length(escalated),
        error_recall: safe_ratio(escalated_errors, total_errors)
      }
    end)
  end

  @doc """
  Sweeps `invoice_number` `p_null` guess-recovery thresholds over succeeded
  rows that recorded `invoice_number_eval`.
  """
  @spec compute_invoice_number_p_null_sweep([map()], [float()], float()) :: [map()]
  def compute_invoice_number_p_null_sweep(
        succeeded,
        thresholds \\ @p_null_thresholds,
        min_confidence \\ Harness.defaults().invoice_number_min_confidence
      ) do
    rows_with_eval = Enum.filter(succeeded, &is_map(&1["invoice_number_eval"]))
    base_correct = Enum.count(rows_with_eval, &raw_invoice_number_correct?/1)

    Enum.map(thresholds, fn threshold ->
      evaluate_p_null_threshold(rows_with_eval, base_correct, threshold, min_confidence)
    end)
  end

  defp evaluate_p_null_threshold(rows_with_eval, base_correct, threshold, min_confidence) do
    total = length(rows_with_eval)

    {recovered_correct, recovered_wrong} =
      Enum.reduce(rows_with_eval, {0, 0}, fn row, counts ->
        accumulate_p_null_outcome(row["invoice_number_eval"], threshold, min_confidence, counts)
      end)

    projected_correct = base_correct + recovered_correct - recovered_wrong

    %{
      threshold: threshold,
      total: total,
      base_correct: base_correct,
      recovered_correct: recovered_correct,
      recovered_wrong: recovered_wrong,
      net_gain: recovered_correct - recovered_wrong,
      projected_correct: projected_correct,
      projected_accuracy: safe_ratio(projected_correct, total)
    }
  end

  defp accumulate_p_null_outcome(eval, threshold, min_confidence, {rc, rw}) do
    case simulate_p_null_recovery(eval, threshold, min_confidence) do
      :recovered_correct -> {rc + 1, rw}
      :recovered_wrong -> {rc, rw + 1}
      :unchanged -> {rc, rw}
    end
  end

  @doc """
  Computes per-field accuracy and error diagnostics across all succeeded rows,
  including high-confidence (`>= 0.85`) miss counts and an `invoice_number`
  miss-mode breakdown (`missed_as_nil` vs `wrong_id` vs `spurious_non_nil`).
  """
  @spec compute_field_diagnostics([map()]) :: %{
          per_field: [map()],
          invoice_number_modes: map()
        }
  def compute_field_diagnostics(succeeded) do
    total = length(succeeded)
    all_fields = @core_fields ++ ["reason_for_payment"]

    per_field =
      Enum.map(all_fields, fn field ->
        summarize_field_errors(succeeded, field, total)
      end)

    %{
      per_field: per_field,
      invoice_number_modes: summarize_invoice_number_modes(succeeded)
    }
  end

  @doc "Formats calibration sections for `ClairicEval.format_summary/1`."
  @spec format_sections(map()) :: [String.t()]
  def format_sections(summary) do
    format_field_diagnostics_section(Map.get(summary, :field_diagnostics)) ++
      format_harness_section(summary.harness) ++
      format_confidence_sweep_section(summary.confidence_sweep) ++
      format_p_null_sweep_section(summary.invoice_number_p_null_sweep)
  end

  # ---------------------------------------------------------------------------
  # Helpers
  # ---------------------------------------------------------------------------

  defp summarize_field_errors(succeeded, field, total) do
    wrong_rows = Enum.filter(succeeded, &(field in (&1["clairic_diffs"] || [])))
    wrong_count = length(wrong_rows)
    high_conf_wrong = Enum.count(wrong_rows, &high_confidence_field?(&1, field, 0.85))
    wrong_confs = Enum.flat_map(wrong_rows, &field_confidence_list(&1, field))

    %{
      field: field,
      correct: total - wrong_count,
      wrong: wrong_count,
      total: total,
      high_conf_wrong: high_conf_wrong,
      wrong_mean_conf: mean_float(wrong_confs)
    }
  end

  defp summarize_invoice_number_modes(succeeded) do
    initial = %{
      missed_as_nil: 0,
      missed_as_nil_with_guess: 0,
      wrong_non_nil: 0,
      spurious_non_nil: 0
    }

    Enum.reduce(succeeded, initial, fn row, acc ->
      classify_invoice_number_row(row, acc)
    end)
  end

  defp classify_invoice_number_row(row, acc) do
    if "invoice_number" in (row["clairic_diffs"] || []) do
      clairic_val = get_in(row, ["clairic", "invoice_number"])
      gt_val = get_in(row, ["ground_truth", "invoice_number"])
      has_guess? = get_in(row, ["invoice_number_eval", "has_guess"]) == true
      update_invoice_number_mode(acc, clairic_val, gt_val, has_guess?)
    else
      acc
    end
  end

  defp update_invoice_number_mode(acc, nil, gt, has_guess?) when is_binary(gt) and gt != "" do
    acc
    |> Map.update!(:missed_as_nil, &(&1 + 1))
    |> Map.update!(:missed_as_nil_with_guess, &(&1 + if(has_guess?, do: 1, else: 0)))
  end

  defp update_invoice_number_mode(acc, val, nil, _has_guess?) when is_binary(val) and val != "",
    do: Map.update!(acc, :spurious_non_nil, &(&1 + 1))

  defp update_invoice_number_mode(acc, _val, _gt, _has_guess?),
    do: Map.update!(acc, :wrong_non_nil, &(&1 + 1))

  defp high_confidence_field?(row, field, threshold) do
    case get_in(row, ["fields", field, "confidence"]) do
      score when is_number(score) -> score >= threshold
      _other -> false
    end
  end

  defp field_confidence_list(row, field) do
    case get_in(row, ["fields", field, "confidence"]) do
      score when is_number(score) -> [score / 1]
      _other -> []
    end
  end

  defp mean_float([]), do: nil
  defp mean_float(values), do: Float.round(Enum.sum(values) / length(values), 3)

  defp passes_confidence_gate?(row, threshold) do
    row["truncated"] != true and
      Enum.all?(@core_fields, fn field ->
        meta = get_in(row, ["fields", field]) || %{}
        score = Map.get(meta, "confidence")

        Map.get(meta, "valid") != false and
          Map.get(meta, "complete") != false and
          is_number(score) and score >= threshold
      end)
  end

  defp raw_invoice_number_correct?(row) do
    eval = row["invoice_number_eval"]

    if eval["raw_value_nil"] do
      not eval["gt_present"]
    else
      "invoice_number" not in (row["clairic_diffs"] || [])
    end
  end

  defp simulate_p_null_recovery(eval, threshold, min_confidence) do
    if eval["raw_value_nil"] and
         eval["has_guess"] and
         Harness.recover_invoice_number_guess?(
           nil,
           "placeholder",
           eval["p_null"],
           eval["confidence"],
           threshold,
           min_confidence
         ) do
      cond do
        eval["gt_present"] and eval["guess_matches_gt"] -> :recovered_correct
        not eval["gt_present"] -> :recovered_wrong
        true -> :unchanged
      end
    else
      :unchanged
    end
  end

  defp normalized_equal?(guess, gt) when is_binary(guess) and is_binary(gt) do
    String.trim(guess) == String.trim(gt)
  end

  defp normalized_equal?(_guess, _gt), do: false

  defp safe_ratio(_num, 0), do: nil
  defp safe_ratio(num, den), do: Float.round(num / den, 4)

  defp format_field_diagnostics_section(nil), do: []
  defp format_field_diagnostics_section(%{per_field: []}), do: []

  defp format_field_diagnostics_section(%{per_field: fields, invoice_number_modes: modes}) do
    if Enum.all?(fields, &(&1.total == 0)) do
      []
    else
      rows = Enum.map(fields, &format_field_diagnostic_row/1)

      mode_line =
        "    invoice_number misses: missed_as_nil=#{modes.missed_as_nil} " <>
          "(with_guess=#{modes.missed_as_nil_with_guess}), " <>
          "wrong_non_nil=#{modes.wrong_non_nil}, spurious_non_nil=#{modes.spurious_non_nil}"

      ["  clairic per-field breakdown (all succeeded):" | rows] ++ [mode_line]
    end
  end

  defp format_field_diagnostic_row(stat) do
    pct = format_pct(safe_ratio(stat.correct, stat.total))
    conf_str = if stat.wrong_mean_conf, do: format_threshold(stat.wrong_mean_conf), else: "n/a"

    "    #{String.pad_trailing(stat.field, 20)} #{stat.correct}/#{stat.total} (#{pct})  " <>
      "wrong=#{stat.wrong}  conf>=0.85_wrong=#{stat.high_conf_wrong}  wrong_conf_mean=#{conf_str}"
  end

  defp format_harness_section(harness) when map_size(harness) == 0, do: []

  defp format_harness_section(harness) do
    rows =
      harness
      |> Enum.sort()
      |> Enum.map(fn {name, %{fired: fired, correct: correct}} ->
        pct = Float.round(correct / max(fired, 1) * 100.0, 1)

        "    #{String.pad_trailing(name, 38)} fired=#{fired}, matched_gt=#{correct}/#{fired} (#{pct}%)"
      end)

    ["  harness interventions:" | rows]
  end

  defp format_confidence_sweep_section([]), do: []

  defp format_confidence_sweep_section(sweep) do
    if Enum.all?(sweep, &(&1.total == 0)) do
      []
    else
      rows =
        Enum.map(sweep, fn row ->
          "    conf>=#{format_threshold(row.threshold)}  " <>
            "auto_accept=#{row.auto_accept}/#{row.total} (#{format_pct(row.auto_accept_rate)})  " <>
            "precision=#{format_pct(row.auto_accept_precision)}  " <>
            "escaped_err=#{row.escaped_errors}  " <>
            "err_recall=#{format_pct(row.error_recall)}"
        end)

      ["  confidence cascade sweep (core fields):" | rows]
    end
  end

  defp format_p_null_sweep_section([]), do: []

  defp format_p_null_sweep_section(sweep) do
    if Enum.all?(sweep, &(&1.total == 0)) do
      []
    else
      ["  invoice_number p_null recovery sweep:" | Enum.map(sweep, &format_p_null_row/1)]
    end
  end

  defp format_p_null_row(row) do
    sign = if row.net_gain >= 0, do: "+", else: ""

    "    p_null<=#{format_threshold(row.threshold)}  " <>
      "recovered_ok=#{row.recovered_correct}  " <>
      "introduced_fp=#{row.recovered_wrong}  " <>
      "net=#{sign}#{row.net_gain}  " <>
      "projected=#{row.projected_correct}/#{row.total} (#{format_pct(row.projected_accuracy)})"
  end

  defp format_threshold(val), do: :erlang.float_to_binary(val / 1, decimals: 2)
  defp format_pct(nil), do: "n/a"
  defp format_pct(ratio), do: "#{Float.round(ratio * 100.0, 1)}%"
end
