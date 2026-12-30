defmodule ZaimuTomo.Datasets.DecisionBenchmark do
  @moduledoc """
  Compare saved scores or explicitly replay a canonical dataset.

  Classification metrics (`TP/FN/FP/TN`, `Recall`, `Precision`, `F1`, `F2`) use
  the intersection of documents successfully scored by every entry. End-to-end
  automation economics (`cost_per_correctly_automated`) and cost-based
  calibration/ranking use the shared cohort of all eligible invoices across
  entries — treating explicit `verification_failed` outcomes as human review —
  while preserving strict `tune` vs `test` split separation and verifying shared
  extraction and production-verifier provenance across compared files.
  """
  alias ZaimuTomo.Datasets.AutomationEconomics
  alias ZaimuTomo.Datasets.CostModel
  alias ZaimuTomo.Datasets.JevThresholdSweep, as: Sweep
  alias ZaimuTomo.Datasets.ThresholdPolicy
  alias ZaimuTomo.DecisionClient
  alias ZaimuTomo.DecisionSpec

  def compare(entries, opts \\ [])
  def compare([], _), do: {:error, :empty_compare_entries}

  def compare(entries, opts) do
    with {:ok, policy} <- policy(opts),
         {:ok, cost_model} <- CostModel.parse_config(opts),
         {:ok, plan} <- Sweep.prepare(Keyword.merge(opts, replay: false, cost_model: cost_model)),
         {:ok, runs} <- map_ok(entries, &load_run(&1, plan)) do
      compare_runs(runs, policy, cost_model, opts)
    end
  end

  def run_specs(specs, opts \\ [])
  def run_specs([], _), do: {:error, :empty_specs}

  def run_specs(specs, opts) do
    # Validate every provider and cost option before the first billable request.
    with {:ok, policy} <- policy(opts),
         {:ok, cost_model} <- CostModel.parse_config(opts),
         opts = Keyword.put(opts, :cost_model, cost_model),
         {:ok, parsed} <- map_ok(specs, &parse_spec/1),
         {:ok, plans} <- map_ok(disambiguate_spec_labels(parsed), &prepare_run(&1, opts)),
         :ok <- check_paths(plans, opts[:save_dir]),
         {:ok, source, records} <- source(opts),
         :ok <- check_calibration(records, policy, hd(plans)),
         {:ok, runs} <- map_ok(plans, fn {entry, plan} -> collect(entry, records, plan) end) do
      compare_runs(runs, policy, cost_model, Keyword.put_new(opts, :source, source))
    end
  end

  # Exported eval slices only contain test data. Don't bill for an unusable run.
  defp check_calibration(records, policy, {entry, plan}) do
    available = fn row ->
      split = row["split"] || get_in(row, ["grouping", "split"])
      split in policy.tune and (plan.splits_filter == :all or split in plan.splits_filter)
    end

    if plan.focus_override || Enum.any?(records, available),
      do: :ok,
      else: {:error, {:pin_threshold_required, entry.label}}
  end

  defp policy(opts) do
    with {:ok, tune} <- Sweep.normalize_splits(opts[:tune_splits] || ["train", "validation"]),
         {:ok, test} <- Sweep.normalize_splits(opts[:eval_splits] || ["test"]) do
      if tune == :all or test == :all or not MapSet.disjoint?(MapSet.new(tune), MapSet.new(test)),
        do: {:error, :overlapping_splits},
        else:
          {:ok,
           %{
             tune: tune,
             test: test,
             source: if(tune == ["train", "validation"], do: :train_validation, else: :custom)
           }}
    end
  end

  # A leading @cf/ is part of a model ID, not a mode suffix.
  def parse_spec(raw) when is_binary(raw) do
    case Regex.run(~r/\A([^:@]+)(?::((?:@cf\/)?[^@]+))?(?:@([^@\/]+))?\z/, String.trim(raw)) do
      [_, name | tail] ->
        parse_spec(%{provider: name, model: Enum.at(tail, 0), input_mode: Enum.at(tail, 1)})

      _ ->
        {:error, {:invalid_spec, raw}}
    end
  end

  def parse_spec(%{provider: provider, model: model} = spec) do
    with {:ok, provider} <- DecisionClient.normalize_provider(provider),
         {:ok, mode} <- DecisionSpec.normalize_input_mode(spec[:input_mode]),
         :ok <- DecisionClient.check_mode(provider, mode),
         {:ok, id} <- resolve_model(provider, model) do
      suffix = if mode == :ocr, do: "", else: "@#{mode}"

      {:ok,
       %{
         provider: provider,
         model: id,
         input_mode: mode,
         label: spec[:label] || "#{provider}:#{id}#{suffix}"
       }}
    end
  end

  def parse_spec(other), do: {:error, {:invalid_spec, other}}

  defp resolve_model(provider, id) when id in [nil, ""],
    do: {:ok, DecisionClient.default_model(provider)}

  defp resolve_model(_, id) when is_binary(id) do
    if String.trim(id) == "", do: {:error, :invalid_model}, else: {:ok, String.trim(id)}
  end

  defp resolve_model(_, _), do: {:error, :invalid_model}

  defp disambiguate_spec_labels(specs) do
    counts = Enum.frequencies_by(specs, fn s -> {s.provider, s.model} end)

    Enum.map(specs, fn spec ->
      if spec.input_mode == :ocr and Map.get(counts, {spec.provider, spec.model}, 0) > 1 do
        %{spec | label: "#{spec.provider}:#{spec.model}@ocr"}
      else
        spec
      end
    end)
  end

  defp prepare_run(spec, opts) do
    path = if opts[:save_dir], do: Path.join(opts[:save_dir], safe_spec_filename(spec))

    fun =
      case opts[:replay_fun] do
        f when is_function(f, 4) -> &f.(spec, &1, &2, &3)
        other -> other
      end

    options =
      Keyword.merge(opts,
        replay: true,
        replay_fun: fun,
        save_replay: path,
        provider: spec.provider,
        model: spec.model,
        input_mode: spec.input_mode
      )

    case Sweep.prepare(options) do
      {:ok, plan} -> {:ok, {Map.put(spec, :path, path), plan}}
      {:error, reason} -> {:error, {:spec_config_invalid, spec.label, reason}}
    end
  end

  defp check_paths(_, nil), do: :ok

  defp check_paths(plans, dir) do
    paths = Enum.map(plans, fn {entry, _} -> entry.path end)

    cond do
      String.trim(dir) == "" -> {:error, :invalid_save_dir}
      Enum.uniq(paths) != paths -> {:error, :duplicate_replay_path}
      true -> File.mkdir_p(dir)
    end
  end

  defp safe_spec_filename(spec) do
    slug =
      "#{spec.provider}_#{spec.model}_#{spec.input_mode}"
      |> String.downcase()
      |> String.replace(~r/[^a-z0-9._-]+/, "_")
      |> String.trim("_")

    slug <> ".jsonl"
  end

  defp source(opts) do
    case opts[:records] do
      records when is_list(records) -> {:ok, "in-memory", records}
      _ -> Sweep.load_source_records(opts)
    end
  end

  defp load_run(raw, plan) when is_binary(raw) do
    case String.split(raw, "=", parts: 2) do
      [path] ->
        load_run(%{label: Path.rootname(Path.basename(path)), path: path}, plan)

      [name, path] ->
        case Regex.run(~r/\A(.+)@([^@]+)\z/, name) do
          [_, label, pin] -> load_run(%{label: label, path: path, threshold: pin}, plan)
          _ -> load_run(%{label: name, path: path}, plan)
        end
    end
  end

  defp load_run(entry, plan) when is_map(entry) do
    label = entry[:label] || entry["label"]
    pin = entry[:pinned_threshold] || entry[:threshold] || entry["threshold"]

    with true <- is_binary(label) and String.trim(label) != "",
         {:ok, threshold} <- Sweep.normalize_focus_threshold(pin),
         {:ok, _, records} <- source(records: entry[:records], input: entry[:path]) do
      collect(
        Map.merge(entry, %{label: String.trim(label), path: entry[:path], threshold: threshold}),
        records,
        plan
      )
    else
      false -> {:error, :missing_label}
      error -> error
    end
  end

  defp load_run(_, _), do: {:error, :invalid_compare_entry}

  defp collect(entry, records, plan) do
    with {:ok, data} <- Sweep.collect(records, plan) do
      samples = Map.new(data.samples, &{&1.document_id, &1})
      failed_by_id = Map.new(data.failed_samples, &{&1.document_id, &1})
      eligible = Map.merge(samples, failed_by_id)
      shadows = Enum.map(data.samples, & &1.shadow)
      total_eligible = length(data.samples) + length(data.failed_samples)

      run = %{
        label: entry.label,
        path: entry.path,
        samples: samples,
        failed_by_id: failed_by_id,
        eligible: eligible,
        all_samples: data.samples,
        failed_samples: data.failed_samples,
        models: values(shadows, "model", entry[:model]),
        providers: values(shadows, "provider", entry[:provider]),
        input_modes: values(shadows, "input_mode", entry[:input_mode]),
        prompt_versions: Enum.uniq(Enum.map(data.samples, & &1.prompt_version)),
        pin: entry[:threshold] || plan.focus_override,
        thresholds: plan.thresholds,
        cost_model: plan.cost_model,
        operational: operational(shadows, data)
      }

      cond do
        Map.has_key?(eligible, nil) or map_size(eligible) != total_eligible ->
          {:error, {:invalid_document_ids, entry.label}}

        Enum.any?(
          [run.models, run.providers, run.input_modes, run.prompt_versions],
          &(length(&1) > 1)
        ) ->
          {:error, {:mixed_replay, entry.label}}

        true ->
          {:ok, run}
      end
    end
  end

  defp values(shadows, key, fallback) do
    case Enum.uniq(for s <- shadows, is_binary(s[key]), do: s[key]) do
      [] when not is_nil(fallback) -> [to_string(fallback)]
      values -> values
    end
  end

  defp compare_runs(runs, policy, cost_model, opts) do
    scored_ids = intersect_ids(runs, :samples)
    economic_ids = intersect_ids(runs, :eligible)

    with :ok <- check_cohort(runs, scored_ids, economic_ids),
         {:ok, entries} <- map_ok(runs, &score_run(&1, scored_ids, economic_ids, policy)) do
      report = report(entries, policy, opts[:source] || "compare", cost_model)
      with :ok <- maybe_write_json(opts[:output_json], report), do: {:ok, report}
    end
  end

  defp intersect_ids(runs, key) do
    runs
    |> Enum.map(&MapSet.new(Map.keys(Map.fetch!(&1, key))))
    |> Enum.reduce(&MapSet.intersection/2)
  end

  defp check_cohort(runs, scored_ids, economic_ids) do
    cond do
      MapSet.size(scored_ids) == 0 ->
        {:error, {:no_common_samples, Map.new(runs, &{&1.label, &1.operational})}}

      cohort_mismatch?(runs, economic_ids, [:split, :expected_issues, :verifier_status]) ->
        {:error, :inconsistent_ground_truth}

      cohort_mismatch?(runs, economic_ids, [:extraction_meta, :verifier_meta]) ->
        {:error, :inconsistent_economic_provenance}

      true ->
        :ok
    end
  end

  defp cohort_mismatch?(runs, ids, fields) do
    Enum.any?(ids, fn id ->
      keys = for run <- runs, do: Map.take(run.eligible[id], fields)
      length(Enum.uniq(keys)) != 1
    end)
  end

  defp score_run(run, scored_ids, economic_ids, policy) do
    scored_all = Enum.map(scored_ids, &Map.fetch!(run.samples, &1))
    scored_tune = Enum.filter(scored_all, &(&1.split in policy.tune))
    scored_test = Enum.filter(scored_all, &(&1.split in policy.test))

    {econ_all_scored, econ_all_failed} = partition_economic_cohort(run, economic_ids, :all)

    {econ_tune_scored, econ_tune_failed} =
      partition_economic_cohort(run, economic_ids, policy.tune)

    {econ_test_scored, econ_test_failed} =
      partition_economic_cohort(run, economic_ids, policy.test)

    tune_opts = [
      label: run.label,
      econ_samples: econ_tune_scored,
      failed_samples: econ_tune_failed
    ]

    threshold = run.pin || Sweep.calibrate(scored_tune, run.thresholds, run.cost_model, tune_opts)

    if threshold do
      entry =
        run
        |> Map.drop([
          :samples,
          :failed_by_id,
          :eligible,
          :all_samples,
          :failed_samples,
          :pin,
          :thresholds,
          :cost_model
        ])
        |> Map.update!(:operational, fn ops ->
          Map.put(
            ops,
            :economics,
            AutomationEconomics.evaluate_decision(
              run.all_samples,
              threshold,
              run.cost_model,
              label: run.label,
              failed_samples: run.failed_samples
            )
          )
        end)

      {:ok,
       Map.merge(entry, %{
         locked_threshold: threshold,
         threshold_source: if(run.pin, do: :pinned, else: policy.source),
         tune: Sweep.score(scored_tune, threshold, run.cost_model, tune_opts),
         test:
           Sweep.score(
             scored_test,
             threshold,
             run.cost_model,
             label: run.label,
             econ_samples: econ_test_scored,
             failed_samples: econ_test_failed
           ),
         combined:
           Sweep.score(
             scored_all,
             threshold,
             run.cost_model,
             label: run.label,
             econ_samples: econ_all_scored,
             failed_samples: econ_all_failed
           )
       })}
    else
      calibration_error(run, scored_tune, econ_tune_scored, econ_tune_failed)
    end
  end

  defp partition_economic_cohort(run, economic_ids, splits) do
    economic_ids
    |> Enum.map(&Map.fetch!(run.eligible, &1))
    |> Enum.filter(&(splits == :all or &1.split in splits))
    |> Enum.split_with(&Map.has_key?(run.samples, &1.document_id))
  end

  defp calibration_error(run, scored_tune, econ_tune_scored, econ_tune_failed) do
    has_positives? = Enum.any?(scored_tune, & &1.has_error?)

    cond do
      not has_positives? ->
        {:error, {:pin_threshold_required, run.label}}

      run.cost_model.calibrate_by == :cost and
          not calibration_pricing_complete?(run, econ_tune_scored, econ_tune_failed) ->
        {:error, {:incomplete_pricing, run.label}}

      run.cost_model.calibrate_by == :cost ->
        {:error, {:no_valid_cost_threshold, run.label}}

      not is_nil(run.cost_model.min_recall) or not is_nil(run.cost_model.max_escaped_error_rate) ->
        {:error, {:calibration_constraints_unmet, run.label}}

      true ->
        {:error, {:pin_threshold_required, run.label}}
    end
  end

  defp calibration_pricing_complete?(run, econ_scored, econ_failed) do
    econ =
      AutomationEconomics.evaluate_decision(
        econ_scored,
        hd(run.thresholds),
        run.cost_model,
        label: run.label,
        failed_samples: econ_failed
      )

    econ.pricing_complete?
  end

  defp report([first | _] = entries, policy, source, cost_model) do
    ranked = first.test.evaluated_count > 0 or first.test.economics.invoice_count > 0
    split_key = if ranked, do: :test, else: :combined

    %{
      source: source,
      tune_splits: policy.tune,
      eval_splits: policy.test,
      leaderboard_split: if(ranked, do: :test),
      cost_model: cost_model,
      calibrate_by: cost_model.calibrate_by,
      rank_by: cost_model.rank_by,
      verifier_baseline: first.test.verifier_baseline,
      tune_verifier_baseline: first.tune.verifier_baseline,
      combined_verifier_baseline: first.combined.verifier_baseline,
      entries: ThresholdPolicy.rank_entries(entries, cost_model.rank_by, split_key)
    }
  end

  defp operational(shadows, data) do
    latencies = Enum.sort(for s <- shadows, is_number(s["latency_ms"]), do: s["latency_ms"])
    usage = for %{"usage" => %{} = u} <- shadows, do: u
    costs = for u <- usage, cost = CostModel.usage_cost(u), is_number(cost), do: cost
    all_rows = data.samples ++ data.failed_samples

    %{
      evaluated_count: length(shadows),
      total_records: data.total_records,
      failures: data.skipped.jev_failed,
      verification_retries: sum_retries(all_rows, [:shadow, "attempts"]),
      extraction_retries: sum_retries(all_rows, [:extraction_meta, :attempts]),
      document_skips: data.document_skips,
      latency_p50_ms: Sweep.percentile(latencies, 0.50),
      latency_p95_ms: Sweep.percentile(latencies, 0.95),
      latency_mean_ms: mean(latencies),
      avg_input_tokens: mean(Enum.map(usage, &(&1["input_tokens"] || &1["prompt_tokens"]))),
      avg_output_tokens: mean(Enum.map(usage, &(&1["output_tokens"] || &1["completion_tokens"]))),
      total_cost: if(costs != [], do: Enum.sum(costs))
    }
  end

  defp sum_retries(rows, path) do
    Enum.reduce(rows, 0, fn row, acc ->
      case get_in(row, path) do
        attempts when is_integer(attempts) and attempts > 1 -> acc + attempts - 1
        _other -> acc
      end
    end)
  end

  defp mean(values) do
    numbers = Enum.filter(values, &is_number/1)
    if numbers != [], do: Enum.sum(numbers) / length(numbers)
  end

  def format_report(report) do
    {econ_title, econ_key, econ_baseline} =
      if report.leaderboard_split == :test do
        {"Automation Economics (Held-Out Test)", :test, report.verifier_baseline}
      else
        {"Automation Economics (Combined Dataset)", :combined, report.combined_verifier_baseline}
      end

    sections = [
      format_header(report),
      metrics("Held-Out Test Leaderboard", report.entries, :test, report.verifier_baseline),
      format_economics_section(
        econ_title,
        report.entries,
        econ_key,
        econ_baseline,
        report.cost_model
      ),
      metrics(
        "Calibration (#{Enum.join(report.tune_splits, ", ")})",
        report.entries,
        :tune,
        report.tune_verifier_baseline
      ),
      metrics(
        "Combined Dataset (All Splits)",
        report.entries,
        :combined,
        report.combined_verifier_baseline
      ),
      format_operational_section(report.entries)
    ]

    sections |> Enum.reject(&is_nil/1) |> Enum.join("\n\n")
  end

  defp format_header(report) do
    objective = if report.calibrate_by == :cost, do: "min $/Auto", else: "best F2"
    rank_label = if report.rank_by == :cost, do: "min $/Auto", else: "best F2"

    [
      "# Decision Model Benchmark Comparison",
      "  source: #{report.source}",
      "  calibration policy: #{objective} on [#{Enum.join(report.tune_splits, ",")}] -> " <>
        "locked eval on [#{Enum.join(report.eval_splits, ",")}] (ranked by #{rank_label})",
      "  cost model: #{CostModel.format_assumptions(report.cost_model)}"
    ]
    |> Enum.join("\n")
  end

  defp metrics(title, [first | _] = entries, key, baseline) do
    if first[key].evaluated_count > 0 do
      header =
        "| Model | Thresh | Source | n | Pos | TP | FN | FP | TN | Recall | Prec | FPR | F1 | F2 | Review% |"

      sep =
        "| --- | ---: | --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |"

      rows =
        for e <- entries,
            do: row([e.label, format_prob(e.locked_threshold), e.threshold_source], e[key])

      base = if baseline, do: [row(["Prod LLM Verifier", "-", "baseline"], baseline)], else: []
      Enum.join(["## #{title}", "", header, sep] ++ rows ++ base, "\n")
    end
  end

  defp row(prefix, m) do
    counts = [m.evaluated_count, m.tp + m.fn_count, m.tp, m.fn_count, m.fp, m.tn]

    percentages =
      Enum.map([m.recall, m.precision, m.fpr, m.f1, m.f2, m.review_rate], &format_pct/1)

    "| " <> Enum.join(prefix ++ counts ++ percentages, " | ") <> " |"
  end

  defp format_economics_section(title, [first | _] = entries, key, baseline, cost_model) do
    if first[key].evaluated_count > 0 do
      escaped? = cost_model.escaped_error_cost > 0.0

      header =
        if escaped? do
          "| Model | Thresh | Auto | Auto% | Review% | Esc | Ext $ | Verif $ | Retry $ | Review $ | Esc $ | Total $ | $/Inv | $/Auto | Priced |"
        else
          "| Model | Thresh | Auto | Auto% | Review% | Esc | Ext $ | Verif $ | Retry $ | Review $ | Total $ | $/Inv | $/Auto | Priced |"
        end

      sep =
        if escaped? do
          "| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | --- |"
        else
          "| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | --- |"
        end

      rows =
        for e <- entries,
            do: econ_row([e.label, format_prob(e.locked_threshold)], e[key].economics, escaped?)

      base =
        case baseline do
          %{economics: %{} = econ} -> [econ_row(["Prod LLM Verifier", "-"], econ, escaped?)]
          _other -> []
        end

      Enum.join(["## #{title}", "", header, sep] ++ rows ++ base, "\n")
    end
  end

  defp econ_row(prefix, econ, escaped?) do
    base = [
      "#{econ.correctly_automated_count}/#{econ.invoice_count}",
      format_pct(econ.correctly_automated_rate),
      format_pct(econ.human_review_rate),
      Integer.to_string(econ.escaped_error_count),
      format_cost(econ.extraction_cost),
      format_cost(econ.verification_cost),
      format_cost(econ.retry_cost),
      format_cost(econ.human_review_cost)
    ]

    esc_col = if escaped?, do: [format_cost(econ.escaped_error_cost)], else: []

    tail = [
      format_cost(econ.total_cost),
      format_cost(econ.cost_per_invoice),
      format_cpa(econ),
      AutomationEconomics.format_coverage(econ)
    ]

    "| " <> Enum.join(prefix ++ base ++ esc_col ++ tail, " | ") <> " |"
  end

  defp format_operational_section(entries) do
    header =
      "| Model | Provider | Mode | Prompt | Eval | Fail | Retries | Doc Skips | " <>
        "p50 ms | p95 ms | Avg In Tok | Avg Out Tok | Verif Cost | All-In $/Auto |"

    sep =
      "| --- | --- | --- | --- | ---: | ---: | ---: | --- | ---: | ---: | ---: | ---: | ---: | ---: |"

    rows =
      Enum.map(entries, fn entry ->
        ops = entry.operational

        cols = [
          entry.label,
          join_or_na(entry.providers),
          join_or_na(entry.input_modes),
          join_or_na(entry.prompt_versions),
          "#{ops.evaluated_count}/#{ops.total_records}",
          Integer.to_string(ops.failures),
          Integer.to_string(ops.verification_retries),
          format_doc_skips(ops.document_skips),
          format_ms(ops.latency_p50_ms),
          format_ms(ops.latency_p95_ms),
          format_float_or_na(ops.avg_input_tokens),
          format_float_or_na(ops.avg_output_tokens),
          format_cost(ops.total_cost),
          format_cpa(ops.economics)
        ]

        "| " <> Enum.join(cols, " | ") <> " |"
      end)

    (["## Operational Metrics", "", header, sep] ++ rows)
    |> Enum.join("\n")
  end

  # Only project aggregate fields; the report never contains samples or provider options.
  def to_json_map(%{fn_count: missed} = metrics) do
    metrics
    |> Map.drop([:fn_count, :verifier_baseline])
    |> Map.merge(%{
      fn: missed,
      positive_count: metrics.tp + missed,
      negative_count: metrics.fp + metrics.tn
    })
    |> to_json_map()
  end

  def to_json_map(map) when is_map(map),
    do: Map.new(map, fn {key, value} -> {to_string(key), to_json_map(value)} end)

  def to_json_map(list) when is_list(list), do: Enum.map(list, &to_json_map/1)

  def to_json_map(value) when is_atom(value) and value not in [true, false, nil],
    do: to_string(value)

  def to_json_map(value), do: value

  defp maybe_write_json(nil, _report), do: :ok

  defp maybe_write_json(path, report) when is_binary(path) do
    with :ok <- File.mkdir_p(Path.dirname(path)),
         :ok <- File.write(path, Jason.encode!(to_json_map(report), pretty: true) <> "\n") do
      :ok
    else
      {:error, reason} -> {:error, {:json_write_failed, path, reason}}
    end
  end

  defp map_ok(items, fun) do
    items
    |> Enum.reduce_while({:ok, []}, fn item, {:ok, acc} ->
      case fun.(item) do
        {:ok, value} -> {:cont, {:ok, [value | acc]}}
        {:error, reason} -> {:halt, {:error, reason}}
      end
    end)
    |> case do
      {:ok, rev} -> {:ok, Enum.reverse(rev)}
      error -> error
    end
  end

  defp format_prob(val) when is_number(val), do: :erlang.float_to_binary(val / 1, decimals: 2)
  defp format_pct(nil), do: "n/a"
  defp format_pct(val), do: :erlang.float_to_binary(val * 100.0, decimals: 1) <> "%"
  defp format_ms(nil), do: "n/a"
  defp format_ms(val), do: Integer.to_string(round(val))
  defp format_float_or_na(nil), do: "n/a"
  defp format_float_or_na(val), do: :erlang.float_to_binary(val / 1, decimals: 1)
  defp format_cost(nil), do: "n/a"
  defp format_cost(val), do: "$" <> :erlang.float_to_binary(val / 1, decimals: 4)
  defp format_cpa(nil), do: "n/a"
  defp format_cpa(%{pricing_complete?: false}), do: "unpriced"
  defp format_cpa(%{cost_per_correctly_automated: val}), do: format_cost(val)
  defp join_or_na([]), do: "n/a"
  defp join_or_na(values), do: Enum.join(values, ",")

  defp format_doc_skips(skips) when map_size(skips) == 0, do: "none"

  defp format_doc_skips(skips) do
    skips
    |> Enum.sort_by(fn {k, _v} -> to_string(k) end)
    |> Enum.map_join(", ", fn {k, v} -> "#{k}=#{v}" end)
  end
end
