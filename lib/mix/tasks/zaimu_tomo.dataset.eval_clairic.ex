defmodule Mix.Tasks.ZaimuTomo.Dataset.EvalClairic do
  @moduledoc """
  Benchmarks `ZaimuTomo.ClairicClient` on a canonical dataset (`canonical.jsonl`)
  or exported evaluation JSONL (`eval/representative.jsonl`,
  `eval/challenge.jsonl`), prints harness impact and calibration sweeps, and
  compares accuracy against the recorded baseline extraction.

      mix zaimu_tomo.dataset.eval_clairic \\
        --input tmp/datasets/v001/canonical.jsonl \\
        --splits train,validation \\
        --output tmp/clairic-v2-trainval.jsonl \\
        --concurrency 4

      mix zaimu_tomo.dataset.eval_clairic \\
        --from-report tmp/clairic-v2-trainval.jsonl

      mix zaimu_tomo.dataset.eval_clairic \\
        --from-s3 --version v001 \\
        --concurrency 4

  Local `--input` and `--from-report` runs execute without booting Postgres or
  the web endpoint; `--from-s3` and `--s3-key` boot the application to read
  from object storage.

  ## Options

    * `--input` — local path to `canonical.jsonl` or `eval/*.jsonl`.
    * `--from-s3` — read `datasets/<version>/canonical.jsonl` from object
      storage (requires `--version`).
    * `--version` — dataset version tag (required with `--from-s3`).
    * `--s3-key` — explicit S3 key of an exported JSONL object.
    * `--from-report` — local path to a previously written `--output` JSONL
      report to re-run calibration sweeps offline with no HTTP calls.
    * `--splits` — comma-separated split filter (`train,validation`, `test`, or
      `all`; default `all`).
    * `--output` — optional local path to write per-document JSONL results
      incrementally as rows complete.
    * `--limit` — optional positive integer capping how many eligible rows to run.
    * `--concurrency` — positive integer controlling concurrent requests (default `1`).
    * `--dry-run` — validate source JSONL and Clairic configuration without HTTP calls.
    * `--endpoint-style` — override `CLAIRIC_ENDPOINT_STYLE` (`cloudflare` or `direct`).
    * `--url` — override `CLAIRIC_URL`.
    * `--model` — override `CLAIRIC_MODEL`.
    * `--invoice-number-p-null-threshold` — optional `0..1` cutoff for
      recovering Clairic's `invoice_number` guess when `value` is `nil`.
    * `--invoice-number-min-confidence` — minimum confidence floor for
      `invoice_number` guess recovery (default `0.5`).
    * `--currency-p-null-threshold` — `p_null` cutoff for `currency_hint`
      fallback (default `0.5`).
    * `--currency-tiebreak-confidence` — confidence below which multi-currency
      hint tie-breaking fires (default `0.9`).
  """
  @shortdoc "Evaluates and calibrates Cloudflare Clairic on an invoice dataset JSONL"

  use Mix.Task

  alias ZaimuTomo.Datasets.ClairicEval
  alias ZaimuTomo.Release

  @usage """
  usage: mix zaimu_tomo.dataset.eval_clairic \
  (--input PATH | --from-s3 --version VERSION | --s3-key KEY | --from-report PATH) \
  [--splits LIST] [--output PATH] [--limit N] [--concurrency N] [--dry-run] \
  [--endpoint-style cloudflare|direct] [--url URL] [--model MODEL] \
  [--invoice-number-p-null-threshold FLOAT] [--invoice-number-min-confidence FLOAT] \
  [--currency-p-null-threshold FLOAT] [--currency-tiebreak-confidence FLOAT]
  """

  @switches [
    input: :string,
    from_s3: :boolean,
    version: :string,
    s3_key: :string,
    from_report: :string,
    splits: :string,
    output: :string,
    limit: :integer,
    concurrency: :integer,
    dry_run: :boolean,
    endpoint_style: :string,
    url: :string,
    model: :string,
    invoice_number_p_null_threshold: :string,
    invoice_number_min_confidence: :string,
    currency_p_null_threshold: :string,
    currency_tiebreak_confidence: :string
  ]

  @impl Mix.Task
  def run(args) do
    case OptionParser.parse(args, strict: @switches) do
      {opts, [], []} ->
        dispatch(opts)

      _other ->
        Mix.raise(@usage)
    end
  end

  defp dispatch(opts) do
    cond do
      Keyword.get(opts, :from_s3, false) or is_binary(Keyword.get(opts, :s3_key)) ->
        Release.eval_dataset_with_clairic!(build_eval_opts(opts))

      is_binary(Keyword.get(opts, :from_report)) or is_binary(Keyword.get(opts, :input)) ->
        run_local(opts)

      true ->
        Mix.raise(@usage)
    end
  end

  defp run_local(opts) do
    if is_binary(Keyword.get(opts, :input)) and not is_binary(Keyword.get(opts, :from_report)) do
      Mix.Task.run("app.config")
      {:ok, _started} = Application.ensure_all_started(:req)
    end

    case ClairicEval.run(build_eval_opts(opts)) do
      {:ok, summary} ->
        IO.puts(ClairicEval.format_summary(summary))

      {:error, reason} ->
        Mix.raise("clairic dataset eval failed: #{inspect(reason)}")
    end
  end

  defp build_eval_opts(opts) do
    clairic_opts =
      []
      |> maybe_put(:endpoint_style, Keyword.get(opts, :endpoint_style))
      |> maybe_put(:base_url, Keyword.get(opts, :url))
      |> maybe_put(:model, Keyword.get(opts, :model))
      |> maybe_put(
        :invoice_number_p_null_threshold,
        Keyword.get(opts, :invoice_number_p_null_threshold)
      )
      |> maybe_put(
        :invoice_number_min_confidence,
        Keyword.get(opts, :invoice_number_min_confidence)
      )
      |> maybe_put(:currency_p_null_threshold, Keyword.get(opts, :currency_p_null_threshold))
      |> maybe_put(
        :currency_tiebreak_confidence,
        Keyword.get(opts, :currency_tiebreak_confidence)
      )

    opts
    |> Keyword.take([
      :input,
      :from_s3,
      :version,
      :s3_key,
      :from_report,
      :splits,
      :output,
      :limit,
      :concurrency,
      :dry_run
    ])
    |> maybe_put(:clairic_opts, if(clairic_opts == [], do: nil, else: clairic_opts))
  end

  defp maybe_put(opts, _key, nil), do: opts
  defp maybe_put(opts, key, value), do: Keyword.put(opts, key, value)
end
