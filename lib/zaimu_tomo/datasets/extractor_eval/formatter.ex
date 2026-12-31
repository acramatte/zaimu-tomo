defmodule ZaimuTomo.Datasets.ExtractorEval.Formatter do
  @moduledoc """
  PII-free CLI Markdown formatting and JSON serialization for
  `ZaimuTomo.Datasets.ExtractorEval` single-run and side-by-side comparison
  reports.
  """

  alias ZaimuTomo.Datasets.ExtractorEval.Scoring

  @split_order ~w(train validation test)

  @doc "Formats either a single-run evaluation report or a comparison report."
  @spec format_report(map()) :: String.t()
  def format_report(%{kind: :comparison} = report), do: format_comparison(report)
  def format_report(%{kind: :single} = report), do: format_single(report)

  @doc "Serializes a single-run or comparison report into a PII-free JSON map."
  @spec to_json_map(map()) :: map()
  def to_json_map(%{kind: :comparison} = report) do
    %{
      "kind" => "comparison",
      "splits_filter" => serialize_filter(report.splits_filter),
      "challenge_only" => report.challenge_only,
      "shared_count" => report.shared_count,
      "baseline" => report.baseline,
      "entries" => Enum.map(report.entries, &comparison_entry_json/1),
      "deltas" => Enum.map(report.deltas, &delta_json/1)
    }
  end

  def to_json_map(%{kind: :single} = report) do
    %{
      "kind" => "single",
      "source" => report.source,
      "mode" => Atom.to_string(report.mode),
      "splits_filter" => serialize_filter(report.splits_filter),
      "challenge_only" => report.challenge_only,
      "total_records" => report.total_records,
      "evaluated_count" => report.overall.count,
      "skipped" => stringify_keys(report.skipped),
      "replay" => serialize_replay(report.replay),
      "overall" => group_json(report.overall),
      "by_split" => Map.new(report.by_split, fn {k, v} -> {k, group_json(v)} end),
      "challenge" => report.challenge && group_json(report.challenge),
      "operational" => operational_json(report.operational),
      "cases" => Enum.map(report.cases, &case_json/1)
    }
  end

  defp format_single(report) do
    [
      format_single_header(report),
      format_replay_section(report.replay),
      format_skip_line(report.skipped),
      format_summary_table(report),
      format_per_field_table(report.overall),
      format_hygiene_section(report.overall),
      format_operational_section(report.operational, report.overall),
      format_cases_section(report.cases)
    ]
    |> Enum.reject(&is_nil/1)
    |> Enum.join("\n\n")
  end

  defp format_single_header(report) do
    filters = [
      "splits=#{format_filter(report.splits_filter)}",
      if(report.challenge_only, do: "challenge_only=true")
    ]

    filter_text = filters |> Enum.reject(&is_nil/1) |> Enum.join(", ")

    [
      "Invoice Extractor Eval (#{report.mode})",
      "  source: #{report.source}",
      "  filter: #{filter_text}",
      "  records: #{report.total_records} total, #{report.overall.count} evaluated"
    ]
    |> Enum.join("\n")
  end

  defp format_replay_section(nil), do: nil

  defp format_replay_section(replay) do
    lines = [
      "Replay: #{replay.backend}/#{replay.model} | prompt=#{replay.prompt_label} " <>
        "(sha256:#{String.slice(replay.prompt_sha256, 0, 12)})",
      "  attempted=#{replay.attempted} succeeded=#{replay.succeeded} failed=#{replay.failed}" <>
        if(replay.saved_path, do: " | saved=#{replay.saved_path}", else: "")
    ]

    Enum.join(lines, "\n")
  end

  defp format_skip_line(skipped) when map_size(skipped) == 0, do: nil

  defp format_skip_line(skipped) do
    parts =
      skipped
      |> Enum.sort_by(fn {k, _} -> to_string(k) end)
      |> Enum.map_join(", ", fn {k, v} -> "#{k}=#{v}" end)

    "Skipped: #{parts}"
  end

  defp format_summary_table(report) do
    rows =
      [{"overall", report.overall}] ++
        for(
          split <- @split_order,
          Map.has_key?(report.by_split, split),
          do: {split, report.by_split[split]}
        ) ++
        if(report.challenge, do: [{"challenge", report.challenge}], else: [])

    header =
      [
        "## Summary",
        "| Cohort | N | OK | Core 4/4 | Core 5/5 Exact | Core 5/5 Clean | Issuer Hygiene |",
        "| --- | ---: | ---: | ---: | ---: | ---: | ---: |"
      ]

    body =
      Enum.map(rows, fn {label, g} ->
        "| #{label} | #{g.count} | #{format_pct(g.success_rate)} | " <>
          "#{format_pct(g.core_4_exact_rate)} | #{format_pct(g.core_5_exact_rate)} | " <>
          "#{format_pct(g.core_5_clean_rate)} | #{g.issuer_hygiene_violation_count} (#{format_pct(g.issuer_hygiene_violation_rate)}) |"
      end)

    Enum.join(header ++ body, "\n")
  end

  defp format_per_field_table(%{count: 0}), do: nil

  defp format_per_field_table(overall) do
    pf = overall.per_field

    header = [
      "## Per-Field Accuracy",
      "| Field | Metric | Score | Details |",
      "| --- | --- | ---: | --- |"
    ]

    strict_rows =
      Enum.map(Scoring.strict_fields(), fn field ->
        f = pf[field]

        "| #{field} | exact | #{format_pct(f.accuracy)} | #{f.matches}/#{overall.count} (#{f.mismatches} mismatched) |"
      end)

    issuer = pf["issuer"]
    reason = pf["reason_for_payment"]

    issuer_rows = [
      "| issuer | exact (norm) | #{format_pct(issuer.exact_accuracy)} | " <>
        "#{issuer.exact_matches}/#{overall.count} (clean exact: #{format_pct(issuer.clean_exact_accuracy)}) |",
      "| issuer | loose (no suffix) | #{format_pct(issuer.loose_accuracy)} | " <>
        "#{issuer.loose_matches}/#{overall.count} (hygiene violations: #{issuer.hygiene_violations}) |"
    ]

    reason_row = [
      "| reason_for_payment | token F1 / null | #{format_pct(reason.avg_token_f1)} | " <>
        "null agreement: #{format_pct(reason.null_agreement_rate)} (#{reason.null_matches}/#{overall.count}) |"
    ]

    Enum.join(header ++ strict_rows ++ issuer_rows ++ reason_row, "\n")
  end

  defp format_hygiene_section(overall) do
    lines =
      [
        format_pred_hygiene_line(overall),
        format_truth_hygiene_line(overall)
      ]
      |> Enum.reject(&is_nil/1)

    if lines == [], do: nil, else: Enum.join(lines, "\n")
  end

  defp format_pred_hygiene_line(%{issuer_hygiene_violation_count: 0}), do: nil

  defp format_pred_hygiene_line(overall) do
    "Issuer hygiene violations: #{overall.issuer_hygiene_violation_count} (#{format_counts(overall.issuer_hygiene_by_kind)})"
  end

  defp format_truth_hygiene_line(%{truth_hygiene_violation_count: 0}), do: nil

  defp format_truth_hygiene_line(overall) do
    "Ground-truth issuer hygiene notes: #{overall.truth_hygiene_violation_count} (#{format_counts(overall.truth_hygiene_by_kind)})"
  end

  defp format_counts(map) do
    map
    |> Enum.sort_by(fn {k, v} -> {-v, k} end)
    |> Enum.map_join(", ", fn {k, v} -> "#{k}=#{v}" end)
  end

  defp format_operational_section(op, overall) do
    error_part =
      if map_size(overall.error_counts) == 0,
        do: "none",
        else: format_counts(overall.error_counts)

    [
      "## Operational",
      "  latency: p50=#{format_ms(op.latency_p50_ms)}, p95=#{format_ms(op.latency_p95_ms)}, avg=#{format_ms(op.avg_latency_ms)}",
      "  tokens: in=#{op.total_input_tokens} (avg #{format_num(op.avg_input_tokens)}), " <>
        "out=#{op.total_output_tokens} (avg #{format_num(op.avg_output_tokens)}), cost=#{format_cost(op.total_cost)}",
      "  errors: #{error_part}"
    ]
    |> Enum.join("\n")
  end

  defp format_cases_section([]), do: nil

  defp format_cases_section(cases) do
    header = [
      "## Sample Mismatches & Failures (PII-free, showing #{length(cases)})",
      "| Doc ID | Split | Challenge | Status | Failed Fields | Hygiene / Error |",
      "| --- | --- | --- | --- | --- | --- |"
    ]

    rows = Enum.map(cases, &format_case_row/1)
    Enum.join(header ++ rows, "\n")
  end

  defp format_case_row(c) do
    fields = if c.mismatched_fields == [], do: "-", else: Enum.join(c.mismatched_fields, ", ")

    "| #{c.document_id} | #{c.split} | #{c.challenge_eval} | #{c.status} | #{fields} | #{format_case_detail(c)} |"
  end

  defp format_case_detail(%{status: status, error: err, finish_reason: fr}) when status != "ok" do
    base = err || "error"
    if is_binary(fr) and fr != "", do: "#{base} (finish_reason=#{fr})", else: base
  end

  defp format_case_detail(%{hygiene_violations: [_ | _] = violations}),
    do: Enum.join(violations, ", ")

  defp format_case_detail(_case), do: "-"

  defp format_comparison(report) do
    [
      format_comparison_header(report),
      format_comparison_leaderboard(report.entries),
      format_comparison_splits(report.entries),
      format_comparison_deltas(report.baseline, report.deltas)
    ]
    |> Enum.reject(&is_nil/1)
    |> Enum.join("\n\n")
  end

  defp format_comparison_header(report) do
    [
      "Invoice Extractor Comparison (shared cohort: #{report.shared_count} docs)",
      "  baseline: #{report.baseline} | splits=#{format_filter(report.splits_filter)}" <>
        if(report.challenge_only, do: " | challenge_only=true", else: "")
    ]
    |> Enum.join("\n")
  end

  defp format_comparison_leaderboard(entries) do
    header = [
      "## Leaderboard (Shared Cohort)",
      "| Entry | OK | Core 4/4 | Core 5/5 Exact | Core 5/5 Clean | Issuer Exact | Issuer Hygiene | Reason F1 | p50 | Cost |",
      "| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |"
    ]

    rows =
      Enum.map(entries, fn e ->
        g = e.overall
        pf = g.per_field

        "| #{e.label} | #{format_pct(g.success_rate)} | #{format_pct(g.core_4_exact_rate)} | " <>
          "#{format_pct(g.core_5_exact_rate)} | #{format_pct(g.core_5_clean_rate)} | " <>
          "#{format_pct(pf["issuer"].exact_accuracy)} | #{g.issuer_hygiene_violation_count} | " <>
          "#{format_pct(pf["reason_for_payment"].avg_token_f1)} | " <>
          "#{format_ms(e.operational.latency_p50_ms)} | #{format_cost(e.operational.total_cost)} |"
      end)

    Enum.join(header ++ rows, "\n")
  end

  defp format_comparison_splits(entries) do
    present_splits =
      Enum.filter(@split_order, fn split ->
        Enum.any?(entries, &Map.has_key?(&1.by_split, split))
      end)

    build_comparison_splits_table(present_splits, entries)
  end

  defp build_comparison_splits_table([], _entries), do: nil

  defp build_comparison_splits_table(present_splits, entries) do
    header = [
      "## Core 5/5 Exact by Split",
      "| Entry | " <> Enum.join(present_splits, " | ") <> " |",
      "| --- | " <> Enum.map_join(present_splits, " | ", fn _ -> "---:" end) <> " |"
    ]

    rows = Enum.map(entries, &format_split_row(&1, present_splits))
    Enum.join(header ++ rows, "\n")
  end

  defp format_split_row(entry, splits) do
    cells = Enum.map_join(splits, " | ", &format_split_cell(Map.get(entry.by_split, &1)))
    "| #{entry.label} | #{cells} |"
  end

  defp format_split_cell(nil), do: "-"

  defp format_split_cell(g),
    do: "#{format_pct(g.core_5_exact_rate)} (#{g.core_5_exact_count}/#{g.count})"

  defp format_comparison_deltas(_baseline, []), do: nil

  defp format_comparison_deltas(baseline, deltas) do
    blocks =
      Enum.map(deltas, fn d ->
        lines = [
          "### #{d.label} vs #{baseline}",
          "  Core 5/5 Exact: #{format_delta_pct(d.delta_core_5_exact_rate)} | " <>
            "Core 5/5 Clean: #{format_delta_pct(d.delta_core_5_clean_rate)} | " <>
            "Core 4/4: #{format_delta_pct(d.delta_core_4_exact_rate)} | " <>
            "Hygiene violations: #{format_signed_int(d.delta_hygiene_violations)}",
          "  Improved docs (Core 5/5): #{d.improved_count} | Regressed docs (Core 5/5): #{d.regressed_count}"
        ]

        improved_lines = format_delta_cases("  + improved", d.improved_cases)
        regressed_lines = format_delta_cases("  - regressed", d.regressed_cases)

        (lines ++ improved_lines ++ regressed_lines) |> Enum.join("\n")
      end)

    Enum.join(["## Deltas vs Baseline" | blocks], "\n\n")
  end

  defp format_delta_cases(_prefix, []), do: []

  defp format_delta_cases(prefix, cases) do
    Enum.map(cases, fn c ->
      "#{prefix}: doc=#{c.document_id} (#{c.split}) fields=[#{Enum.join(c.fields, ", ")}]"
    end)
  end

  defp comparison_entry_json(entry) do
    %{
      "label" => entry.label,
      "source" => entry.source,
      "pre_intersection_count" => entry.pre_intersection_count,
      "pre_intersection_failed" => entry.pre_intersection_failed,
      "overall" => group_json(entry.overall),
      "by_split" => Map.new(entry.by_split, fn {k, v} -> {k, group_json(v)} end),
      "challenge" => entry.challenge && group_json(entry.challenge),
      "operational" => operational_json(entry.operational)
    }
  end

  defp delta_json(d) do
    %{
      "label" => d.label,
      "delta_core_4_exact_rate" => d.delta_core_4_exact_rate,
      "delta_core_5_exact_rate" => d.delta_core_5_exact_rate,
      "delta_core_5_clean_rate" => d.delta_core_5_clean_rate,
      "delta_hygiene_violations" => d.delta_hygiene_violations,
      "improved_count" => d.improved_count,
      "regressed_count" => d.regressed_count,
      "improved_cases" => Enum.map(d.improved_cases, &delta_case_json/1),
      "regressed_cases" => Enum.map(d.regressed_cases, &delta_case_json/1)
    }
  end

  defp delta_case_json(c) do
    %{"document_id" => c.document_id, "split" => c.split, "fields" => c.fields}
  end

  defp group_json(g) do
    %{
      "count" => g.count,
      "succeeded" => g.succeeded,
      "failed" => g.failed,
      "success_rate" => g.success_rate,
      "error_counts" => g.error_counts,
      "core_4_exact_count" => g.core_4_exact_count,
      "core_4_exact_rate" => g.core_4_exact_rate,
      "core_5_exact_count" => g.core_5_exact_count,
      "core_5_exact_rate" => g.core_5_exact_rate,
      "core_5_clean_count" => g.core_5_clean_count,
      "core_5_clean_rate" => g.core_5_clean_rate,
      "issuer_hygiene_violation_count" => g.issuer_hygiene_violation_count,
      "issuer_hygiene_violation_rate" => g.issuer_hygiene_violation_rate,
      "issuer_hygiene_by_kind" => g.issuer_hygiene_by_kind,
      "truth_hygiene_violation_count" => g.truth_hygiene_violation_count,
      "truth_hygiene_by_kind" => g.truth_hygiene_by_kind,
      "per_field" => Map.new(g.per_field, fn {k, v} -> {k, stringify_keys(v)} end)
    }
  end

  defp operational_json(op) do
    %{
      "latency_p50_ms" => op.latency_p50_ms,
      "latency_p95_ms" => op.latency_p95_ms,
      "avg_latency_ms" => op.avg_latency_ms,
      "total_input_tokens" => op.total_input_tokens,
      "total_output_tokens" => op.total_output_tokens,
      "avg_input_tokens" => op.avg_input_tokens,
      "avg_output_tokens" => op.avg_output_tokens,
      "total_cost" => op.total_cost
    }
  end

  defp case_json(c) do
    %{
      "document_id" => c.document_id,
      "split" => c.split,
      "challenge_eval" => c.challenge_eval,
      "status" => c.status,
      "error" => c.error,
      "finish_reason" => c.finish_reason,
      "mismatched_fields" => c.mismatched_fields,
      "hygiene_violations" => c.hygiene_violations
    }
  end

  defp serialize_replay(nil), do: nil

  defp serialize_replay(replay) do
    %{
      "backend" => replay.backend,
      "model" => replay.model,
      "prompt_label" => replay.prompt_label,
      "prompt_sha256" => replay.prompt_sha256,
      "attempted" => replay.attempted,
      "succeeded" => replay.succeeded,
      "failed" => replay.failed,
      "saved_path" => replay.saved_path
    }
  end

  defp serialize_filter(:all), do: "all"
  defp serialize_filter(list) when is_list(list), do: list

  defp format_filter(:all), do: "all"
  defp format_filter(list) when is_list(list), do: Enum.join(list, ",")

  defp stringify_keys(map) when is_map(map),
    do: Map.new(map, fn {k, v} -> {to_string(k), v} end)

  defp format_pct(nil), do: "-"
  defp format_pct(rate), do: "#{Float.round(rate * 100.0, 1)}%"

  defp format_delta_pct(nil), do: "-"

  defp format_delta_pct(delta) do
    pct = Float.round(delta * 100.0, 1)
    if pct >= 0, do: "+#{pct}pp", else: "#{pct}pp"
  end

  defp format_signed_int(n) when n >= 0, do: "+#{n}"
  defp format_signed_int(n), do: "#{n}"

  defp format_ms(nil), do: "-"
  defp format_ms(ms) when is_integer(ms), do: "#{ms}ms"
  defp format_ms(ms) when is_float(ms), do: "#{Float.round(ms, 1)}ms"

  defp format_num(nil), do: "-"
  defp format_num(n), do: "#{n}"

  defp format_cost(nil), do: "-"
  defp format_cost(c), do: "$#{:erlang.float_to_binary(c * 1.0, decimals: 4)}"
end
