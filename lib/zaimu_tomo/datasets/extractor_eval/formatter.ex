defmodule ZaimuTomo.Datasets.ExtractorEval.Formatter do
  @moduledoc "PII-free Markdown and JSON for single-run and comparison invoice extractor reports."

  alias ZaimuTomo.Datasets.ExtractorEval.Scoring

  @doc "Formats either a single-run evaluation report or a comparison report."
  @spec format_report(map()) :: String.t()
  def format_report(%{kind: :single} = report) do
    filter = filters(report, ", ")

    sections([
      [
        "Invoice Extractor Eval (#{report.mode})",
        "  source: #{report.source}",
        "  filter: #{filter}",
        "  records: #{report.total_records} total, #{report.overall.count} evaluated"
      ],
      replay_lines(report.replay),
      skipped_line(report.skipped),
      summary_table(report),
      stability_section(Map.get(report, :stability)),
      field_table(report.overall),
      hygiene_lines(report.overall),
      operational_lines(report.operational, report.overall),
      cases_table(report.cases)
    ])
  end

  def format_report(%{kind: :comparison} = report) do
    sections([
      [
        "Invoice Extractor Comparison (shared cohort: #{report.shared_count} docs)",
        "  baseline: #{report.baseline} | #{filters(report, " | ")}"
      ],
      leaderboard(report.entries),
      comparison_stability_table(report.entries),
      split_table(report.entries),
      deltas(report.baseline, report.deltas)
    ])
  end

  # Each section can contain optional lines or lists of table rows.
  defp sections(blocks) do
    blocks
    |> Enum.map(fn block -> block |> List.wrap() |> List.flatten() |> Enum.reject(&is_nil/1) end)
    |> Enum.reject(&(&1 == []))
    |> Enum.map_join("\n\n", &Enum.join(&1, "\n"))
  end

  defp filters(report, separator) do
    splits = format_filter(report.splits_filter)

    "splits=#{splits}" <>
      if(report.challenge_only, do: separator <> "challenge_only=true", else: "")
  end

  defp format_filter(:all), do: "all"
  defp format_filter(list) when is_list(list), do: Enum.join(list, ",")

  defp replay_lines(nil), do: nil

  defp replay_lines(replay) do
    runs_suffix = if Map.get(replay, :runs, 1) > 1, do: " | runs=#{replay.runs}", else: ""

    [
      "Replay: #{replay.backend}/#{replay.model} | prompt=#{replay.prompt_label} " <>
        "(sha256:#{String.slice(replay.prompt_sha256, 0, 12)})#{runs_suffix}",
      "  attempted=#{replay.attempted} succeeded=#{replay.succeeded} failed=#{replay.failed}" <>
        if(replay.saved_path, do: " | saved=#{replay.saved_path}", else: "")
    ]
  end

  defp skipped_line(skipped) when map_size(skipped) == 0, do: nil
  defp skipped_line(skipped), do: "Skipped: #{counts(skipped, fn {k, _} -> to_string(k) end)}"

  defp summary_table(report) do
    splits =
      for split <- Scoring.split_order(),
          Map.has_key?(report.by_split, split),
          do: {split, report.by_split[split]}

    challenge = if report.challenge, do: [{"challenge", report.challenge}], else: []
    cohorts = [{"overall", report.overall} | splits] ++ challenge

    [
      "## Summary",
      "| Cohort | N | OK | Core 4/4 | Core 5/5 Exact | Core 5/5 Clean | Issuer Hygiene |",
      "| --- | ---: | ---: | ---: | ---: | ---: | ---: |",
      for {label, g} <- cohorts do
        "| #{label} | #{g.count} | #{core_rates(g)} | " <>
          "#{g.issuer_hygiene_violation_count} (#{pct(g.issuer_hygiene_violation_rate)}) |"
      end
    ]
  end

  defp core_rates(g) do
    "#{pct(g.success_rate)} | #{pct(g.core_4_exact_rate)} | " <>
      "#{pct(g.core_5_exact_rate)} | #{pct(g.core_5_clean_rate)}"
  end

  defp field_table(%{count: 0}), do: nil

  defp field_table(overall) do
    fields = overall.per_field

    strict =
      for field <- Scoring.strict_fields() do
        f = fields[field]

        "| #{field} | exact | #{pct(f.accuracy)} | #{f.matches}/#{overall.count} (#{f.mismatches} mismatched) |"
      end

    issuer = fields["issuer"]
    reason = fields["reason_for_payment"]

    [
      "## Per-Field Accuracy",
      "| Field | Metric | Score | Details |",
      "| --- | --- | ---: | --- |",
      strict,
      "| issuer | exact (norm) | #{pct(issuer.exact_accuracy)} | " <>
        "#{issuer.exact_matches}/#{overall.count} (clean exact: #{pct(issuer.clean_exact_accuracy)}) |",
      "| issuer | loose (no suffix) | #{pct(issuer.loose_accuracy)} | " <>
        "#{issuer.loose_matches}/#{overall.count} (hygiene violations: #{issuer.hygiene_violations}) |",
      "| reason_for_payment | token F1 / null | #{pct(reason.avg_token_f1)} | " <>
        "null agreement: #{pct(reason.null_agreement_rate)} (#{reason.null_matches}/#{overall.count}) |"
    ]
  end

  defp hygiene_lines(g) do
    [
      if g.issuer_hygiene_violation_count !== 0 do
        "Issuer hygiene violations: #{g.issuer_hygiene_violation_count} (#{counts(g.issuer_hygiene_by_kind)})"
      end,
      if g.truth_hygiene_violation_count !== 0 do
        "Ground-truth issuer hygiene notes: #{g.truth_hygiene_violation_count} (#{counts(g.truth_hygiene_by_kind)})"
      end
    ]
  end

  defp counts(map, sort_key \\ fn {k, v} -> {-v, k} end) do
    Enum.map_join(Enum.sort_by(map, sort_key), ", ", fn {k, v} -> "#{k}=#{v}" end)
  end

  defp operational_lines(op, overall) do
    errors = overall.error_counts
    error_text = if map_size(errors) == 0, do: "none", else: counts(errors)

    [
      "## Operational",
      "  latency: p50=#{format_ms(op.latency_p50_ms)}, p95=#{format_ms(op.latency_p95_ms)}, avg=#{format_ms(op.avg_latency_ms)}",
      "  tokens: in=#{op.total_input_tokens} (avg #{num(op.avg_input_tokens)}), " <>
        "out=#{op.total_output_tokens} (avg #{num(op.avg_output_tokens)}), cost=#{cost(op.total_cost)}",
      "  errors: #{error_text}"
    ]
  end

  defp cases_table([]), do: nil

  defp cases_table(cases) do
    [
      "## Sample Mismatches & Failures (PII-free, showing #{length(cases)})",
      "| Doc ID | Split | Challenge | Status | Failed Fields | Hygiene / Error |",
      "| --- | --- | --- | --- | --- | --- |",
      for c <- cases do
        fields = if c.mismatched_fields == [], do: "-", else: Enum.join(c.mismatched_fields, ", ")

        "| #{c.document_id} | #{c.split} | #{c.challenge_eval} | #{c.status} | #{fields} | #{case_detail(c)} |"
      end
    ]
  end

  defp case_detail(%{status: status, error: err, finish_reason: fr}) when status != "ok" do
    base = err || "error"
    if is_binary(fr) and fr != "", do: "#{base} (finish_reason=#{fr})", else: base
  end

  defp case_detail(%{hygiene_violations: [_ | _] = kinds}), do: Enum.join(kinds, ", ")
  defp case_detail(_case), do: "-"

  defp leaderboard(entries) do
    [
      "## Leaderboard (Shared Cohort)",
      "| Entry | OK | Core 4/4 | Core 5/5 Exact | Core 5/5 Clean | Issuer Exact | Issuer Hygiene | Reason F1 | p50 | Cost |",
      "| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |",
      for entry <- entries do
        g = entry.overall
        fields = g.per_field

        "| #{entry.label} | #{core_rates(g)} | #{pct(fields["issuer"].exact_accuracy)} | " <>
          "#{g.issuer_hygiene_violation_count} | #{pct(fields["reason_for_payment"].avg_token_f1)} | " <>
          "#{format_ms(entry.operational.latency_p50_ms)} | #{cost(entry.operational.total_cost)} |"
      end
    ]
  end

  defp split_table(entries) do
    splits =
      for split <- Scoring.split_order(),
          Enum.any?(entries, &Map.has_key?(&1.by_split, split)),
          do: split

    if splits != [] do
      [
        "## Core 5/5 Exact by Split",
        "| Entry | #{Enum.join(splits, " | ")} |",
        "| --- |" <> String.duplicate(" ---: |", length(splits)),
        for entry <- entries do
          cells = Enum.map_join(splits, " | ", &split_cell(Map.get(entry.by_split, &1)))
          "| #{entry.label} | #{cells} |"
        end
      ]
    end
  end

  defp split_cell(nil), do: "-"
  defp split_cell(g), do: "#{pct(g.core_5_exact_rate)} (#{g.core_5_exact_count}/#{g.count})"

  defp deltas(_baseline, []), do: nil

  defp deltas(baseline, deltas) do
    blocks =
      for d <- deltas do
        [
          "### #{d.label} vs #{baseline}",
          "  Core 5/5 Exact: #{delta_pct(d.delta_core_5_exact_rate)} | " <>
            "Core 5/5 Clean: #{delta_pct(d.delta_core_5_clean_rate)} | " <>
            "Core 4/4: #{delta_pct(d.delta_core_4_exact_rate)} | " <>
            "Hygiene violations: #{signed(d.delta_hygiene_violations)}",
          "  Improved docs (Core 5/5): #{d.improved_count} | Regressed docs (Core 5/5): #{d.regressed_count}",
          delta_cases("  + improved", d.improved_cases),
          delta_cases("  - regressed", d.regressed_cases)
        ]
      end

    sections(["## Deltas vs Baseline" | blocks])
  end

  defp delta_cases(prefix, cases) do
    for c <- cases,
        do: "#{prefix}: doc=#{c.document_id} (#{c.split}) fields=[#{Enum.join(c.fields, ", ")}]"
  end

  defp stability_section(nil), do: nil

  defp stability_section(s) do
    sections([
      [
        "## Stability (#{s.runs} runs x #{s.docs_per_run} docs)",
        "  Core 4/4: #{format_range(s.core_4_exact)}",
        "  Core 5/5 Exact: #{format_range(s.core_5_exact)}",
        "  Core 5/5 Clean: #{format_range(s.core_5_clean)}",
        "  Consistency (Core 5/5): pass^#{s.runs}=#{pct(s.pass_all_core_5_rate)} " <>
          "(#{s.pass_all_core_5_count}/#{s.docs_per_run}) | " <>
          "pass@#{s.runs}=#{pct(s.pass_any_core_5_rate)} " <>
          "(#{s.pass_any_core_5_count}/#{s.docs_per_run}) | " <>
          "flaky=#{s.flaky_count} (#{pct(s.flaky_rate)})"
      ],
      [
        "| Run | N | OK | Core 4/4 | Core 5/5 Exact | Core 5/5 Clean | Issuer Hygiene |",
        "| --- | ---: | ---: | ---: | ---: | ---: | ---: |",
        for row <- s.per_run do
          "| #{row.run} | #{row.count} | #{core_rates(row)} | #{row.issuer_hygiene_violation_count} |"
        end
      ],
      flaky_table(s.flaky_cases)
    ])
  end

  defp flaky_table([]), do: nil

  defp flaky_table(cases) do
    [
      "### Flaky Documents (PII-free, showing #{length(cases)})",
      "| Doc ID | Split | Challenge | Core 5/5 Passes | Failed Fields |",
      "| --- | --- | --- | ---: | --- |",
      for c <- cases do
        fields = if c.failed_fields == [], do: "-", else: Enum.join(c.failed_fields, ", ")

        "| #{c.document_id} | #{c.split} | #{c.challenge_eval} | " <>
          "#{c.pass_count}/#{c.runs} | #{fields} |"
      end
    ]
  end

  defp comparison_stability_table(entries) do
    if Enum.any?(entries, &(Map.get(&1, :stability) != nil)) do
      [
        "## Stability (Multi-Run Entries)",
        "| Entry | Runs | Core 5/5 Range | Spread | pass^N | pass@N | Flaky |",
        "| --- | ---: | --- | ---: | ---: | ---: | ---: |",
        for entry <- entries do
          comparison_stability_row(entry)
        end
      ]
    end
  end

  defp comparison_stability_row(%{label: label, stability: nil} = entry) do
    "| #{label} | #{Map.get(entry, :runs, 1)} | - | - | - | - | - |"
  end

  defp comparison_stability_row(%{label: label, stability: s}) do
    r = s.core_5_exact

    "| #{label} | #{s.runs} | #{pct(r.min)}..#{pct(r.max)} | #{spread_pp(r.spread)} | " <>
      "#{pct(s.pass_all_core_5_rate)} (#{s.pass_all_core_5_count}/#{s.docs_per_run}) | " <>
      "#{pct(s.pass_any_core_5_rate)} (#{s.pass_any_core_5_count}/#{s.docs_per_run}) | " <>
      "#{s.flaky_count} (#{pct(s.flaky_rate)}) |"
  end

  defp format_range(%{mean: nil}), do: "-"

  defp format_range(r) do
    "mean=#{pct(r.mean)} (min=#{pct(r.min)}, max=#{pct(r.max)}, spread=#{spread_pp(r.spread)})"
  end

  defp spread_pp(nil), do: "-"
  defp spread_pp(spread), do: "#{Float.round(spread * 100.0, 1)}pp"

  defp pct(nil), do: "-"
  defp pct(rate), do: "#{Float.round(rate * 100.0, 1)}%"

  defp delta_pct(nil), do: "-"
  defp delta_pct(delta), do: "#{signed(Float.round(delta * 100.0, 1))}pp"

  defp signed(n) when n >= 0, do: "+#{n}"
  defp signed(n), do: "#{n}"

  defp format_ms(nil), do: "-"
  defp format_ms(ms) when is_integer(ms), do: "#{ms}ms"
  defp format_ms(ms) when is_float(ms), do: "#{Float.round(ms, 1)}ms"

  defp num(nil), do: "-"
  defp num(n), do: "#{n}"

  defp cost(nil), do: "-"
  defp cost(c), do: "$#{:erlang.float_to_binary(c * 1.0, decimals: 4)}"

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
      "replay" => serialize_replay(report.replay)
    }
    |> Map.merge(metrics_json(report))
    |> Map.put("cases", Enum.map(report.cases, &case_json/1))
  end

  # Only project explicitly listed fields: reports may carry private metadata.
  defp json_fields(map, keys), do: Map.new(keys, &{Atom.to_string(&1), Map.fetch!(map, &1)})

  defp comparison_entry_json(entry) do
    entry
    |> json_fields(~w(label source pre_intersection_count pre_intersection_failed)a)
    |> Map.put("runs", Map.get(entry, :runs, 1))
    |> Map.merge(metrics_json(entry))
  end

  defp metrics_json(entry) do
    %{
      "overall" => group_json(entry.overall),
      "by_split" => Map.new(entry.by_split, fn {split, group} -> {split, group_json(group)} end),
      "challenge" => entry.challenge && group_json(entry.challenge),
      "operational" => json_fields(entry.operational, ~w(
        latency_p50_ms latency_p95_ms avg_latency_ms total_input_tokens total_output_tokens
        avg_input_tokens avg_output_tokens total_cost
      )a),
      "stability" => stability_json(Map.get(entry, :stability))
    }
  end

  defp stability_json(nil), do: nil

  defp stability_json(s) do
    s
    |> json_fields(~w(
      runs docs_per_run pass_all_core_5_count pass_all_core_5_rate
      pass_any_core_5_count pass_any_core_5_rate flaky_count flaky_rate
    )a)
    |> Map.merge(%{
      "core_4_exact" => range_json(s.core_4_exact),
      "core_5_exact" => range_json(s.core_5_exact),
      "core_5_clean" => range_json(s.core_5_clean),
      "per_run" => Enum.map(s.per_run, &per_run_json/1),
      "flaky_cases" => Enum.map(s.flaky_cases, &flaky_case_json/1)
    })
  end

  @range_keys ~w(mean min max spread)a
  defp range_json(r), do: json_fields(r, @range_keys)

  @per_run_keys ~w(run count success_rate core_4_exact_rate core_5_exact_rate
                   core_5_clean_rate issuer_hygiene_violation_count)a
  defp per_run_json(row), do: json_fields(row, @per_run_keys)

  @flaky_case_keys ~w(document_id split challenge_eval pass_count runs failed_fields)a
  defp flaky_case_json(c), do: json_fields(c, @flaky_case_keys)

  defp group_json(group) do
    metrics = json_fields(group, ~w(
      count succeeded failed success_rate error_counts core_4_exact_count core_4_exact_rate
      core_5_exact_count core_5_exact_rate core_5_clean_count core_5_clean_rate
      issuer_hygiene_violation_count issuer_hygiene_violation_rate issuer_hygiene_by_kind
      truth_hygiene_violation_count truth_hygiene_by_kind
    )a)
    fields = Map.new(group.per_field, fn {key, value} -> {key, stringify_keys(value)} end)
    Map.put(metrics, "per_field", fields)
  end

  defp delta_json(delta) do
    delta
    |> json_fields(~w(
      label delta_core_4_exact_rate delta_core_5_exact_rate delta_core_5_clean_rate
      delta_hygiene_violations improved_count regressed_count
    )a)
    |> Map.put("improved_cases", Enum.map(delta.improved_cases, &delta_case_json/1))
    |> Map.put("regressed_cases", Enum.map(delta.regressed_cases, &delta_case_json/1))
  end

  defp delta_case_json(c), do: json_fields(c, ~w(document_id split fields)a)

  @case_keys ~w(document_id split challenge_eval status error finish_reason
                mismatched_fields hygiene_violations)a
  defp case_json(c), do: json_fields(c, @case_keys)

  @replay_keys ~w(backend model prompt_label prompt_sha256 attempted succeeded failed saved_path)a
  defp serialize_replay(nil), do: nil

  defp serialize_replay(replay) do
    replay
    |> json_fields(@replay_keys)
    |> Map.put("runs", Map.get(replay, :runs, 1))
  end

  defp serialize_filter(:all), do: "all"
  defp serialize_filter(list) when is_list(list), do: list

  defp stringify_keys(map) when is_map(map),
    do: Map.new(map, fn {k, v} -> {to_string(k), v} end)
end
