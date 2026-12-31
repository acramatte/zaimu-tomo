defmodule Mix.Tasks.ZaimuTomo.Dataset.EvalExtractor do
  @moduledoc """
  Evaluates invoice extraction prompts and models offline against a frozen
  `canonical.jsonl` dataset or saved replay files.

  Supports four workflows:

    * **Historical baseline (zero LLM calls):** scores the recorded latest
      successful production extraction in `canonical.jsonl` against
      `ground_truth.extracted_faithful`:

          mix zaimu_tomo.dataset.eval_extractor \\
            --input tmp/datasets/v003/canonical.jsonl

    * **Dump the built-in local prompt template to edit a candidate:**

          mix zaimu_tomo.dataset.eval_extractor \\
            --dump-prompt tmp/prompts/extract_invoice_v4.txt

    * **Offline replay with a candidate prompt or model** (never calls Langfuse
      or emits production traces; uses frozen OCR markdown):

          mix zaimu_tomo.dataset.eval_extractor \\
            --input tmp/datasets/v003/canonical.jsonl \\
            --splits train,validation \\
            --replay \\
            --backend nousresearch --model qwen/qwen4-35b-a3b \\
            --prompt-file tmp/prompts/extract_invoice_v4.txt \\
            --save-replay tmp/replays/v4_train_val.jsonl

    * **Side-by-side comparison** across saved replays (and/or a
      `canonical.jsonl` historical baseline) on their shared `document_id`
      cohort:

          mix zaimu_tomo.dataset.eval_extractor \\
            --compare Baseline=tmp/replays/v3.jsonl \\
            --compare Candidate=tmp/replays/v4.jsonl \\
            --output-json tmp/eval_compare.json

  Runs without booting Postgres or the web endpoint; `--replay` loads runtime
  config (`AI_EXTRACTOR_BACKEND`, `AI_EXTRACTOR_MODEL`, `NOUSRESEARCH_API_KEY`,
  `MISTRAL_API_KEY`, `OLLAMA_URL`, `FLM_URL`) and starts only `:req_llm`.

  CLI and `--output-json` reports are PII-free (aggregate metrics, non-PII
  `document_id`, split, failed field names, hygiene flags, and error classes).
  Keep `--save-replay` files private (they contain ground truth and predictions).

  ## Options

    * `--input` — local path to `canonical.jsonl` or a saved `extractor_eval_v1`
      replay JSONL file.
    * `--splits` — comma-separated split filter (`train,validation`, `test`, or
      `all`; default `all`).
    * `--challenge-only` — evaluate only `challenge_eval: true` records.
    * `--include-ocr-unfaithful` — include `ocr_faithful: false` rows.
    * `--replay` — re-run invoice extraction against frozen OCR markdown.
    * `--prompt-file` — path to a candidate prompt template file (defaults to
      the built-in local `"extract-invoice"` template).
    * `--backend` — backend override when `--replay` is set (`flm`, `ollama`,
      `nousresearch`, or `mistral`).
    * `--model` — model ID override when `--replay` is set.
    * `--base-url` — optional backend endpoint base URL override.
    * `--max-tokens` — optional output token limit override.
    * `--receive-timeout` — optional per-request receive timeout in ms.
    * `--temperature` — optional sampling temperature in `0.0..2.0` (default `0.0`).
    * `--concurrency` — parallel replay workers (`1..16`, default `4`).
    * `--save-replay` — path to save per-document replay predictions JSONL.
    * `--overwrite` — allow overwriting an existing `--save-replay` or
      `--dump-prompt` file.
    * `--compare LABEL=PATH` — repeat to compare saved replays (or a canonical
      baseline) offline on their shared cohort.
    * `--dump-prompt PATH` — write the built-in `"extract-invoice"` template to
      `PATH` and exit.
    * `--case-limit` — max mismatch/failure/delta cases printed (default `15`).
    * `--output-json` — optional path to write the PII-free report as JSON.
  """
  @shortdoc "Evaluates invoice extraction prompts/models offline against a dataset"

  use Mix.Task

  alias ZaimuTomo.Datasets.ExtractorEval

  @usage """
  usage:
    mix zaimu_tomo.dataset.eval_extractor --dump-prompt PATH [--overwrite]
    mix zaimu_tomo.dataset.eval_extractor --compare LABEL=PATH --compare LABEL=PATH ... [--splits LIST] [--challenge-only] [--output-json PATH]
    mix zaimu_tomo.dataset.eval_extractor --input PATH [--splits LIST] [--challenge-only] [--include-ocr-unfaithful] [--replay] [--prompt-file PATH] [--backend flm|ollama|nousresearch|mistral] [--model MODEL] [--base-url URL] [--max-tokens N] [--receive-timeout MS] [--temperature FLOAT] [--concurrency N] [--save-replay PATH] [--overwrite] [--case-limit N] [--output-json PATH]
  """

  @switches [
    input: :string,
    splits: :string,
    challenge_only: :boolean,
    include_ocr_unfaithful: :boolean,
    replay: :boolean,
    prompt_file: :string,
    backend: :string,
    model: :string,
    base_url: :string,
    max_tokens: :integer,
    receive_timeout: :integer,
    temperature: :float,
    concurrency: :integer,
    save_replay: :string,
    overwrite: :boolean,
    compare: :keep,
    dump_prompt: :string,
    case_limit: :integer,
    output_json: :string
  ]

  @impl Mix.Task
  def run(args) do
    case OptionParser.parse(args, strict: @switches) do
      {opts, [], []} -> dispatch(opts)
      _ -> Mix.raise(@usage)
    end
  end

  defp dispatch(opts) do
    compares = Keyword.get_values(opts, :compare)

    cond do
      is_binary(opts[:dump_prompt]) ->
        run_dump_prompt(opts[:dump_prompt], opts)

      compares != [] ->
        run_compare(compares, opts)

      is_binary(opts[:input]) ->
        run_evaluate(opts)

      true ->
        Mix.raise(@usage)
    end
  end

  defp run_dump_prompt(path, opts) do
    case ExtractorEval.dump_default_prompt(path, overwrite: opts[:overwrite] == true) do
      {:ok, written} -> IO.puts("Wrote default extract-invoice prompt template to #{written}")
      {:error, reason} -> Mix.raise(format_error(reason))
    end
  end

  defp run_compare(compares, opts) do
    if opts[:replay], do: Mix.raise("--compare cannot be combined with --replay")
    handle_eval_result(ExtractorEval.compare(compares, opts))
  end

  defp run_evaluate(opts) do
    if opts[:replay] do
      Mix.Task.run("app.config")
      {:ok, _} = Application.ensure_all_started(:req_llm)
    end

    handle_eval_result(ExtractorEval.evaluate(opts))
  end

  defp handle_eval_result({:ok, report}) do
    IO.puts(ExtractorEval.format_report(report))
  end

  defp handle_eval_result({:error, {:post_eval_write_failed, path, reason, report}}) do
    IO.puts(ExtractorEval.format_report(report))
    Mix.raise("failed to write #{path} (#{inspect(reason)}); report printed above")
  end

  defp handle_eval_result({:error, reason}) do
    Mix.raise(format_error(reason))
  end

  defp format_error({:file_already_exists, path}),
    do: "refusing to overwrite existing file #{path} (pass --overwrite to replace)"

  defp format_error({:path_is_directory, path}),
    do: "output path is a directory: #{path}"

  defp format_error({:unwritable_path, path, reason}),
    do: "output path is not writable: #{path} (#{inspect(reason)})"

  defp format_error({:invalid_output_path, path}),
    do: "invalid output path: #{inspect(path)}"

  defp format_error({:missing_api_key, backend}),
    do: "extractor replay for backend #{backend} is missing its API key environment variable"

  defp format_error({:invalid_backend, value}),
    do: "invalid --backend #{inspect(value)} (expected flm, ollama, nousresearch, or mistral)"

  defp format_error({:invalid_prompt_template, :missing_ocr_markdown_placeholder}),
    do: "prompt template must include the {{ocr_markdown}} placeholder"

  defp format_error({:invalid_prompt_template, {:missing_prompt_variables, missing}}),
    do: "prompt template references unsupported variables: #{Enum.join(missing, ", ")}"

  defp format_error({:empty_prompt_file, path}),
    do: "prompt file is empty: #{path}"

  defp format_error({:prompt_file_read_failed, path, reason}),
    do: "could not read prompt file #{path}: #{inspect(reason)}"

  defp format_error(:inconsistent_ground_truth),
    do: "compared entries disagree on split or ground_truth for shared document_ids"

  defp format_error(:duplicate_compare_labels),
    do: "--compare entries must have unique labels"

  defp format_error({:no_common_samples, counts}),
    do: "no shared evaluated document_ids across compared entries: #{inspect(counts)}"

  defp format_error(reason),
    do: "extractor evaluation failed: #{inspect(reason)}"
end
