defmodule Mix.Tasks.ZaimuTomo.Dataset.SweepDecision do
  @moduledoc """
  Unified decision-model benchmark and comparison task across TypeSafe Jev,
  Cloudflare Clef-2, Google Gemini Decision, OpenRouter, and OpenAI Decisions.

  Supports three workflows:

    * **Compare saved replays (`--compare`)** with leak-free `train+validation`
      F2 calibration evaluated on held-out `test` (or pinned `@threshold`):

          mix zaimu_tomo.dataset.sweep_decision \\
            --compare Jev=tmp/jev.jsonl \\
            --compare Clef2=tmp/clef2.jsonl \\
            --compare GeminiPDF=tmp/gemini_pdf.jsonl \\
            --output-json tmp/decision_compare.json

    * **Execute and compare specs (`--specs`)** in one command:

          mix zaimu_tomo.dataset.sweep_decision \\
            --input tmp/eval/rep.jsonl \\
            --specs typesafe:jev-latest,cloudflare:clef-2,google:gemini-decision-2@pdf \\
            --documents-dir tmp/docs \\
            --save-dir tmp/replays

    * **Single-model sweep / PDF replay** (delegates to `JevThresholdSweep`):

          mix zaimu_tomo.dataset.sweep_decision \\
            --input tmp/eval/rep.jsonl --replay --provider google \\
            --model gemini-decision-2 --input-mode pdf --documents-dir tmp/docs
  """
  @shortdoc "Compares and benchmarks decision models (Jev, Clef-2, Gemini Decision, OpenAI)"

  use Mix.Task

  alias ZaimuTomo.Datasets.DecisionBenchmark
  alias ZaimuTomo.Datasets.JevThresholdSweep
  alias ZaimuTomo.Release

  @usage """
  usage:
    mix zaimu_tomo.dataset.sweep_decision --compare LABEL[@THRESH]=PATH ... [--output-json PATH]
    mix zaimu_tomo.dataset.sweep_decision (--input PATH | --from-s3 --version VER | --s3-key KEY) \
  --specs SPEC[,SPEC...] [--save-dir DIR] [--documents-dir PATH | --documents-from-s3] ...
    mix zaimu_tomo.dataset.sweep_decision (--input PATH | --from-s3 --version VER | --s3-key KEY) \
  [--replay --provider PROVIDER --model MODEL --input-mode MODE ...]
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
    output_json: :string
  ]

  @impl Mix.Task
  def run(args) do
    case OptionParser.parse(args, strict: @switches) do
      {opts, [], []} ->
        opts
        |> normalize_cli_opts()
        |> dispatch()

      _other ->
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
    compares = Keyword.get_values(opts, :compare)
    specs = opts |> Keyword.get_values(:specs) |> split_spec_values()

    cond do
      compares != [] and specs != [] ->
        Mix.raise("--compare and --specs cannot be combined in one invocation")

      compares != [] ->
        run_compare(compares, opts)

      specs != [] ->
        run_specs(specs, opts)

      true ->
        dispatch_single(opts)
    end
  end

  defp split_spec_values(raw_values) do
    Enum.flat_map(raw_values, fn val ->
      val |> String.split(",", trim: true) |> Enum.map(&String.trim/1) |> Enum.reject(&(&1 == ""))
    end)
  end

  defp run_compare(compares, opts) do
    case DecisionBenchmark.compare(compares, opts) do
      {:ok, report} -> IO.puts(DecisionBenchmark.format_report(report))
      {:error, reason} -> Mix.raise("decision comparison failed: #{inspect(reason)}")
    end
  end

  defp run_specs(specs, opts) do
    if needs_app_storage?(opts) do
      Release.compare_decision_models!(specs, Keyword.put(opts, :mode, :specs))
    else
      prepare_spec_runtimes()

      case DecisionBenchmark.run_specs(specs, opts) do
        {:ok, report} -> IO.puts(DecisionBenchmark.format_report(report))
        {:error, reason} -> Mix.raise("decision benchmark failed: #{inspect(reason)}")
      end
    end
  end

  defp dispatch_single(opts) do
    cond do
      needs_app_storage?(opts) ->
        Release.sweep_jev_thresholds!(opts)

      is_binary(Keyword.get(opts, :input)) ->
        run_single_local(opts)

      true ->
        Mix.raise(@usage)
    end
  end

  defp run_single_local(opts) do
    if Keyword.get(opts, :replay, false) do
      prepare_single_runtime(Keyword.get(opts, :provider))
    end

    case JevThresholdSweep.sweep(opts) do
      {:ok, report} -> IO.puts(JevThresholdSweep.format_report(report))
      {:error, reason} -> Mix.raise("decision sweep failed: #{inspect(reason)}")
    end
  end

  defp needs_app_storage?(opts) do
    Keyword.get(opts, :from_s3, false) or is_binary(Keyword.get(opts, :s3_key)) or
      Keyword.get(opts, :documents_from_s3, false)
  end

  defp prepare_spec_runtimes do
    Mix.Task.run("app.config")
    {:ok, _started} = Application.ensure_all_started(:req)
    {:ok, _started} = Application.ensure_all_started(:req_llm)
  end

  defp prepare_single_runtime(provider) do
    Mix.Task.run("app.config")

    case provider do
      p when is_binary(p) ->
        if String.downcase(String.trim(p)) == "cloudflare" do
          {:ok, _started} = Application.ensure_all_started(:req)
        else
          {:ok, _started} = Application.ensure_all_started(:req_llm)
        end

      _other ->
        {:ok, _started} = Application.ensure_all_started(:req_llm)
    end
  end
end
