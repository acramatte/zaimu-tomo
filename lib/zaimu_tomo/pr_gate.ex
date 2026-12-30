defmodule ZaimuTomo.PrGate do
  @moduledoc """
  Orchestrates deterministic blast-radius analysis, optional TypeSafe Jev
  System One evaluation, and policy decisioning for pull requests and corpus replay.
  """

  alias ZaimuTomo.PrGate.BlastRadius
  alias ZaimuTomo.PrGate.JevClient
  alias ZaimuTomo.PrGate.Policy

  @doc """
  Evaluates a single PR input map through deterministic blast-radius analysis,
  optional TypeSafe Jev evaluation, and `Policy.decide/4`.
  """
  @spec evaluate_pr(map(), keyword()) :: map()
  def evaluate_pr(pr_input, opts \\ []) when is_map(pr_input) do
    facts = BlastRadius.analyze(pr_input, opts)

    short_circuit? =
      not Keyword.get(opts, :force_jev, false) and
        (facts.hard_hitl_reasons != [] or facts.fast_path_eligible?)

    jev_outcome =
      cond do
        opts[:jev_outcome] != nil -> opts[:jev_outcome]
        Keyword.get(opts, :dry_run, false) or short_circuit? -> :not_run
        true -> JevClient.evaluate(pr_input, facts, opts)
      end

    verdict = Policy.decide(facts, jev_outcome, opts[:rubric_outcome], opts)

    Map.put(
      verdict,
      :markdown,
      Policy.render_markdown(
        verdict,
        Keyword.get(opts, :gate_mode, :shadow),
        head_sha: opts[:head_sha]
      )
    )
  end

  @doc "Collects a git diff (`base...head`) and evaluates it through the PR gate."
  @spec run_git(keyword()) :: {:ok, map()} | {:error, term()}
  def run_git(opts \\ []) do
    repo_root = Keyword.get(opts, :repo_root, ".")
    base = Keyword.get(opts, :base, "origin/main")
    head = Keyword.get(opts, :head, "HEAD")

    with {:ok, git_ctx} <- BlastRadius.collect_from_git(repo_root, base, head) do
      pr_input =
        Map.merge(git_ctx, %{
          title: Keyword.get(opts, :title, ""),
          body: Keyword.get(opts, :body, ""),
          author: Keyword.get(opts, :author, ""),
          is_fork: Keyword.get(opts, :fork, false)
        })

      head_sha = opts[:head_sha] || resolve_head_sha(repo_root, head)

      {:ok,
       evaluate_pr(
         pr_input,
         Keyword.merge(opts, repo_root: repo_root, base: base, head_sha: head_sha)
       )}
    end
  end

  defp resolve_head_sha(repo_root, head) do
    case System.cmd(
           "git",
           [
             "--no-pager",
             "-c",
             "core.hooksPath=/dev/null",
             "rev-parse",
             "--verify",
             "#{head}^{commit}"
           ],
           cd: repo_root,
           stderr_to_stdout: true
         ) do
      {out, 0} -> String.trim(out)
      _ -> nil
    end
  end

  @doc "Replays historical PR records against the current dependency graph."
  @spec replay_corpus([map()], keyword()) :: map()
  def replay_corpus(corpus, opts \\ []) when is_list(corpus) do
    graph = opts[:graph] || BlastRadius.build_dependency_graph(Keyword.get(opts, :repo_root, "."))
    eval_opts = Keyword.merge(opts, graph: graph, dry_run: Keyword.get(opts, :dry_run, true))
    entries = Enum.map(corpus, &build_replay_entry(&1, eval_opts))
    total = length(entries)
    tier_counts = Enum.frequencies_by(entries, &Atom.to_string(&1.tier))
    gray = Enum.count(entries, & &1.gray_zone?)

    %{
      total_prs: total,
      tier_counts: tier_counts,
      decision_counts: Enum.frequencies_by(entries, &Atom.to_string(&1.decision)),
      hard_hitl_count: Map.get(tier_counts, "hard_hitl", 0),
      tier0_fast_path_count: Map.get(tier_counts, "tier0_fast_path", 0),
      gray_zone_count: gray,
      jev_calls_skipped_pct:
        if(total == 0, do: 0.0, else: Float.round((total - gray) / total * 100.0, 1)),
      top_fan_in_modules: BlastRadius.top_fan_in(graph, 12),
      entries: entries
    }
  end

  defp build_replay_entry(pr, eval_opts) do
    t0 = System.monotonic_time(:millisecond)
    v = evaluate_pr(pr, eval_opts)
    ms = System.monotonic_time(:millisecond) - t0

    %{
      number: meta(pr, :number, nil),
      title: meta(pr, :title),
      author: meta(pr, :author),
      state: meta(pr, :state),
      decision: v.decision,
      tier: v.tier,
      needs_rubric: v.needs_rubric,
      reasons: v.reasons,
      zones: v.facts.zones,
      prod_files_changed: v.facts.prod_files_changed,
      prod_lines_changed: v.facts.prod_lines_changed,
      transitive_dependents_count: v.facts.transitive_dependents_count,
      diff_complete?: v.facts.diff_complete?,
      gray_zone?: v.facts.hard_hitl_reasons == [] and not v.facts.fast_path_eligible?,
      jev: v.jev,
      latency_ms: if(is_nil(v.jev), do: nil, else: ms)
    }
  end

  defp meta(pr, k, default \\ ""), do: pr[k] || pr[Atom.to_string(k)] || default
end
