defmodule ZaimuTomo.PrGate.OutcomeReport do
  @moduledoc """
  Collects merged/closed pull request lifecycle data from GitHub and local git
  history, joins it against PR Gate sticky comments, and aggregates funnel
  metrics and pre-merge human outcomes for safe threshold calibration.
  """

  alias ZaimuTomo.PrGate.Telemetry

  @comment_marker "<!-- zaimu-tomo-pr-gate -->"
  @auto_clear_tiers MapSet.new(~w(tier0_fast_path jev_cleared tier2_rubric_cleared))
  @operational_tiers MapSet.new(
                       ~w(ci_failed draft_pr gray_zone_fail_closed tier2_rubric_unavailable)
                     )
  @bot_logins MapSet.new([
                "github-actions",
                "github-actions[bot]",
                "dependabot",
                "dependabot[bot]",
                "app/github-actions",
                "app/dependabot"
              ])
  @repo_regex ~r/\A[A-Za-z0-9._-]+\/[A-Za-z0-9._-]+\z/
  @git_cmd_prefix ["--no-pager", "-c", "core.hooksPath=/dev/null"]

  @graphql_query """
  query($owner: String!, $name: String!, $first: Int!, $after: String) {
    repository(owner: $owner, name: $name) {
      pullRequests(
        first: $first
        after: $after
        states: [MERGED, CLOSED]
        orderBy: {field: UPDATED_AT, direction: DESC}
      ) {
        pageInfo { hasNextPage endCursor }
        nodes {
          number
          title
          state
          merged
          mergedAt
          createdAt
          closedAt
          author { login __typename }
          additions
          deletions
          changedFiles
          headRefOid
          mergeCommit { oid }
          labels(first: 20) { nodes { name } }
          comments(first: 100) {
            nodes {
              author { login __typename }
              body
              createdAt
              updatedAt
            }
          }
          reviews(first: 30) {
            nodes {
              author { login __typename }
              state
              submittedAt
              commit { oid }
            }
          }
          reviewThreads(first: 30) {
            nodes {
              comments(first: 20) {
                nodes {
                  author { login __typename }
                  createdAt
                }
              }
            }
          }
          commits(last: 30) {
            nodes {
              commit {
                oid
                committedDate
                messageHeadline
                author {
                  name
                  email
                  user { login }
                }
              }
            }
          }
          timelineItems(itemTypes: [READY_FOR_REVIEW_EVENT], first: 10) {
            nodes {
              ... on ReadyForReviewEvent { createdAt }
            }
          }
        }
      }
    }
  }
  """

  @type reverts :: %{pr_numbers: MapSet.t(integer()), commit_shas: MapSet.t(String.t())}

  @doc "Infers `owner/name` from the `origin` git remote."
  @spec infer_repo(Path.t()) :: {:ok, String.t()} | {:error, term()}
  def infer_repo(repo_root \\ ".") do
    case System.cmd("git", @git_cmd_prefix ++ ["remote", "get-url", "origin"],
           cd: repo_root,
           stderr_to_stdout: true
         ) do
      {out, 0} ->
        url = String.trim(out)

        case Regex.run(~r/github\.com[:\/]([A-Za-z0-9._-]+\/[A-Za-z0-9._-]+?)(?:\.git)?\z/, url) do
          [_, repo] -> {:ok, repo}
          _ -> {:error, {:unrecognized_origin_url, url}}
        end

      {out, code} ->
        {:error, {:git_failed, code, String.trim(out)}}
    end
  end

  @doc "Fetches closed and merged pull requests from GitHub via `gh api graphql`."
  @spec fetch_github_prs(String.t(), keyword()) :: {:ok, [map()]} | {:error, term()}
  def fetch_github_prs(repo, opts \\ []) when is_binary(repo) do
    limit = Keyword.get(opts, :limit, 50)

    with true <- Regex.match?(@repo_regex, repo),
         [owner, name] <- String.split(repo, "/", parts: 2) do
      paginate_prs(owner, name, limit, nil, [])
    else
      _ -> {:error, {:invalid_repo, repo}}
    end
  end

  @doc "Returns an empty revert-evidence map."
  @spec empty_reverts() :: reverts()
  def empty_reverts, do: %{pr_numbers: MapSet.new(), commit_shas: MapSet.new()}

  @doc "Scans git history for revert commits and extracts reverted PR numbers and SHAs."
  @spec detect_reverts(Path.t(), String.t() | nil) :: reverts()
  def detect_reverts(repo_root \\ ".", ref \\ nil) do
    target_ref = ref || default_git_ref(repo_root)

    case System.cmd(
           "git",
           @git_cmd_prefix ++
             ["log", "--grep=Revert", "--format=%H%x1f%s%x1f%b%x1e", target_ref],
           cd: repo_root,
           stderr_to_stdout: true
         ) do
      {out, 0} -> parse_revert_log(out)
      _ -> empty_reverts()
    end
  end

  @doc """
  Scans local git history for reverts only when `target_repo` is nil/empty or
  matches the local checkout's `origin` remote.
  """
  @spec detect_reverts_for_repo(Path.t(), String.t() | nil) :: reverts()
  def detect_reverts_for_repo(repo_root, nil), do: detect_reverts(repo_root)
  def detect_reverts_for_repo(repo_root, ""), do: detect_reverts(repo_root)

  def detect_reverts_for_repo(repo_root, target_repo) when is_binary(target_repo) do
    case infer_repo(repo_root) do
      {:ok, local_repo} ->
        if String.downcase(local_repo) == String.downcase(target_repo),
          do: detect_reverts(repo_root),
          else: empty_reverts()

      _ ->
        empty_reverts()
    end
  end

  @doc "Parses `git log --format=%H%x1f%s%x1f%b%x1e` output into reverted PR numbers and SHAs."
  @spec parse_revert_log(String.t()) :: reverts()
  def parse_revert_log(raw) when is_binary(raw) do
    raw
    |> String.split("\x1e", trim: true)
    |> Enum.reduce(empty_reverts(), fn record, acc ->
      case String.split(record, "\x1f", parts: 3) do
        [_sha, subject, body] -> record_revert(String.trim(subject), body, acc)
        _ -> acc
      end
    end)
  end

  @doc "Classifies a single GitHub PR map against revert evidence and PR Gate metadata."
  @spec classify_pr(map(), reverts()) :: map()
  def classify_pr(pr, reverts \\ empty_reverts()) when is_map(pr) do
    number = pr["number"]
    author = pr["author"]
    merged? = pr["merged"] == true or pr["state"] == "MERGED"
    gate_comment = find_gate_comment(get_nodes(pr, "comments"))

    case parse_gate_comment(gate_comment) do
      nil ->
        %{
          number: number,
          title: pr["title"] || "",
          author: author_login(author),
          closed_or_merged_at: pr["mergedAt"] || pr["closedAt"],
          evaluated?: false,
          schema_version: nil,
          gate_mode: nil,
          decision: nil,
          tier: nil,
          gate_category: :not_evaluated,
          reasons: [],
          canonical_rules: [],
          outcome: :not_evaluated,
          reverted?: reverted_pr?(number, get_in(pr, ["mergeCommit", "oid"]), reverts),
          changes_requested?: false,
          human_review_comments: 0,
          post_gate_commits: 0,
          evaluated_sha_stale?: false,
          head_sha: pr["headRefOid"],
          evaluated_head_sha: nil,
          jev: nil,
          rubric: nil
        }

      meta ->
        classify_evaluated_pr(pr, gate_comment, meta, merged?, reverts)
    end
  end

  @doc "Aggregates PR Gate funnel metrics and pre-merge human outcomes."
  @spec analyze([map()], keyword()) :: map()
  def analyze(prs, opts \\ []) when is_list(prs) do
    reverts = Keyword.get(opts, :reverts, empty_reverts())
    since = Keyword.get(opts, :since)
    min_sample = Keyword.get(opts, :min_sample_size, 30)

    entries =
      prs
      |> Enum.filter(&within_since?(&1, since))
      |> Enum.map(&classify_pr(&1, reverts))
      |> Enum.sort_by(&(-(&1.number || 0)))

    evaluated = Enum.filter(entries, & &1.evaluated?)
    fresh = Enum.reject(evaluated, & &1.evaluated_sha_stale?)
    eval_count = length(evaluated)
    fresh_count = length(fresh)

    %{
      total_prs: length(entries),
      evaluated_prs: eval_count,
      calibrated_prs: fresh_count,
      unevaluated_prs: length(entries) - eval_count,
      min_sample_size: min_sample,
      ready_for_tuning?: fresh_count >= min_sample,
      stale_sha_count: eval_count - fresh_count,
      schema_counts: %{
        v0: Enum.count(evaluated, &(&1.schema_version == 0)),
        v1: Enum.count(evaluated, &(&1.schema_version == 1))
      },
      by_category: aggregate_categories(fresh),
      by_tier: aggregate_tiers(fresh),
      by_rule: aggregate_hitl_rules(fresh),
      operational_issues: aggregate_operational_issues(fresh),
      entries: entries
    }
  end

  @doc "Renders a concise Markdown summary of an outcome report."
  @spec render_markdown(map()) :: String.t()
  def render_markdown(report) when is_map(report) do
    calibrated = Map.get(report, :calibrated_prs, report.evaluated_prs)

    status =
      if report.ready_for_tuning? do
        "**Ready for calibration:** #{calibrated}/#{report.min_sample_size} evaluated PRs collected."
      else
        "**Collect more data before relaxing rules:** " <>
          "#{calibrated}/#{report.min_sample_size} evaluated closed PRs."
      end

    stale_note =
      if report.stale_sha_count > 0,
        do: " (#{report.stale_sha_count} stale excluded from aggregates)",
        else: ""

    sections = [
      "## PR Gate Outcome Funnel Report",
      "",
      status,
      "",
      "- **Closed/merged PRs:** #{report.total_prs} " <>
        "(#{report.evaluated_prs} evaluated, #{report.unevaluated_prs} without PR Gate comment)",
      "- **Telemetry schema:** v1=#{report.schema_counts.v1}, v0=#{report.schema_counts.v0} · " <>
        "**Stale evaluated SHA:** #{report.stale_sha_count}#{stale_note}",
      "",
      "### Funnel Summary",
      "| Category | Total | Merged clean | Merged w/ changes | Closed unmerged | Reverted | Clean % |",
      "|---|---:|---:|---:|---:|---:|---:|"
    ]

    cat_rows =
      Enum.map(report.by_category, fn row ->
        "| `#{row.category}` | #{row.total} | #{row.merged_clean} | #{row.merged_with_changes} | " <>
          "#{row.closed_unmerged} | #{row.reverted_post_merge} | #{fmt_pct(row.clean_merge_pct)} |"
      end)

    tier_section = [
      "",
      "### Breakdown by Tier",
      "| Tier | Total | Merged clean | Merged w/ changes | Closed unmerged | Reverted | Clean % |",
      "|---|---:|---:|---:|---:|---:|---:|"
    ]

    tier_rows =
      Enum.map(report.by_tier, fn row ->
        "| `#{row.tier}` | #{row.total} | #{row.merged_clean} | #{row.merged_with_changes} | " <>
          "#{row.closed_unmerged} | #{row.reverted_post_merge} | #{fmt_pct(row.clean_merge_pct)} |"
      end)

    rule_section = render_rule_section(report.by_rule)
    ops_section = render_operational_section(report.operational_issues)
    pr_section = render_pr_section(report.entries)

    (sections ++
       cat_rows ++ tier_section ++ tier_rows ++ rule_section ++ ops_section ++ pr_section)
    |> Enum.join("\n")
    |> Kernel.<>("\n")
  end

  defp paginate_prs(_owner, _name, remaining, _cursor, acc) when remaining <= 0,
    do: {:ok, Enum.reverse(acc)}

  defp paginate_prs(owner, name, remaining, cursor, acc) do
    page_size = min(remaining, 50)

    base_args = [
      "api",
      "graphql",
      "-f",
      "query=#{@graphql_query}",
      "-f",
      "owner=#{owner}",
      "-f",
      "name=#{name}",
      "-F",
      "first=#{page_size}"
    ]

    args = if cursor, do: base_args ++ ["-f", "after=#{cursor}"], else: base_args

    case System.cmd("gh", args, stderr_to_stdout: true) do
      {out, 0} ->
        handle_graphql_page(out, owner, name, remaining, acc)

      {out, code} ->
        {:error, {:gh_failed, code, String.trim(out)}}
    end
  end

  defp handle_graphql_page(out, owner, name, remaining, acc) do
    case Jason.decode(out) do
      {:ok, %{"data" => %{"repository" => %{"pullRequests" => pr_conn}}}} ->
        nodes = pr_conn["nodes"] || []
        page_info = pr_conn["pageInfo"] || %{}
        next_acc = Enum.reverse(nodes) ++ acc
        next_rem = remaining - length(nodes)

        if page_info["hasNextPage"] == true and is_binary(page_info["endCursor"]) and next_rem > 0 do
          paginate_prs(owner, name, next_rem, page_info["endCursor"], next_acc)
        else
          {:ok, Enum.reverse(next_acc)}
        end

      {:ok, decoded} ->
        {:error, {:unexpected_graphql_response, decoded}}

      {:error, reason} ->
        {:error, {:invalid_graphql_json, reason}}
    end
  end

  defp default_git_ref(repo_root) do
    case System.cmd("git", @git_cmd_prefix ++ ["rev-parse", "--verify", "origin/main"],
           cd: repo_root,
           stderr_to_stdout: true
         ) do
      {_, 0} -> "origin/main"
      _ -> "HEAD"
    end
  end

  defp record_revert("Revert " <> _ = subject, body, acc) do
    pr_numbers =
      subject
      |> extract_reverted_pr_numbers()
      |> Enum.reduce(acc.pr_numbers, &MapSet.put(&2, &1))

    commit_shas =
      Regex.scan(~r/This reverts commit ([0-9a-f]{7,40})/i, body)
      |> Enum.reduce(acc.commit_shas, fn [_, sha], set ->
        MapSet.put(set, String.downcase(sha))
      end)

    %{pr_numbers: pr_numbers, commit_shas: commit_shas}
  end

  defp record_revert(_, _, acc), do: acc

  defp extract_reverted_pr_numbers(subject) do
    case Regex.run(~r/\ARevert\s+"(.*)"(?:\s+\(#\d+\))?\z/, subject) do
      [_, quoted_title] ->
        case Regex.scan(~r/\(#(\d+)\)/, quoted_title) |> List.last() do
          [_, num] -> [String.to_integer(num)]
          nil -> []
        end

      nil ->
        case Regex.run(~r/\(#(\d+)\)/, subject) do
          [_, num] -> [String.to_integer(num)]
          nil -> []
        end
    end
  end

  defp classify_evaluated_pr(pr, gate_comment, meta, merged?, reverts) do
    number = pr["number"]
    author = pr["author"]
    closed_at = pr["mergedAt"] || pr["closedAt"]
    closed_dt = parse_dt(closed_at)
    anchor_at = gate_anchor_at(gate_comment, get_nodes(pr, "timelineItems"), closed_at)
    signals = compute_signals(pr, author, anchor_at, closed_dt, reverts)
    reasons = meta["reasons"] || []
    head_sha = pr["headRefOid"]
    eval_sha = meta["head_sha"]

    %{
      number: number,
      title: pr["title"] || "",
      author: author_login(author),
      closed_or_merged_at: closed_at,
      evaluated?: true,
      schema_version: meta["schema_version"],
      gate_mode: meta["gate_mode"],
      decision: meta["decision"],
      tier: meta["tier"],
      gate_category: gate_category(meta["tier"]),
      reasons: reasons,
      canonical_rules: reasons |> Enum.flat_map(&Telemetry.normalize_reason/1) |> Enum.uniq(),
      outcome: classify_outcome(signals, merged?),
      reverted?: signals.reverted?,
      changes_requested?: signals.changes_requested?,
      human_review_comments: signals.human_comments,
      post_gate_commits: signals.post_commits,
      evaluated_sha_stale?: stale_head_sha?(eval_sha, head_sha),
      head_sha: head_sha,
      evaluated_head_sha: eval_sha,
      jev: meta["jev"],
      rubric: meta["rubric"]
    }
  end

  defp compute_signals(pr, author, anchor_at, closed_dt, reverts) do
    reviews = get_nodes(pr, "reviews")
    comments = get_nodes(pr, "comments")
    commits = get_nodes(pr, "commits")

    %{
      reverted?: reverted_pr?(pr["number"], get_in(pr, ["mergeCommit", "oid"]), reverts),
      changes_requested?: Enum.any?(reviews, &human_changes_requested?(&1, anchor_at, closed_dt)),
      human_comments:
        count_human_thread_comments(pr, anchor_at, closed_dt) +
          count_human_issue_comments(comments, anchor_at, closed_dt),
      post_commits: count_post_gate_commits(commits, bot_author?(author), anchor_at, closed_dt)
    }
  end

  defp human_changes_requested?(review, anchor_at, closed_dt) do
    not bot_author?(review["author"]) and review["state"] == "CHANGES_REQUESTED" and
      review_timestamp_in_window?(review["submittedAt"], anchor_at, closed_dt)
  end

  defp review_timestamp_in_window?(nil, _anchor_at, _closed_dt), do: true

  defp review_timestamp_in_window?(ts, anchor_at, closed_dt),
    do: in_review_window?(ts, anchor_at, closed_dt)

  defp count_human_thread_comments(pr, anchor_at, closed_dt) do
    pr
    |> get_nodes("reviewThreads")
    |> Enum.flat_map(&get_nodes(&1, "comments"))
    |> Enum.count(fn c ->
      not bot_author?(c["author"]) and in_review_window?(c["createdAt"], anchor_at, closed_dt)
    end)
  end

  defp count_human_issue_comments(comments, anchor_at, closed_dt) do
    Enum.count(comments, fn c ->
      not bot_author?(c["author"]) and in_review_window?(c["createdAt"], anchor_at, closed_dt)
    end)
  end

  defp count_post_gate_commits(commits, bot_pr?, anchor_at, closed_dt) do
    Enum.count(commits, fn node ->
      commit = node["commit"] || %{}

      in_review_window?(commit["committedDate"], anchor_at, closed_dt) and
        not (bot_pr? and bot_commit?(commit))
    end)
  end

  defp classify_outcome(%{reverted?: true}, _merged?), do: :reverted_post_merge
  defp classify_outcome(_signals, false), do: :closed_unmerged

  defp classify_outcome(
         %{changes_requested?: req?, human_comments: comments, post_commits: commits},
         true
       )
       when req? or comments > 0 or commits > 0,
       do: :merged_with_changes

  defp classify_outcome(_signals, true), do: :merged_clean

  defp stale_head_sha?(eval_sha, head_sha) when is_binary(eval_sha) and is_binary(head_sha),
    do: String.downcase(eval_sha) != String.downcase(head_sha)

  defp stale_head_sha?(_, _), do: false

  defp find_gate_comment(comments) do
    Enum.find(comments, fn c ->
      bot_author?(c["author"]) and is_binary(c["body"]) and
        String.starts_with?(c["body"], @comment_marker)
    end)
  end

  defp parse_gate_comment(nil), do: nil

  defp parse_gate_comment(%{"body" => body}) do
    case Telemetry.parse_comment(body) do
      {:ok, meta} -> meta
      :error -> nil
    end
  end

  defp gate_category(tier) do
    cond do
      MapSet.member?(@auto_clear_tiers, tier) -> :auto_clear
      MapSet.member?(@operational_tiers, tier) -> :operational_or_unready
      true -> :policy_hitl
    end
  end

  defp gate_anchor_at(comment, timeline_nodes, closed_at) do
    comment_dt = parse_dt(comment["createdAt"])
    closed_dt = parse_dt(closed_at)

    timeline_nodes
    |> Enum.map(&parse_dt(&1["createdAt"]))
    |> Enum.reject(&is_nil/1)
    |> Enum.filter(&(is_nil(closed_dt) or DateTime.compare(&1, closed_dt) != :gt))
    |> List.insert_at(0, comment_dt)
    |> Enum.reject(&is_nil/1)
    |> Enum.reduce(nil, &later_dt/2)
  end

  defp later_dt(dt, nil), do: dt
  defp later_dt(a, b), do: if(DateTime.compare(a, b) == :gt, do: a, else: b)

  defp in_review_window?(timestamp, anchor_dt, closed_dt) do
    case {parse_dt(timestamp), anchor_dt} do
      {%DateTime{} = ts, %DateTime{} = anchor} ->
        DateTime.compare(ts, anchor) == :gt and
          (is_nil(closed_dt) or DateTime.compare(ts, closed_dt) != :gt)

      _ ->
        false
    end
  end

  defp parse_dt(value) when is_binary(value) do
    case DateTime.from_iso8601(value) do
      {:ok, dt, _offset} -> dt
      _ -> nil
    end
  end

  defp parse_dt(_), do: nil

  defp reverted_pr?(number, merge_sha, reverts) do
    MapSet.member?(reverts.pr_numbers, number) or sha_reverted?(merge_sha, reverts.commit_shas)
  end

  defp sha_reverted?(sha, rev_shas) when is_binary(sha) and sha != "" do
    down = String.downcase(sha)
    Enum.any?(rev_shas, &String.starts_with?(down, &1))
  end

  defp sha_reverted?(_, _), do: false

  defp bot_author?(%{"__typename" => "Bot"}), do: true

  defp bot_author?(%{"login" => login}) when is_binary(login),
    do: MapSet.member?(@bot_logins, login)

  defp bot_author?(_), do: false

  defp bot_commit?(commit) do
    author = commit["author"] || %{}
    user_login = get_in(author, ["user", "login"])

    cond do
      is_binary(user_login) and MapSet.member?(@bot_logins, user_login) ->
        true

      is_nil(user_login) ->
        identity = "#{author["name"]} #{author["email"]}" |> String.downcase()
        String.contains?(identity, ["[bot]", "dependabot", "github-actions"])

      true ->
        false
    end
  end

  defp author_login(%{"login" => login}) when is_binary(login), do: login
  defp author_login(_), do: "unknown"

  defp get_nodes(map, key) do
    case get_in(map, [key, "nodes"]) do
      nodes when is_list(nodes) -> Enum.filter(nodes, &is_map/1)
      _ -> []
    end
  end

  defp within_since?(_pr, nil), do: true
  defp within_since?(_pr, ""), do: true

  defp within_since?(pr, since) when is_binary(since) do
    ts = pr["mergedAt"] || pr["closedAt"] || ""
    String.slice(ts, 0, 10) >= since
  end

  defp aggregate_categories(evaluated) do
    for cat <- [:auto_clear, :policy_hitl, :operational_or_unready] do
      entries = Enum.filter(evaluated, &(&1.gate_category == cat))
      Map.merge(%{category: cat}, outcome_counts(entries))
    end
  end

  defp aggregate_tiers(evaluated) do
    evaluated
    |> Enum.group_by(& &1.tier)
    |> Enum.map(fn {tier, entries} ->
      Map.merge(%{tier: tier}, outcome_counts(entries))
    end)
    |> Enum.sort_by(&{-&1.total, &1.tier})
  end

  defp aggregate_hitl_rules(evaluated) do
    evaluated
    |> Enum.filter(&(&1.gate_category == :policy_hitl))
    |> Enum.flat_map(fn entry ->
      Enum.map(entry.canonical_rules, &{&1, entry})
    end)
    |> Enum.group_by(fn {rule, _} -> rule end, fn {_, entry} -> entry end)
    |> Enum.map(fn {rule, entries} ->
      Map.merge(%{rule: rule}, outcome_counts(entries))
    end)
    |> Enum.sort_by(&{-&1.merged_clean, -&1.total, &1.rule})
  end

  defp aggregate_operational_issues(evaluated) do
    evaluated
    |> Enum.filter(&(&1.gate_category == :operational_or_unready))
    |> Enum.flat_map(fn entry ->
      rules = if entry.reasons == [], do: [entry.tier], else: entry.reasons
      Enum.map(Enum.uniq(rules), &{&1, entry.number})
    end)
    |> Enum.group_by(fn {reason, _} -> reason end, fn {_, number} -> number end)
    |> Enum.map(fn {reason, nums} ->
      sorted = nums |> Enum.uniq() |> Enum.sort(:desc)
      %{reason: reason, count: length(sorted), pr_numbers: sorted}
    end)
    |> Enum.sort_by(&{-&1.count, &1.reason})
  end

  defp outcome_counts(entries) do
    clean = Enum.count(entries, &(&1.outcome == :merged_clean))
    changed = Enum.count(entries, &(&1.outcome == :merged_with_changes))
    closed = Enum.count(entries, &(&1.outcome == :closed_unmerged))
    reverted = Enum.count(entries, &(&1.outcome == :reverted_post_merge))
    merged_total = clean + changed + reverted

    %{
      total: length(entries),
      merged_clean: clean,
      merged_with_changes: changed,
      closed_unmerged: closed,
      reverted_post_merge: reverted,
      clean_merge_pct:
        if(merged_total > 0, do: Float.round(clean / merged_total * 100.0, 1), else: nil)
    }
  end

  defp render_rule_section([]) do
    ["", "### Top HITL Trigger Rules", "", "_No policy HITL evaluations in window._"]
  end

  defp render_rule_section(rules) do
    header = [
      "",
      "### Top HITL Trigger Rules",
      "| Rule | PRs | Merged clean | Merged w/ changes | Closed unmerged | Reverted | Clean % |",
      "|---|---:|---:|---:|---:|---:|---:|"
    ]

    rows =
      Enum.map(rules, fn row ->
        "| `#{row.rule}` | #{row.total} | #{row.merged_clean} | #{row.merged_with_changes} | " <>
          "#{row.closed_unmerged} | #{row.reverted_post_merge} | #{fmt_pct(row.clean_merge_pct)} |"
      end)

    header ++ rows
  end

  defp render_operational_section([]), do: []

  defp render_operational_section(issues) do
    header = [
      "",
      "### Operational / Fail-Closed Gaps",
      "| Reason | Count | PRs |",
      "|---|---:|---|"
    ]

    rows =
      Enum.map(issues, fn item ->
        prs = Enum.map_join(item.pr_numbers, ", ", &"##{&1}")
        "| `#{item.reason}` | #{item.count} | #{prs} |"
      end)

    header ++ rows
  end

  defp render_pr_section(entries) do
    header = [
      "",
      "### Pull Requests",
      "| PR | Tier | Mode | Outcome | Signals | Reasons |",
      "|---:|---|---|---|---|---|"
    ]

    rows =
      Enum.map(entries, fn entry ->
        tier = if entry.tier, do: "`#{entry.tier}`", else: "_none_"
        mode = entry.gate_mode || "—"

        reasons =
          if entry.reasons == [], do: "—", else: Enum.map_join(entry.reasons, ", ", &"`#{&1}`")

        signals = format_signals(entry)
        "| ##{entry.number} | #{tier} | #{mode} | `#{entry.outcome}` | #{signals} | #{reasons} |"
      end)

    header ++ rows
  end

  defp format_signals(entry) do
    parts =
      []
      |> maybe_signal(entry.reverted?, "reverted")
      |> maybe_signal(entry.changes_requested?, "changes_requested")
      |> maybe_signal(entry.human_review_comments > 0, "comments=#{entry.human_review_comments}")
      |> maybe_signal(entry.post_gate_commits > 0, "post_commits=#{entry.post_gate_commits}")
      |> maybe_signal(entry.evaluated_sha_stale?, "stale_sha")

    if parts == [], do: "—", else: Enum.join(parts, ", ")
  end

  defp maybe_signal(acc, true, label), do: acc ++ [label]
  defp maybe_signal(acc, false, _label), do: acc

  defp fmt_pct(nil), do: "—"
  defp fmt_pct(val), do: :erlang.float_to_binary(val, decimals: 1) <> "%"
end
