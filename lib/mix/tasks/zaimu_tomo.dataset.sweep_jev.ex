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
      `jev-1.16.0`, `jev-latest`, `clef-2`, `@cf/cloudflare/clef-2`,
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
    * `--runs` — repeated sequential replay passes per document (`1..10`,
      default `1`; requires `--replay` or `--specs`) to measure probability
      jitter and decision stability across runs.
    * `--save-replay` — optional path to save the replayed JSONL records so
      follow-up sweeps can run offline.
    * `--output-json` — optional path to write the full sweep report as JSON.
    * `--compare LABEL[@THRESH]=PATH` — repeat to compare saved replays offline.
    * `--specs PROVIDER:MODEL[@MODE],...` — replay and compare, optionally saving to `--save-dir`.
    * `--tune-splits` / `--eval-splits` — disjoint calibration and evaluation splits
      (default `train,validation` / `test`). `--focus-threshold` pins all unpinned entries.
  """
  @shortdoc "Sweeps decision review thresholds offline (or via live replay) against a dataset"

  use Mix.Task

  alias ZaimuTomo.Datasets.DecisionBenchmark
  alias ZaimuTomo.Datasets.JevThresholdSweep
  alias ZaimuTomo.Release

  @usage """
  usage: mix zaimu_tomo.dataset.sweep_decision --compare LABEL[@THRESH]=PATH ...
  mix zaimu_tomo.dataset.sweep_decision --input PATH --specs SPEC,... [--runs N] [--save-dir DIR]
  usage: mix zaimu_tomo.dataset.sweep_jev \
  (--input PATH | --from-s3 --version VERSION | --s3-key KEY) \
  [--splits LIST] [--prompt-version LIST] [--thresholds LIST] \
  [--focus-threshold FLOAT] [--case-limit N] [--replay] [--runs N] \
  [--provider typesafe|cloudflare|google|openrouter|openai] [--model MODEL] \
  [--input-mode ocr|pdf|pdf_ocr|image|image_ocr] \
  [--documents-dir PATH | --documents-from-s3] \
  [--image-resolution low|medium|high] [--include-ocr-unfaithful] \
  [--base-url URL] [--zdr | --no-zdr] [--review-threshold FLOAT] \
  [--receive-timeout MS] [--total-timeout MS] [--max-retries N] \
  [--concurrency N] [--save-replay PATH] [--output-json PATH]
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
    runs: :integer,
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
    output_json: :string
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

        if is_integer(opts[:runs]) and opts[:runs] > 1,
          do: Mix.raise("--compare cannot be combined with --runs")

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

  defp format_error_message({:invalid_runs, value}) do
    "invalid --runs #{inspect(value)} (expected integer in 1..#{JevThresholdSweep.max_runs()})"
  end

  defp format_error_message(:runs_requires_replay) do
    "--runs > 1 requires --replay or --specs"
  end

  defp format_error_message(:multi_run_replay_input) do
    "cannot replay an existing multi-run JSONL file; pass the original single-pass canonical or eval dataset"
  end

  defp format_error_message(:duplicate_replay_document_ids) do
    "cannot replay an input containing duplicate document_id rows; deduplicate the dataset first"
  end

  defp format_error_message(reason) do
    "decision threshold sweep failed: #{inspect(reason)}"
  end
end
