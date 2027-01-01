defmodule Mix.Tasks.ZaimuTomo.PrGate do
  @moduledoc """
  Runs the deterministic blast-radius + TypeSafe Jev PR gate against a git diff
  or replays a historical PR corpus (`mix zaimu_tomo.pr_gate --help` for options).
  """
  @shortdoc "Runs the deterministic + TypeSafe Jev PR gate"

  use Mix.Task

  alias ZaimuTomo.PrGate
  alias ZaimuTomo.PrGate.JevClient

  @switches [
    repo_root: :string,
    base: :string,
    head: :string,
    title: :string,
    body_file: :string,
    author: :string,
    fork: :boolean,
    dry_run: :boolean,
    jev_json: :string,
    live_jev: :boolean,
    rubric_json: :string,
    rubric_error: :string,
    replay: :string,
    model: :string,
    base_url: :string,
    output_json: :string,
    output_md: :string,
    github_output: :string,
    gate_mode: :string,
    release_please_app_slug: :string
  ]

  @fact_keys ~w(
    changed_files file_count zones hard_hitl_zones hard_hitl_reasons fast_path_eligible?
    fast_path_reason prod_files_changed prod_lines_changed test_files_changed test_lines_deleted
    cross_context_count direct_dependents_count transitive_dependents_count impacted_modules
    diff_complete? diff_truncated? diff_omitted_files
  )a

  @entry_keys ~w(
    number title author state decision tier needs_rubric reasons zones prod_files_changed
    prod_lines_changed transitive_dependents_count diff_complete? gray_zone? latency_ms jev
  )a

  @report_keys ~w(
    total_prs tier_counts decision_counts hard_hitl_count tier0_fast_path_count
    gray_zone_count jev_calls_skipped_pct top_fan_in_modules
  )a

  @jev_keys ~w(
    model usage blast_radius hidden_risk test_integrity_risk intent_mismatch recommended_gate
  )a

  @impl Mix.Task
  def run(args) do
    case OptionParser.parse(args, strict: @switches) do
      {opts, [], []} ->
        maybe_start_req(opts)
        dispatch(opts)

      {_opts, _rest, invalid} ->
        Mix.raise("Invalid arguments for zaimu_tomo.pr_gate: #{inspect(invalid)}")
    end
  end

  defp maybe_start_req(opts) do
    replay? = present?(opts[:replay])

    needs_http? =
      (replay? and opts[:live_jev] == true) or
        (not replay? and opts[:dry_run] != true and not present?(opts[:jev_json]))

    if needs_http?, do: {:ok, _} = Application.ensure_all_started(:req_llm)
  end

  defp dispatch(opts) do
    if present?(opts[:replay]), do: run_replay(opts[:replay], opts), else: run_single_pr(opts)
  end

  defp run_replay(path, opts) do
    corpus = path |> File.read!() |> Jason.decode!()

    replay_opts =
      [
        repo_root: opts[:repo_root] || ".",
        dry_run: not (opts[:live_jev] == true),
        release_please_app_slug: opts[:release_please_app_slug]
      ] ++ typesafe_opts(opts)

    report = PrGate.replay_corpus(corpus, replay_opts)

    payload =
      report
      |> serialize_keys(@report_keys)
      |> Map.put("entries", Enum.map(report.entries, &serialize_keys(&1, @entry_keys)))

    maybe_write_file(opts[:output_json], Jason.encode!(payload, pretty: true) <> "\n")

    summary =
      report.tier_counts |> Enum.sort() |> Enum.map_join(", ", fn {t, c} -> "#{t}=#{c}" end)

    Mix.shell().info(
      "Replayed #{report.total_prs} PRs: #{summary} " <>
        "(gray_zone=#{report.gray_zone_count}, skipped=#{report.jev_calls_skipped_pct}%)"
    )
  end

  defp run_single_pr(opts) do
    case PrGate.run_git(build_gate_opts(opts)) do
      {:ok, verdict} ->
        payload =
          verdict
          |> serialize_keys(~w(decision tier needs_rubric reasons jev)a)
          |> Map.put("facts", serialize_keys(verdict.facts, @fact_keys))

        maybe_write_file(opts[:output_json], Jason.encode!(payload, pretty: true) <> "\n")
        maybe_write_file(opts[:output_md], verdict.markdown)
        maybe_write_github_output(opts[:github_output], verdict)
        unless present?(opts[:output_md]), do: Mix.shell().info(verdict.markdown)

      {:error, reason} ->
        Mix.raise("PR gate failed: #{inspect(reason)}")
    end
  end

  defp build_gate_opts(opts) do
    [
      repo_root: opts[:repo_root] || ".",
      base: opts[:base] || "origin/main",
      head: opts[:head] || "HEAD",
      title: opts[:title] || "",
      body: read_body_file(opts[:body_file]),
      author: opts[:author] || "",
      fork: opts[:fork] == true,
      dry_run: opts[:dry_run] == true,
      jev_outcome: read_optional_jev_json(opts[:jev_json]),
      rubric_outcome: resolve_rubric_outcome(opts),
      gate_mode: parse_gate_mode(opts[:gate_mode]),
      release_please_app_slug: opts[:release_please_app_slug]
    ] ++ typesafe_opts(opts)
  end

  # Absent means advisory, like the workflow default; a typo must not pick a mode.
  defp parse_gate_mode(nil), do: :shadow
  defp parse_gate_mode("shadow"), do: :shadow
  defp parse_gate_mode("enforce"), do: :enforce

  defp parse_gate_mode(other),
    do: Mix.raise("Invalid --gate-mode #{inspect(other)}: expected shadow or enforce")

  defp typesafe_opts(opts) do
    [
      api_key: System.get_env("TYPESAFE_API_KEY"),
      base_url: opts[:base_url] || System.get_env("TYPESAFE_URL") || "https://api.typesafe.ai",
      model: opts[:model] || "jev-latest"
    ]
  end

  defp read_body_file(path) do
    if present?(path) and File.exists?(path), do: File.read!(path), else: ""
  end

  defp serialize_keys(map, keys) do
    Map.new(keys, fn key ->
      json_key = key |> Atom.to_string() |> String.trim_trailing("?")
      {json_key, serialize_value(key, Map.get(map, key))}
    end)
  end

  defp serialize_value(k, v) when k in [:zones, :hard_hitl_zones] and is_list(v),
    do: Enum.map(v, &Atom.to_string/1)

  defp serialize_value(_k, v) when is_boolean(v) or is_nil(v), do: v
  defp serialize_value(_k, v) when is_atom(v), do: Atom.to_string(v)
  defp serialize_value(:jev, jev) when is_map(jev), do: serialize_keys(jev, @jev_keys)
  defp serialize_value(_k, v), do: v

  defp maybe_write_github_output(path, v) do
    if present?(path) do
      File.write!(
        path,
        "decision=#{v.decision}\ntier=#{v.tier}\nneeds_rubric=#{v.needs_rubric}\n",
        [:append]
      )
    end
  end

  defp resolve_rubric_outcome(opts) do
    case read_optional_json(opts[:rubric_json]) do
      rubric when is_map(rubric) ->
        rubric

      _ ->
        if is_binary(opts[:rubric_error]) and String.trim(opts[:rubric_error]) != "",
          do: {:error, String.trim(opts[:rubric_error])}
    end
  end

  defp read_optional_json(path) do
    if present?(path) and File.exists?(path), do: path |> File.read!() |> Jason.decode!()
  end

  defp read_optional_jev_json(path) do
    with %{"jev" => jev_map} when is_map(jev_map) <- read_optional_json(path),
         {:ok, jev} <- JevClient.deserialize_assessment(jev_map) do
      {:ok, jev}
    else
      _ -> nil
    end
  end

  defp maybe_write_file(path, content), do: if(present?(path), do: File.write!(path, content))
  defp present?(v), do: is_binary(v) and v != ""
end
