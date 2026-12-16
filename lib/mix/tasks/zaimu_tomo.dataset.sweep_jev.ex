defmodule Mix.Tasks.ZaimuTomo.Dataset.SweepJev do
  @moduledoc """
  Runs an offline threshold calibration sweep for decision-model shadow
  verification against an exported `canonical.jsonl` or `eval/*.jsonl` dataset,
  with an optional `--replay` mode to re-evaluate records live across TypeSafe
  Jev, Cloudflare Clef-2, Google Gemini Decision, OpenRouter, or OpenAI.

      mix zaimu_tomo.dataset.sweep_jev --input tmp/datasets/v001/canonical.jsonl
      mix zaimu_tomo.dataset.sweep_jev --input tmp/datasets/v001/canonical.jsonl --splits train,validation
      mix zaimu_tomo.dataset.sweep_jev --input tmp/eval/rep.jsonl --replay --provider google --model gemini-decision-2 --input-mode pdf --documents-dir tmp/docs --save-replay tmp/rep_gemini_pdf.jsonl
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
  """
  @shortdoc "Sweeps decision review thresholds offline (or via live replay) against a dataset"

  use Mix.Task

  alias ZaimuTomo.Datasets.JevThresholdSweep
  alias ZaimuTomo.Release

  @usage """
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
  [--concurrency N] [--save-replay PATH] [--output-json PATH]
  """

  @switches [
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
    output_json: :string
  ]

  @impl Mix.Task
  def run(args) do
    case OptionParser.parse(args, strict: @switches) do
      {opts, [], []} ->
        opts
        |> normalize_cli_opts()
        |> dispatch()

      _ ->
        Mix.raise(@usage)
    end
  end

  defp normalize_cli_opts(opts) do
    case Keyword.fetch(opts, :image_resolution) do
      {:ok, raw} -> Keyword.put(opts, :image_resolution, parse_image_resolution!(raw))
      :error -> opts
    end
  end

  defp parse_image_resolution!(raw) do
    case String.downcase(String.trim(raw)) do
      "low" ->
        :low

      "medium" ->
        :medium

      "high" ->
        :high

      other ->
        Mix.raise("invalid --image-resolution #{inspect(other)}; expected low, medium, or high")
    end
  end

  defp dispatch(opts) do
    cond do
      Keyword.get(opts, :from_s3, false) or is_binary(Keyword.get(opts, :s3_key)) or
          Keyword.get(opts, :documents_from_s3, false) ->
        Release.sweep_jev_thresholds!(opts)

      is_binary(Keyword.get(opts, :input)) ->
        run_local(opts)

      true ->
        Mix.raise(@usage)
    end
  end

  defp run_local(opts) do
    if Keyword.get(opts, :replay, false) do
      prepare_replay_runtime(Keyword.get(opts, :provider))
    end

    case JevThresholdSweep.sweep(opts) do
      {:ok, report} ->
        IO.puts(JevThresholdSweep.format_report(report))

      {:error, reason} ->
        Mix.raise(format_error_message(reason))
    end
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

  defp prepare_replay_runtime(provider) do
    Mix.Task.run("app.config")

    case JevThresholdSweep.normalize_replay_provider(provider) do
      {:ok, :cloudflare} -> {:ok, _started} = Application.ensure_all_started(:req)
      {:ok, _provider} -> {:ok, _started} = Application.ensure_all_started(:req_llm)
      {:error, {:invalid_provider, other}} -> Mix.raise("invalid --provider #{inspect(other)}")
    end
  end
end
