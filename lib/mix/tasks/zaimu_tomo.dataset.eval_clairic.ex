defmodule Mix.Tasks.ZaimuTomo.Dataset.EvalClairic do
  @moduledoc """
  Benchmarks `ZaimuTomo.ClairicClient` on an exported evaluation JSONL
  (`eval/representative.jsonl` or `eval/challenge.jsonl`) and compares accuracy
  against the recorded baseline extraction.

      mix zaimu_tomo.dataset.eval_clairic \\
        --input tmp/datasets/v001/exports/eval/challenge.jsonl \\
        --output tmp/clairic-eval-challenge.jsonl \\
        --concurrency 4

      mix zaimu_tomo.dataset.eval_clairic \\
        --s3-key datasets/v001/exports/eval/representative.jsonl \\
        --endpoint-style direct \\
        --url https://example.endpoints.huggingface.cloud \\
        --limit 10

  ## Options

    * `--input` — local path to an exported `eval/*.jsonl` file (required unless
      `--s3-key` is given).
    * `--s3-key` — S3 key of an exported `eval/*.jsonl` object (required unless
      `--input` is given).
    * `--output` — optional local path to write per-document JSONL results
      incrementally as rows complete.
    * `--limit` — optional positive integer capping how many eligible rows to run.
    * `--concurrency` — positive integer controlling concurrent requests (default `1`).
    * `--dry-run` — validate source JSONL and Clairic configuration without HTTP calls.
    * `--endpoint-style` — override `CLAIRIC_ENDPOINT_STYLE` (`cloudflare` or `direct`).
    * `--url` — override `CLAIRIC_URL`.
    * `--model` — override `CLAIRIC_MODEL`.
  """
  @shortdoc "Evaluates Cloudflare Clairic on an exported invoice evaluation JSONL"

  use Mix.Task

  alias ZaimuTomo.Release

  @usage """
  usage: mix zaimu_tomo.dataset.eval_clairic (--input PATH | --s3-key KEY) \
  [--output PATH] [--limit N] [--concurrency N] [--dry-run] \
  [--endpoint-style cloudflare|direct] [--url URL] [--model MODEL]
  """

  @switches [
    input: :string,
    s3_key: :string,
    output: :string,
    limit: :integer,
    concurrency: :integer,
    dry_run: :boolean,
    endpoint_style: :string,
    url: :string,
    model: :string
  ]

  @impl Mix.Task
  def run(args) do
    case OptionParser.parse(args, strict: @switches) do
      {opts, [], []} ->
        has_source? =
          is_binary(Keyword.get(opts, :input)) or is_binary(Keyword.get(opts, :s3_key))

        if has_source? do
          Mix.Task.run("app.config")
          Release.eval_dataset_with_clairic!(build_eval_opts(opts))
        else
          Mix.raise(@usage)
        end

      _other ->
        Mix.raise(@usage)
    end
  end

  defp build_eval_opts(opts) do
    clairic_opts =
      []
      |> maybe_put(:endpoint_style, Keyword.get(opts, :endpoint_style))
      |> maybe_put(:base_url, Keyword.get(opts, :url))
      |> maybe_put(:model, Keyword.get(opts, :model))

    opts
    |> Keyword.take([:input, :s3_key, :output, :limit, :concurrency, :dry_run])
    |> maybe_put(:clairic_opts, if(clairic_opts == [], do: nil, else: clairic_opts))
  end

  defp maybe_put(opts, _key, nil), do: opts
  defp maybe_put(opts, key, value), do: Keyword.put(opts, key, value)
end
