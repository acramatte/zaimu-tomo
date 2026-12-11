defmodule Mix.Tasks.ZaimuTomo.PrGate do
  @moduledoc """
  Runs the deterministic blast-radius + TypeSafe Jev PR gate against a git
  diff or replays a historical PR JSON corpus.

      mix zaimu_tomo.pr_gate --base origin/main --head HEAD --dry-run
      mix zaimu_tomo.pr_gate --replay /path/to/pr_corpus.json --output-json /path/to/out.json

  ## Options

    * `--repo-root` — repository root (default `.`)
    * `--base` — git base ref or SHA (default `origin/main`)
    * `--head` — git head ref or SHA (default `HEAD`)
    * `--title` — pull request title
    * `--body-file` — file containing pull request description
    * `--author` — pull request author login
    * `--fork` — mark PR as originating from a fork (always forces HITL)
    * `--dry-run` — skip live Jev HTTP calls (gray zone fails closed)
    * `--jev-json` — path to prior PR Gate JSON containing a Jev assessment to reuse
    * `--live-jev` — enable live Jev calls during `--replay`
    * `--rubric-json` — path to Tier-2 rubric JSON result
    * `--rubric-error` — reason string when Tier-2 rubric failed or was skipped (fails closed to HITL)
    * `--replay` — path to historical PR corpus JSON array
    * `--model` — TypeSafe model override (default `TYPESAFE_MODEL` or `jev-latest`)
    * `--base-url` — TypeSafe base URL override (default `TYPESAFE_URL` or `https://api.typesafe.ai`)
    * `--output-json` — write structured JSON result to path
    * `--output-md` — write rendered Markdown comment to path
    * `--github-output` — append `decision`, `tier`, and `needs_rubric` to GitHub outputs file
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
    github_output: :string
  ]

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
    replay? = is_binary(opts[:replay]) and opts[:replay] != ""
    live_jev? = Keyword.get(opts, :live_jev, false)
    dry_run? = Keyword.get(opts, :dry_run, false)
    has_jev_json? = is_binary(opts[:jev_json]) and opts[:jev_json] != ""

    needs_http? = (replay? and live_jev?) or (not replay? and not dry_run? and not has_jev_json?)

    if needs_http? do
      {:ok, _} = Application.ensure_all_started(:req_llm)
    end
  end

  defp dispatch(opts) do
    case opts[:replay] do
      path when is_binary(path) and path != "" ->
        run_replay(path, opts)

      _ ->
        run_single_pr(opts)
    end
  end

  defp run_replay(path, opts) do
    corpus = path |> File.read!() |> Jason.decode!()
    repo_root = Keyword.get(opts, :repo_root, ".")
    live_jev? = Keyword.get(opts, :live_jev, false)

    replay_opts = [
      repo_root: repo_root,
      dry_run: not live_jev?,
      api_key: System.get_env("TYPESAFE_API_KEY"),
      base_url: opts[:base_url] || System.get_env("TYPESAFE_URL") || "https://api.typesafe.ai",
      model: opts[:model] || System.get_env("TYPESAFE_MODEL") || "jev-latest"
    ]

    report = PrGate.replay_corpus(corpus, replay_opts)
    payload = serialize_replay_report(report)

    maybe_write_file(opts[:output_json], Jason.encode!(payload, pretty: true) <> "\n")

    tier_summary =
      report.tier_counts
      |> Enum.sort()
      |> Enum.map_join(", ", fn {tier, count} -> "#{tier}=#{count}" end)

    Mix.shell().info(
      "Replayed #{report.total_prs} PRs: #{tier_summary} (gray_zone=#{report.gray_zone_count}, Jev calls skipped: #{report.jev_calls_skipped_pct}%)"
    )
  end

  defp run_single_pr(opts) do
    gate_opts = [
      repo_root: Keyword.get(opts, :repo_root, "."),
      base: Keyword.get(opts, :base, "origin/main"),
      head: Keyword.get(opts, :head, "HEAD"),
      title: Keyword.get(opts, :title, ""),
      body: read_optional_file(opts[:body_file]),
      author: Keyword.get(opts, :author, ""),
      fork: Keyword.get(opts, :fork, false),
      dry_run: Keyword.get(opts, :dry_run, false),
      jev_outcome: read_optional_jev_json(opts[:jev_json]),
      rubric_outcome: resolve_rubric_outcome(opts),
      api_key: System.get_env("TYPESAFE_API_KEY"),
      base_url: opts[:base_url] || System.get_env("TYPESAFE_URL") || "https://api.typesafe.ai",
      model: opts[:model] || System.get_env("TYPESAFE_MODEL") || "jev-latest"
    ]

    case PrGate.run_git(gate_opts) do
      {:ok, verdict} ->
        json_payload = serialize_verdict(verdict)
        maybe_write_file(opts[:output_json], Jason.encode!(json_payload, pretty: true) <> "\n")
        maybe_write_file(opts[:output_md], verdict.markdown)
        maybe_write_github_output(opts[:github_output], verdict)

        unless is_binary(opts[:output_md]) and opts[:output_md] != "" do
          Mix.shell().info(verdict.markdown)
        end

      {:error, reason} ->
        Mix.raise("PR gate failed: #{inspect(reason)}")
    end
  end

  defp serialize_verdict(verdict) do
    %{
      "decision" => Atom.to_string(verdict.decision),
      "tier" => Atom.to_string(verdict.tier),
      "needs_rubric" => verdict.needs_rubric,
      "reasons" => verdict.reasons,
      "facts" => %{
        "changed_files" => verdict.facts.changed_files,
        "file_count" => verdict.facts.file_count,
        "zones" => Enum.map(verdict.facts.zones, &Atom.to_string/1),
        "hard_hitl_zones" => Enum.map(verdict.facts.hard_hitl_zones, &Atom.to_string/1),
        "hard_hitl_reasons" => verdict.facts.hard_hitl_reasons,
        "fast_path_eligible" => verdict.facts.fast_path_eligible?,
        "fast_path_reason" =>
          verdict.facts.fast_path_reason && Atom.to_string(verdict.facts.fast_path_reason),
        "prod_files_changed" => verdict.facts.prod_files_changed,
        "prod_lines_changed" => verdict.facts.prod_lines_changed,
        "test_files_changed" => verdict.facts.test_files_changed,
        "test_lines_deleted" => verdict.facts.test_lines_deleted,
        "cross_context_count" => verdict.facts.cross_context_count,
        "direct_dependents_count" => verdict.facts.direct_dependents_count,
        "transitive_dependents_count" => verdict.facts.transitive_dependents_count,
        "impacted_modules" => verdict.facts.impacted_modules,
        "diff_complete" => verdict.facts.diff_complete?,
        "diff_truncated" => verdict.facts.diff_truncated?,
        "diff_omitted_files" => verdict.facts.diff_omitted_files
      },
      "jev" => serialize_jev(verdict.jev)
    }
  end

  defp serialize_jev(nil), do: nil

  defp serialize_jev(jev) do
    %{
      "model" => jev.model,
      "usage" => jev.usage,
      "blast_radius" => jev.blast_radius,
      "hidden_risk" => jev.hidden_risk,
      "test_integrity_risk" => jev.test_integrity_risk,
      "intent_mismatch" => jev.intent_mismatch,
      "recommended_gate" => jev.recommended_gate
    }
  end

  defp serialize_replay_report(report) do
    %{
      "total_prs" => report.total_prs,
      "tier_counts" => report.tier_counts,
      "decision_counts" => report.decision_counts,
      "hard_hitl_count" => report.hard_hitl_count,
      "tier0_fast_path_count" => report.tier0_fast_path_count,
      "gray_zone_count" => report.gray_zone_count,
      "jev_calls_skipped_pct" => report.jev_calls_skipped_pct,
      "top_fan_in_modules" => report.top_fan_in_modules,
      "entries" =>
        Enum.map(report.entries, fn entry ->
          %{
            "number" => entry.number,
            "title" => entry.title,
            "author" => entry.author,
            "state" => entry.state,
            "decision" => Atom.to_string(entry.decision),
            "tier" => Atom.to_string(entry.tier),
            "needs_rubric" => entry.needs_rubric,
            "reasons" => entry.reasons,
            "zones" => Enum.map(entry.zones, &Atom.to_string/1),
            "prod_files_changed" => entry.prod_files_changed,
            "prod_lines_changed" => entry.prod_lines_changed,
            "transitive_dependents_count" => entry.transitive_dependents_count,
            "diff_complete" => entry.diff_complete?,
            "gray_zone" => entry.gray_zone?,
            "latency_ms" => entry.latency_ms,
            "jev" => serialize_jev(entry.jev)
          }
        end)
    }
  end

  defp maybe_write_github_output(path, verdict) when is_binary(path) and path != "" do
    content =
      [
        "decision=#{verdict.decision}",
        "tier=#{verdict.tier}",
        "needs_rubric=#{verdict.needs_rubric}"
      ]
      |> Enum.join("\n")
      |> Kernel.<>("\n")

    File.write!(path, content, [:append])
  end

  defp maybe_write_github_output(_, _), do: :ok

  defp read_optional_file(path) when is_binary(path) and path != "" do
    if File.exists?(path), do: File.read!(path), else: ""
  end

  defp read_optional_file(_), do: ""

  defp resolve_rubric_outcome(opts) do
    case read_optional_json(opts[:rubric_json]) do
      rubric when is_map(rubric) -> rubric
      _ -> parse_rubric_error(opts[:rubric_error])
    end
  end

  defp parse_rubric_error(reason) when is_binary(reason) do
    case String.trim(reason) do
      "" -> nil
      trimmed -> {:error, trimmed}
    end
  end

  defp parse_rubric_error(_), do: nil

  defp read_optional_json(path) when is_binary(path) and path != "" do
    if File.exists?(path), do: path |> File.read!() |> Jason.decode!(), else: nil
  end

  defp read_optional_json(_), do: nil

  defp read_optional_jev_json(path) do
    with %{"jev" => jev_map} when is_map(jev_map) <- read_optional_json(path),
         {:ok, jev} <- JevClient.deserialize_assessment(jev_map) do
      {:ok, jev}
    else
      _ -> nil
    end
  end

  defp maybe_write_file(path, content) when is_binary(path) and path != "" do
    File.write!(path, content)
  end

  defp maybe_write_file(_, _), do: :ok
end
