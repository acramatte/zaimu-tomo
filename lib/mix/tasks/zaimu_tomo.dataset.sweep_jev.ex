defmodule Mix.Tasks.ZaimuTomo.Dataset.SweepJev do
  @moduledoc """
  Runs an offline threshold calibration sweep for decision-model shadow
  verification against an exported `canonical.jsonl` or `eval/*.jsonl` dataset,
  with an optional `--replay` mode to re-evaluate records live across TypeSafe
  Jev, Cloudflare Clef-2, Google Gemini Decision, OpenRouter, or OpenAI.

      mix zaimu_tomo.dataset.sweep_jev --input tmp/datasets/v001/canonical.jsonl
      mix zaimu_tomo.dataset.sweep_jev --input tmp/datasets/v001/canonical.jsonl --splits train,validation
      mix zaimu_tomo.dataset.sweep_jev --input tmp/canonical.jsonl --replay --provider google --model gemini-decision-2 --input-mode pdf --documents-dir tmp/docs --save-replay tmp/rep_gemini_pdf.jsonl
      mix zaimu_tomo.dataset.sweep_jev --from-s3 --version v001 --thresholds 0.2,0.25,0.3,0.35,0.4,0.7

  Local `--input` runs without booting Postgres or the web endpoint; `--replay`
  loads runtime config (`TYPESAFE_API_KEY`, `CLOUDFLARE_ACCOUNT_ID` +
  `CLOUDFLARE_API_TOKEN`, `GOOGLE_API_KEY`/`GEMINI_API_KEY`, `OPENROUTER_API_KEY`,
  or `OPENAI_API_KEY`) and starts only the required HTTP client (`:req_llm` / `:req`).
  `--from-s3`, `--s3-key`, and `--documents-from-s3` boot the application to read
  from object storage.

  ## Options

    * `--input` — local path to `canonical.jsonl` or `eval/*.jsonl`.
    * `--from-s3` — read `datasets/<version>/canonical.jsonl` from object storage
      (requires `--version`).
    * `--s3-key` — read an explicit S3 key (for example
      `datasets/v001/exports/eval/representative.jsonl`).
    * `--version` — dataset version tag (required with `--from-s3`).
    * `--splits` — comma-separated split filter (`train,validation`, `test`, or
      `all`; default `all`).
    * `--prompt-version` — comma-separated prompt version filter (for example
      `v2`, `v2-doc`, `v2-doc-ocr`, `unversioned`, or `all`; default `all`).
    * `--thresholds` — comma-separated candidate thresholds in `0..1`.
    * `--focus-threshold` — threshold in `0..1` used for per-field metrics and
      missed/false-positive diagnostics (default: best F2 threshold).
    * `--case-limit` — max missed errors and false positives printed (default `15`).
    * `--replay` — re-evaluate eligible records live via `ZaimuTomo.DecisionClient`.
    * `--provider` — decision provider when `--replay` is set (`typesafe`,
      `cloudflare`, `google`, `openrouter`, or `openai`; default `typesafe`).
    * `--model` — optional model override when `--replay` is set (for example
      `jev-1.14.0`, `jev-latest`, `clef-2`, `@cf/cloudflare/clef-2`,
      `gemini-decision-2`, `google/gemini-decision-2`, `gpt-6-luna`).
    * `--input-mode` — input mode (`ocr`, `pdf`, `pdf_ocr`, `image`,
      `image_ocr`, `document`, or `document_ocr`; default `ocr`).
    * `--documents-dir` — local directory containing PDF/image documents when
      `--input-mode` is not `ocr`.
    * `--documents-from-s3` — read PDF/image documents directly from S3 when
      `--input-mode` is not `ocr`.
    * `--image-resolution` — optional `low`, `medium`, or `high` hint for images.
    * `--include-ocr-unfaithful` — include `ocr_faithful: false` rows during
      evaluation/replay.
    * `--base-url` — optional provider endpoint base URL override.
    * `--zdr` / `--no-zdr` — enable or disable OpenRouter Zero Data Retention
      routing (default enabled).
    * `--review-threshold` — optional review threshold recorded on replayed rows.
    * `--receive-timeout` — optional per-socket receive timeout in milliseconds.
    * `--total-timeout` — optional overall request budget in milliseconds.
    * `--max-retries` — optional HTTP retry count during replay.
    * `--concurrency` — parallel replay workers (`1..16`, default `4`).
    * `--save-replay` — optional path to save the replayed JSONL records so
      follow-up sweeps can run offline.
    * `--output-json` — optional path to write the full sweep report as JSON.
    * `--compare LABEL[@THRESH]=PATH` — repeat to compare saved replays offline.
    * `--specs PROVIDER:MODEL[@MODE],...` — replay and compare, optionally saving to `--save-dir`.
    * `--tune-splits` / `--eval-splits` — disjoint calibration and evaluation splits
      (default `train,validation` / `test`). `--focus-threshold` pins all unpinned entries.
    * `--human-review-cost USD` — USD cost per human-reviewed invoice (default `1.0`).
    * `--human-amend-cost USD` — optional USD cost per human-amended invoice (TP;
      defaults to `--human-review-cost`).
    * `--human-hourly-rate USD` + `--human-review-minutes MIN` — derive human
      review cost from hourly labor rate and review duration instead of
      `--human-review-cost`.
    * `--escaped-error-cost USD` — optional USD penalty per missed extraction error
      (FN; default `0.0`).
    * `--ocr-cost-per-page USD` — optional OCR cost per invoice page per extraction
      attempt (default `0.0`).
    * `--extraction-cost USD` — optional fixed extraction cost fallback per attempt.
    * `--extraction-input-cost-per-1m USD` / `--extraction-output-cost-per-1m USD` —
      optional extraction token pricing fallback (USD per 1M tokens).
    * `--extraction-retry-cost USD` — optional explicit cost per extraction retry.
    * `--verification-cost USD` — optional fixed verification cost fallback per call.
    * `--verification-input-cost-per-1m USD` / `--verification-output-cost-per-1m USD` —
      optional verification token pricing fallback (USD per 1M tokens).
    * `--model-price KEY=PRICE` — repeatable per-model/label pricing override,
      either `KEY=PER_CALL` (e.g. `clef-2=0.0003`) or `KEY=IN_PER_1M/OUT_PER_1M`
      (e.g. `prod_verifier=0.50/1.50`).
    * `--calibrate-by f2|cost` — threshold calibration objective (default `f2`;
      `cost` minimizes cost per correctly automated invoice and requires
      `--escaped-error-cost > 0`, `--min-recall`, or `--max-escaped-error-rate`).
    * `--rank-by f2|cost` — benchmark leaderboard sort key (default `f2`).
    * `--min-recall FLOAT` — optional minimum recall (`0..1`) during calibration.
    * `--max-escaped-error-rate FLOAT` — optional maximum escaped error rate (`0..1`)
      during calibration.
  """
  @shortdoc "Sweeps decision review thresholds offline (or via live replay) against a dataset"

  use Mix.Task

  alias ZaimuTomo.Datasets.DecisionBenchmark
  alias ZaimuTomo.Datasets.JevThresholdSweep
  alias ZaimuTomo.Release

  @usage """
  usage: mix zaimu_tomo.dataset.sweep_decision --compare LABEL[@THRESH]=PATH ...
  mix zaimu_tomo.dataset.sweep_decision --input PATH --specs SPEC,... [--save-dir DIR]
  usage: mix zaimu_tomo.dataset.sweep_jev \
  (--input PATH | --from-s3 --version VERSION | --s3-key KEY) \
  [--splits LIST] [--prompt-version LIST] [--thresholds LIST] \
  [--focus-threshold FLOAT] [--case-limit N] [--replay] \
  [--provider typesafe|cloudflare|google|openrouter|openai] [--model MODEL] \
  [--input-mode ocr|pdf|pdf_ocr|image|image_ocr] \
  [--documents-dir PATH | --documents-from-s3] \
  [--image-resolution low|medium|high] [--include-ocr-unfaithful] \
  [--base-url URL] [--zdr | --no-zdr] [--review-threshold FLOAT] \
  [--receive-timeout MS] [--total-timeout MS] [--max-retries N] \
  [--concurrency N] [--save-replay PATH] [--output-json PATH] \
  [--human-review-cost USD | --human-hourly-rate USD --human-review-minutes MIN] \
  [--human-amend-cost USD] [--escaped-error-cost USD] [--ocr-cost-per-page USD] \
  [--extraction-cost USD] [--extraction-retry-cost USD] \
  [--verification-cost USD] [--model-price KEY=PRICE ...] \
  [--calibrate-by f2|cost] [--rank-by f2|cost] \
  [--min-recall FLOAT] [--max-escaped-error-rate FLOAT]
  """

  @switches [
    compare: :keep,
    specs: :keep,
    save_dir: :string,
    tune_splits: :string,
    eval_splits: :string,
    input: :string,
    from_s3: :boolean,
    s3_key: :string,
    version: :string,
    splits: :string,
    prompt_version: :string,
    thresholds: :string,
    focus_threshold: :string,
    case_limit: :integer,
    replay: :boolean,
    provider: :string,
    model: :string,
    input_mode: :string,
    documents_dir: :string,
    documents_from_s3: :boolean,
    image_resolution: :string,
    include_ocr_unfaithful: :boolean,
    base_url: :string,
    zdr: :boolean,
    review_threshold: :float,
    receive_timeout: :integer,
    total_timeout: :integer,
    max_retries: :integer,
    concurrency: :integer,
    save_replay: :string,
    output_json: :string,
    human_review_cost: :string,
    human_amend_cost: :string,
    human_hourly_rate: :string,
    human_review_minutes: :string,
    escaped_error_cost: :string,
    ocr_cost_per_page: :string,
    extraction_cost: :string,
    extraction_input_cost_per_1m: :string,
    extraction_output_cost_per_1m: :string,
    extraction_retry_cost: :string,
    verification_cost: :string,
    verification_input_cost_per_1m: :string,
    verification_output_cost_per_1m: :string,
    model_price: :keep,
    calibrate_by: :string,
    rank_by: :string,
    min_recall: :string,
    max_escaped_error_rate: :string
  ]

  @impl Mix.Task
  def run(args) do
    case OptionParser.parse(args, strict: @switches) do
      {opts, [], []} ->
        dispatch(opts)

      _ ->
        Mix.raise(@usage)
    end
  end

  defp dispatch(opts) do
    compares = Keyword.get_values(opts, :compare)

    specs =
      for group <- Keyword.get_values(opts, :specs),
          value <- String.split(group, ","),
          do: String.trim(value)

    case compares do
      [] ->
        dispatch_sweep(specs, opts)

      _ when specs != [] ->
        Mix.raise("--compare cannot be combined with --specs")

      _ ->
        if opts[:replay], do: Mix.raise("--compare cannot be combined with --replay")
        print_result(DecisionBenchmark.compare(compares, opts), DecisionBenchmark)
    end
  end

  defp dispatch_sweep(specs, opts) do
    storage? = opts[:from_s3] || opts[:s3_key] || opts[:documents_from_s3]

    cond do
      specs != [] && storage? ->
        Release.compare_decision_models!(specs, Keyword.put(opts, :mode, :specs))

      storage? ->
        Release.sweep_jev_thresholds!(opts)

      not is_binary(opts[:input]) ->
        Mix.raise(@usage)

      true ->
        run_local(specs, opts)
    end
  end

  defp run_local(specs, opts) do
    if opts[:replay] || specs != [] do
      Mix.Task.run("app.config")
      {:ok, _} = Application.ensure_all_started(:req_llm)
    end

    if specs == [],
      do: print_result(JevThresholdSweep.sweep(opts), JevThresholdSweep),
      else: print_result(DecisionBenchmark.run_specs(specs, opts), DecisionBenchmark)
  end

  defp print_result({:ok, report}, module), do: IO.puts(module.format_report(report))
  defp print_result({:error, reason}, _), do: Mix.raise(format_error_message(reason))

  defp format_error_message({:pin_threshold_required, label}) do
    "#{label}: no shared calibration positives; use canonical data or pin --focus-threshold or LABEL@THRESH=PATH"
  end

  defp format_error_message({:calibration_constraints_unmet, label}) do
    "#{label}: no candidate threshold satisfied calibration constraints (--min-recall / --max-escaped-error-rate)"
  end

  defp format_error_message({:incomplete_pricing, label}) do
    "#{label}: incomplete verification or extraction pricing on calibration cohort; supply --model-price or recorded costs before using --calibrate-by cost"
  end

  defp format_error_message({:no_valid_cost_threshold, label}) do
    "#{label}: no candidate threshold achieved a defined cost per correctly automated invoice under active calibration constraints"
  end

  defp format_error_message(:inconsistent_economic_provenance) do
    "compared replays have conflicting extraction or production-verifier cost/attempt metadata; compare replays generated from the same canonical dataset"
  end

  defp format_error_message(:unconstrained_cost_calibration) do
    "--calibrate-by cost requires --escaped-error-cost > 0, --min-recall, or --max-escaped-error-rate"
  end

  defp format_error_message(:conflicting_human_review_cost) do
    "--human-review-cost cannot be combined with --human-hourly-rate or --human-review-minutes"
  end

  defp format_error_message(:incomplete_human_rate_config) do
    "--human-hourly-rate and --human-review-minutes must be provided together"
  end

  defp format_error_message({:invalid_model_price, raw}) do
    "invalid --model-price #{inspect(raw)} (expected KEY=PER_CALL or KEY=IN_PER_1M/OUT_PER_1M)"
  end

  defp format_error_message(:typesafe_not_configured) do
    "decision sweep replay requires TYPESAFE_API_KEY to be set in the environment"
  end

  defp format_error_message(:missing_api_key) do
    "decision sweep replay is missing the provider API key environment variable"
  end

  defp format_error_message({:cloudflare_not_configured, missing}) do
    "cloudflare Clef replay requires CLOUDFLARE_ACCOUNT_ID and CLOUDFLARE_API_TOKEN (missing: #{missing})"
  end

  defp format_error_message({:unsupported_input_mode, provider, mode}) do
    "provider #{provider} does not support input mode #{mode}"
  end

  defp format_error_message(:missing_document_source) do
    "document replay requires --documents-dir PATH or --documents-from-s3"
  end

  defp format_error_message({:documents_dir_not_found, dir}) do
    "documents directory does not exist: #{dir}"
  end

  defp format_error_message({:prompt_version_not_found, requested, available}) do
    "no eligible records matched --prompt-version #{Enum.join(requested, ",")} " <>
      "(available in slice: #{Enum.join(available, ", ")})"
  end

  defp format_error_message({:incompatible_replay_prompt_version, requested, current}) do
    "--replay produces prompt version #{current}, which is excluded by --prompt-version #{Enum.join(requested, ",")}"
  end

  defp format_error_message(reason) do
    "decision threshold sweep failed: #{inspect(reason)}"
  end
end
