defmodule ZaimuTomo.Datasets.JevThresholdSweep do
  @moduledoc """
  Offline threshold calibration sweep for TypeSafe Jev shadow verification.

  Reads either a canonical dataset (`canonical.jsonl`) or an exported eval
  slice (`eval/representative.jsonl`, `eval/challenge.jsonl`) — locally or from
  S3 — and evaluates candidate `AI_DECISION_REVIEW_THRESHOLD` values against
  human-reviewed ground truth alongside the baseline LLM verifier.

  With `replay: true`, re-scores eligible records live through
  `ZaimuTomo.DecisionClient` (including older records that
  predate Jev shadow verification) so prompt or model changes can be measured
  before updating production configuration.

  Outputs contain only aggregate metrics and non-PII identifiers
  (`document_id`, split, field names, and probabilities), never raw OCR text or
  financial values.
  """

  alias ZaimuTomo.ClefClient
  alias ZaimuTomo.Datasets.DocumentSource
  alias ZaimuTomo.Datasets.Exporters
  alias ZaimuTomo.Datasets.Record
  alias ZaimuTomo.DecisionClient
  alias ZaimuTomo.DecisionSpec
  alias ZaimuTomo.Storage

  @invoice_fields ~w(amount_to_pay_cents currency invoice_date invoice_number issuer reason_for_payment)
  @valid_splits ~w(train validation test)
  @version_regex ~r/\A[a-zA-Z0-9][a-zA-Z0-9._-]*\z/
  @prompt_version_regex ~r/\A[a-z0-9][a-z0-9._-]*\z/
  @default_thresholds [
    0.05,
    0.10,
    0.15,
    0.20,
    0.25,
    0.30,
    0.35,
    0.40,
    0.45,
    0.50,
    0.60,
    0.70,
    0.80,
    0.90
  ]
  @default_case_limit 15
  @default_replay_concurrency 4
  @max_replay_concurrency 16
  @default_runs 1
  @max_runs 10
  @replay_task_timeout_ms 60_000
  @unversioned_prompt_label "unversioned"

  @type sample :: %{
          document_id: term(),
          run: pos_integer(),
          split: String.t(),
          expected_issues: [String.t()],
          has_error?: boolean(),
          field_probabilities: %{String.t() => float()},
          max_error_probability: float(),
          shadow: map(),
          jev_model: String.t() | nil,
          prompt_version: String.t(),
          recorded_threshold: float() | nil,
          verifier_status: String.t() | nil,
          verifier_flagged?: boolean() | nil
        }

  @type confusion_metrics :: %{
          tp: non_neg_integer(),
          fn_count: non_neg_integer(),
          fp: non_neg_integer(),
          tn: non_neg_integer(),
          recall: float() | nil,
          precision: float() | nil,
          fpr: float() | nil,
          f1: float() | nil,
          f2: float() | nil,
          review_rate: float() | nil
        }

  @type replay_summary :: %{
          required(:attempted) => non_neg_integer(),
          required(:succeeded) => non_neg_integer(),
          required(:failed) => non_neg_integer(),
          required(:error_counts) => %{String.t() => non_neg_integer()},
          required(:saved_path) => String.t() | nil,
          optional(:runs) => pos_integer(),
          optional(:document_skips) => %{atom() => non_neg_integer()}
        }

  @type report :: %{
          source: String.t(),
          splits_filter: [String.t()] | :all,
          prompt_version_filter: [String.t()] | :all,
          total_records: non_neg_integer(),
          evaluated_count: non_neg_integer(),
          positive_count: non_neg_integer(),
          negative_count: non_neg_integer(),
          split_counts: %{String.t() => non_neg_integer()},
          models: [String.t()],
          prompt_versions: [String.t()],
          recorded_thresholds: [float()],
          skipped: %{atom() => non_neg_integer()},
          replay: replay_summary() | nil,
          runs: pos_integer(),
          stability: map() | nil,
          thresholds: [map()],
          verifier_baseline: map() | nil,
          recommended_threshold: float() | nil,
          focus_threshold: float() | nil,
          per_field: [map()],
          missed_errors: [map()],
          false_positives: [map()]
        }

  @doc """
  Default candidate thresholds swept when `:thresholds` is not provided.
  """
  @spec default_thresholds() :: [float()]
  def default_thresholds, do: @default_thresholds

  @doc false
  @spec default_runs() :: pos_integer()
  def default_runs, do: @default_runs

  @doc false
  @spec max_runs() :: pos_integer()
  def max_runs, do: @max_runs

  @doc """
  Loads a canonical or eval JSONL dataset and runs a Jev threshold sweep.

  ## Options

    * `:input` — local path to `canonical.jsonl` or `eval/*.jsonl`.
    * `:from_s3` — when `true`, reads `datasets/<version>/canonical.jsonl` from S3
      (requires `:version`).
    * `:s3_key` — explicit S3 key to read instead of `:input` / `:from_s3`.
    * `:version` — dataset version tag (required when `:from_s3` is `true`).
    * `:splits` — optional list of split names (`"train"`, `"validation"`, `"test"`)
      to include; omit or pass `:all` to evaluate all splits.
    * `:prompt_version` — optional prompt version filter (e.g. `"v2"`,
      `"v2-doc"`, `"v2-doc-ocr"`, `"unversioned"`, comma-separated tags, or list);
      omit or pass `:all` / `"all"` to include all prompt versions.
    * `:thresholds` — optional list of candidate thresholds in `0.0..1.0`.
    * `:focus_threshold` — optional threshold in `0.0..1.0` used for per-field
      metrics and FN/FP diagnostics (defaults to the best F2 threshold).
    * `:case_limit` — maximum FN and FP examples included in the report (default `15`).
    * `:replay` — when `true`, re-evaluates eligible records live via
      `ZaimuTomo.DecisionClient` before sweeping.
    * `:provider` — decision provider when `:replay` is `true` (`:typesafe`,
      `:cloudflare`, `:google`, `:openrouter`, `:openai`).
    * `:model` — optional model override when `:replay` is `true`.
    * `:input_mode` — `:ocr` (default), `:pdf`, `:pdf_ocr`, `:image`, or `:image_ocr`.
    * `:documents_dir` — local directory containing PDF/image documents when
      `:input_mode` is not `:ocr`.
    * `:documents_from_s3` — read PDF/image documents from S3 when `:input_mode`
      is not `:ocr`.
    * `:image_resolution` — optional `:low | :medium | :high` passed for image modes.
    * `:include_ocr_unfaithful` — include `ocr_faithful: false` rows (default `false`).
    * `:base_url`, `:zdr`, `:review_threshold`, `:receive_timeout`, `:total_timeout`,
      `:max_retries`, `:req_http_options` — optional client overrides during replay.
    * `:concurrency` — parallel replay workers (`1..16`, default `4`).
    * `:save_replay` — optional local path to save the replayed JSONL records so
      subsequent sweeps can run offline without additional API calls.
    * `:replay_fun` — optional 3-arity evaluator function used in tests instead
      of calling live decision providers.
    * `:output_json` — optional local file path to write the JSON report.
  """
  @spec sweep(keyword()) :: {:ok, report()} | {:error, term()}
  def sweep(opts) when is_list(opts) do
    with {:ok, source_label, records} <- load_source(opts),
         {:ok, report} <- evaluate_records(records, Keyword.put(opts, :source, source_label)),
         :ok <- maybe_write_json(Keyword.get(opts, :output_json), report) do
      {:ok, report}
    end
  end

  @doc """
  Runs a Jev threshold sweep directly on decoded canonical or eval JSONL records.
  """
  @spec evaluate_records([map()], keyword()) :: {:ok, report()} | {:error, term()}
  def evaluate_records(records, opts \\ []) when is_list(records) and is_list(opts) do
    with {:ok, plan} <- prepare(opts), {:ok, data} <- collect(records, plan) do
      {:ok, build_report(data)}
    end
  end

  @doc false
  def prepare(opts) do
    opts = Keyword.drop(opts, [:records, :compare, :specs])
    include_ocr_unfaithful? = Keyword.get(opts, :include_ocr_unfaithful, false) == true

    with {:ok, splits_filter} <- normalize_splits(Keyword.get(opts, :splits)),
         {:ok, prompt_version_filter} <-
           normalize_prompt_versions(Keyword.get(opts, :prompt_version)),
         {:ok, input_mode} <- DecisionSpec.normalize_input_mode(Keyword.get(opts, :input_mode)),
         {:ok, thresholds} <- normalize_thresholds(Keyword.get(opts, :thresholds)),
         {:ok, focus_override} <- normalize_focus_threshold(Keyword.get(opts, :focus_threshold)),
         {:ok, case_limit} <-
           normalize_case_limit(Keyword.get(opts, :case_limit, @default_case_limit)),
         {:ok, concurrency} <-
           normalize_concurrency(Keyword.get(opts, :concurrency, @default_replay_concurrency)),
         {:ok, runs} <- normalize_runs(Keyword.get(opts, :runs, @default_runs), opts[:replay]),
         {:ok, replay} <- prepare_replay(prompt_version_filter, input_mode, opts) do
      {:ok,
       %{
         source: opts[:source] || "in-memory",
         splits_filter: splits_filter,
         prompt_version_filter: prompt_version_filter,
         input_mode: input_mode,
         include_unfaithful: include_ocr_unfaithful?,
         thresholds: thresholds,
         focus_override: focus_override,
         case_limit: case_limit,
         concurrency: concurrency,
         runs: runs,
         replay: replay,
         opts: Keyword.put(opts, :input_mode, input_mode)
       }}
    end
  end

  @doc false
  def collect(records, plan) do
    with {:ok, rows, summary} <- maybe_replay_records(records, plan),
         {samples, skipped, versions} =
           extract_samples(
             rows,
             plan.splits_filter,
             plan.prompt_version_filter,
             plan.include_unfaithful
           ),
         :ok <-
           check_prompt_version_matches(samples, skipped, plan.prompt_version_filter, versions) do
      {attempted_runs, attempted_doc_ids} = attempted_cohort(rows, plan)

      {:ok,
       %{
         source: plan.source,
         splits_filter: plan.splits_filter,
         prompt_version_filter: plan.prompt_version_filter,
         total_records: length(rows),
         samples: samples,
         attempted_runs: attempted_runs,
         attempted_doc_ids: attempted_doc_ids,
         skipped: skipped,
         replay_summary: summary,
         document_skips:
           if(summary,
             do: Map.get(summary, :document_skips, %{}),
             else: document_skips(rows, plan.splits_filter)
           ),
         thresholds: maybe_include_threshold(plan.thresholds, plan.focus_override),
         focus_override: plan.focus_override,
         case_limit: plan.case_limit
       }}
    end
  end

  @doc """
  Formats a sweep report as a human-readable CLI summary table.
  """
  @spec format_report(report()) :: String.t()
  def format_report(report) when is_map(report) do
    sections =
      [
        format_header(report),
        format_replay_line(report.replay),
        format_skip_line(report.skipped),
        format_sweep_table(report),
        format_stability_section(report.stability),
        format_per_field_table(report),
        format_diagnostics(report),
        format_recommendation(report)
      ]
      |> Enum.reject(&is_nil/1)

    Enum.join(sections, "\n\n")
  end

  @doc """
  Converts a report into a JSON-encodable map with string keys.
  """
  @spec to_json_map(report()) :: map()
  def to_json_map(report) when is_map(report) do
    %{
      "source" => report.source,
      "splits_filter" => serialize_filter(report.splits_filter),
      "prompt_version_filter" => serialize_filter(report.prompt_version_filter),
      "total_records" => report.total_records,
      "evaluated_count" => report.evaluated_count,
      "observation_count" => report.observation_count,
      "positive_count" => report.positive_count,
      "negative_count" => report.negative_count,
      "split_counts" => report.split_counts,
      "models" => report.models,
      "prompt_versions" => report.prompt_versions,
      "recorded_thresholds" => report.recorded_thresholds,
      "skipped" => Map.new(report.skipped, fn {k, v} -> {Atom.to_string(k), v} end),
      "replay" => serialize_replay(report.replay),
      "runs" => report.runs,
      "stability" => serialize_stability(report.stability),
      "recommended_threshold" => report.recommended_threshold,
      "focus_threshold" => report.focus_threshold,
      "verifier_baseline" => serialize_verifier_baseline(report.verifier_baseline),
      "thresholds" => Enum.map(report.thresholds, &serialize_threshold_row/1),
      "per_field" => Enum.map(report.per_field, &serialize_field_row/1),
      "missed_errors" => Enum.map(report.missed_errors, &serialize_case/1),
      "false_positives" => Enum.map(report.false_positives, &serialize_case/1)
    }
  end

  # --- Live replay ---

  defp maybe_replay_records(records, %{replay: nil}), do: {:ok, records, nil}

  defp maybe_replay_records(records, plan) do
    with :ok <- validate_replay_inputs(records) do
      results =
        if plan.runs == 1 do
          replay_pass(records, plan, nil)
        else
          Enum.flat_map(1..plan.runs, &replay_pass(records, plan, &1))
        end

      updated_records = Enum.map(results, &elem(&1, 0))
      summary = summarize_replay(results, plan.opts[:save_replay], plan.runs)

      with :ok <- maybe_write_replayed_jsonl(summary.saved_path, updated_records) do
        {:ok, updated_records, summary}
      end
    end
  end

  defp validate_replay_inputs(records) do
    has_run_tag? =
      Enum.any?(records, fn r -> is_map(r) and not is_nil(Map.get(r, "run")) end)

    doc_ids =
      for r <- records,
          is_map(r),
          id = Map.get(r, "document_id"),
          not is_nil(id),
          do: id

    duplicate_ids? = length(doc_ids) != length(Enum.uniq(doc_ids))

    cond do
      has_run_tag? -> {:error, :multi_run_replay_input}
      duplicate_ids? -> {:error, :duplicate_replay_document_ids}
      true -> :ok
    end
  end

  defp attempted_cohort(rows, plan) do
    in_scope =
      Enum.filter(rows, fn record ->
        split = record_split(record)

        check_split(split, plan.splits_filter) == :ok and
          record_has_ground_truth?(record) and
          check_ocr_faithful(record_ocr_faithful(record), plan.include_unfaithful) == :ok
      end)

    runs =
      cond do
        plan.replay != nil and plan.runs > 1 ->
          Enum.to_list(1..plan.runs)

        in_scope != [] ->
          in_scope
          |> Enum.map(&normalize_run_tag(&1["run"]))
          |> Enum.uniq()
          |> Enum.sort()

        rows != [] ->
          rows
          |> Enum.map(&normalize_run_tag(&1["run"]))
          |> Enum.uniq()
          |> Enum.sort()

        true ->
          [1]
      end

    doc_ids =
      in_scope
      |> Enum.map(& &1["document_id"])
      |> Enum.reject(&is_nil/1)
      |> MapSet.new()

    {runs, doc_ids}
  end

  defp record_split(record) do
    if eval_record?(record),
      do: record["split"] || "unknown",
      else: get_in(record, ["grouping", "split"]) || "unknown"
  end

  defp record_ocr_faithful(record) do
    if eval_record?(record),
      do: record["ocr_faithful"],
      else: get_in(record, ["label", "ocr_faithful"])
  end

  defp record_has_ground_truth?(record) do
    if eval_record?(record) do
      match?({:ok, _}, eval_expected_issues(record))
    else
      check_canonical_ground_truth(record) == :ok and
        match?({:ok, _, _}, latest_candidate(record))
    end
  end

  defp replay_pass(records, plan, run_idx) do
    records
    |> Task.async_stream(&replay_record(&1, plan),
      max_concurrency: plan.concurrency,
      timeout: replay_task_timeout(plan.opts),
      ordered: true,
      on_timeout: :kill_task
    )
    |> Enum.zip(records)
    |> Enum.map(fn item ->
      {updated, outcome} = unpack_replay_result(item)
      tagged = if is_integer(run_idx), do: Map.put(updated, "run", run_idx), else: updated
      {tagged, outcome}
    end)
  end

  defp replay_task_timeout(opts) do
    case Keyword.get(opts, :total_timeout) do
      val when is_integer(val) and val > 0 -> max(@replay_task_timeout_ms, val + 15_000)
      _other -> @replay_task_timeout_ms + 15_000
    end
  end

  defp prepare_replay(versions, mode, opts) do
    if opts[:replay], do: resolve_replay(versions, mode, opts), else: {:ok, nil}
  end

  defp resolve_replay(versions, mode, opts) do
    with :ok <- DocumentSource.validate_source(mode, opts) do
      case opts[:replay_fun] do
        fun when is_function(fun, 3) -> {:ok, fun}
        nil -> live_replay(versions, mode, opts)
        other -> {:error, {:invalid_replay_fun, other}}
      end
    end
  end

  defp live_replay(versions, mode, opts) do
    with :ok <- check_live_replay_prompt_version(versions, mode),
         {:ok, provider} <- DecisionClient.normalize_provider(opts[:provider]) do
      case DecisionClient.prepare(opts) do
        {:error, reason} -> {:error, map_replay_config_error(provider, reason)}
        ok -> ok
      end
    end
  end

  defp check_live_replay_prompt_version(:all, _input_mode), do: :ok

  defp check_live_replay_prompt_version(allowed, input_mode) when is_list(allowed) do
    current = DecisionSpec.prompt_version(input_mode)

    if current in allowed do
      :ok
    else
      {:error, {:incompatible_replay_prompt_version, allowed, current}}
    end
  end

  defp map_replay_config_error(:typesafe, reason) when reason in [:disabled, :missing_api_key],
    do: :typesafe_not_configured

  defp map_replay_config_error(:cloudflare, reason)
       when reason in [:missing_account_id, :missing_api_token],
       do: {:cloudflare_not_configured, reason}

  defp map_replay_config_error(_provider, reason), do: reason

  defp replay_record(record, plan) do
    record = Map.delete(record, "decision_skip")
    inputs = if eval_record?(record), do: &eval_replay_inputs/4, else: &canonical_replay_inputs/4

    with {:ok, text, candidate, hint} <-
           inputs.(
             record,
             plan.splits_filter,
             DecisionSpec.requires_ocr?(plan.input_mode),
             plan.include_unfaithful
           ),
         {:ok, evidence} <- evidence(record, text, plan),
         {:ok, shadow} <- plan.replay.(evidence, candidate, hint) do
      {put_record_shadow(record, normalize_replayed_shadow(shadow)), :ok}
    else
      :skip ->
        {put_record_shadow(record, nil), :skipped}

      {:skip, reason} ->
        row = put_record_shadow(record, nil) |> Map.put("decision_skip", to_string(reason))
        {row, {:doc_skipped, reason}}

      {:error, reason} ->
        failed_replay(record, reason)

      :disabled ->
        failed_replay(record, :disabled)
    end
  end

  defp evidence(_, text, %{input_mode: :ocr}), do: {:ok, text}

  defp evidence(record, text, plan) do
    with {:ok, doc} <- DocumentSource.load(record, plan.opts) do
      if DecisionSpec.requires_ocr?(plan.input_mode),
        do: {:ok, Map.put(doc, :ocr_markdown, text)},
        else: {:ok, doc}
    end
  end

  defp document_skips(rows, splits) do
    for %{"decision_skip" => reason} = row <- rows,
        :ok == check_split(row["split"] || get_in(row, ["grouping", "split"]), splits),
        key <- [
          :non_pdf_document,
          :snapshot_mismatch,
          :no_document_source,
          :unsupported_document_mime
        ],
        to_string(key) == reason,
        reduce: %{} do
      counts -> Map.update(counts, key, 1, &(&1 + 1))
    end
  end

  defp unpack_replay_result({{:ok, {updated, outcome}}, _original}), do: {updated, outcome}

  defp unpack_replay_result({{:exit, reason}, original}),
    do: failed_replay(Map.delete(original, "decision_skip"), reason)

  defp failed_replay(original, reason) do
    error = format_replay_error(reason)
    failed = %{"status" => "verification_failed", "error" => error}
    {put_record_shadow(original, failed), {:failed, error}}
  end

  defp summarize_replay(results, save_path, runs) do
    succeeded = Enum.count(results, &(elem(&1, 1) == :ok))

    error_counts =
      Enum.reduce(results, %{}, fn
        {_record, {:failed, error}}, acc -> Map.update(acc, error, 1, &(&1 + 1))
        _other, acc -> acc
      end)

    doc_skips =
      Enum.reduce(results, %{}, fn
        {_record, {:doc_skipped, reason}}, acc -> Map.update(acc, reason, 1, &(&1 + 1))
        _other, acc -> acc
      end)

    failed = error_counts |> Map.values() |> Enum.sum()

    summary = %{
      attempted: succeeded + failed,
      succeeded: succeeded,
      failed: failed,
      error_counts: error_counts,
      saved_path: save_path
    }

    summary = if runs > 1, do: Map.put(summary, :runs, runs), else: summary

    if map_size(doc_skips) > 0 do
      Map.put(summary, :document_skips, doc_skips)
    else
      summary
    end
  end

  defp eval_replay_inputs(record, splits_filter, require_ocr?, include_ocr_unfaithful?) do
    split = record["split"] || "unknown"
    markdown = record["ocr_markdown"]
    candidate = record["candidate_extraction"]

    with :ok <- check_split(split, splits_filter),
         :ok <- check_ocr_faithful(record["ocr_faithful"], include_ocr_unfaithful?),
         {:ok, _issues} <- eval_expected_issues(record),
         :ok <- check_optional_markdown(markdown, require_ocr?),
         true <- is_map(candidate) do
      {:ok, markdown, candidate, record["currency_hint"] || "CHF"}
    else
      _ -> :skip
    end
  end

  defp canonical_replay_inputs(record, splits_filter, require_ocr?, include_ocr_unfaithful?) do
    split = get_in(record, ["grouping", "split"]) || "unknown"
    markdown = get_in(record, ["inputs", "ocr", "markdown"])

    with :ok <- check_split(split, splits_filter),
         :ok <- check_canonical_ground_truth(record),
         :ok <-
           check_ocr_faithful(
             get_in(record, ["label", "ocr_faithful"]),
             include_ocr_unfaithful?
           ),
         {:ok, _latest_run, candidate} <- latest_candidate(record),
         :ok <- check_optional_markdown(markdown, require_ocr?) do
      {:ok, markdown, candidate, get_in(record, ["inputs", "currency_hint"]) || "CHF"}
    else
      _ -> :skip
    end
  end

  defp check_optional_markdown(_markdown, false), do: :ok

  defp check_optional_markdown(markdown, true) do
    if is_binary(markdown) and String.trim(markdown) != "", do: :ok, else: :skip
  end

  defp put_record_shadow(record, shadow) do
    if eval_record?(record) do
      Map.put(record, "baseline_jev", shadow)
    else
      put_latest_run_shadow(record, shadow)
    end
  end

  defp put_latest_run_shadow(%{"processing_runs" => runs} = record, shadow) when is_list(runs) do
    case last_success_index(runs) do
      nil ->
        record

      idx ->
        updated_runs =
          List.update_at(runs, idx, fn run -> Map.put(run, "typesafe_shadow", shadow) end)

        Map.put(record, "processing_runs", updated_runs)
    end
  end

  defp put_latest_run_shadow(record, _shadow), do: record

  defp last_success_index(runs) do
    runs
    |> Enum.with_index()
    |> Enum.filter(fn {run, _idx} -> is_map(run) and run["status"] == "success" end)
    |> List.last()
    |> case do
      {_run, idx} -> idx
      nil -> nil
    end
  end

  defp normalize_replayed_shadow(shadow) do
    shadow |> Record.build_run_shadow() |> Map.update!("usage", &normalize_usage/1)
  end

  defp normalize_usage(%_{} = struct), do: struct |> Map.from_struct() |> normalize_usage()

  defp normalize_usage(map) when is_map(map) do
    Map.new(map, fn
      {k, v} when is_atom(k) -> {Atom.to_string(k), normalize_usage(v)}
      {k, v} -> {k, normalize_usage(v)}
    end)
  end

  defp normalize_usage(other), do: other

  defp format_replay_error({:http, status}) when is_integer(status), do: "http_#{status}"

  defp format_replay_error({:cloudflare_error, codes}) when is_list(codes),
    do: ClefClient.error_class(codes)

  defp format_replay_error(reason) when is_atom(reason), do: Atom.to_string(reason)
  defp format_replay_error(_reason), do: "request_failed"

  defp maybe_write_replayed_jsonl(nil, _records), do: :ok

  defp maybe_write_replayed_jsonl(path, records) when is_binary(path) do
    body = Enum.map_join(records, "\n", &Jason.encode!/1) <> if(records == [], do: "", else: "\n")

    with :ok <- File.mkdir_p(Path.dirname(path)),
         :ok <- File.write(path, body) do
      :ok
    else
      {:error, reason} -> {:error, {:replay_write_failed, path, reason}}
    end
  end

  # --- Report assembly ---

  @doc false
  def calibrate(samples, thresholds, attempted_runs \\ nil) do
    runs = attempted_runs || infer_runs(samples)
    rows = Enum.map(thresholds, &evaluate_threshold_runs(samples, &1, runs))
    choose_recommended_threshold(rows, positive_count_for_runs(samples, runs))
  end

  @doc false
  def score(samples, threshold) do
    row = evaluate_threshold(samples, threshold)

    row
    |> Map.drop([:threshold, :verifier_agreement, :verifier_compared])
    |> Map.merge(%{
      evaluated_count: length(samples),
      positive_count: row.tp + row.fn_count,
      negative_count: row.tn + row.fp,
      verifier_baseline: evaluate_verifier_baseline(samples)
    })
  end

  @doc false
  def score_runs(samples, threshold, attempted_runs \\ nil) do
    runs = attempted_runs || infer_runs(samples)

    if length(runs) <= 1 do
      score(samples, threshold)
    else
      by_run = Enum.group_by(samples, & &1.run)

      per_run =
        for run_id <- runs do
          score(Map.get(by_run, run_id, []), threshold)
        end

      first = hd(per_run)

      %{
        evaluated_count: first.evaluated_count,
        positive_count: first.positive_count,
        negative_count: first.negative_count,
        tp: mean_metric(per_run, :tp),
        fn_count: mean_metric(per_run, :fn_count),
        fp: mean_metric(per_run, :fp),
        tn: mean_metric(per_run, :tn),
        recall: mean_metric(per_run, :recall),
        precision: mean_metric(per_run, :precision),
        fpr: mean_metric(per_run, :fpr),
        f1: mean_metric(per_run, :f1),
        f2: mean_metric(per_run, :f2),
        review_rate: mean_metric(per_run, :review_rate),
        verifier_baseline: first.verifier_baseline
      }
    end
  end

  @doc false
  def stability(samples, threshold, attempted_runs \\ nil, incomplete_docs \\ nil)
  def stability(_samples, nil, _attempted_runs, _incomplete_docs), do: nil

  def stability(samples, threshold, attempted_runs, incomplete_docs) do
    runs = attempted_runs || infer_runs(samples)

    if length(runs) <= 1 do
      nil
    else
      expected_runs = MapSet.new(runs)
      {complete_groups, partial_count} = partition_complete_docs(samples, expected_runs)
      incomplete = if is_integer(incomplete_docs), do: incomplete_docs, else: partial_count
      complete_samples = Enum.flat_map(complete_groups, &elem(&1, 1))
      docs_compared = length(complete_groups)

      {unstable_ids, spreads, per_run} =
        stability_run_stats(complete_groups, complete_samples, runs, threshold)

      unstable_count = length(unstable_ids)

      %{
        runs: length(runs),
        threshold: threshold,
        docs_compared: docs_compared,
        incomplete_docs: incomplete,
        unstable_docs: unstable_count,
        unstable_doc_ids: unstable_ids,
        decision_agreement_rate: safe_div(docs_compared - unstable_count, docs_compared),
        mean_prob_spread: mean_numbers(spreads),
        max_prob_spread: if(spreads == [], do: nil, else: Enum.max(spreads)),
        f2_min: min_metric(per_run, :f2),
        f2_max: max_metric(per_run, :f2),
        recall_min: min_metric(per_run, :recall),
        recall_max: max_metric(per_run, :recall),
        fp_min: min_metric(per_run, :fp),
        fp_max: max_metric(per_run, :fp)
      }
    end
  end

  defp stability_run_stats([], _complete_samples, _runs, _threshold), do: {[], [], []}

  defp stability_run_stats(complete_groups, complete_samples, runs, threshold) do
    by_run = Enum.group_by(complete_samples, & &1.run)

    runs_eval =
      for run_id <- runs do
        evaluate_threshold(Map.get(by_run, run_id, []), threshold)
      end

    {u_ids, sp} = doc_group_variance(complete_groups, threshold)
    {u_ids, sp, runs_eval}
  end

  defp infer_runs(samples) do
    case samples |> Enum.map(& &1.run) |> Enum.uniq() |> Enum.sort() do
      [] -> [1]
      runs -> runs
    end
  end

  defp positive_count_for_runs(samples, runs) when length(runs) <= 1 do
    Enum.count(samples, & &1.has_error?)
  end

  defp positive_count_for_runs(samples, [first_run | _rest]) do
    samples
    |> Enum.filter(&(&1.run == first_run))
    |> Enum.count(& &1.has_error?)
  end

  defp partition_complete_docs(samples, expected_runs) do
    expected_size = MapSet.size(expected_runs)

    grouped =
      samples
      |> Enum.group_by(& &1.document_id)
      |> Enum.sort_by(&elem(&1, 0))

    {complete, incomplete} =
      Enum.split_with(grouped, fn {doc_id, rows} ->
        not is_nil(doc_id) and
          length(rows) == expected_size and
          MapSet.equal?(MapSet.new(Enum.map(rows, & &1.run)), expected_runs)
      end)

    {complete, length(incomplete)}
  end

  defp doc_group_variance(complete_groups, threshold) do
    unstable_ids =
      for {id, rows} <- complete_groups,
          decisions = Enum.map(rows, &jev_flagged?(&1.field_probabilities, threshold)),
          length(Enum.uniq(decisions)) > 1,
          do: id

    spreads =
      for {_id, rows} <- complete_groups do
        probs = Enum.map(rows, & &1.max_error_probability)
        Enum.max(probs) - Enum.min(probs)
      end

    {unstable_ids, spreads}
  end

  defp mean_metric(rows, key), do: rows |> Enum.map(&Map.get(&1, key)) |> mean_numbers()

  defp min_metric(rows, key) do
    case Enum.filter(Enum.map(rows, &Map.get(&1, key)), &is_number/1) do
      [] -> nil
      vals -> Enum.min(vals)
    end
  end

  defp max_metric(rows, key) do
    case Enum.filter(Enum.map(rows, &Map.get(&1, key)), &is_number/1) do
      [] -> nil
      vals -> Enum.max(vals)
    end
  end

  defp mean_numbers(values) do
    nums = Enum.filter(values, &is_number/1)
    if nums == [], do: nil, else: Enum.sum(nums) / length(nums)
  end

  defp build_report(
         %{
           source: source,
           splits_filter: splits_filter,
           prompt_version_filter: prompt_version_filter,
           total_records: total_records,
           samples: samples,
           skipped: skipped,
           replay_summary: replay_summary,
           thresholds: thresholds,
           focus_override: focus_override,
           case_limit: case_limit
         } = data
       ) do
    attempted_runs = Map.get(data, :attempted_runs, infer_runs(samples))
    attempted_doc_ids = Map.get(data, :attempted_doc_ids, sample_doc_ids(samples))
    run_count = length(attempted_runs)

    {cohort_samples, unique_docs, incomplete_docs} =
      select_report_cohort(samples, attempted_runs, attempted_doc_ids)

    positive_count = Enum.count(unique_docs, & &1.has_error?)
    negative_count = length(unique_docs) - positive_count

    threshold_rows =
      Enum.map(thresholds, &evaluate_threshold_runs(cohort_samples, &1, attempted_runs))

    verifier_baseline = evaluate_verifier_baseline(unique_docs)
    recommended = choose_recommended_threshold(threshold_rows, positive_count)
    focus = focus_override || recommended || default_focus_threshold(thresholds)

    %{
      source: source,
      splits_filter: splits_filter,
      prompt_version_filter: prompt_version_filter,
      total_records: total_records,
      evaluated_count: length(unique_docs),
      observation_count: length(samples),
      positive_count: positive_count,
      negative_count: negative_count,
      split_counts: count_splits(unique_docs),
      models:
        samples
        |> Enum.map(& &1.jev_model)
        |> Enum.reject(&is_nil/1)
        |> Enum.uniq()
        |> Enum.sort(),
      prompt_versions:
        samples
        |> Enum.map(& &1.prompt_version)
        |> Enum.uniq()
        |> Enum.sort(),
      recorded_thresholds:
        samples
        |> Enum.map(& &1.recorded_threshold)
        |> Enum.reject(&is_nil/1)
        |> Enum.uniq()
        |> Enum.sort(),
      skipped: skipped,
      replay: replay_summary,
      runs: run_count,
      stability: stability(cohort_samples, focus, attempted_runs, incomplete_docs),
      thresholds: threshold_rows,
      verifier_baseline: verifier_baseline,
      recommended_threshold: recommended,
      focus_threshold: focus,
      per_field: evaluate_per_field(cohort_samples, focus),
      missed_errors: diagnostic_missed_errors(cohort_samples, focus, case_limit),
      false_positives: diagnostic_false_positives(cohort_samples, focus, case_limit)
    }
  end

  defp sample_doc_ids(samples) do
    samples |> Enum.map(& &1.document_id) |> Enum.reject(&is_nil/1) |> MapSet.new()
  end

  defp select_report_cohort(samples, runs, _attempted_doc_ids) when length(runs) <= 1 do
    {samples, samples, 0}
  end

  defp select_report_cohort(samples, [first_run | _rest] = runs, attempted_doc_ids) do
    expected_runs = MapSet.new(runs)
    {complete_groups, _partial} = partition_complete_docs(samples, expected_runs)
    complete_ids = MapSet.new(Enum.map(complete_groups, &elem(&1, 0)))
    complete_samples = Enum.flat_map(complete_groups, &elem(&1, 1))
    unique_docs = Enum.filter(complete_samples, &(&1.run == first_run))
    all_seen_ids = MapSet.union(attempted_doc_ids, sample_doc_ids(samples))
    incomplete_docs = MapSet.size(MapSet.difference(all_seen_ids, complete_ids))
    {complete_samples, unique_docs, incomplete_docs}
  end

  defp evaluate_threshold_runs(samples, threshold, runs) when length(runs) <= 1 do
    evaluate_threshold(samples, threshold)
  end

  defp evaluate_threshold_runs(samples, threshold, runs) do
    by_run = Enum.group_by(samples, & &1.run)

    per_run =
      for run_id <- runs do
        evaluate_threshold(Map.get(by_run, run_id, []), threshold)
      end

    first = hd(per_run)

    %{
      threshold: threshold,
      tp: mean_metric(per_run, :tp),
      fn_count: mean_metric(per_run, :fn_count),
      fp: mean_metric(per_run, :fp),
      tn: mean_metric(per_run, :tn),
      recall: mean_metric(per_run, :recall),
      precision: mean_metric(per_run, :precision),
      fpr: mean_metric(per_run, :fpr),
      f1: mean_metric(per_run, :f1),
      f2: mean_metric(per_run, :f2),
      review_rate: mean_metric(per_run, :review_rate),
      verifier_agreement: mean_metric(per_run, :verifier_agreement),
      verifier_compared: first.verifier_compared
    }
  end

  defp evaluate_threshold(samples, threshold) do
    counts =
      Enum.reduce(samples, %{tp: 0, fn_count: 0, fp: 0, tn: 0, agree: 0, compared: 0}, fn sample,
                                                                                          acc ->
        flagged? = jev_flagged?(sample.field_probabilities, threshold)
        acc = update_confusion(acc, sample.has_error?, flagged?)
        update_agreement(acc, sample.verifier_flagged?, flagged?)
      end)

    metrics = compute_metrics(counts.tp, counts.fn_count, counts.fp, counts.tn)

    Map.merge(metrics, %{
      threshold: threshold,
      verifier_agreement: safe_div(counts.agree, counts.compared),
      verifier_compared: counts.compared
    })
  end

  defp evaluate_verifier_baseline(samples) do
    with_verifier = Enum.reject(samples, &is_nil(&1.verifier_flagged?))

    case with_verifier do
      [] ->
        nil

      rows ->
        counts =
          Enum.reduce(rows, %{tp: 0, fn_count: 0, fp: 0, tn: 0}, fn sample, acc ->
            update_confusion(acc, sample.has_error?, sample.verifier_flagged?)
          end)

        counts
        |> then(&compute_metrics(&1.tp, &1.fn_count, &1.fp, &1.tn))
        |> Map.put(:evaluated_count, length(rows))
    end
  end

  defp update_confusion(acc, true, true), do: Map.update!(acc, :tp, &(&1 + 1))
  defp update_confusion(acc, true, false), do: Map.update!(acc, :fn_count, &(&1 + 1))
  defp update_confusion(acc, false, true), do: Map.update!(acc, :fp, &(&1 + 1))
  defp update_confusion(acc, false, false), do: Map.update!(acc, :tn, &(&1 + 1))

  defp update_agreement(acc, nil, _flagged?), do: acc

  defp update_agreement(acc, verifier_flagged?, jev_flagged?) do
    acc
    |> Map.update!(:compared, &(&1 + 1))
    |> Map.update!(:agree, &if(verifier_flagged? == jev_flagged?, do: &1 + 1, else: &1))
  end

  defp compute_metrics(tp, fn_count, fp, tn) do
    total = tp + fn_count + fp + tn
    recall = safe_div(tp, tp + fn_count)
    precision = safe_div(tp, tp + fp)
    fpr = safe_div(fp, fp + tn)

    %{
      tp: tp,
      fn_count: fn_count,
      fp: fp,
      tn: tn,
      recall: recall,
      precision: precision,
      fpr: fpr,
      f1: f_beta_counts(tp, fn_count, fp, 1.0),
      f2: f_beta_counts(tp, fn_count, fp, 2.0),
      review_rate: safe_div(tp + fp, total)
    }
  end

  # Compute F-beta directly from confusion counts so a run with positives that
  # flags zero documents yields 0.0 instead of nil (which would be silently
  # dropped by multi-run averaging), while preserving nil when positives == 0.
  defp f_beta_counts(tp, fn_count, fp, beta) do
    if tp + fn_count == 0 do
      nil
    else
      beta_sq = beta * beta
      denom = (1.0 + beta_sq) * tp + beta_sq * fn_count + fp
      if denom == 0.0, do: 0.0, else: (1.0 + beta_sq) * tp / denom
    end
  end

  defp choose_recommended_threshold(_rows, 0), do: nil
  defp choose_recommended_threshold([], _positive_count), do: nil

  defp choose_recommended_threshold(rows, _positive_count) do
    rows
    |> Enum.max_by(fn row ->
      {
        row.f2 || -1.0,
        row.recall || -1.0,
        -(row.fpr || 1.0),
        row.threshold
      }
    end)
    |> Map.fetch!(:threshold)
  end

  defp default_focus_threshold([]), do: nil

  defp default_focus_threshold(thresholds),
    do: if(0.30 in thresholds, do: 0.30, else: hd(thresholds))

  defp evaluate_per_field([], _focus), do: []
  defp evaluate_per_field(_samples, nil), do: []

  defp evaluate_per_field(samples, focus) do
    Enum.map(@invoice_fields, &evaluate_single_field(samples, &1, focus))
  end

  defp evaluate_single_field(samples, field, focus) do
    acc =
      Enum.reduce(
        samples,
        %{
          clean_probs: [],
          error_probs: [],
          unscored_errors: 0,
          tp: 0,
          fn_count: 0,
          fp: 0,
          tn: 0
        },
        fn sample, state -> accumulate_field(state, sample, field, focus) end
      )

    clean_sorted = Enum.sort(acc.clean_probs)
    error_sorted = Enum.sort(acc.error_probs)

    %{
      field: field,
      error_count: length(error_sorted) + acc.unscored_errors,
      unscored_errors: acc.unscored_errors,
      clean_count: length(clean_sorted),
      clean_p95: percentile(clean_sorted, 0.95),
      clean_max: List.last(clean_sorted),
      error_min: List.first(error_sorted),
      error_median: percentile(error_sorted, 0.50),
      recall: safe_div(acc.tp, acc.tp + acc.fn_count),
      precision: safe_div(acc.tp, acc.tp + acc.fp),
      tp: acc.tp,
      fn_count: acc.fn_count,
      fp: acc.fp,
      tn: acc.tn
    }
  end

  defp accumulate_field(state, sample, field, focus) do
    expected_wrong? = field in sample.expected_issues

    case Map.fetch(sample.field_probabilities, field) do
      {:ok, prob} ->
        flagged? = prob >= focus

        state
        |> update_confusion(expected_wrong?, flagged?)
        |> put_field_prob(expected_wrong?, prob)

      :error ->
        if expected_wrong? do
          state
          |> Map.update!(:unscored_errors, &(&1 + 1))
          |> Map.update!(:fn_count, &(&1 + 1))
        else
          state
        end
    end
  end

  defp put_field_prob(state, true, prob), do: Map.update!(state, :error_probs, &[prob | &1])
  defp put_field_prob(state, false, prob), do: Map.update!(state, :clean_probs, &[prob | &1])

  defp diagnostic_missed_errors(_samples, nil, _limit), do: []

  defp diagnostic_missed_errors(samples, focus, limit) do
    samples
    |> Enum.filter(fn sample ->
      sample.has_error? and not jev_flagged?(sample.field_probabilities, focus)
    end)
    |> Enum.sort_by(&{-&1.max_error_probability, &1.document_id})
    |> Enum.take(limit)
    |> Enum.map(&diagnostic_entry(&1, focus))
  end

  defp diagnostic_false_positives(_samples, nil, _limit), do: []

  defp diagnostic_false_positives(samples, focus, limit) do
    samples
    |> Enum.filter(fn sample ->
      not sample.has_error? and jev_flagged?(sample.field_probabilities, focus)
    end)
    |> Enum.sort_by(&{-&1.max_error_probability, &1.document_id})
    |> Enum.take(limit)
    |> Enum.map(&diagnostic_entry(&1, focus))
  end

  defp diagnostic_entry(sample, focus) do
    %{
      document_id: sample.document_id,
      split: sample.split,
      expected_issues: sample.expected_issues,
      flagged_fields: flagged_fields(sample.field_probabilities, focus),
      max_error_probability: sample.max_error_probability,
      field_probabilities: sample.field_probabilities,
      verifier_status: sample.verifier_status
    }
  end

  defp jev_flagged?(probabilities, threshold) do
    Enum.any?(probabilities, fn {_field, prob} -> prob >= threshold end)
  end

  defp flagged_fields(probabilities, threshold) do
    Enum.filter(@invoice_fields, fn field ->
      case Map.fetch(probabilities, field) do
        {:ok, prob} -> prob >= threshold
        :error -> false
      end
    end)
  end

  defp count_splits(samples) do
    Enum.frequencies_by(samples, & &1.split)
  end

  # --- Record extraction (supports both canonical.jsonl and eval/*.jsonl) ---

  defp extract_samples(records, splits_filter, prompt_version_filter, include_ocr_unfaithful?) do
    initial_skipped = %{
      split_filtered: 0,
      prompt_version_filtered: 0,
      no_ground_truth: 0,
      ocr_unfaithful: 0,
      no_jev_shadow: 0,
      jev_failed: 0,
      no_field_probabilities: 0
    }

    {rev_samples, skipped, available_set} =
      Enum.reduce(records, {[], initial_skipped, MapSet.new()}, fn record,
                                                                   {acc, skip_acc, seen} ->
        case extract_sample(record, splits_filter, prompt_version_filter, include_ocr_unfaithful?) do
          {:ok, sample} ->
            {[sample | acc], skip_acc, MapSet.put(seen, sample.prompt_version)}

          {:skip, {:prompt_version_filtered, version}} ->
            {acc, Map.update!(skip_acc, :prompt_version_filtered, &(&1 + 1)),
             MapSet.put(seen, version)}

          {:skip, reason} ->
            {acc, Map.update!(skip_acc, reason, &(&1 + 1)), seen}
        end
      end)

    {Enum.reverse(rev_samples), skipped, available_set |> MapSet.to_list() |> Enum.sort()}
  end

  defp check_prompt_version_matches([], %{prompt_version_filtered: n}, filter, available)
       when is_list(filter) and n > 0 do
    {:error, {:prompt_version_not_found, filter, available}}
  end

  defp check_prompt_version_matches(_samples, _skipped, _filter, _available), do: :ok

  defp extract_sample(record, splits_filter, prompt_version_filter, include_ocr_unfaithful?) do
    if eval_record?(record) do
      extract_eval_sample(record, splits_filter, prompt_version_filter, include_ocr_unfaithful?)
    else
      extract_canonical_sample(
        record,
        splits_filter,
        prompt_version_filter,
        include_ocr_unfaithful?
      )
    end
  end

  defp eval_record?(record) when is_map(record) do
    Map.has_key?(record, "expected_verdict") or Map.has_key?(record, "baseline_jev")
  end

  defp extract_eval_sample(record, splits_filter, prompt_version_filter, include_ocr_unfaithful?) do
    split = record["split"] || "unknown"

    with :ok <- check_split(split, splits_filter),
         :ok <- check_ocr_faithful(record["ocr_faithful"], include_ocr_unfaithful?),
         {:ok, expected_issues} <- eval_expected_issues(record),
         {:ok, shadow_info} <- parse_shadow(record["baseline_jev"]),
         :ok <- check_prompt_version(shadow_info.prompt_version, prompt_version_filter) do
      verifier = record["baseline_verifier"]

      {:ok,
       build_sample(
         record["document_id"],
         split,
         expected_issues,
         shadow_info,
         verifier,
         record["run"]
       )}
    end
  end

  defp extract_canonical_sample(
         record,
         splits_filter,
         prompt_version_filter,
         include_ocr_unfaithful?
       ) do
    split = get_in(record, ["grouping", "split"]) || "unknown"

    with :ok <- check_split(split, splits_filter),
         :ok <- check_canonical_ground_truth(record),
         :ok <-
           check_ocr_faithful(
             get_in(record, ["label", "ocr_faithful"]),
             include_ocr_unfaithful?
           ),
         {:ok, latest_run, candidate} <- latest_candidate(record),
         {:ok, shadow_info} <- parse_shadow(latest_run["typesafe_shadow"]),
         :ok <- check_prompt_version(shadow_info.prompt_version, prompt_version_filter) do
      gt = get_in(record, ["ground_truth", "extracted_faithful"])
      expected_issues = Exporters.diff_fields(candidate, gt, record)

      {:ok,
       build_sample(
         record["document_id"],
         split,
         expected_issues,
         shadow_info,
         latest_run["verification"],
         record["run"]
       )}
    end
  end

  defp build_sample(document_id, split, expected_issues, shadow_info, verifier, run) do
    verifier_status = is_map(verifier) && verifier["status"]

    %{
      document_id: document_id,
      run: normalize_run_tag(run),
      split: split,
      expected_issues: expected_issues,
      has_error?: expected_issues != [],
      field_probabilities: shadow_info.probabilities,
      max_error_probability: shadow_info.max_probability,
      shadow: shadow_info.shadow,
      jev_model: shadow_info.model,
      prompt_version: shadow_info.prompt_version,
      recorded_threshold: shadow_info.recorded_threshold,
      verifier_status: verifier_status,
      verifier_flagged?: verifier_flagged(verifier_status)
    }
  end

  defp normalize_run_tag(run) when is_integer(run) and run >= 1, do: run
  defp normalize_run_tag(_other), do: 1

  defp verifier_flagged(status) when is_binary(status) and status != "", do: status != "verified"
  defp verifier_flagged(_other), do: nil

  defp check_split(_split, :all), do: :ok

  defp check_split(split, allowed),
    do: if(split in allowed, do: :ok, else: {:skip, :split_filtered})

  defp check_prompt_version(_version, :all), do: :ok

  defp check_prompt_version(version, allowed),
    do: if(version in allowed, do: :ok, else: {:skip, {:prompt_version_filtered, version}})

  defp check_ocr_faithful(_value, true), do: :ok
  defp check_ocr_faithful(false, false), do: {:skip, :ocr_unfaithful}
  defp check_ocr_faithful(_other, false), do: :ok

  defp eval_expected_issues(%{"expected_verdict" => nil}), do: {:skip, :no_ground_truth}

  defp eval_expected_issues(%{"expected_field_issues" => issues}) when is_list(issues) do
    {:ok, issues}
  end

  defp eval_expected_issues(_record), do: {:skip, :no_ground_truth}

  defp check_canonical_ground_truth(record) do
    status = get_in(record, ["label", "review_status"])
    gt = get_in(record, ["ground_truth", "extracted_faithful"])

    if status in ["approved", "amended"] and is_map(gt) do
      :ok
    else
      {:skip, :no_ground_truth}
    end
  end

  defp latest_candidate(record) do
    latest =
      (record["processing_runs"] || [])
      |> Enum.filter(&(&1["status"] == "success"))
      |> List.last()

    case latest && get_in(latest, ["extraction", "output"]) do
      candidate when is_map(candidate) -> {:ok, latest, candidate}
      _other -> {:skip, :no_ground_truth}
    end
  end

  defp parse_shadow(nil), do: {:skip, :no_jev_shadow}
  defp parse_shadow(%{"status" => "verification_failed"}), do: {:skip, :jev_failed}

  defp parse_shadow(%{"field_probabilities" => probs} = shadow) when is_map(probs) do
    parsed =
      probs
      |> Enum.reduce(%{}, fn
        {field, prob}, acc
        when is_binary(field) and is_number(prob) and prob >= 0 and prob <= 1 ->
          Map.put(acc, field, prob / 1)

        _entry, acc ->
          acc
      end)

    if map_size(parsed) == 0 do
      {:skip, :no_field_probabilities}
    else
      {:ok,
       %{
         shadow: shadow,
         probabilities: parsed,
         max_probability: parsed |> Map.values() |> Enum.max(),
         model: shadow["model"],
         prompt_version: normalize_shadow_prompt_version(shadow["prompt_version"]),
         recorded_threshold: numeric_or_nil(shadow["review_threshold"])
       }}
    end
  end

  defp parse_shadow(%{}), do: {:skip, :no_field_probabilities}
  defp parse_shadow(_other), do: {:skip, :no_jev_shadow}

  defp normalize_shadow_prompt_version(version) when is_binary(version) do
    case String.trim(version) do
      "" -> @unversioned_prompt_label
      trimmed -> trimmed
    end
  end

  defp normalize_shadow_prompt_version(_other), do: @unversioned_prompt_label

  defp numeric_or_nil(val) when is_number(val), do: val / 1
  defp numeric_or_nil(_other), do: nil

  @doc """
  Loads decoded JSONL records from `:input`, `:from_s3`, or `:s3_key`.
  """
  @spec load_source_records(keyword()) :: {:ok, String.t(), [map()]} | {:error, term()}
  def load_source_records(opts) when is_list(opts), do: load_source(opts)

  # --- Option normalization & IO ---

  defp load_source(opts) do
    from_s3? = Keyword.get(opts, :from_s3, false)
    s3_key = Keyword.get(opts, :s3_key)
    input_path = Keyword.get(opts, :input)

    cond do
      is_binary(s3_key) and s3_key != "" ->
        read_s3_jsonl(s3_key)

      from_s3? ->
        with {:ok, version} <- validate_version(Keyword.get(opts, :version)) do
          read_s3_jsonl("datasets/#{version}/canonical.jsonl")
        end

      is_binary(input_path) and input_path != "" ->
        read_local_jsonl(input_path)

      true ->
        {:error, :missing_input}
    end
  end

  defp read_s3_jsonl(key) do
    with {:ok, raw} <- Storage.read_object(key),
         {:ok, records} <- decode_jsonl(raw) do
      {:ok, "s3://#{key}", records}
    else
      {:error, {:invalid_jsonl, _}} = err -> err
      {:error, reason} -> {:error, {:s3_read_failed, key, reason}}
    end
  end

  defp read_local_jsonl(path) do
    with {:ok, raw} <- read_file(path),
         {:ok, records} <- decode_jsonl(raw) do
      {:ok, path, records}
    end
  end

  defp read_file(path) do
    case File.read(path) do
      {:ok, content} -> {:ok, content}
      {:error, reason} -> {:error, {:input_read_failed, path, reason}}
    end
  end

  defp decode_jsonl(content) do
    content
    |> String.split("\n")
    |> Enum.with_index(1)
    |> Enum.reduce_while({:ok, []}, &decode_jsonl_line/2)
    |> case do
      {:ok, rev_rows} -> {:ok, Enum.reverse(rev_rows)}
      {:error, _reason} = err -> err
    end
  end

  defp decode_jsonl_line({line, line_no}, {:ok, acc}) do
    case String.trim(line) do
      "" -> {:cont, {:ok, acc}}
      trimmed -> parse_jsonl_object(trimmed, line_no, acc)
    end
  end

  defp parse_jsonl_object(line, line_no, acc) do
    case Jason.decode(line) do
      {:ok, map} when is_map(map) -> {:cont, {:ok, [map | acc]}}
      _other -> {:halt, {:error, {:invalid_jsonl, line_no}}}
    end
  end

  defp validate_version(version) when is_binary(version) do
    if Regex.match?(@version_regex, version),
      do: {:ok, version},
      else: {:error, {:invalid_version, version}}
  end

  defp validate_version(_other), do: {:error, :missing_version}

  def normalize_splits(nil), do: {:ok, :all}
  def normalize_splits(:all), do: {:ok, :all}
  def normalize_splits("all"), do: {:ok, :all}

  def normalize_splits(raw) when is_binary(raw) do
    raw
    |> String.split(",", trim: true)
    |> Enum.map(&String.trim/1)
    |> normalize_splits()
  end

  def normalize_splits(splits) when is_list(splits) do
    case Enum.reject(splits, &(&1 in @valid_splits)) do
      [] when splits != [] -> {:ok, Enum.uniq(splits)}
      _invalid -> {:error, {:invalid_splits, splits}}
    end
  end

  def normalize_splits(other), do: {:error, {:invalid_splits, other}}

  defp normalize_prompt_versions(nil), do: {:ok, :all}
  defp normalize_prompt_versions(:all), do: {:ok, :all}
  defp normalize_prompt_versions("all"), do: {:ok, :all}

  defp normalize_prompt_versions(raw) when is_binary(raw) do
    if raw == "" or String.trim(raw) != raw do
      {:error, {:invalid_prompt_version, raw}}
    else
      raw
      |> String.split(",")
      |> Enum.map(&String.trim/1)
      |> normalize_prompt_versions()
    end
  end

  defp normalize_prompt_versions(versions) when is_list(versions) and versions != [] do
    valid? =
      Enum.all?(versions, fn val ->
        is_binary(val) and
          val != "all" and
          Regex.match?(@prompt_version_regex, val)
      end)

    if valid? do
      {:ok, Enum.uniq(versions)}
    else
      {:error, {:invalid_prompt_version, versions}}
    end
  end

  defp normalize_prompt_versions(other), do: {:error, {:invalid_prompt_version, other}}

  defp normalize_thresholds(nil), do: {:ok, default_thresholds()}

  defp normalize_thresholds(raw) when is_binary(raw) do
    raw
    |> String.split(",", trim: true)
    |> Enum.reduce_while({:ok, []}, fn part, {:ok, acc} ->
      case parse_probability(part) do
        {:ok, val} -> {:cont, {:ok, [val | acc]}}
        {:error, _reason} -> {:halt, {:error, {:invalid_thresholds, raw}}}
      end
    end)
    |> case do
      {:ok, list} when list != [] -> {:ok, list |> Enum.uniq() |> Enum.sort()}
      {:ok, []} -> {:error, {:invalid_thresholds, raw}}
      {:error, _reason} = err -> err
    end
  end

  defp normalize_thresholds(list) when is_list(list) and list != [] do
    if Enum.all?(list, &(is_number(&1) and &1 >= 0 and &1 <= 1)) do
      {:ok, list |> Enum.map(&(&1 / 1)) |> Enum.uniq() |> Enum.sort()}
    else
      {:error, {:invalid_thresholds, list}}
    end
  end

  defp normalize_thresholds(other), do: {:error, {:invalid_thresholds, other}}

  def normalize_focus_threshold(nil), do: {:ok, nil}

  def normalize_focus_threshold(val) when is_number(val) and val >= 0 and val <= 1,
    do: {:ok, val / 1}

  def normalize_focus_threshold(val) when is_binary(val) do
    case parse_probability(val) do
      {:ok, prob} -> {:ok, prob}
      {:error, _reason} -> {:error, {:invalid_focus_threshold, val}}
    end
  end

  def normalize_focus_threshold(other), do: {:error, {:invalid_focus_threshold, other}}

  defp normalize_case_limit(n) when is_integer(n) and n >= 0, do: {:ok, n}
  defp normalize_case_limit(other), do: {:error, {:invalid_case_limit, other}}

  defp normalize_concurrency(n) when is_integer(n) and n >= 1 and n <= @max_replay_concurrency,
    do: {:ok, n}

  defp normalize_concurrency(other), do: {:error, {:invalid_concurrency, other}}

  defp normalize_runs(nil, _replay?), do: {:ok, @default_runs}

  defp normalize_runs(n, replay?) when is_integer(n) and n >= 1 and n <= @max_runs do
    if n > 1 and replay? != true, do: {:error, :runs_requires_replay}, else: {:ok, n}
  end

  defp normalize_runs(other, _replay?), do: {:error, {:invalid_runs, other}}

  defp parse_probability(raw) when is_binary(raw) do
    case Float.parse(String.trim(raw)) do
      {val, ""} when val >= 0 and val <= 1 -> {:ok, val}
      _other -> {:error, :invalid_probability}
    end
  end

  defp maybe_include_threshold(thresholds, nil), do: thresholds

  defp maybe_include_threshold(thresholds, focus) do
    if Enum.any?(thresholds, &(abs(&1 - focus) < 1.0e-9)) do
      thresholds
    else
      [focus | thresholds] |> Enum.sort()
    end
  end

  defp maybe_write_json(nil, _report), do: :ok

  defp maybe_write_json(path, report) when is_binary(path) do
    body = report |> to_json_map() |> Jason.encode!(pretty: true) |> Kernel.<>("\n")

    with :ok <- File.mkdir_p(Path.dirname(path)),
         :ok <- File.write(path, body) do
      :ok
    else
      {:error, reason} -> {:error, {:json_write_failed, path, reason}}
    end
  end

  # --- Formatting ---

  defp format_header(report) do
    splits_label = format_filter_label(report.splits_filter)

    split_breakdown =
      report.split_counts
      |> Enum.sort()
      |> Enum.map_join(", ", fn {split, count} -> "#{split}=#{count}" end)

    models_label = if(report.models == [], do: "none", else: Enum.join(report.models, ", "))

    prompt_versions_label =
      if(report.prompt_versions == [], do: "none", else: Enum.join(report.prompt_versions, ", "))

    recorded_label =
      case report.recorded_thresholds do
        [] -> "none"
        vals -> Enum.map_join(vals, ", ", &format_prob/1)
      end

    prompt_line =
      "  jev models: #{models_label} | prompt version(s): #{prompt_versions_label} | recorded threshold(s): #{recorded_label}"

    filter_line =
      case report.prompt_version_filter do
        :all -> nil
        versions -> "  prompt version filter: #{Enum.join(versions, ",")}"
      end

    [
      "Jev Threshold Calibration Sweep",
      "  source: #{report.source}",
      "  splits: #{splits_label} (#{if(split_breakdown == "", do: "none", else: split_breakdown)})",
      filter_line,
      "  evaluated: #{report.evaluated_count} / #{report.total_records} " <>
        "(#{report.positive_count} with errors, #{report.negative_count} clean)",
      prompt_line
    ]
    |> Enum.reject(&is_nil/1)
    |> Enum.join("\n")
  end

  defp format_filter_label(:all), do: "all"
  defp format_filter_label(values), do: Enum.join(values, ",")

  defp format_replay_line(nil), do: nil

  defp format_replay_line(replay) do
    failed_part =
      case Map.to_list(replay.error_counts) do
        [] ->
          "#{replay.failed} failed"

        entries ->
          breakdown =
            entries
            |> Enum.sort_by(&elem(&1, 0))
            |> Enum.map_join(", ", fn {err, count} -> "#{err}=#{count}" end)

          "#{replay.failed} failed: #{breakdown}"
      end

    doc_skips_part =
      case Map.get(replay, :document_skips) do
        skips when is_map(skips) and map_size(skips) > 0 ->
          summary =
            skips
            |> Enum.sort_by(fn {k, _count} -> to_string(k) end)
            |> Enum.map_join(", ", fn {k, count} -> "#{k}=#{count}" end)

          " | doc skips: #{summary}"

        _other ->
          ""
      end

    saved_part = if replay.saved_path, do: " | saved: #{replay.saved_path}", else: ""

    "  replay: #{replay.attempted} records evaluated live (#{replay.succeeded} ok, #{failed_part})" <>
      doc_skips_part <> saved_part
  end

  defp format_skip_line(skipped) do
    nonzero =
      skipped
      |> Enum.filter(fn {_k, count} -> count > 0 end)
      |> Enum.sort_by(&elem(&1, 0))

    if nonzero == [] do
      nil
    else
      summary = Enum.map_join(nonzero, ", ", fn {k, count} -> "#{k}=#{count}" end)
      "  skipped: #{summary}"
    end
  end

  defp format_sweep_table(%{evaluated_count: 0}) do
    "No eligible records with Jev shadow probabilities found."
  end

  defp format_sweep_table(report) do
    header =
      "  Thresh  |  TP |  FN |  FP |  TN |  Recall |   Prec  |    FPR  |    F1   |    F2   | Review% | VerifAgr"

    sep = String.duplicate("-", String.length(header))

    rows =
      Enum.map(report.thresholds, fn row ->
        marker = threshold_marker(row.threshold, report.recommended_threshold)

        "#{marker} #{pad_left(format_prob(row.threshold), 6)}  | " <>
          format_metric_columns(row) <> " | #{pad_left(format_pct(row.verifier_agreement), 8)}"
      end)

    verifier_lines =
      case report.verifier_baseline do
        nil ->
          []

        baseline ->
          [
            sep,
            "  LLM Ver | " <>
              format_metric_columns(baseline) <>
              " | (n=#{baseline.evaluated_count})"
          ]
      end

    (["Document-level sweep (flag when max field error probability >= threshold):", header, sep] ++
       rows ++ verifier_lines)
    |> Enum.join("\n")
  end

  defp threshold_marker(threshold, recommended) when is_float(recommended) do
    if abs(threshold - recommended) < 1.0e-9, do: "*", else: " "
  end

  defp threshold_marker(_threshold, _recommended), do: " "

  defp format_metric_columns(row) do
    [
      pad_count(row.tp, 3),
      pad_count(row.fn_count, 3),
      pad_count(row.fp, 3),
      pad_count(row.tn, 3),
      pad_left(format_pct(row.recall), 7),
      pad_left(format_pct(row.precision), 7),
      pad_left(format_pct(row.fpr), 7),
      pad_left(format_pct(row.f1), 7),
      pad_left(format_pct(row.f2), 7),
      pad_left(format_pct(row.review_rate), 7)
    ]
    |> Enum.join(" | ")
  end

  defp format_per_field_table(%{per_field: []}), do: nil

  defp format_per_field_table(report) do
    header =
      "  Field                | Err | Clean | Clean p95 | Clean max | Err min | Err med |  Recall |   Prec"

    sep = String.duplicate("-", String.length(header))

    rows =
      Enum.map(report.per_field, fn row ->
        "  #{pad_right(row.field, 20)} | " <>
          "#{pad_int(row.error_count, 3)} | " <>
          "#{pad_int(row.clean_count, 5)} | " <>
          "#{pad_left(format_prob_or_na(row.clean_p95), 9)} | " <>
          "#{pad_left(format_prob_or_na(row.clean_max), 9)} | " <>
          "#{pad_left(format_prob_or_na(row.error_min), 7)} | " <>
          "#{pad_left(format_prob_or_na(row.error_median), 7)} | " <>
          "#{pad_left(format_pct(row.recall), 7)} | " <>
          "#{pad_left(format_pct(row.precision), 7)}"
      end)

    ([
       "Per-field probability separation (metrics at threshold #{format_prob(report.focus_threshold)}):",
       header,
       sep
     ] ++
       rows)
    |> Enum.join("\n")
  end

  defp format_diagnostics(%{evaluated_count: 0}), do: nil

  defp format_diagnostics(report) do
    fn_block =
      format_case_list(
        "Missed errors (FN) at #{format_prob(report.focus_threshold)}:",
        report.missed_errors,
        "none"
      )

    fp_block =
      format_case_list(
        "False positives (FP) at #{format_prob(report.focus_threshold)}:",
        report.false_positives,
        "none"
      )

    fn_block <> "\n\n" <> fp_block
  end

  defp format_case_list(title, [], empty_label), do: "#{title} #{empty_label}"

  defp format_case_list(title, cases, _empty_label) do
    lines =
      Enum.map(cases, fn entry ->
        expected =
          if(entry.expected_issues == [], do: "none", else: Enum.join(entry.expected_issues, ","))

        flagged =
          if(entry.flagged_fields == [], do: "none", else: Enum.join(entry.flagged_fields, ","))

        probs = format_relevant_probs(entry)

        "  doc=#{entry.document_id} split=#{entry.split} max=#{format_prob(entry.max_error_probability)} " <>
          "expected=[#{expected}] flagged=[#{flagged}] verifier=#{entry.verifier_status || "n/a"} | #{probs}"
      end)

    Enum.join([title | lines], "\n")
  end

  defp format_relevant_probs(entry) do
    entry.field_probabilities
    |> Enum.filter(fn {field, prob} ->
      field in entry.expected_issues or field in entry.flagged_fields or prob >= 0.15
    end)
    |> Enum.sort_by(fn {_field, prob} -> -prob end)
    |> Enum.map_join(", ", fn {field, prob} -> "#{field}=#{format_prob(prob)}" end)
  end

  defp format_recommendation(%{evaluated_count: 0}), do: nil

  defp format_recommendation(%{recommended_threshold: nil, positive_count: 0} = report) do
    base =
      "Recommendation: no ground-truth error cases in this slice, so recall cannot be calibrated here."

    tips = [mixed_prompt_version_tip(report)] |> Enum.reject(&is_nil/1)
    Enum.join([base | tips], "\n")
  end

  defp format_recommendation(report) do
    best =
      Enum.find(report.thresholds, fn row ->
        abs(row.threshold - report.recommended_threshold) < 1.0e-9
      end)

    base =
      "Recommended threshold (best F2): #{format_prob(best.threshold)} " <>
        "(Recall #{format_pct(best.recall)}, Precision #{format_pct(best.precision)}, " <>
        "FPR #{format_pct(best.fpr)}, Review rate #{format_pct(best.review_rate)})"

    tips =
      [
        split_tip(report),
        mixed_prompt_version_tip(report)
      ]
      |> Enum.reject(&is_nil/1)

    Enum.join([base | tips], "\n")
  end

  defp split_tip(%{splits_filter: :all}) do
    "  Tip: tune on --splits train,validation and confirm on held-out --splits test before updating AI_DECISION_REVIEW_THRESHOLD."
  end

  defp split_tip(_report), do: nil

  defp mixed_prompt_version_tip(%{prompt_version_filter: :all, prompt_versions: versions})
       when length(versions) > 1 do
    "  Note: mixed Jev prompt versions (#{Enum.join(versions, ", ")}); pass --prompt-version to isolate one revision."
  end

  defp mixed_prompt_version_tip(_report), do: nil

  defp format_stability_section(nil), do: nil

  defp format_stability_section(s) do
    flips =
      if s.unstable_docs == 0,
        do: "0/#{s.docs_compared} docs flipped",
        else:
          "#{s.unstable_docs}/#{s.docs_compared} docs flipped (#{Enum.join(s.unstable_doc_ids, ", ")})"

    incomplete_part =
      if s.incomplete_docs > 0, do: " | incomplete: #{s.incomplete_docs} docs", else: ""

    [
      "Run stability (#{s.runs} runs at threshold #{format_prob(s.threshold)}):",
      "  decision stability: #{flips} (agreement #{format_pct(s.decision_agreement_rate)})#{incomplete_part}",
      "  probability jitter: mean spread #{format_prob_or_na(s.mean_prob_spread)} | max spread #{format_prob_or_na(s.max_prob_spread)}",
      "  metric ranges: F2 #{format_pct(s.f2_min)}..#{format_pct(s.f2_max)} | Recall #{format_pct(s.recall_min)}..#{format_pct(s.recall_max)} | FP #{format_int_or_na(s.fp_min)}..#{format_int_or_na(s.fp_max)}"
    ]
    |> Enum.join("\n")
  end

  # --- Serialization & math helpers ---

  defp serialize_filter(:all), do: "all"
  defp serialize_filter(values) when is_list(values), do: values

  defp serialize_replay(nil), do: nil

  defp serialize_replay(replay) do
    base = %{
      "attempted" => replay.attempted,
      "succeeded" => replay.succeeded,
      "failed" => replay.failed,
      "error_counts" => replay.error_counts,
      "saved_path" => replay.saved_path
    }

    base =
      case Map.get(replay, :runs) do
        runs when is_integer(runs) and runs > 1 -> Map.put(base, "runs", runs)
        _other -> base
      end

    case Map.get(replay, :document_skips) do
      skips when is_map(skips) and map_size(skips) > 0 ->
        Map.put(base, "document_skips", Map.new(skips, fn {k, v} -> {to_string(k), v} end))

      _other ->
        base
    end
  end

  defp serialize_stability(nil), do: nil

  defp serialize_stability(s) do
    %{
      "runs" => s.runs,
      "threshold" => s.threshold,
      "docs_compared" => s.docs_compared,
      "incomplete_docs" => s.incomplete_docs,
      "unstable_docs" => s.unstable_docs,
      "unstable_doc_ids" => s.unstable_doc_ids,
      "decision_agreement_rate" => s.decision_agreement_rate,
      "mean_prob_spread" => s.mean_prob_spread,
      "max_prob_spread" => s.max_prob_spread,
      "f2_min" => s.f2_min,
      "f2_max" => s.f2_max,
      "recall_min" => s.recall_min,
      "recall_max" => s.recall_max,
      "fp_min" => s.fp_min,
      "fp_max" => s.fp_max
    }
  end

  defp serialize_verifier_baseline(nil), do: nil

  defp serialize_verifier_baseline(baseline) do
    %{
      "evaluated_count" => baseline.evaluated_count,
      "tp" => baseline.tp,
      "fn" => baseline.fn_count,
      "fp" => baseline.fp,
      "tn" => baseline.tn,
      "recall" => baseline.recall,
      "precision" => baseline.precision,
      "fpr" => baseline.fpr,
      "f1" => baseline.f1,
      "f2" => baseline.f2,
      "review_rate" => baseline.review_rate
    }
  end

  defp serialize_threshold_row(row) do
    %{
      "threshold" => row.threshold,
      "tp" => row.tp,
      "fn" => row.fn_count,
      "fp" => row.fp,
      "tn" => row.tn,
      "recall" => row.recall,
      "precision" => row.precision,
      "fpr" => row.fpr,
      "f1" => row.f1,
      "f2" => row.f2,
      "review_rate" => row.review_rate,
      "verifier_agreement" => row.verifier_agreement,
      "verifier_compared" => row.verifier_compared
    }
  end

  defp serialize_field_row(row) do
    %{
      "field" => row.field,
      "error_count" => row.error_count,
      "unscored_errors" => row.unscored_errors,
      "clean_count" => row.clean_count,
      "clean_p95" => row.clean_p95,
      "clean_max" => row.clean_max,
      "error_min" => row.error_min,
      "error_median" => row.error_median,
      "recall" => row.recall,
      "precision" => row.precision,
      "tp" => row.tp,
      "fn" => row.fn_count,
      "fp" => row.fp,
      "tn" => row.tn
    }
  end

  defp serialize_case(entry) do
    %{
      "document_id" => entry.document_id,
      "split" => entry.split,
      "expected_issues" => entry.expected_issues,
      "flagged_fields" => entry.flagged_fields,
      "max_error_probability" => entry.max_error_probability,
      "field_probabilities" => entry.field_probabilities,
      "verifier_status" => entry.verifier_status
    }
  end

  defp safe_div(_num, 0), do: nil
  defp safe_div(num, denom), do: num / denom

  def percentile([], _q), do: nil

  def percentile(sorted, q) do
    idx =
      sorted
      |> length()
      |> Kernel.-(1)
      |> Kernel.*(q)
      |> round()

    Enum.at(sorted, idx)
  end

  defp format_prob(val) when is_number(val), do: :erlang.float_to_binary(val / 1, decimals: 2)
  defp format_prob_or_na(nil), do: "n/a"
  defp format_prob_or_na(val), do: format_prob(val)

  defp format_pct(nil), do: "n/a"
  defp format_pct(val), do: :erlang.float_to_binary(val * 100.0, decimals: 1) <> "%"

  defp format_int_or_na(nil), do: "n/a"
  defp format_int_or_na(val) when is_integer(val), do: Integer.to_string(val)
  defp format_int_or_na(val) when is_float(val), do: :erlang.float_to_binary(val, decimals: 1)

  defp pad_count(nil, width), do: pad_left("n/a", width)
  defp pad_count(val, width) when is_integer(val), do: pad_int(val, width)

  defp pad_count(val, width) when is_float(val),
    do: val |> :erlang.float_to_binary(decimals: 1) |> pad_left(width)

  defp pad_int(val, width), do: val |> Integer.to_string() |> pad_left(width)
  defp pad_left(str, width), do: String.pad_leading(str, width)
  defp pad_right(str, width), do: String.pad_trailing(str, width)
end
