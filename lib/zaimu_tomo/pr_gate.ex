defmodule ZaimuTomo.PrGate do
  @moduledoc """
  Orchestrates deterministic blast-radius analysis, optional TypeSafe Jev
  System One evaluation, and policy decisioning for pull requests and historical
  PR corpus replay.
  """

  alias ZaimuTomo.PrGate.BlastRadius
  alias ZaimuTomo.PrGate.JevClient
  alias ZaimuTomo.PrGate.Policy

  @doc """
  Evaluates a single PR input map through:
    1. Deterministic blast-radius + risk-zone analysis
    2. Short-circuit on Hard-HITL or Tier-0 Fast-Path (unless `force_jev: true`)
    3. TypeSafe Jev System One evaluation on Gray-Zone PRs (unless `dry_run: true`)
    4. Authoritative `Policy.decide/4` verdict + rendered markdown
  """
  @spec evaluate_pr(map(), keyword()) :: map()
  def evaluate_pr(pr_input, opts \\ []) when is_map(pr_input) do
    facts = BlastRadius.analyze(pr_input, opts)
    force_jev? = Keyword.get(opts, :force_jev, false)
    dry_run? = Keyword.get(opts, :dry_run, false)
    rubric_outcome = Keyword.get(opts, :rubric_outcome)

    jev_outcome =
      cond do
        Keyword.has_key?(opts, :jev_outcome) and not is_nil(opts[:jev_outcome]) ->
          opts[:jev_outcome]

        dry_run? ->
          :not_run

        not force_jev? and (facts.hard_hitl_reasons != [] or facts.fast_path_eligible?) ->
          :not_run

        true ->
          JevClient.evaluate(pr_input, facts, opts)
      end

    verdict = Policy.decide(facts, jev_outcome, rubric_outcome, opts)
    markdown = Policy.render_markdown(verdict)

    Map.put(verdict, :markdown, markdown)
  end

  @doc "Collects a git diff (`base...head`) and evaluates it through the PR gate."
  @spec run_git(keyword()) :: {:ok, map()} | {:error, term()}
  def run_git(opts \\ []) do
    repo_root = Keyword.get(opts, :repo_root, ".")
    base = Keyword.get(opts, :base, "origin/main")
    head = Keyword.get(opts, :head, "HEAD")

    with {:ok, git_ctx} <- BlastRadius.collect_from_git(repo_root, base, head) do
      pr_input = %{
        title: Keyword.get(opts, :title, ""),
        body: Keyword.get(opts, :body, ""),
        author: Keyword.get(opts, :author, ""),
        is_fork: Keyword.get(opts, :fork, false),
        files: git_ctx.files,
        diff_body: git_ctx.diff_body,
        diff_complete?: git_ctx.diff_complete?,
        diff_truncated?: git_ctx.diff_truncated?,
        diff_omitted_files: git_ctx.diff_omitted_files,
        diff_original_chars: git_ctx.diff_original_chars,
        diff_sent_chars: git_ctx.diff_sent_chars
      }

      {:ok, evaluate_pr(pr_input, Keyword.put(opts, :repo_root, repo_root))}
    end
  end

  @doc """
  Replays a list of historical PR records against the current repository AST
  dependency graph and returns per-PR verdicts plus aggregate statistics.
  """
  @spec replay_corpus([map()], keyword()) :: map()
  def replay_corpus(corpus, opts \\ []) when is_list(corpus) do
    repo_root = Keyword.get(opts, :repo_root, ".")
    graph = Keyword.get(opts, :graph) || BlastRadius.build_dependency_graph(repo_root)
    eval_opts = Keyword.merge(opts, graph: graph, dry_run: Keyword.get(opts, :dry_run, true))
    entries = Enum.map(corpus, &build_replay_entry(&1, eval_opts))

    total = length(entries)
    tier_counts = Enum.frequencies_by(entries, &Atom.to_string(&1.tier))
    decision_counts = Enum.frequencies_by(entries, &Atom.to_string(&1.decision))
    gray_zone_count = Enum.count(entries, & &1.gray_zone?)

    %{
      total_prs: total,
      tier_counts: tier_counts,
      decision_counts: decision_counts,
      hard_hitl_count: Map.get(tier_counts, "hard_hitl", 0),
      tier0_fast_path_count: Map.get(tier_counts, "tier0_fast_path", 0),
      gray_zone_count: gray_zone_count,
      jev_calls_skipped_pct: jev_skip_percent(total, gray_zone_count),
      top_fan_in_modules: BlastRadius.top_fan_in(graph, 12),
      entries: entries
    }
  end

  defp build_replay_entry(pr, eval_opts) do
    t0 = System.monotonic_time(:millisecond)
    verdict = evaluate_pr(pr, eval_opts)
    elapsed_ms = System.monotonic_time(:millisecond) - t0

    %{
      number: field_get(pr, :number, "number", nil),
      title: field_get(pr, :title, "title", ""),
      author: field_get(pr, :author, "author", ""),
      state: field_get(pr, :state, "state", ""),
      decision: verdict.decision,
      tier: verdict.tier,
      needs_rubric: verdict.needs_rubric,
      reasons: verdict.reasons,
      zones: verdict.facts.zones,
      prod_files_changed: verdict.facts.prod_files_changed,
      prod_lines_changed: verdict.facts.prod_lines_changed,
      transitive_dependents_count: verdict.facts.transitive_dependents_count,
      diff_complete?: verdict.facts.diff_complete?,
      gray_zone?: verdict.facts.hard_hitl_reasons == [] and not verdict.facts.fast_path_eligible?,
      jev: verdict.jev,
      latency_ms: if(is_nil(verdict.jev), do: nil, else: elapsed_ms)
    }
  end

  defp jev_skip_percent(0, _gray_zone_count), do: 0.0

  defp jev_skip_percent(total, gray_zone_count),
    do: Float.round((total - gray_zone_count) / total * 100.0, 1)

  defp field_get(map, atom_key, string_key, default) do
    Map.get(map, atom_key) || Map.get(map, string_key) || default
  end
end
