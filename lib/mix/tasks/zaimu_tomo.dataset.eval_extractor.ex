defmodule Mix.Tasks.ZaimuTomo.Dataset.EvalExtractor do
  @shortdoc "Evaluates invoice extraction prompts/models offline against a dataset"

  use Mix.Task

  alias ZaimuTomo.Datasets.ExtractorEval
  alias ZaimuTomo.LLMClient

  @task_name "mix zaimu_tomo.dataset.eval_extractor"
  @aliases [h: :help]

  @backends_text Enum.join(LLMClient.backends(), ", ")
  @splits_text Enum.join(ExtractorEval.valid_splits(), ", ")
  @default_concurrency ExtractorEval.default_concurrency()
  @max_concurrency ExtractorEval.max_concurrency()
  @default_runs ExtractorEval.default_runs()
  @max_runs ExtractorEval.max_runs()
  @default_case_limit ExtractorEval.default_case_limit()

  @options [
    {:input, :string, "PATH", "Local canonical.jsonl or saved extractor_eval_v1 replay file."},
    {:splits, :string, "LIST",
     "Comma-separated split filter (#{@splits_text}, or all; default: all)."},
    {:challenge_only, :boolean, nil, "Evaluate only challenge_eval=true records."},
    {:include_ocr_unfaithful, :boolean, nil, "Include ocr_faithful=false rows."},
    {:replay, :boolean, nil,
     "Re-run extraction against frozen OCR markdown (starts :req_llm; no Postgres/Langfuse/OTel)."},
    {:runs, :integer, "N",
     "Repeated replay passes per document (1..#{@max_runs}, default: #{@default_runs})."},
    {:prompt_file, :string, "PATH",
     "Candidate prompt template file (default: built-in extract-invoice template)."},
    {:backend, :string, "BACKEND", "Backend override with --replay (#{@backends_text})."},
    {:model, :string, "MODEL", "Model ID override with --replay."},
    {:base_url, :string, "URL", "Backend endpoint base URL override."},
    {:max_tokens, :integer, "N", "Output token limit override."},
    {:receive_timeout, :integer, "MS", "Per-request receive timeout in milliseconds."},
    {:temperature, :float, "FLOAT", "Sampling temperature in 0.0..2.0 (default: 0.0)."},
    {:concurrency, :integer, "N",
     "Parallel replay workers (1..#{@max_concurrency}, default: #{@default_concurrency})."},
    {:save_replay, :string, "PATH",
     "Save per-document replay JSONL (contains ground truth/predictions; keep private)."},
    {:overwrite, :boolean, nil,
     "Allow overwriting an existing --save-replay or --dump-prompt file."},
    {:compare, :keep, "LABEL=PATH",
     "Compare saved replays or a canonical baseline on their shared cohort (repeatable)."},
    {:dump_prompt, :string, "PATH",
     "Write the built-in extract-invoice template to PATH and exit."},
    {:case_limit, :integer, "N",
     "Max mismatch/failure/delta cases printed (default: #{@default_case_limit})."},
    {:output_json, :string, "PATH", "Write the PII-free report as JSON."},
    {:help, :boolean, nil, "Show this help message and exit."}
  ]

  @switches Enum.map(@options, fn {key, type, _arg, _desc} -> {key, type} end)
  @aliases_by_key Map.new(@aliases, fn {short, key} -> {key, short} end)

  @usage_lines """
      #{@task_name} --dump-prompt PATH [--overwrite]
      #{@task_name} --compare LABEL=PATH --compare LABEL=PATH ... [OPTIONS]
      #{@task_name} --input PATH [OPTIONS]
      #{@task_name} --help
  """

  @usage """
  usage:
  #{@usage_lines}
  Run `#{@task_name} --help` for all options and examples.
  """

  @options_doc Enum.map_join(@options, "\n", fn {key, _type, arg, desc} ->
                 long = "--" <> String.replace(Atom.to_string(key), "_", "-")
                 flag = if arg, do: "#{long} #{arg}", else: long
                 short = if alias_key = @aliases_by_key[key], do: "`-#{alias_key}`, "
                 "  * #{short}`#{flag}` — #{desc}"
               end)

  @help_text String.trim_trailing("""
             Evaluates invoice extraction prompts and models offline against a frozen
             `canonical.jsonl` dataset or saved replay files.

             ## Usage

             #{@usage_lines}
             ## Options

             #{@options_doc}

             ## Examples

                 # Historical baseline (zero LLM calls)
                 #{@task_name} --input tmp/datasets/v003/canonical.jsonl

                 # Dump the built-in prompt template to edit a candidate
                 #{@task_name} --dump-prompt tmp/prompts/extract_invoice_v4.txt

                 # Offline replay with a candidate prompt or model
                 #{@task_name} --input tmp/datasets/v003/canonical.jsonl \\
                   --splits train,validation --replay \\
                   --backend nousresearch --model qwen/qwen4-35b-a3b \\
                   --prompt-file tmp/prompts/extract_invoice_v4.txt \\
                   --save-replay tmp/replays/v4_train_val.jsonl

                 # Side-by-side comparison on shared document_id cohort
                 #{@task_name} \\
                   --compare Baseline=tmp/replays/v3.jsonl \\
                   --compare Candidate=tmp/replays/v4.jsonl \\
                   --output-json tmp/eval_compare.json
             """)

  @moduledoc @help_text

  @doc false
  def option_specs, do: @options

  @doc false
  def option_aliases, do: @aliases

  @doc false
  def help_text, do: @help_text

  @impl Mix.Task
  def run(args) do
    case OptionParser.parse(args, strict: @switches, aliases: @aliases) do
      {opts, [], []} -> dispatch(opts)
      _ -> Mix.raise(@usage)
    end
  end

  defp dispatch(opts) do
    compares = Keyword.get_values(opts, :compare)

    cond do
      opts[:help] ->
        IO.puts(@help_text)

      opts[:dump_prompt] ->
        handle_result(ExtractorEval.dump_default_prompt(opts[:dump_prompt], opts))

      compares != [] and opts[:replay] == true ->
        Mix.raise("--compare cannot be combined with --replay")

      compares != [] ->
        handle_result(ExtractorEval.compare(compares, opts))

      opts[:input] ->
        evaluate(opts)

      true ->
        Mix.raise(@usage)
    end
  end

  defp evaluate(opts) do
    if opts[:replay] do
      Mix.Task.run("app.config")
      {:ok, _} = Application.ensure_all_started(:req_llm)
    end

    handle_result(ExtractorEval.evaluate(opts))
  end

  defp handle_result({:ok, path}) when is_binary(path),
    do: IO.puts("Wrote default extract-invoice prompt template to #{path}")

  defp handle_result({:ok, report}), do: IO.puts(ExtractorEval.format_report(report))

  defp handle_result({:error, {:post_eval_write_failed, path, reason, report}}) do
    handle_result({:ok, report})
    Mix.raise("failed to write #{path} (#{inspect(reason)}); report printed above")
  end

  defp handle_result({:error, reason}), do: Mix.raise(format_error(reason))

  defp format_error({:file_already_exists, path}),
    do: "refusing to overwrite existing file #{path} (pass --overwrite to replace)"

  defp format_error({:path_is_directory, path}),
    do: "output path is a directory: #{path}"

  defp format_error({:unwritable_path, path, reason}),
    do: "output path is not writable: #{path} (#{inspect(reason)})"

  defp format_error({:invalid_output_path, path}),
    do: "invalid output path: #{inspect(path)}"

  defp format_error({:aliased_output_path, flag, path}) do
    flag_name = "--" <> String.replace(Atom.to_string(flag), "_", "-")
    "refusing to write #{flag_name} to #{path} because it aliases an input or replay file"
  end

  defp format_error({:missing_api_key, backend}),
    do: "extractor replay for backend #{backend} is missing its API key environment variable"

  defp format_error({:invalid_backend, value}),
    do: "invalid --backend #{inspect(value)} (expected one of: #{@backends_text})"

  defp format_error({:invalid_splits, value}),
    do: "invalid --splits #{inspect(value)} (expected comma-separated: #{@splits_text}, or all)"

  defp format_error({:invalid_concurrency, value}),
    do: "invalid --concurrency #{inspect(value)} (expected integer in 1..#{@max_concurrency})"

  defp format_error({:invalid_runs, value}),
    do: "invalid --runs #{inspect(value)} (expected integer in 1..#{@max_runs})"

  defp format_error(:runs_requires_replay),
    do: "--runs > 1 requires --replay"

  defp format_error({:inconsistent_run_cohorts, label}),
    do: "multi-run entry #{inspect(label)} has mismatched document_ids across runs"

  defp format_error({:invalid_run_id, value}),
    do: "invalid run identifier #{inspect(value)} (expected positive integer)"

  defp format_error({:invalid_document_ids, label}),
    do: "duplicate or missing document_id in #{inspect(label)}"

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
