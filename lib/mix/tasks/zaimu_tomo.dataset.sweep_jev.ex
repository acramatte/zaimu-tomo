defmodule Mix.Tasks.ZaimuTomo.Dataset.SweepJev do
  @moduledoc """
  Runs an offline threshold calibration sweep for TypeSafe Jev shadow
  verification against an exported `canonical.jsonl` or `eval/*.jsonl` dataset,
  with an optional `--replay` mode to re-score records live through the current
  `ZaimuTomo.TypeSafeClient` questions.

      mix zaimu_tomo.dataset.sweep_jev --input tmp/datasets/v001/canonical.jsonl
      mix zaimu_tomo.dataset.sweep_jev --input tmp/datasets/v001/canonical.jsonl --splits train,validation
      mix zaimu_tomo.dataset.sweep_jev --input tmp/datasets/v001/canonical.jsonl --replay --save-replay tmp/v001_replayed.jsonl
      mix zaimu_tomo.dataset.sweep_jev --input tmp/datasets/v001/canonical.jsonl --replay --provider cloudflare --model clef-2 --save-replay tmp/v001_clef2.jsonl
      mix zaimu_tomo.dataset.sweep_jev --from-s3 --version v001 --thresholds 0.2,0.25,0.3,0.35,0.4,0.7

  Local `--input` runs without booting Postgres or the web endpoint; `--replay`
  loads runtime config (`TYPESAFE_API_KEY` for `--provider typesafe`, or
  `CLOUDFLARE_ACCOUNT_ID` + `CLOUDFLARE_API_TOKEN` for `--provider cloudflare`)
  and starts only the required HTTP client (`:req_llm` / `:req`). `--from-s3`
  and `--s3-key` boot the application to read from object storage.

  ## Options

    * `--input` — local path to `canonical.jsonl` or `eval/*.jsonl`.
    * `--from-s3` — read `datasets/<version>/canonical.jsonl` from object storage
      (requires `--version`).
    * `--s3-key` — read an explicit S3 key (for example
      `datasets/v001/exports/eval/representative.jsonl`).
    * `--version` — dataset version tag (required with `--from-s3`).
    * `--splits` — comma-separated split filter (`train,validation`, `test`, or
      `all`; default `all`).
    * `--prompt-version` — comma-separated Jev prompt version filter (for
      example `v2`, `unversioned`, or `all`; default `all`).
    * `--thresholds` — comma-separated candidate thresholds in `0..1`.
    * `--focus-threshold` — threshold in `0..1` used for per-field metrics and
      missed/false-positive diagnostics (default: best F2 threshold).
    * `--case-limit` — max missed errors and false positives printed (default `15`).
    * `--replay` — re-score eligible records live via the selected decision
      provider (`typesafe` by default, or `cloudflare` for Clef models).
    * `--provider` — decision provider when `--replay` is set (`typesafe` or
      `cloudflare`; default `typesafe`).
    * `--model` — optional model override when `--replay` is set (for example
      `jev-1.14.0`, `jev-latest`, `clef-2`, `@cf/cloudflare/clef-2`,
      `clef-flash`). TypeSafe models are a versioned `jev-X.Y.Z` ID or an ID
      listed by `ReqLLM.evaluation_models/0`. Reports show the model name from
      TypeSafe's response, which can be a pinned version rather than the alias
      requested.
    * `--concurrency` — parallel replay workers (`1..16`, default `4`).
    * `--save-replay` — optional path to save the replayed JSONL records so
      follow-up sweeps can run offline.
    * `--output-json` — optional path to write the full sweep report as JSON.
  """
  @shortdoc "Sweeps Jev/Clef review thresholds offline (or via live replay) against a dataset"

  use Mix.Task

  alias ZaimuTomo.Datasets.JevThresholdSweep
  alias ZaimuTomo.Release

  @usage """
  usage: mix zaimu_tomo.dataset.sweep_jev \
  (--input PATH | --from-s3 --version VERSION | --s3-key KEY) \
  [--splits LIST] [--prompt-version LIST] [--thresholds LIST] \
  [--focus-threshold FLOAT] [--case-limit N] [--replay] \
  [--provider typesafe|cloudflare] [--model MODEL] \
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
    cond do
      Keyword.get(opts, :from_s3, false) or is_binary(Keyword.get(opts, :s3_key)) ->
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

      {:error, :typesafe_not_configured} ->
        Mix.raise(
          "jev threshold sweep replay requires TYPESAFE_API_KEY to be set in the environment"
        )

      {:error, {:cloudflare_not_configured, missing}} ->
        Mix.raise(
          "cloudflare Clef replay requires CLOUDFLARE_ACCOUNT_ID and CLOUDFLARE_API_TOKEN " <>
            "(missing: #{missing})"
        )

      {:error, {:prompt_version_not_found, requested, available}} ->
        Mix.raise(
          "no eligible records matched --prompt-version #{Enum.join(requested, ",")} " <>
            "(available in slice: #{Enum.join(available, ", ")})"
        )

      {:error, {:incompatible_replay_prompt_version, requested, current}} ->
        Mix.raise(
          "--replay produces prompt version #{current}, which is excluded by " <>
            "--prompt-version #{Enum.join(requested, ",")}"
        )

      {:error, reason} ->
        Mix.raise("jev threshold sweep failed: #{inspect(reason)}")
    end
  end

  defp prepare_replay_runtime(provider) do
    Mix.Task.run("app.config")

    case JevThresholdSweep.normalize_replay_provider(provider) do
      {:ok, :cloudflare} -> {:ok, _started} = Application.ensure_all_started(:req)
      {:ok, :typesafe} -> {:ok, _started} = Application.ensure_all_started(:req_llm)
      {:error, {:invalid_provider, other}} -> Mix.raise("invalid --provider #{inspect(other)}")
    end
  end
end
