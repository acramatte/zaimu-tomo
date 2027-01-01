defmodule ZaimuTomo.Datasets.ExtractorEval do
  @moduledoc """
  Offline invoice extraction evaluation, replay, and shared-cohort comparison.

  Saved `--save-replay` JSONL files contain ground truth and predictions and
  must be kept private (never committed).
  """

  require Logger

  alias ZaimuTomo.Datasets.ExtractorEval.{Formatter, Scoring}
  alias ZaimuTomo.DocumentProcessing.ExtractedData
  alias ZaimuTomo.{Fingerprint, Langfuse, LLMClient}

  @valid_splits Scoring.split_order()
  @required_truth_fields ~w(amount_to_pay_cents currency invoice_date issuer)
  @invoice_keys ~w(amount_to_pay_cents currency invoice_date invoice_number issuer reason_for_payment)a
  @invoice_fields Enum.map(@invoice_keys, &Atom.to_string/1)
  @replay_record_type "extractor_eval_v1"
  @default_concurrency 4
  @max_concurrency 16
  @default_runs 1
  @max_runs 10
  @default_case_limit Scoring.default_case_limit()
  @default_currency_hint "CHF"
  @task_timeout_padding_ms 10_000

  @doc false
  @spec valid_splits() :: [String.t()]
  def valid_splits, do: @valid_splits

  @doc false
  @spec default_concurrency() :: pos_integer()
  def default_concurrency, do: @default_concurrency

  @doc false
  @spec max_concurrency() :: pos_integer()
  def max_concurrency, do: @max_concurrency

  @doc false
  @spec default_runs() :: pos_integer()
  def default_runs, do: @default_runs

  @doc false
  @spec max_runs() :: pos_integer()
  def max_runs, do: @max_runs

  @doc false
  @spec default_case_limit() :: non_neg_integer()
  def default_case_limit, do: @default_case_limit

  @doc "Evaluates a canonical or saved-replay JSONL file."
  @spec evaluate(keyword()) :: {:ok, map()} | {:error, term()}
  def evaluate(opts) when is_list(opts) do
    path = opts[:input]

    with true <- is_binary(path) and path != "",
         {:ok, records} <- read_jsonl_file(path),
         {:ok, report} <- evaluate_records(records, Keyword.put(opts, :source, path)) do
      save_report(report, opts[:output_json])
    else
      false -> {:error, :missing_input}
      error -> error
    end
  end

  @doc """
  Evaluates decoded canonical or saved-replay JSONL records in memory.
  """
  @spec evaluate_records([map()], keyword()) :: {:ok, map()} | {:error, term()}
  def evaluate_records(records, opts \\ []) when is_list(records) and is_list(opts) do
    source = Keyword.get(opts, :source, "in-memory")

    with {:ok, plan} <- prepare(opts),
         {rows, skipped} = collect_samples(records, plan),
         :ok <- validate_evaluated_rows(rows, plan, source) do
      {samples, replay} = run_samples(rows, plan.replay, plan.concurrency)

      summary =
        Scoring.summarize(Enum.map(samples, &Scoring.score_sample/1), case_limit: plan.case_limit)

      report =
        Map.merge(summary, %{
          kind: :single,
          source: source,
          mode: if(replay, do: :replay, else: :offline),
          splits_filter: plan.splits_filter,
          challenge_only: plan.challenge_only?,
          total_records: length(records),
          skipped: skipped,
          replay: replay
        })

      save_result(report, replay && replay.saved_path, fn ->
        Enum.map(samples, &[Jason.encode_to_iodata!(&1), "\n"])
      end)
    end
  end

  defp validate_evaluated_rows([], _plan, _source), do: :ok

  defp validate_evaluated_rows(rows, %{replay: nil}, source) do
    with {:ok, _, _} <- index_compare_samples(rows, source), do: :ok
  end

  defp validate_evaluated_rows(candidates, _plan, source) do
    samples = Enum.map(candidates, &elem(&1, 0))
    with {:ok, _} <- index_single_run_samples({1, samples}, source), do: :ok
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
    with :ok <-
           check_alias(:output_json, opts[:output_json], Enum.map(entries, &compare_entry_path/1)),
         {:ok, plan} <- prepare(Keyword.put(opts, :replay, false)),
         {:ok, loaded} <- map_ok(entries, &load_compare_entry(&1, plan)),
         :ok <- validate_unique_labels(loaded),
         {:ok, ids} <- resolve_shared_cohort(loaded),
         :ok <- validate_consistent_truth(loaded, ids) do
      save_report(build_comparison_report(loaded, ids, plan), opts[:output_json])
    end
  end

  @doc """
  Writes the built-in local `"extract-invoice"` prompt template to `path` so a
  candidate prompt file can be edited and evaluated with `--prompt-file`.
  Refuses to overwrite an existing file unless `overwrite: true` is passed.
  """
  @spec dump_default_prompt(String.t(), keyword()) :: {:ok, String.t()} | {:error, term()}
  def dump_default_prompt(path, opts \\ []) when is_binary(path) and is_list(opts) do
    with :ok <- check_writable_path(path, opts[:overwrite] == true),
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

  defp prepare(opts) do
    replay? = opts[:replay] == true
    save = if replay?, do: opts[:save_replay]
    concurrency = Keyword.get(opts, :concurrency, @default_concurrency)
    limit = Keyword.get(opts, :case_limit, @default_case_limit)
    runs = Keyword.get(opts, :runs, @default_runs)

    with {:ok, splits} <- normalize_splits(opts[:splits]),
         :ok <- validate_limits(concurrency, limit, runs, replay?),
         :ok <- check_alias(:save_replay, save, [opts[:input]]),
         :ok <- check_alias(:output_json, opts[:output_json], [save, opts[:input]]),
         :ok <- check_writable_path(opts[:output_json], true),
         {:ok, replay} <- prepare_replay(replay?, runs, opts) do
      {:ok,
       %{
         splits_filter: splits,
         challenge_only?: opts[:challenge_only] == true,
         include_ocr_unfaithful?: opts[:include_ocr_unfaithful] == true,
         concurrency: concurrency,
         case_limit: limit,
         runs: runs,
         replay: replay
       }}
    end
  end

  defp validate_limits(concurrency, limit, runs, replay?) do
    cond do
      concurrency not in 1..@max_concurrency -> {:error, {:invalid_concurrency, concurrency}}
      not is_integer(limit) or limit < 0 -> {:error, {:invalid_case_limit, limit}}
      runs not in 1..@max_runs -> {:error, {:invalid_runs, runs}}
      runs > 1 and not replay? -> {:error, :runs_requires_replay}
      true -> :ok
    end
  end

  defp check_alias(flag, path, inputs) do
    output = expanded(path)

    if output && Enum.any?(inputs, &(expanded(&1) == output)),
      do: {:error, {:aliased_output_path, flag, path}},
      else: :ok
  end

  defp expanded(path) when is_binary(path) do
    case String.trim(path) do
      "" -> nil
      trimmed -> Path.expand(trimmed)
    end
  end

  defp expanded(_), do: nil

  defp compare_entry_path(spec) when is_binary(spec) do
    case String.split(spec, "=", parts: 2) do
      [_label, path] -> String.trim(path)
      _ -> nil
    end
  end

  defp compare_entry_path(%{path: path}) when is_binary(path), do: path
  defp compare_entry_path(_other), do: nil

  defp prepare_replay(false, _runs, _opts), do: {:ok, nil}

  defp prepare_replay(true, runs, opts) do
    with :ok <- check_writable_path(opts[:save_replay], opts[:overwrite] == true),
         {:ok, label, template} <- resolve_prompt(opts),
         {:ok, runner} <- resolve_replay_runner(opts) do
      {:ok,
       Map.merge(runner, %{
         runs: runs,
         prompt_label: label,
         prompt_template: template,
         prompt_sha256: Fingerprint.sha256(template),
         save_path: opts[:save_replay]
       })}
    end
  end

  defp resolve_prompt(opts) do
    case {opts[:prompt_file], opts[:prompt_template]} do
      {path, _} when is_binary(path) and path != "" ->
        with {:ok, text} <- read_file(path, :prompt_file_read_failed),
             do: validate_prompt_file(path, text)

      {_, text} when is_binary(text) ->
        validate_prompt_template(Keyword.get(opts, :prompt_label, "inline"), text)

      _ ->
        with {:ok, text} <- Langfuse.local_prompt_template("extract-invoice"),
             do: {:ok, "local:extract-invoice", text}
    end
  end

  defp validate_prompt_file(path, text) do
    if String.trim(text) == "",
      do: {:error, {:empty_prompt_file, path}},
      else: validate_prompt_template(Path.basename(path), text)
  end

  defp validate_prompt_template(label, template) do
    variables = %{currency_hint: @default_currency_hint, ocr_markdown: "sample"}

    with {:ok, _} <- Langfuse.compile_prompt_template(template, variables),
         true <- "ocr_markdown" in Langfuse.prompt_template_variables(template) do
      {:ok, label, template}
    else
      false -> {:error, {:invalid_prompt_template, :missing_ocr_markdown_placeholder}}
      {:error, reason} -> {:error, {:invalid_prompt_template, reason}}
    end
  end

  defp resolve_replay_runner(opts) do
    case opts[:eval_fun] do
      nil ->
        with {:ok, cfg} <- LLMClient.resolve_eval_config(opts) do
          timeout = Keyword.get(cfg.req_llm_opts, :receive_timeout, 120_000)
          run = &LLMClient.extract_invoice_for_eval(&1, &2, eval_config: cfg, prompt_template: &3)
          runner(cfg.backend, cfg.model, timeout, run)
        end

      fun when is_function(fun, 3) ->
        backend = Keyword.get(opts, :backend, "custom")
        model = to_string(Keyword.get(opts, :model, "custom"))
        runner(backend, model, Keyword.get(opts, :receive_timeout, 60_000), fun)

      other ->
        {:error, {:invalid_option, :eval_fun, other}}
    end
  end

  defp runner(backend, model, timeout, fun) do
    {:ok,
     %{
       backend: to_string(backend),
       model: model,
       task_timeout_ms: timeout + @task_timeout_padding_ms,
       eval_fun: fun
     }}
  end

  defp collect_samples(records, plan) do
    Enum.flat_map_reduce(records, %{}, fn row, skipped ->
      case extract_sample(row, plan) do
        {:ok, sample} -> {[sample], skipped}
        {:skip, reason} -> {[], Map.update(skipped, reason, 1, &(&1 + 1))}
      end
    end)
  end

  defp extract_sample(%{"record_type" => @replay_record_type} = row, %{replay: nil} = plan) do
    with :ok <- check_filters(row, plan), do: with_truth(row, row["ground_truth"])
  end

  defp extract_sample(row, plan) when is_map(row) do
    sample = %{
      "record_type" => @replay_record_type,
      "document_id" => row["document_id"],
      "split" => get_in(row, ["grouping", "split"]) || row["split"],
      "challenge_eval" =>
        get_in(row, ["grouping", "challenge_eval"]) == true or row["challenge_eval"] == true,
      "label_quality" => get_in(row, ["label", "quality"]),
      "ocr_faithful" => get_in(row, ["label", "ocr_faithful"])
    }

    with :ok <- check_filters(sample, plan),
         {:ok, sample} <- with_truth(sample, get_in(row, ["ground_truth", "extracted_faithful"])) do
      if plan.replay,
        do: replay_candidate(sample, row),
        else: historical_sample(sample, row["processing_runs"])
    end
  end

  defp check_filters(row, plan) do
    splits = plan.splits_filter

    cond do
      splits != :all and row["split"] not in splits ->
        {:skip, :split_filtered}

      plan.challenge_only? and row["challenge_eval"] != true ->
        {:skip, :non_challenge}

      row["ocr_faithful"] == false and not plan.include_ocr_unfaithful? ->
        {:skip, :ocr_unfaithful}

      true ->
        :ok
    end
  end

  defp with_truth(sample, truth) do
    if is_map(truth) and Enum.all?(@required_truth_fields, &(not is_nil(truth[&1]))),
      do: {:ok, Map.put(sample, "ground_truth", Map.take(truth, @invoice_fields))},
      else: {:skip, :missing_ground_truth}
  end

  defp replay_candidate(sample, row) do
    markdown = get_in(row, ["inputs", "ocr", "markdown"])

    if is_binary(markdown) and String.trim(markdown) != "" do
      hint = get_in(row, ["inputs", "currency_hint"]) || @default_currency_hint
      {:ok, {sample, markdown, hint}}
    else
      {:skip, :missing_ocr}
    end
  end

  defp historical_sample(sample, runs) when is_list(runs) do
    latest =
      Enum.reduce(runs, nil, fn run, last ->
        if run["status"] == "success" and is_map(get_in(run, ["extraction", "output"])),
          do: run["extraction"],
          else: last
      end)

    case latest do
      nil ->
        {:skip, :missing_extraction}

      ext ->
        meta = %{
          "backend" => ext["backend"],
          "model" => ext["model"],
          "prompt_label" => ext["prompt_name"] || "extract-invoice",
          "prompt_version" => ext["prompt_version"],
          "latency_ms" => if(is_number(ext["latency_s"]), do: round(ext["latency_s"] * 1000)),
          "usage" => normalize_historical_usage(ext["usage"], ext["cost"])
        }

        {:ok, with_result(sample, Map.take(ext["output"], @invoice_fields), nil, meta)}
    end
  end

  defp historical_sample(_, _), do: {:skip, :missing_extraction}

  defp with_result(sample, prediction, error, meta) do
    Map.merge(sample, %{
      "prediction" => prediction,
      "status" => if(is_nil(error), do: "ok", else: "error"),
      "error" => error,
      "meta" => meta
    })
  end

  defp run_samples(samples, nil, _concurrency), do: {samples, nil}

  defp run_samples(candidates, cfg, concurrency) do
    samples =
      Enum.flat_map(1..cfg.runs, fn run ->
        candidates
        |> tag_pass(run, cfg.runs)
        |> run_pass(cfg, concurrency)
      end)

    succeeded = Enum.count(samples, &(&1["status"] == "ok"))

    summary = %{
      backend: cfg.backend,
      model: cfg.model,
      prompt_label: cfg.prompt_label,
      prompt_sha256: cfg.prompt_sha256,
      runs: cfg.runs,
      attempted: length(samples),
      succeeded: succeeded,
      failed: length(samples) - succeeded,
      saved_path: cfg.save_path
    }

    {samples, summary}
  end

  defp tag_pass(candidates, _run, 1), do: candidates

  defp tag_pass(candidates, run, _runs) do
    Enum.map(candidates, fn {sample, markdown, hint} ->
      {Map.put(sample, "run", run), markdown, hint}
    end)
  end

  defp run_pass(pass_candidates, cfg, concurrency) do
    pass_candidates
    |> Task.async_stream(&execute_replay(&1, cfg),
      max_concurrency: concurrency,
      timeout: cfg.task_timeout_ms,
      on_timeout: :kill_task,
      zip_input_on_exit: true,
      ordered: true
    )
    |> Enum.map(fn
      {:ok, sample} ->
        sample

      {:exit, {{sample, _, _}, reason}} ->
        error = if reason == :timeout, do: "timeout", else: "task_exit"
        with_result(sample, nil, error, replay_meta(cfg, nil, %{}))
    end)
  end

  defp execute_replay({sample, markdown, hint}, cfg) do
    started = System.monotonic_time(:millisecond)

    result =
      try do
        cfg.eval_fun.(markdown, hint, cfg.prompt_template)
      rescue
        exception ->
          Logger.error(
            "[ExtractorEval] eval_fun raised #{inspect(exception.__struct__)} for document_id=#{sample["document_id"]}"
          )

          {:error, :eval_exception}
      end

    latency = System.monotonic_time(:millisecond) - started

    {prediction, error, meta} =
      case result do
        {:ok, data, meta} -> {serialize_prediction(data), nil, meta || %{}}
        {:error, reason, meta} when is_map(meta) -> {nil, classify_eval_error(reason), meta}
        {:error, reason} -> {nil, classify_eval_error(reason), %{}}
      end

    with_result(sample, prediction, error, replay_meta(cfg, latency, meta))
  end

  defp replay_meta(cfg, latency, meta) do
    %{
      "backend" => meta["extractor_backend"] || cfg.backend,
      "model" => meta["extractor_model"] || cfg.model,
      "prompt_label" => cfg.prompt_label,
      "prompt_sha256" => cfg.prompt_sha256,
      "latency_ms" => latency,
      "usage" => meta["usage"],
      "finish_reason" => meta["finish_reason"]
    }
  end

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
    {samples, _skipped} = collect_samples(records, plan)

    with {:ok, by_id, run_count} <- index_compare_samples(samples, label) do
      scores = Enum.map(samples, &Scoring.score_sample/1)

      {:ok,
       %{
         label: label,
         source: Map.get(entry, :source, "in-memory"),
         runs: run_count,
         samples: by_id,
         scores_by_id: Enum.group_by(scores, & &1.document_id),
         pre_intersection_count: length(scores),
         pre_intersection_failed: Enum.count(scores, &(&1.status != "ok"))
       }}
    end
  end

  defp load_compare_entry(other, _plan), do: {:error, {:invalid_compare_entry, other}}

  defp index_compare_samples([], _label), do: {:ok, %{}, 1}

  defp index_compare_samples(samples, label) do
    with :ok <- validate_run_ids(samples),
         by_run = samples |> Enum.group_by(&(&1["run"] || 1)) |> Enum.sort_by(&elem(&1, 0)),
         {:ok, indexed_runs} <- map_ok(by_run, &index_single_run_samples(&1, label)),
         :ok <- validate_entry_run_cohorts(indexed_runs, label) do
      {:ok, hd(indexed_runs), length(indexed_runs)}
    end
  end

  defp validate_run_ids(samples) do
    case Enum.find(samples, &(not valid_run_id?(&1["run"]))) do
      nil -> :ok
      sample -> {:error, {:invalid_run_id, sample["run"]}}
    end
  end

  defp valid_run_id?(nil), do: true
  defp valid_run_id?(run) when is_integer(run) and run >= 1, do: true
  defp valid_run_id?(_other), do: false

  defp index_single_run_samples({_run, run_samples}, label) do
    by_id = Map.new(run_samples, &{&1["document_id"], &1})

    if Map.has_key?(by_id, nil) or map_size(by_id) != length(run_samples),
      do: {:error, {:invalid_document_ids, label}},
      else: {:ok, by_id}
  end

  defp validate_entry_run_cohorts([_single], _label), do: :ok

  defp validate_entry_run_cohorts([first | rest], label) do
    ids = Map.keys(first) |> MapSet.new()

    cond do
      not Enum.all?(rest, &(Map.keys(&1) |> MapSet.new() == ids)) ->
        {:error, {:inconsistent_run_cohorts, label}}

      not runs_consistent_truth?(first, rest) ->
        {:error, :inconsistent_ground_truth}

      true ->
        :ok
    end
  end

  defp runs_consistent_truth?(first, rest) do
    Enum.all?(first, fn {id, base} ->
      Enum.all?(rest, fn run_map ->
        row = run_map[id]
        row["split"] == base["split"] and row["ground_truth"] == base["ground_truth"]
      end)
    end)
  end

  defp validate_unique_labels(entries) do
    if length(Enum.uniq_by(entries, & &1.label)) == length(entries),
      do: :ok,
      else: {:error, :duplicate_compare_labels}
  end

  defp resolve_shared_cohort(entries) do
    shared =
      entries
      |> Enum.map(&MapSet.new(Map.keys(&1.samples)))
      |> Enum.reduce(&MapSet.intersection/2)
      |> Enum.sort_by(&to_string/1)

    if shared == [] do
      counts = Map.new(entries, &{&1.label, %{evaluated_count: &1.pre_intersection_count}})
      {:error, {:no_common_samples, counts}}
    else
      {:ok, shared}
    end
  end

  defp validate_consistent_truth([baseline | rest], ids) do
    consistent? =
      Enum.all?(ids, fn id ->
        base = baseline.samples[id]

        Enum.all?(rest, fn other ->
          row = other.samples[id]
          row["split"] == base["split"] and row["ground_truth"] == base["ground_truth"]
        end)
      end)

    if consistent?, do: :ok, else: {:error, :inconsistent_ground_truth}
  end

  defp build_comparison_report([baseline | others], ids, plan) do
    base = summarize_entry(baseline, baseline, ids, plan.case_limit)

    comparisons =
      for candidate <- others do
        entry = summarize_entry(candidate, baseline, ids, plan.case_limit)
        improved = changed_cases(ids, baseline.scores_by_id, candidate.scores_by_id)
        regressed = changed_cases(ids, candidate.scores_by_id, baseline.scores_by_id)
        {entry, build_delta(base.overall, entry, improved, regressed, plan.case_limit)}
      end

    {entries, deltas} = Enum.unzip(comparisons)

    %{
      kind: :comparison,
      splits_filter: plan.splits_filter,
      challenge_only: plan.challenge_only?,
      shared_count: length(ids),
      baseline: baseline.label,
      entries: [base | entries],
      deltas: deltas
    }
  end

  defp summarize_entry(entry, baseline, ids, limit) do
    scores =
      for id <- ids, score <- entry.scores_by_id[id] do
        %{score | challenge_eval: hd(baseline.scores_by_id[id]).challenge_eval}
      end

    summary = Scoring.summarize(scores, case_limit: limit)

    entry
    |> Map.take([:label, :source, :runs, :pre_intersection_count, :pre_intersection_failed])
    |> Map.merge(Map.take(summary, [:overall, :by_split, :challenge, :operational, :stability]))
  end

  defp changed_cases(ids, losing_by_id, winning_by_id) do
    for id <- ids,
        losing = losing_by_id[id],
        winning = winning_by_id[id],
        doc_pass_rate(winning) > doc_pass_rate(losing) do
      %{document_id: id, split: hd(losing).split, fields: doc_failed_fields(losing)}
    end
  end

  defp doc_pass_rate(scores), do: Enum.count(scores, & &1.core_5_exact) / length(scores)

  defp doc_failed_fields([single]), do: single.mismatched_fields

  defp doc_failed_fields(scores) do
    scores |> Enum.flat_map(& &1.mismatched_fields) |> Enum.uniq() |> Enum.sort()
  end

  defp build_delta(base, %{label: label, overall: candidate}, improved, regressed, limit) do
    %{
      label: label,
      delta_core_4_exact_rate: rate_delta(candidate.core_4_exact_rate, base.core_4_exact_rate),
      delta_core_5_exact_rate: rate_delta(candidate.core_5_exact_rate, base.core_5_exact_rate),
      delta_core_5_clean_rate: rate_delta(candidate.core_5_clean_rate, base.core_5_clean_rate),
      delta_hygiene_violations:
        candidate.issuer_hygiene_violation_count - base.issuer_hygiene_violation_count,
      improved_count: length(improved),
      regressed_count: length(regressed),
      improved_cases: Enum.take(improved, limit),
      regressed_cases: Enum.take(regressed, limit)
    }
  end

  defp rate_delta(nil, _), do: nil
  defp rate_delta(_, nil), do: nil
  defp rate_delta(a, b), do: Float.round(a - b, 4)

  defp serialize_prediction(%ExtractedData{} = data) do
    Map.new(@invoice_keys, &{Atom.to_string(&1), Map.fetch!(data, &1)})
  end

  defp serialize_prediction(map) when is_map(map), do: Map.take(map, @invoice_fields)

  defp classify_eval_error({:validation_failed, _}), do: "validation_failed"

  defp classify_eval_error({:llm_request_failed, %{status: status}}) when is_integer(status),
    do: "http_#{status}"

  defp classify_eval_error({:llm_request_failed, _}), do: "llm_request_failed"
  defp classify_eval_error(reason) when is_atom(reason), do: Atom.to_string(reason)
  defp classify_eval_error(_), do: "unknown_error"

  defp normalize_splits(value) when value in [nil, :all, "all"], do: {:ok, :all}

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

  defp read_file(path, error) do
    case File.read(path) do
      {:ok, _} = result -> result
      {:error, reason} -> {:error, {error, path, reason}}
    end
  end

  defp read_jsonl_file(path) do
    with {:ok, content} <- read_file(path, :input_read_failed) do
      content
      |> String.split("\n")
      |> Stream.map(&String.trim/1)
      |> Stream.with_index(1)
      |> Stream.reject(fn {line, _} -> line == "" end)
      |> map_ok(&decode_row(&1, path))
    end
  end

  defp decode_row({line, number}, path) do
    case Jason.decode(line) do
      {:ok, row} when is_map(row) -> {:ok, row}
      _ -> {:error, {:invalid_jsonl, path, number}}
    end
  end

  defp check_writable_path(nil, _overwrite?), do: :ok

  defp check_writable_path(path, overwrite?) when is_binary(path) do
    cond do
      String.trim(path) == "" -> {:error, {:invalid_output_path, path}}
      File.dir?(path) -> {:error, {:path_is_directory, path}}
      File.exists?(path) and not overwrite? -> {:error, {:file_already_exists, path}}
      File.exists?(path) -> probe_file(path, path, [:append])
      true -> probe_new_path_writable(path)
    end
  end

  defp check_writable_path(other, _overwrite?), do: {:error, {:invalid_output_path, other}}

  defp probe_new_path_writable(path) do
    dir = path |> Path.expand() |> Path.dirname() |> nearest_existing_ancestor()

    if File.dir?(dir) do
      name = ".zaimu_eval_probe_#{System.unique_integer([:positive])}_#{:rand.uniform(1_000_000)}"
      probe_file(path, Path.join(dir, name), [:write, :exclusive])
    else
      {:error, {:unwritable_path, path, :enotdir}}
    end
  end

  defp nearest_existing_ancestor(dir) do
    parent = Path.dirname(dir)
    if File.exists?(dir) or parent == dir, do: dir, else: nearest_existing_ancestor(parent)
  end

  defp probe_file(path, probe, modes) do
    case File.open(probe, modes, fn _ -> :ok end) do
      {:ok, :ok} ->
        if :exclusive in modes, do: File.rm(probe)
        :ok

      {:error, reason} ->
        {:error, {:unwritable_path, path, reason}}
    end
  end

  defp save_report(report, path) do
    save_result(report, path, fn ->
      [Jason.encode_to_iodata!(to_json_map(report), pretty: true), "\n"]
    end)
  end

  defp save_result(report, nil, _encode), do: {:ok, report}

  defp save_result(report, path, encode) do
    case write_file_creating_dirs(path, encode.()) do
      :ok ->
        {:ok, report}

      {:error, {:write_failed, _, reason}} ->
        {:error, {:post_eval_write_failed, path, reason, report}}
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
