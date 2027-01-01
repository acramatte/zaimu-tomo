defmodule ZaimuTomo.Datasets.DecisionBenchmark do
  @moduledoc """
  Compare saved scores or explicitly replay a canonical dataset. Only documents
  scored by every entry participate in calibration and ranking. Operational
  metrics cover each run before intersection, so failures stay visible.
  """
  alias ZaimuTomo.Datasets.JevThresholdSweep, as: Sweep
  alias ZaimuTomo.DecisionClient
  alias ZaimuTomo.DecisionSpec

  def compare(entries, opts \\ [])
  def compare([], _), do: {:error, :empty_compare_entries}

  def compare(entries, opts) do
    with {:ok, policy} <- policy(opts),
         {:ok, plan} <- Sweep.prepare(Keyword.put(opts, :replay, false)),
         {:ok, runs} <- map_ok(entries, &load_run(&1, plan)) do
      compare_runs(runs, policy, opts)
    end
  end

  def run_specs(specs, opts \\ [])
  def run_specs([], _), do: {:error, :empty_specs}

  def run_specs(specs, opts) do
    # Validate every provider before the first billable request.
    with {:ok, policy} <- policy(opts),
         {:ok, parsed} <- map_ok(specs, &parse_spec/1),
         {:ok, plans} <- map_ok(disambiguate_spec_labels(parsed), &prepare_run(&1, opts)),
         :ok <- check_paths(plans, opts[:save_dir]),
         {:ok, source, records} <- source(opts),
         :ok <- check_calibration(records, policy, hd(plans)),
         {:ok, runs} <- map_ok(plans, fn {entry, plan} -> collect(entry, records, plan) end) do
      compare_runs(runs, policy, Keyword.put_new(opts, :source, source))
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
      grouped = Enum.group_by(data.samples, & &1.run)

      runs_map =
        Map.new(data.attempted_runs, fn run_idx ->
          list = Map.get(grouped, run_idx, [])
          {run_idx, Map.new(list, &{&1.document_id, &1})}
        end)

      invalid_ids? =
        Enum.any?(grouped, fn {run_idx, list} ->
          run_samples = Map.get(runs_map, run_idx, %{})
          Map.has_key?(run_samples, nil) or map_size(run_samples) != length(list)
        end)

      common_ids = entry_common_ids(%{runs: runs_map})
      incomplete_docs = MapSet.size(MapSet.difference(data.attempted_doc_ids, common_ids))
      shadows = Enum.map(data.samples, & &1.shadow)

      run = %{
        label: entry.label,
        path: entry.path,
        runs: runs_map,
        attempted_runs: data.attempted_runs,
        run_count: length(data.attempted_runs),
        incomplete_docs: incomplete_docs,
        models: values(shadows, "model", entry[:model]),
        providers: values(shadows, "provider", entry[:provider]),
        input_modes: values(shadows, "input_mode", entry[:input_mode]),
        prompt_versions: Enum.uniq(Enum.map(data.samples, & &1.prompt_version)),
        pin: entry[:threshold] || plan.focus_override,
        thresholds: plan.thresholds,
        operational: operational(shadows, data)
      }

      cond do
        invalid_ids? ->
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

  defp compare_runs(runs, policy, opts) do
    ids =
      runs
      |> Enum.map(&entry_common_ids/1)
      |> Enum.reduce(&MapSet.intersection/2)

    with :ok <- check_cohort(runs, ids),
         {:ok, entries} <- map_ok(runs, &score_run(&1, ids, policy)) do
      report = report(entries, policy, opts[:source] || "compare")
      with :ok <- maybe_write_json(opts[:output_json], report), do: {:ok, report}
    end
  end

  defp entry_common_ids(%{runs: runs_map}) when map_size(runs_map) == 0, do: MapSet.new()

  defp entry_common_ids(%{runs: runs_map}) do
    runs_map
    |> Map.values()
    |> Enum.map(&MapSet.new(Map.keys(&1)))
    |> Enum.reduce(&MapSet.intersection/2)
  end

  defp check_cohort(runs, ids) do
    mismatch =
      Enum.any?(ids, fn id ->
        keys =
          for run <- runs,
              {_r, run_map} <- run.runs,
              do: Map.take(run_map[id], [:split, :expected_issues, :verifier_status])

        length(Enum.uniq(keys)) != 1
      end)

    cond do
      MapSet.size(ids) == 0 ->
        {:error, {:no_common_samples, Map.new(runs, &{&1.label, &1.operational})}}

      mismatch ->
        {:error, :inconsistent_ground_truth}

      true ->
        :ok
    end
  end

  defp score_run(run, ids, policy) do
    all =
      for r <- run.attempted_runs,
          run_map = Map.fetch!(run.runs, r),
          id <- ids,
          do: Map.fetch!(run_map, id)

    tune = Enum.filter(all, &(&1.split in policy.tune))
    test = Enum.filter(all, &(&1.split in policy.test))
    threshold = run.pin || Sweep.calibrate(tune, run.thresholds, run.attempted_runs)

    if threshold do
      entry = Map.drop(run, [:runs, :attempted_runs, :incomplete_docs, :pin, :thresholds])

      {:ok,
       Map.merge(entry, %{
         locked_threshold: threshold,
         threshold_source: if(run.pin, do: :pinned, else: policy.source),
         tune: Sweep.score_runs(tune, threshold, run.attempted_runs),
         test: Sweep.score_runs(test, threshold, run.attempted_runs),
         combined: Sweep.score_runs(all, threshold, run.attempted_runs),
         stability: Sweep.stability(all, threshold, run.attempted_runs, run.incomplete_docs)
       })}
    else
      {:error, {:pin_threshold_required, run.label}}
    end
  end

  defp report([first | _] = entries, policy, source) do
    ranked = first.test.evaluated_count > 0

    %{
      source: source,
      tune_splits: policy.tune,
      eval_splits: policy.test,
      leaderboard_split: if(ranked, do: :test),
      verifier_baseline: first.test.verifier_baseline,
      tune_verifier_baseline: first.tune.verifier_baseline,
      combined_verifier_baseline: first.combined.verifier_baseline,
      entries: Enum.sort_by(entries, &{-(&1.test.f2 || -1), -(&1.test.recall || -1), &1.label})
    }
  end

  defp operational(shadows, data) do
    latencies = Enum.sort(for s <- shadows, is_number(s["latency_ms"]), do: s["latency_ms"])
    usage = for %{"usage" => %{} = u} <- shadows, do: u
    eval_count = length(shadows)

    Map.merge(
      %{
        evaluated_count: eval_count,
        total_records: data.total_records,
        failures: data.skipped.jev_failed,
        document_skips: data.document_skips,
        latency_p50_ms: Sweep.percentile(latencies, 0.50),
        latency_p95_ms: Sweep.percentile(latencies, 0.95),
        latency_mean_ms: mean(latencies),
        avg_input_tokens: mean(Enum.map(usage, &(&1["input_tokens"] || &1["prompt_tokens"]))),
        avg_output_tokens:
          mean(Enum.map(usage, &(&1["output_tokens"] || &1["completion_tokens"])))
      },
      cost_summary(usage, eval_count)
    )
  end

  defp cost_summary(usage, eval_count) do
    costs = for u <- usage, cost = cost(u), is_number(cost), do: cost
    priced_count = length(costs)
    complete? = eval_count > 0 and priced_count == eval_count
    sum = if priced_count > 0, do: Enum.sum(costs)

    %{
      priced_count: priced_count,
      cost_complete?: complete?,
      total_cost: if(complete?, do: sum),
      partial_cost: if(not complete?, do: sum)
    }
  end

  defp cost(%{"total_cost" => cost}) when is_number(cost), do: cost
  defp cost(%{"cost" => %{"total" => cost}}) when is_number(cost), do: cost
  defp cost(%{"provider_cost" => %{"cost" => cost}}) when is_number(cost), do: cost
  defp cost(%{"cost" => cost}) when is_number(cost), do: cost
  defp cost(_usage), do: nil

  defp mean(values) do
    numbers = Enum.filter(values, &is_number/1)
    if numbers != [], do: Enum.sum(numbers) / length(numbers)
  end

  def format_report(report) do
    sections = [
      format_header(report),
      metrics("Held-Out Test Leaderboard", report.entries, :test, report.verifier_baseline),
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
      format_stability_section(report.entries),
      format_operational_section(report.entries)
    ]

    sections |> Enum.reject(&is_nil/1) |> Enum.join("\n\n")
  end

  defp format_header(report) do
    [
      "# Decision Model Benchmark Comparison",
      "  source: #{report.source}",
      "  calibration policy: best F2 on [#{Enum.join(report.tune_splits, ",")}] -> " <>
        "locked eval on [#{Enum.join(report.eval_splits, ",")}]"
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
    counts = [
      m.evaluated_count,
      m[:positive_count] || m.tp + m.fn_count,
      format_count(m.tp),
      format_count(m.fn_count),
      format_count(m.fp),
      format_count(m.tn)
    ]

    percentages =
      Enum.map([m.recall, m.precision, m.fpr, m.f1, m.f2, m.review_rate], &format_pct/1)

    "| " <> Enum.join(prefix ++ counts ++ percentages, " | ") <> " |"
  end

  defp format_stability_section(entries) do
    multi = Enum.filter(entries, &(is_map(&1.stability) and &1.stability.runs > 1))

    if multi != [] do
      header =
        "| Model | Runs | Thresh | Flips | Incomplete | Agreement | Mean Jitter | Max Jitter | F2 Range | Recall Range | FP Range |"

      sep =
        "| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | --- | --- | --- |"

      rows =
        Enum.map(multi, fn entry ->
          s = entry.stability

          cols = [
            entry.label,
            Integer.to_string(s.runs),
            format_prob(s.threshold),
            "#{s.unstable_docs}/#{s.docs_compared}",
            Integer.to_string(s.incomplete_docs),
            format_pct(s.decision_agreement_rate),
            format_prob_or_na(s.mean_prob_spread),
            format_prob_or_na(s.max_prob_spread),
            "#{format_pct(s.f2_min)}..#{format_pct(s.f2_max)}",
            "#{format_pct(s.recall_min)}..#{format_pct(s.recall_max)}",
            "#{format_int_or_na(s.fp_min)}..#{format_int_or_na(s.fp_max)}"
          ]

          "| " <> Enum.join(cols, " | ") <> " |"
        end)

      (["## Run Stability", "", header, sep] ++ rows)
      |> Enum.join("\n")
    end
  end

  defp format_operational_section(entries) do
    header =
      "| Model | Provider | Mode | Prompt | Eval | Fail | Doc Skips | " <>
        "p50 ms | p95 ms | Avg In Tok | Avg Out Tok | Total Cost |"

    sep =
      "| --- | --- | --- | --- | ---: | ---: | --- | ---: | ---: | ---: | ---: | ---: |"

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
          format_doc_skips(ops.document_skips),
          format_ms(ops.latency_p50_ms),
          format_ms(ops.latency_p95_ms),
          format_float_or_na(ops.avg_input_tokens),
          format_float_or_na(ops.avg_output_tokens),
          format_cost(ops)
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
      positive_count: Map.get(metrics, :positive_count, metrics.tp + missed),
      negative_count: Map.get(metrics, :negative_count, metrics.fp + metrics.tn)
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
  defp format_prob_or_na(nil), do: "n/a"
  defp format_prob_or_na(val), do: format_prob(val)
  defp format_count(val) when is_integer(val), do: Integer.to_string(val)
  defp format_count(val) when is_float(val), do: :erlang.float_to_binary(val, decimals: 1)
  defp format_int_or_na(nil), do: "n/a"
  defp format_int_or_na(val) when is_integer(val), do: Integer.to_string(val)
  defp format_int_or_na(val) when is_float(val), do: :erlang.float_to_binary(val, decimals: 1)
  defp format_pct(nil), do: "n/a"
  defp format_pct(val), do: :erlang.float_to_binary(val * 100.0, decimals: 1) <> "%"
  defp format_ms(nil), do: "n/a"
  defp format_ms(val), do: Integer.to_string(round(val))
  defp format_float_or_na(nil), do: "n/a"
  defp format_float_or_na(val), do: :erlang.float_to_binary(val / 1, decimals: 1)

  defp format_cost(%{total_cost: val}) when is_number(val),
    do: "$" <> :erlang.float_to_binary(val / 1, decimals: 4)

  defp format_cost(%{priced_count: priced, evaluated_count: eval})
       when is_integer(priced) and priced > 0,
       do: "n/a (#{priced}/#{eval} priced)"

  defp format_cost(_ops), do: "n/a"

  defp join_or_na([]), do: "n/a"
  defp join_or_na(values), do: Enum.join(values, ",")

  defp format_doc_skips(skips) when map_size(skips) == 0, do: "none"

  defp format_doc_skips(skips) do
    skips
    |> Enum.sort_by(fn {k, _v} -> to_string(k) end)
    |> Enum.map_join(", ", fn {k, v} -> "#{k}=#{v}" end)
  end
end
