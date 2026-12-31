defmodule ZaimuTomo.Datasets.ExtractorEval do
  @moduledoc """
  Offline evaluation and side-by-side prompt/model comparison harness for
  invoice extraction (`extract-invoice`).

  Reads a local canonical dataset (`canonical.jsonl`) or saved replay file
  (`extractor_eval_v1` JSONL) without booting Postgres, S3, or Langfuse:

    * **Historical baseline mode (`replay: false`, default):** scores the latest
      recorded successful extraction in `canonical.jsonl` against
      `ground_truth.extracted_faithful`.
    * **Replay mode (`replay: true`):** re-runs extraction offline against frozen
      `inputs.ocr.markdown` + `inputs.currency_hint` using either the built-in
      local `"extract-invoice"` template or a candidate `--prompt-file`, across
      any configured backend (`flm`, `ollama`, `nousresearch`, `mistral`), and
      optionally saves per-document predictions to `--save-replay` for later
      comparisons.
    * **Comparison mode (`compare/2`):** intersects saved replays (and/or a
      `canonical.jsonl` historical baseline) on their shared `document_id` cohort
      and reports leaderboard metrics, per-split accuracy, and document-level
      improvements/regressions.

  CLI and JSON reports contain only aggregate metrics and non-PII identifiers
  (`document_id`, split, failed field names, error classes, hygiene flags),
  never raw OCR text or financial values. Saved replay files contain ground
  truth and predictions for offline diffing and must be kept private.
  """

  alias ZaimuTomo.Datasets.ExtractorEval.{Formatter, Scoring}
  alias ZaimuTomo.DocumentProcessing.ExtractedData
  alias ZaimuTomo.{Fingerprint, Langfuse, LLMClient}

  @valid_splits ~w(train validation test)
  @required_truth_fields ~w(amount_to_pay_cents currency invoice_date issuer)
  @invoice_fields ~w(amount_to_pay_cents currency invoice_date invoice_number issuer reason_for_payment)
  @replay_record_type "extractor_eval_v1"
  @default_concurrency 4
  @max_concurrency 16
  @default_case_limit 15
  @default_currency_hint "CHF"
  @task_timeout_padding_ms 10_000

  @doc """
  Loads a local JSONL dataset (canonical or saved replay) and evaluates invoice
  extraction accuracy.
  """
  @spec evaluate(keyword()) :: {:ok, map()} | {:error, term()}
  def evaluate(opts) when is_list(opts) do
    with {:ok, input_path} <- fetch_input_path(opts),
         {:ok, records} <- read_jsonl_file(input_path),
         {:ok, report} <- evaluate_records(records, Keyword.put(opts, :source, input_path)),
         :ok <- write_json_preserving_report(Keyword.get(opts, :output_json), report) do
      {:ok, report}
    end
  end

  @doc """
  Evaluates decoded canonical or saved-replay JSONL records in memory.
  """
  @spec evaluate_records([map()], keyword()) :: {:ok, map()} | {:error, term()}
  def evaluate_records(records, opts \\ []) when is_list(records) and is_list(opts) do
    with {:ok, plan} <- prepare(opts),
         {:ok, samples, skipped, replay_summary} <- collect_samples(records, plan) do
      report = build_single_report(records, samples, skipped, replay_summary, plan)

      case maybe_save_replay_after_run(plan, samples) do
        :ok ->
          {:ok, report}

        {:error, {:write_failed, path, reason}} ->
          {:error, {:post_eval_write_failed, path, reason, report}}
      end
    end
  end

  @doc """
  Compares one or more saved replays (and/or a `canonical.jsonl` historical
  baseline) offline on their shared `document_id` cohort.

  Each entry may be a `"LABEL=PATH"` string or a map with `:label` and either
  `:path` or `:records`. The first entry acts as the baseline for delta and
  regression reporting.
  """
  @spec compare([String.t() | map()], keyword()) :: {:ok, map()} | {:error, term()}
  def compare(entries, opts \\ [])
  def compare([], _opts), do: {:error, :empty_compare_entries}

  def compare(entries, opts) when is_list(entries) and is_list(opts) do
    with {:ok, plan} <- prepare(Keyword.put(opts, :replay, false)),
         {:ok, loaded} <- map_ok(entries, &load_compare_entry(&1, plan)),
         :ok <- validate_unique_labels(loaded),
         {:ok, shared_ids} <- resolve_shared_cohort(loaded),
         :ok <- validate_consistent_truth(loaded, shared_ids),
         report = build_comparison_report(loaded, shared_ids, plan),
         :ok <- write_json_preserving_report(Keyword.get(opts, :output_json), report) do
      {:ok, report}
    end
  end

  @doc """
  Writes the built-in local `"extract-invoice"` prompt template to `path` so a
  candidate prompt file can be edited and evaluated with `--prompt-file`.
  Refuses to overwrite an existing file unless `overwrite: true` is passed.
  """
  @spec dump_default_prompt(String.t(), keyword()) :: {:ok, String.t()} | {:error, term()}
  def dump_default_prompt(path, opts \\ []) when is_binary(path) and is_list(opts) do
    overwrite? = Keyword.get(opts, :overwrite, false) == true

    with :ok <- check_writable_path(path, overwrite?),
         {:ok, template} <- Langfuse.local_prompt_template("extract-invoice"),
         :ok <- write_file_creating_dirs(path, template) do
      {:ok, path}
    end
  end

  @doc "Formats a single-run or comparison report for CLI output."
  @spec format_report(map()) :: String.t()
  defdelegate format_report(report), to: Formatter

  @doc "Converts a single-run or comparison report into a PII-free JSON map."
  @spec to_json_map(map()) :: map()
  defdelegate to_json_map(report), to: Formatter

  defp build_single_report(records, samples, skipped, replay_summary, plan) do
    scored = Enum.map(samples, &Scoring.score_sample/1)
    summary = Scoring.summarize(scored, case_limit: plan.case_limit)

    %{
      kind: :single,
      source: plan.source,
      mode: if(plan.replay?, do: :replay, else: :offline),
      splits_filter: plan.splits_filter,
      challenge_only: plan.challenge_only?,
      total_records: length(records),
      skipped: skipped,
      replay: replay_summary,
      overall: summary.overall,
      by_split: summary.by_split,
      challenge: summary.challenge,
      operational: summary.operational,
      cases: summary.cases
    }
  end

  defp prepare(opts) do
    replay? = Keyword.get(opts, :replay, false) == true
    overwrite? = Keyword.get(opts, :overwrite, false) == true

    with {:ok, splits_filter} <- normalize_splits(Keyword.get(opts, :splits)),
         {:ok, concurrency} <-
           normalize_concurrency(Keyword.get(opts, :concurrency, @default_concurrency)),
         {:ok, case_limit} <-
           normalize_case_limit(Keyword.get(opts, :case_limit, @default_case_limit)),
         :ok <- maybe_check_writable_path(Keyword.get(opts, :output_json), true),
         {:ok, replay_cfg} <- prepare_replay(replay?, overwrite?, opts) do
      {:ok,
       %{
         source: Keyword.get(opts, :source, "in-memory"),
         replay?: replay?,
         splits_filter: splits_filter,
         challenge_only?: Keyword.get(opts, :challenge_only, false) == true,
         include_ocr_unfaithful?: Keyword.get(opts, :include_ocr_unfaithful, false) == true,
         concurrency: concurrency,
         case_limit: case_limit,
         replay_cfg: replay_cfg
       }}
    end
  end

  defp prepare_replay(false, _overwrite?, _opts), do: {:ok, nil}

  defp prepare_replay(true, overwrite?, opts) do
    save_path = Keyword.get(opts, :save_replay)

    with :ok <- maybe_check_writable_path(save_path, overwrite?),
         {:ok, prompt_cfg} <- resolve_prompt_config(opts),
         {:ok, runner} <- resolve_replay_runner(opts) do
      {:ok,
       %{
         prompt_label: prompt_cfg.label,
         prompt_template: prompt_cfg.template,
         prompt_sha256: prompt_cfg.sha256,
         save_path: save_path,
         backend: runner.backend,
         model: runner.model,
         task_timeout_ms: runner.task_timeout_ms,
         eval_fun: runner.eval_fun
       }}
    end
  end

  defp resolve_prompt_config(opts) do
    case {Keyword.get(opts, :prompt_file), Keyword.get(opts, :prompt_template)} do
      {path, _} when is_binary(path) and path != "" ->
        with {:ok, template} <- read_prompt_file(path),
             :ok <- validate_prompt_template(template) do
          {:ok,
           %{
             label: Path.basename(path),
             template: template,
             sha256: Fingerprint.sha256(template)
           }}
        end

      {_, template} when is_binary(template) ->
        with :ok <- validate_prompt_template(template) do
          {:ok,
           %{
             label: Keyword.get(opts, :prompt_label, "inline"),
             template: template,
             sha256: Fingerprint.sha256(template)
           }}
        end

      _ ->
        with {:ok, template} <- Langfuse.local_prompt_template("extract-invoice") do
          {:ok,
           %{
             label: "local:extract-invoice",
             template: template,
             sha256: Fingerprint.sha256(template)
           }}
        end
    end
  end

  defp read_prompt_file(path) do
    case File.read(path) do
      {:ok, content} ->
        if String.trim(content) == "",
          do: {:error, {:empty_prompt_file, path}},
          else: {:ok, content}

      {:error, reason} ->
        {:error, {:prompt_file_read_failed, path, reason}}
    end
  end

  defp validate_prompt_template(template) do
    case Langfuse.compile_prompt_template(template, %{
           currency_hint: @default_currency_hint,
           ocr_markdown: "sample"
         }) do
      {:ok, _compiled} ->
        if "ocr_markdown" in Langfuse.prompt_template_variables(template),
          do: :ok,
          else: {:error, {:invalid_prompt_template, :missing_ocr_markdown_placeholder}}

      {:error, reason} ->
        {:error, {:invalid_prompt_template, reason}}
    end
  end

  defp resolve_replay_runner(opts) do
    case Keyword.get(opts, :eval_fun) do
      fun when is_function(fun, 3) ->
        {:ok,
         %{
           backend: to_string(Keyword.get(opts, :backend, "custom")),
           model: to_string(Keyword.get(opts, :model, "custom")),
           task_timeout_ms:
             Keyword.get(opts, :receive_timeout, 60_000) + @task_timeout_padding_ms,
           eval_fun: fun
         }}

      nil ->
        build_llm_runner(opts)

      other ->
        {:error, {:invalid_option, :eval_fun, other}}
    end
  end

  defp build_llm_runner(opts) do
    with {:ok, resolved} <- LLMClient.resolve_eval_config(opts) do
      timeout_ms =
        Keyword.get(resolved.req_llm_opts, :receive_timeout, 120_000) +
          @task_timeout_padding_ms

      eval_fun = fn markdown, currency_hint, prompt_template ->
        LLMClient.extract_invoice_for_eval(markdown, currency_hint,
          eval_config: resolved,
          prompt_template: prompt_template
        )
      end

      {:ok,
       %{
         backend: Atom.to_string(resolved.backend),
         model: resolved.model,
         task_timeout_ms: timeout_ms,
         eval_fun: eval_fun
       }}
    end
  end

  defp collect_samples(records, %{replay?: false} = plan) do
    {rev_samples, skipped} =
      Enum.reduce(records, {[], %{}}, fn row, {acc, skips} ->
        case extract_offline_sample(row, plan) do
          {:ok, sample} -> {[sample | acc], skips}
          {:skip, reason} -> {acc, increment_skip(skips, reason)}
        end
      end)

    {:ok, Enum.reverse(rev_samples), skipped, nil}
  end

  defp collect_samples(records, %{replay?: true} = plan) do
    {rev_eligible, skipped} =
      Enum.reduce(records, {[], %{}}, fn row, {acc, skips} ->
        case extract_replay_candidate(row, plan) do
          {:ok, candidate} -> {[candidate | acc], skips}
          {:skip, reason} -> {acc, increment_skip(skips, reason)}
        end
      end)

    candidates = Enum.reverse(rev_eligible)
    cfg = plan.replay_cfg
    samples = run_replay_stream(candidates, cfg, plan.concurrency)
    succeeded = Enum.count(samples, &(&1["status"] == "ok"))
    failed = length(samples) - succeeded

    summary = %{
      backend: cfg.backend,
      model: cfg.model,
      prompt_label: cfg.prompt_label,
      prompt_sha256: cfg.prompt_sha256,
      attempted: length(samples),
      succeeded: succeeded,
      failed: failed,
      saved_path: cfg.save_path
    }

    {:ok, samples, skipped, summary}
  end

  defp maybe_save_replay_after_run(%{replay?: true, replay_cfg: %{save_path: path}}, samples),
    do: maybe_save_replay(path, samples)

  defp maybe_save_replay_after_run(_plan, _samples), do: :ok

  defp run_replay_stream([], _cfg, _concurrency), do: []

  defp run_replay_stream(candidates, cfg, concurrency) do
    candidates
    |> Task.async_stream(
      fn candidate -> execute_replay_candidate(candidate, cfg) end,
      max_concurrency: concurrency,
      timeout: cfg.task_timeout_ms,
      on_timeout: :kill_task,
      ordered: true
    )
    |> Enum.zip(candidates)
    |> Enum.map(fn
      {{:ok, sample}, _candidate} -> sample
      {{:exit, :timeout}, candidate} -> failed_replay_sample(candidate, cfg, "timeout", nil, %{})
      {{:exit, _reason}, candidate} -> failed_replay_sample(candidate, cfg, "task_exit", nil, %{})
    end)
  end

  defp execute_replay_candidate(candidate, cfg) do
    started = System.monotonic_time(:millisecond)

    result =
      try do
        cfg.eval_fun.(candidate.ocr_markdown, candidate.currency_hint, cfg.prompt_template)
      rescue
        _ -> {:error, :eval_exception}
      end

    latency_ms = System.monotonic_time(:millisecond) - started

    case result do
      {:ok, extracted, meta} ->
        build_replay_sample(candidate, cfg, serialize_prediction(extracted), "ok", nil,
          latency_ms: latency_ms,
          meta: meta
        )

      {:error, reason, meta} when is_map(meta) ->
        failed_replay_sample(candidate, cfg, classify_eval_error(reason), latency_ms, meta)

      {:error, reason} ->
        failed_replay_sample(candidate, cfg, classify_eval_error(reason), latency_ms, %{})
    end
  end

  defp failed_replay_sample(candidate, cfg, error_class, latency_ms, meta) do
    build_replay_sample(candidate, cfg, nil, "error", error_class,
      latency_ms: latency_ms,
      meta: meta
    )
  end

  defp build_replay_sample(candidate, cfg, prediction, status, error, extra) do
    meta = Keyword.get(extra, :meta) || %{}

    %{
      "record_type" => @replay_record_type,
      "document_id" => candidate.document_id,
      "split" => candidate.split,
      "challenge_eval" => candidate.challenge_eval,
      "label_quality" => candidate.label_quality,
      "ocr_faithful" => candidate.ocr_faithful,
      "ground_truth" => candidate.ground_truth,
      "prediction" => prediction,
      "status" => status,
      "error" => error,
      "meta" => %{
        "backend" => meta["extractor_backend"] || cfg.backend,
        "model" => meta["extractor_model"] || cfg.model,
        "prompt_label" => cfg.prompt_label,
        "prompt_sha256" => cfg.prompt_sha256,
        "latency_ms" => Keyword.get(extra, :latency_ms),
        "usage" => meta["usage"],
        "finish_reason" => meta["finish_reason"]
      }
    }
  end

  defp extract_offline_sample(%{"record_type" => @replay_record_type} = row, plan) do
    with :ok <-
           check_row_filters(
             row["split"],
             row["challenge_eval"] == true,
             row["ocr_faithful"],
             plan
           ),
         {:ok, truth} <- validate_ground_truth(row["ground_truth"]) do
      {:ok, Map.put(row, "ground_truth", truth)}
    end
  end

  defp extract_offline_sample(row, plan) when is_map(row) do
    split = canonical_split(row)
    challenge? = canonical_challenge?(row)
    ocr_faithful = get_in(row, ["label", "ocr_faithful"])

    with :ok <- check_row_filters(split, challenge?, ocr_faithful, plan),
         {:ok, truth} <-
           validate_ground_truth(get_in(row, ["ground_truth", "extracted_faithful"])),
         {:ok, prediction, meta} <- extract_historical_prediction(row) do
      {:ok,
       %{
         "record_type" => @replay_record_type,
         "document_id" => row["document_id"],
         "split" => split,
         "challenge_eval" => challenge?,
         "label_quality" => get_in(row, ["label", "quality"]),
         "ocr_faithful" => ocr_faithful,
         "ground_truth" => truth,
         "prediction" => prediction,
         "status" => "ok",
         "error" => nil,
         "meta" => meta
       }}
    end
  end

  defp extract_replay_candidate(row, plan) when is_map(row) do
    split = canonical_split(row)
    challenge? = canonical_challenge?(row)
    ocr_faithful = get_in(row, ["label", "ocr_faithful"])
    markdown = get_in(row, ["inputs", "ocr", "markdown"])
    currency_hint = get_in(row, ["inputs", "currency_hint"]) || @default_currency_hint

    with :ok <- check_row_filters(split, challenge?, ocr_faithful, plan),
         {:ok, truth} <-
           validate_ground_truth(get_in(row, ["ground_truth", "extracted_faithful"])),
         :ok <- check_non_blank_ocr(markdown) do
      {:ok,
       %{
         document_id: row["document_id"],
         split: split,
         challenge_eval: challenge?,
         label_quality: get_in(row, ["label", "quality"]),
         ocr_faithful: ocr_faithful,
         ground_truth: truth,
         ocr_markdown: markdown,
         currency_hint: currency_hint
       }}
    end
  end

  defp check_row_filters(split, challenge?, ocr_faithful, plan) do
    cond do
      plan.splits_filter != :all and split not in plan.splits_filter ->
        {:skip, :split_filtered}

      plan.challenge_only? and not challenge? ->
        {:skip, :non_challenge}

      ocr_faithful == false and not plan.include_ocr_unfaithful? ->
        {:skip, :ocr_unfaithful}

      true ->
        :ok
    end
  end

  defp validate_ground_truth(truth) when is_map(truth) do
    if Enum.all?(@required_truth_fields, &(not is_nil(Map.get(truth, &1)))) do
      {:ok, Map.take(truth, @invoice_fields)}
    else
      {:skip, :missing_ground_truth}
    end
  end

  defp validate_ground_truth(_), do: {:skip, :missing_ground_truth}

  defp check_non_blank_ocr(markdown) when is_binary(markdown) do
    if String.trim(markdown) == "", do: {:skip, :missing_ocr}, else: :ok
  end

  defp check_non_blank_ocr(_), do: {:skip, :missing_ocr}

  defp extract_historical_prediction(%{"processing_runs" => runs}) when is_list(runs) do
    latest =
      runs
      |> Enum.filter(fn run ->
        run["status"] == "success" and is_map(get_in(run, ["extraction", "output"]))
      end)
      |> List.last()

    case latest do
      nil ->
        {:skip, :missing_extraction}

      run ->
        ext = run["extraction"] || %{}
        latency_ms = if is_number(ext["latency_s"]), do: round(ext["latency_s"] * 1000)

        meta = %{
          "backend" => ext["backend"],
          "model" => ext["model"],
          "prompt_label" => ext["prompt_name"] || "extract-invoice",
          "prompt_version" => ext["prompt_version"],
          "latency_ms" => latency_ms,
          "usage" => normalize_historical_usage(ext["usage"], ext["cost"])
        }

        {:ok, Map.take(ext["output"], @invoice_fields), meta}
    end
  end

  defp extract_historical_prediction(_), do: {:skip, :missing_extraction}

  defp normalize_historical_usage(usage, cost) when is_map(usage) do
    %{
      "input_tokens" => usage["input_tokens"] || usage["input"],
      "output_tokens" => usage["output_tokens"] || usage["output"],
      "total_cost" => cost || usage["total_cost"]
    }
    |> Map.reject(fn {_k, v} -> is_nil(v) end)
    |> case do
      empty when map_size(empty) == 0 -> nil
      non_empty -> non_empty
    end
  end

  defp normalize_historical_usage(_, cost) when is_number(cost), do: %{"total_cost" => cost}
  defp normalize_historical_usage(_, _), do: nil

  defp load_compare_entry(spec, plan) when is_binary(spec) do
    case String.split(spec, "=", parts: 2) do
      [label, path] when label != "" and path != "" ->
        load_compare_entry(%{label: String.trim(label), path: String.trim(path)}, plan)

      _ ->
        {:error, {:invalid_compare_entry, spec}}
    end
  end

  defp load_compare_entry(%{label: label, path: path}, plan)
       when is_binary(label) and is_binary(path) do
    with {:ok, records} <- read_jsonl_file(path) do
      load_compare_entry(%{label: label, source: path, records: records}, plan)
    end
  end

  defp load_compare_entry(%{label: label, records: records} = entry, plan)
       when is_binary(label) and is_list(records) do
    with {:ok, samples, _skipped, _} <- collect_samples(records, plan),
         :ok <- validate_unique_document_ids(label, samples) do
      scored = Enum.map(samples, &Scoring.score_sample/1)

      {:ok,
       %{
         label: label,
         source: Map.get(entry, :source, "in-memory"),
         samples_by_id: Map.new(samples, &{&1["document_id"], &1}),
         scored_by_id: Map.new(scored, &{&1.document_id, &1}),
         pre_intersection_count: length(scored),
         pre_intersection_failed: Enum.count(scored, &(&1.status != "ok"))
       }}
    end
  end

  defp load_compare_entry(other, _plan), do: {:error, {:invalid_compare_entry, other}}

  defp validate_unique_labels(entries) do
    labels = Enum.map(entries, & &1.label)

    if length(labels) == length(Enum.uniq(labels)),
      do: :ok,
      else: {:error, :duplicate_compare_labels}
  end

  defp validate_unique_document_ids(label, samples) do
    ids = Enum.map(samples, & &1["document_id"])

    if Enum.any?(ids, &is_nil/1) or length(ids) != length(Enum.uniq(ids)),
      do: {:error, {:invalid_document_ids, label}},
      else: :ok
  end

  defp resolve_shared_cohort(entries) do
    shared =
      entries
      |> Enum.map(fn e -> e.samples_by_id |> Map.keys() |> MapSet.new() end)
      |> Enum.reduce(&MapSet.intersection/2)
      |> MapSet.to_list()
      |> Enum.sort_by(&to_string/1)

    if shared == [] do
      counts =
        Map.new(entries, fn e ->
          {e.label, %{evaluated_count: e.pre_intersection_count}}
        end)

      {:error, {:no_common_samples, counts}}
    else
      {:ok, shared}
    end
  end

  defp validate_consistent_truth([baseline | rest], shared_ids) do
    inconsistent? =
      Enum.any?(shared_ids, fn id ->
        base = baseline.samples_by_id[id]

        Enum.any?(rest, fn other ->
          row = other.samples_by_id[id]
          row["split"] != base["split"] or row["ground_truth"] != base["ground_truth"]
        end)
      end)

    if inconsistent?, do: {:error, :inconsistent_ground_truth}, else: :ok
  end

  defp build_comparison_report([baseline | _] = loaded, shared_ids, plan) do
    entries =
      Enum.map(loaded, fn entry ->
        shared_scored = Enum.map(shared_ids, &entry.scored_by_id[&1])
        summary = Scoring.summarize(shared_scored, case_limit: plan.case_limit)

        %{
          label: entry.label,
          source: entry.source,
          pre_intersection_count: entry.pre_intersection_count,
          pre_intersection_failed: entry.pre_intersection_failed,
          overall: summary.overall,
          by_split: summary.by_split,
          challenge: summary.challenge,
          operational: summary.operational
        }
      end)

    base_summary = hd(entries).overall

    deltas =
      loaded
      |> tl()
      |> Enum.zip(tl(entries))
      |> Enum.map(fn {cand_raw, cand_entry} ->
        build_delta(baseline, base_summary, cand_raw, cand_entry, shared_ids, plan.case_limit)
      end)

    %{
      kind: :comparison,
      splits_filter: plan.splits_filter,
      challenge_only: plan.challenge_only?,
      shared_count: length(shared_ids),
      baseline: baseline.label,
      entries: entries,
      deltas: deltas
    }
  end

  defp build_delta(base_raw, base_overall, cand_raw, cand_entry, shared_ids, case_limit) do
    {improved, regressed} =
      Enum.reduce(shared_ids, {[], []}, fn id, {imp, reg} ->
        b = base_raw.scored_by_id[id]
        c = cand_raw.scored_by_id[id]

        cond do
          not b.core_5_exact and c.core_5_exact ->
            {[%{document_id: id, split: b.split, fields: b.mismatched_fields} | imp], reg}

          b.core_5_exact and not c.core_5_exact ->
            {imp, [%{document_id: id, split: c.split, fields: c.mismatched_fields} | reg]}

          true ->
            {imp, reg}
        end
      end)

    improved = Enum.reverse(improved)
    regressed = Enum.reverse(regressed)
    cand_overall = cand_entry.overall

    %{
      label: cand_entry.label,
      delta_core_4_exact_rate:
        rate_delta(cand_overall.core_4_exact_rate, base_overall.core_4_exact_rate),
      delta_core_5_exact_rate:
        rate_delta(cand_overall.core_5_exact_rate, base_overall.core_5_exact_rate),
      delta_core_5_clean_rate:
        rate_delta(cand_overall.core_5_clean_rate, base_overall.core_5_clean_rate),
      delta_hygiene_violations:
        cand_overall.issuer_hygiene_violation_count - base_overall.issuer_hygiene_violation_count,
      improved_count: length(improved),
      regressed_count: length(regressed),
      improved_cases: Enum.take(improved, case_limit),
      regressed_cases: Enum.take(regressed, case_limit)
    }
  end

  defp rate_delta(nil, _), do: nil
  defp rate_delta(_, nil), do: nil
  defp rate_delta(a, b), do: Float.round(a - b, 4)

  defp serialize_prediction(%ExtractedData{} = data) do
    %{
      "amount_to_pay_cents" => data.amount_to_pay_cents,
      "currency" => data.currency,
      "invoice_date" => data.invoice_date,
      "invoice_number" => data.invoice_number,
      "issuer" => data.issuer,
      "reason_for_payment" => data.reason_for_payment
    }
  end

  defp serialize_prediction(map) when is_map(map), do: Map.take(map, @invoice_fields)

  defp classify_eval_error({:validation_failed, _}), do: "validation_failed"
  defp classify_eval_error(:missing_structured_output), do: "missing_structured_output"

  defp classify_eval_error({:llm_request_failed, %{status: status}}) when is_integer(status),
    do: "http_#{status}"

  defp classify_eval_error({:llm_request_failed, _}), do: "llm_request_failed"
  defp classify_eval_error(reason) when is_atom(reason), do: Atom.to_string(reason)
  defp classify_eval_error(_), do: "unknown_error"

  defp canonical_split(row), do: get_in(row, ["grouping", "split"]) || row["split"]

  defp canonical_challenge?(row),
    do: get_in(row, ["grouping", "challenge_eval"]) == true or row["challenge_eval"] == true

  defp increment_skip(skips, reason), do: Map.update(skips, reason, 1, &(&1 + 1))

  defp normalize_splits(nil), do: {:ok, :all}
  defp normalize_splits(:all), do: {:ok, :all}
  defp normalize_splits("all"), do: {:ok, :all}

  defp normalize_splits(splits) when is_binary(splits) do
    splits
    |> String.split(",", trim: true)
    |> Enum.map(&String.trim/1)
    |> normalize_splits()
  end

  defp normalize_splits(splits) when is_list(splits) do
    cleaned = splits |> Enum.map(&to_string/1) |> Enum.uniq()

    cond do
      cleaned == [] or cleaned == ["all"] -> {:ok, :all}
      Enum.all?(cleaned, &(&1 in @valid_splits)) -> {:ok, cleaned}
      true -> {:error, {:invalid_splits, cleaned}}
    end
  end

  defp normalize_splits(other), do: {:error, {:invalid_splits, other}}

  defp normalize_concurrency(n) when is_integer(n) and n >= 1 and n <= @max_concurrency,
    do: {:ok, n}

  defp normalize_concurrency(other), do: {:error, {:invalid_concurrency, other}}

  defp normalize_case_limit(n) when is_integer(n) and n >= 0, do: {:ok, n}
  defp normalize_case_limit(other), do: {:error, {:invalid_case_limit, other}}

  defp fetch_input_path(opts) do
    case Keyword.get(opts, :input) do
      path when is_binary(path) and path != "" -> {:ok, path}
      _ -> {:error, :missing_input}
    end
  end

  defp read_jsonl_file(path) do
    case File.read(path) do
      {:ok, content} -> decode_jsonl(content, path)
      {:error, reason} -> {:error, {:input_read_failed, path, reason}}
    end
  end

  defp decode_jsonl(content, path) do
    content
    |> String.split("\n")
    |> Enum.with_index(1)
    |> Enum.reduce_while({:ok, []}, &decode_jsonl_line(&1, &2, path))
    |> case do
      {:ok, rev} -> {:ok, Enum.reverse(rev)}
      {:error, _} = err -> err
    end
  end

  defp decode_jsonl_line({line, line_no}, {:ok, acc}, path) do
    case String.trim(line) do
      "" -> {:cont, {:ok, acc}}
      trimmed -> decode_jsonl_object(trimmed, line_no, path, acc)
    end
  end

  defp decode_jsonl_object(trimmed, line_no, path, acc) do
    case Jason.decode(trimmed) do
      {:ok, map} when is_map(map) -> {:cont, {:ok, [map | acc]}}
      _ -> {:halt, {:error, {:invalid_jsonl, path, line_no}}}
    end
  end

  defp maybe_check_writable_path(nil, _overwrite?), do: :ok
  defp maybe_check_writable_path(path, overwrite?), do: check_writable_path(path, overwrite?)

  defp check_writable_path(path, overwrite?) when is_binary(path) do
    cond do
      String.trim(path) == "" -> {:error, {:invalid_output_path, path}}
      File.dir?(path) -> {:error, {:path_is_directory, path}}
      File.exists?(path) and not overwrite? -> {:error, {:file_already_exists, path}}
      File.exists?(path) -> probe_existing_file_writable(path)
      true -> probe_new_path_writable(path)
    end
  end

  defp check_writable_path(other, _overwrite?), do: {:error, {:invalid_output_path, other}}

  defp probe_existing_file_writable(path) do
    case File.open(path, [:append]) do
      {:ok, io} ->
        File.close(io)
        :ok

      {:error, reason} ->
        {:error, {:unwritable_path, path, reason}}
    end
  end

  defp probe_new_path_writable(path) do
    ancestor = path |> Path.expand() |> Path.dirname() |> nearest_existing_ancestor()

    if File.dir?(ancestor) do
      probe_directory_writable(ancestor, path)
    else
      {:error, {:unwritable_path, path, :enotdir}}
    end
  end

  defp nearest_existing_ancestor(dir) do
    if File.exists?(dir) do
      dir
    else
      parent = Path.dirname(dir)
      if parent == dir, do: dir, else: nearest_existing_ancestor(parent)
    end
  end

  defp probe_directory_writable(dir, target_path) do
    probe =
      Path.join(
        dir,
        ".zaimu_eval_probe_#{System.unique_integer([:positive])}_#{:rand.uniform(1_000_000)}"
      )

    case File.open(probe, [:write, :exclusive]) do
      {:ok, io} ->
        File.close(io)
        _ = File.rm(probe)
        :ok

      {:error, reason} ->
        {:error, {:unwritable_path, target_path, reason}}
    end
  end

  defp maybe_save_replay(nil, _samples), do: :ok

  defp maybe_save_replay(path, samples) do
    body =
      case samples do
        [] -> ""
        rows -> Enum.map_join(rows, "\n", &Jason.encode!/1) <> "\n"
      end

    write_file_creating_dirs(path, body)
  end

  defp write_json_preserving_report(nil, _report), do: :ok

  defp write_json_preserving_report(path, report) do
    body = report |> to_json_map() |> Jason.encode!(pretty: true)

    case write_file_creating_dirs(path, body <> "\n") do
      :ok ->
        :ok

      {:error, {:write_failed, failed_path, reason}} ->
        {:error, {:post_eval_write_failed, failed_path, reason, report}}
    end
  end

  defp write_file_creating_dirs(path, content) do
    with :ok <- File.mkdir_p(Path.dirname(path)),
         :ok <- File.write(path, content) do
      :ok
    else
      {:error, reason} -> {:error, {:write_failed, path, reason}}
    end
  end

  defp map_ok(items, fun) do
    Enum.reduce_while(items, {:ok, []}, fn item, {:ok, acc} ->
      case fun.(item) do
        {:ok, value} -> {:cont, {:ok, [value | acc]}}
        {:error, _} = err -> {:halt, err}
      end
    end)
    |> case do
      {:ok, rev} -> {:ok, Enum.reverse(rev)}
      {:error, _} = err -> err
    end
  end
end
