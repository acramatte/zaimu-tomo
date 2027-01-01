defmodule ZaimuTomo.PrGate.OutcomeReport do
  @moduledoc """
  Collects merged/closed pull request lifecycle data from GitHub and local git
  history, joins it against PR Gate sticky comments (including edit history),
  and aggregates funnel metrics and pre-merge human outcomes for safe threshold
  calibration.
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
  @approval_only_phrases MapSet.new([
                           "lgtm",
                           "lg2m",
                           "looks good",
                           "looks good to me",
                           "approved",
                           "approve",
                           "ship it",
                           "shipit",
                           ":shipit:",
                           "sgtm",
                           "gtm",
                           "ack",
                           "+1",
                           ":+1:",
                           "👍",
                           "🚀",
                           "✅",
                           "nice"
                         ])
  @repo_regex ~r/\A[A-Za-z0-9._-]+\/[A-Za-z0-9._-]+\z/
  @revert_subject_regex ~r/\Arevert(?:\([^)]*\))?[:\s]/i
  @quoted_revert_regex ~r/\Arevert(?:\([^)]*\))?[:\s]+"(.*)"(?:\s+\(#\d+\))?\z/i
  @git_cmd_prefix ["--no-pager", "-c", "core.hooksPath=/dev/null"]
  @default_limit 50
  @default_since_limit 500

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
          updatedAt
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
              userContentEdits(first: 30) {
                nodes {
                  createdAt
                  editedAt
                  diff
                }
              }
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
                  body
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
                authoredDate
                messageHeadline
                author {
                  name
                  email
                  user { login }
                }
                committer {
                  name
                  email
                  user { login }
                }
              }
            }
          }
          timelineItems(
            itemTypes: [READY_FOR_REVIEW_EVENT, CONVERT_TO_DRAFT_EVENT, HEAD_REF_FORCE_PUSHED_EVENT]
            first: 30
          ) {
            nodes {
              __typename
              ... on ReadyForReviewEvent { createdAt }
              ... on ConvertToDraftEvent { createdAt }
              ... on HeadRefForcePushedEvent {
                createdAt
                beforeCommit { oid committedDate authoredDate }
                afterCommit { oid committedDate authoredDate }
              }
            }
          }
        }
      }
    }
  }
  """

  @default_branch_reverts_query """
  query($owner: String!, $name: String!) {
    repository(owner: $owner, name: $name) {
      defaultBranchRef {
        name
        target {
          oid
          ... on Commit {
            history(first: 100) {
              nodes { oid messageHeadline messageBody }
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
    case fetch_github_prs_with_meta(repo, opts) do
      {:ok, %{prs: prs}} -> {:ok, prs}
      {:error, reason} -> {:error, reason}
    end
  end

  @doc """
  Fetches closed and merged pull requests from GitHub along with pagination
  truncation metadata.

  When `:since` is set without an explicit `:limit`, pagination continues past
  the default 50-PR page until `updatedAt < since` (up to `500` PRs).
  """
  @spec fetch_github_prs_with_meta(String.t(), keyword()) :: {:ok, map()} | {:error, term()}
  def fetch_github_prs_with_meta(repo, opts \\ []) when is_binary(repo) do
    since = non_blank(opts[:since])
    explicit_limit = opts[:limit]

    limit =
      cond do
        is_integer(explicit_limit) and explicit_limit > 0 -> explicit_limit
        is_binary(since) -> Keyword.get(opts, :max_since_limit, @default_since_limit)
        true -> @default_limit
      end

    with true <- Regex.match?(@repo_regex, repo),
         [owner, name] <- String.split(repo, "/", parts: 2) do
      paginate_prs(owner, name, limit, since, nil, [], limit)
    else
      _ -> {:error, {:invalid_repo, repo}}
    end
  end

  @doc "Fetches revert evidence from the remote repository's default branch via `gh api graphql`."
  @spec fetch_github_reverts(String.t()) :: {:ok, reverts()} | {:error, term()}
  def fetch_github_reverts(repo) when is_binary(repo) do
    with true <- Regex.match?(@repo_regex, repo),
         [owner, name] <- String.split(repo, "/", parts: 2) do
      args = [
        "api",
        "graphql",
        "-f",
        "query=#{@default_branch_reverts_query}",
        "-f",
        "owner=#{owner}",
        "-f",
        "name=#{name}"
      ]

      case System.cmd("gh", args, stderr_to_stdout: true) do
        {out, 0} -> decode_github_reverts(out)
        {out, code} -> {:error, {:gh_failed, code, String.trim(out)}}
      end
    else
      _ -> {:error, {:invalid_repo, repo}}
    end
  end

  @doc "Builds a commit patch-id resolver backed by GitHub's commit diff API and `git patch-id --stable`."
  @spec github_patch_id_resolver(String.t()) :: (String.t() -> {:ok, String.t()} | :error)
  def github_patch_id_resolver(repo) when is_binary(repo) do
    fn sha ->
      if Regex.match?(@repo_regex, repo) and is_binary(sha) and
           Regex.match?(~r/\A[0-9a-f]{7,40}\z/i, sha) do
        fetch_commit_patch_id(repo, sha)
      else
        :error
      end
    end
  end

  @doc "Returns an empty revert-evidence map."
  @spec empty_reverts() :: reverts()
  def empty_reverts, do: %{pr_numbers: MapSet.new(), commit_shas: MapSet.new()}

  @doc "Merges two revert-evidence maps."
  @spec merge_reverts(reverts(), reverts()) :: reverts()
  def merge_reverts(a, b) do
    %{
      pr_numbers: MapSet.union(a.pr_numbers, b.pr_numbers),
      commit_shas: MapSet.union(a.commit_shas, b.commit_shas)
    }
  end

  @doc "Scans git history for revert commits and extracts reverted PR numbers and SHAs."
  @spec detect_reverts(Path.t(), String.t() | nil) :: reverts()
  def detect_reverts(repo_root \\ ".", ref \\ nil) do
    target_ref = ref || default_git_ref(repo_root)

    case System.cmd(
           "git",
           @git_cmd_prefix ++
             [
               "log",
               "--regexp-ignore-case",
               "--grep=^revert",
               "--format=%H%x1f%s%x1f%b%x1e",
               target_ref
             ],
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

  @doc "Parses GraphQL commit history nodes into reverted PR numbers and SHAs."
  @spec parse_commit_history_reverts([map()]) :: reverts()
  def parse_commit_history_reverts(nodes) when is_list(nodes) do
    Enum.reduce(nodes, empty_reverts(), fn node, acc ->
      subject = (node["messageHeadline"] || "") |> to_string() |> String.trim()
      body = (node["messageBody"] || "") |> to_string()
      record_revert(subject, body, acc)
    end)
  end

  @doc "Returns true for short, unambiguous approval/ack-only comments like `LGTM` or `+1`."
  @spec approval_only_comment?(String.t() | nil) :: boolean()
  def approval_only_comment?(body) when is_binary(body) do
    normalized =
      body
      |> String.trim()
      |> String.downcase()
      |> String.replace(~r/[!.,\s]+/u, " ")
      |> String.trim()

    MapSet.member?(@approval_only_phrases, normalized)
  end

  def approval_only_comment?(_), do: false

  @doc "Classifies a single GitHub PR map against revert evidence and PR Gate metadata."
  @spec classify_pr(map(), reverts(), keyword()) :: map()
  def classify_pr(pr, reverts \\ empty_reverts(), opts \\ []) when is_map(pr) do
    number = pr["number"]
    author = pr["author"]
    merged? = pr["merged"] == true or pr["state"] == "MERGED"
    gate_comment = find_gate_comment(get_nodes(pr, "comments"))

    case parse_gate_comment(gate_comment) do
      nil ->
        unevaluated_entry(pr, number, author, reverts)

      meta ->
        classify_evaluated_pr(pr, gate_comment, meta, merged?, reverts, opts)
    end
  end

  @doc "Aggregates PR Gate funnel metrics and pre-merge human outcomes."
  @spec analyze([map()], keyword()) :: map()
  def analyze(prs, opts \\ []) when is_list(prs) do
    reverts = Keyword.get(opts, :reverts, empty_reverts())
    since = non_blank(opts[:since])
    min_sample = Keyword.get(opts, :min_sample_size, 30)
    classify_opts = Keyword.take(opts, [:patch_id])

    entries =
      prs
      |> Enum.filter(&within_since?(&1, since))
      |> Enum.map(&classify_pr(&1, reverts, classify_opts))
      |> Enum.sort_by(&(-(&1.number || 0)))

    evaluated = Enum.filter(entries, & &1.evaluated?)
    fresh = Enum.reject(evaluated, & &1.evaluated_sha_stale?)
    fresh_policy = Enum.filter(fresh, &(&1.gate_category in [:auto_clear, :policy_hitl]))
    eval_count = length(evaluated)
    calibrated_count = length(fresh_policy)

    %{
      total_prs: length(entries),
      evaluated_prs: eval_count,
      calibrated_prs: calibrated_count,
      unevaluated_prs: length(entries) - eval_count,
      min_sample_size: min_sample,
      ready_for_tuning?: calibrated_count >= min_sample,
      stale_sha_count: eval_count - length(fresh),
      window_truncated?: Keyword.get(opts, :window_truncated?, false),
      fetch_limit: opts[:fetch_limit],
      since: since,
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
        "**Ready for calibration:** #{calibrated}/#{report.min_sample_size} fresh policy PRs collected."
      else
        "**Collect more data before relaxing rules:** " <>
          "#{calibrated}/#{report.min_sample_size} fresh policy PRs (`auto_clear` + `policy_hitl`)."
      end

    stale_note =
      if report.stale_sha_count > 0,
        do: " (#{report.stale_sha_count} stale excluded from aggregates)",
        else: ""

    truncation_banner = render_truncation_banner(report)

    sections =
      [
        "## PR Gate Outcome Funnel Report",
        "",
        status
      ] ++
        truncation_banner ++
        [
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

  defp render_truncation_banner(%{window_truncated?: true} = report) do
    limit_str = if report[:fetch_limit], do: " (#{report.fetch_limit} PRs)", else: ""

    [
      "",
      "> [!WARNING]",
      "> GitHub pagination hit the fetch limit#{limit_str} before exhausting the requested window; pass a higher `--limit` for complete totals."
    ]
  end

  defp render_truncation_banner(_), do: []

  defp unevaluated_entry(pr, number, author, reverts) do
    %{
      number: number,
      title: pr["title"] || "",
      author: author_login(author),
      closed_or_merged_at: pr["mergedAt"] || pr["closedAt"],
      evaluated?: false,
      had_policy_hitl?: false,
      schema_version: nil,
      gate_mode: nil,
      decision: nil,
      tier: nil,
      gate_category: :not_evaluated,
      reasons: [],
      canonical_rules: [],
      historical_hitl_rules: [],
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
  end

  defp paginate_prs(_owner, _name, remaining, _since, _cursor, acc, limit) when remaining <= 0 do
    {:ok, %{prs: Enum.reverse(acc), truncated?: true, limit: limit}}
  end

  defp paginate_prs(owner, name, remaining, since, cursor, acc, limit) do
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
        handle_graphql_page(out, owner, name, remaining, since, acc, limit)

      {out, code} ->
        {:error, {:gh_failed, code, String.trim(out)}}
    end
  end

  defp handle_graphql_page(out, owner, name, remaining, since, acc, limit) do
    case Jason.decode(out) do
      {:ok, %{"data" => %{"repository" => %{"pullRequests" => pr_conn}}}} ->
        advance_pagination(pr_conn, owner, name, remaining, since, acc, limit)

      {:ok, decoded} ->
        {:error, {:unexpected_graphql_response, decoded}}

      {:error, reason} ->
        {:error, {:invalid_graphql_json, reason}}
    end
  end

  defp advance_pagination(pr_conn, owner, name, remaining, since, acc, limit) do
    nodes = pr_conn["nodes"] || []
    page_info = pr_conn["pageInfo"] || %{}
    next_acc = Enum.reverse(nodes) ++ acc
    next_rem = remaining - length(nodes)
    has_next? = page_info["hasNextPage"] == true and is_binary(page_info["endCursor"])
    past_since? = reached_before_since?(nodes, since)

    cond do
      not has_next? or past_since? ->
        {:ok, %{prs: Enum.reverse(next_acc), truncated?: false, limit: limit}}

      next_rem > 0 ->
        paginate_prs(owner, name, next_rem, since, page_info["endCursor"], next_acc, limit)

      true ->
        {:ok, %{prs: Enum.reverse(next_acc), truncated?: is_binary(since), limit: limit}}
    end
  end

  defp reached_before_since?([], _since), do: true
  defp reached_before_since?(_nodes, nil), do: false

  defp reached_before_since?(nodes, since) when is_binary(since) do
    oldest = List.last(nodes)
    updated = oldest["updatedAt"] || oldest["mergedAt"] || oldest["closedAt"] || ""
    updated != "" and String.slice(updated, 0, 10) < since
  end

  defp decode_github_reverts(out) do
    case Jason.decode(out) do
      {:ok, %{"data" => %{"repository" => %{"defaultBranchRef" => %{"target" => target}}}}} ->
        nodes = get_in(target, ["history", "nodes"]) || []
        {:ok, parse_commit_history_reverts(nodes)}

      {:ok, decoded} ->
        {:error, {:unexpected_graphql_response, decoded}}

      {:error, reason} ->
        {:error, {:invalid_graphql_json, reason}}
    end
  end

  defp fetch_commit_patch_id(repo, sha) do
    case System.cmd(
           "gh",
           [
             "api",
             "-H",
             "Accept: application/vnd.github.v3.diff",
             "repos/#{repo}/commits/#{sha}"
           ],
           stderr_to_stdout: true
         ) do
      {diff, 0} when diff != "" -> compute_git_patch_id(diff)
      _ -> :error
    end
  end

  defp compute_git_patch_id(diff) do
    tmp = Path.join(System.tmp_dir!(), "pr_gate_patch_#{System.unique_integer([:positive])}.diff")

    try do
      File.write!(tmp, diff)

      case System.cmd("bash", ["-c", ~s(exec git patch-id --stable < "$1"), "_", tmp],
             stderr_to_stdout: true
           ) do
        {out, 0} ->
          case String.split(String.trim(out), ~r/\s+/, parts: 2) do
            [pid | _] when pid != "" -> {:ok, pid}
            _ -> :error
          end

        _ ->
          :error
      end
    after
      File.rm(tmp)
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

  defp record_revert(subject, body, acc) do
    if Regex.match?(@revert_subject_regex, subject) do
      pr_numbers =
        subject
        |> extract_reverted_pr_numbers(body)
        |> Enum.reduce(acc.pr_numbers, &MapSet.put(&2, &1))

      commit_shas =
        Regex.scan(~r/This reverts commit ([0-9a-f]{7,40})/i, body)
        |> Enum.reduce(acc.commit_shas, fn [_, sha], set ->
          MapSet.put(set, String.downcase(sha))
        end)

      %{pr_numbers: pr_numbers, commit_shas: commit_shas}
    else
      acc
    end
  end

  defp extract_reverted_pr_numbers(subject, body) do
    subject_nums = extract_subject_pr_numbers(subject)
    body_nums = extract_body_revert_pr_numbers(body)
    Enum.uniq(subject_nums ++ body_nums)
  end

  defp extract_subject_pr_numbers(subject) do
    case Regex.run(@quoted_revert_regex, subject) do
      [_, quoted_title] ->
        case Regex.scan(~r/\(#(\d+)\)/, quoted_title) |> List.last() do
          [_, num] -> [String.to_integer(num)]
          nil -> []
        end

      nil ->
        # Strip a trailing GitHub squash-merge suffix ` (#own)` so the revert
        # PR's own number is never recorded as a reverted PR.
        subject
        |> String.replace(~r/\s+\(#\d+\)\z/, "")
        |> then(&Regex.scan(~r/(?:^|[\s(])#(\d+)\b/, &1))
        |> Enum.map(fn [_, num] -> String.to_integer(num) end)
    end
  end

  defp extract_body_revert_pr_numbers(body) when is_binary(body) do
    Regex.scan(~r/\breverts?\s+(?:pr\s+)?(?:[a-z0-9._-]+\/[a-z0-9._-]+)?#(\d+)\b/i, body)
    |> Enum.map(fn [_, num] -> String.to_integer(num) end)
  end

  defp extract_body_revert_pr_numbers(_), do: []

  defp classify_evaluated_pr(pr, gate_comment, meta, merged?, reverts, opts) do
    number = pr["number"]
    author = pr["author"]
    closed_at = pr["mergedAt"] || pr["closedAt"]
    closed_dt = parse_dt(closed_at)
    timeline = get_nodes(pr, "timelineItems")
    revisions = parse_comment_revisions(gate_comment, meta)
    first_policy_dt = first_policy_timestamp(revisions, gate_comment)
    latest_eval_dt = latest_eval_timestamp(revisions, gate_comment)
    anchor_at = compute_anchor_at(first_policy_dt, timeline, closed_dt)

    signals =
      compute_signals(pr, author, first_policy_dt, anchor_at, closed_dt, timeline, reverts, opts)

    latest_reasons = meta["reasons"] || []
    historical_hitl = collect_historical_hitl_rules(revisions)
    latest_rules = latest_reasons |> Enum.flat_map(&Telemetry.normalize_reason/1) |> Enum.uniq()
    head_sha = pr["headRefOid"]
    eval_sha = meta["head_sha"]

    stale? =
      stale_evaluation?(
        eval_sha,
        head_sha,
        latest_eval_dt,
        get_nodes(pr, "commits"),
        timeline,
        closed_dt
      )

    %{
      number: number,
      title: pr["title"] || "",
      author: author_login(author),
      closed_or_merged_at: closed_at,
      evaluated?: true,
      had_policy_hitl?: historical_hitl != [],
      schema_version: meta["schema_version"],
      gate_mode: meta["gate_mode"],
      decision: meta["decision"],
      tier: meta["tier"],
      gate_category: gate_category(meta["tier"]),
      reasons: latest_reasons,
      canonical_rules: if(historical_hitl != [], do: historical_hitl, else: latest_rules),
      historical_hitl_rules: historical_hitl,
      outcome: classify_outcome(signals, merged?),
      reverted?: signals.reverted?,
      changes_requested?: signals.changes_requested?,
      human_review_comments: signals.human_comments,
      post_gate_commits: signals.post_commits,
      evaluated_sha_stale?: stale?,
      head_sha: head_sha,
      evaluated_head_sha: eval_sha,
      jev: meta["jev"],
      rubric: meta["rubric"]
    }
  end

  defp parse_comment_revisions(gate_comment, final_meta) do
    edits =
      gate_comment
      |> get_nodes("userContentEdits")
      |> Enum.flat_map(&parse_edit_revision/1)
      |> Enum.sort(&compare_revision_asc/2)

    if edits == [] do
      [build_revision(parse_dt(gate_comment["createdAt"]), final_meta)]
    else
      edits
    end
  end

  defp parse_edit_revision(edit) do
    with body when is_binary(body) <- edit["diff"],
         {:ok, meta} <- Telemetry.parse_comment(body) do
      [build_revision(parse_dt(edit["editedAt"] || edit["createdAt"]), meta)]
    else
      _ -> []
    end
  end

  defp build_revision(dt, meta) do
    %{at: dt, meta: meta, category: gate_category(meta["tier"])}
  end

  defp compare_revision_asc(%{at: %DateTime{} = a}, %{at: %DateTime{} = b}),
    do: DateTime.compare(a, b) != :gt

  defp compare_revision_asc(%{at: nil}, _), do: true
  defp compare_revision_asc(_, %{at: nil}), do: false

  defp first_policy_timestamp(revisions, gate_comment) do
    case Enum.find(revisions, &(&1.category in [:auto_clear, :policy_hitl] and not is_nil(&1.at))) do
      %{at: dt} -> dt
      nil -> parse_dt(gate_comment["createdAt"])
    end
  end

  defp latest_eval_timestamp(revisions, gate_comment) do
    rev_latest =
      revisions
      |> Enum.map(& &1.at)
      |> Enum.reject(&is_nil/1)
      |> Enum.reduce(nil, &later_dt/2)

    later_dt(rev_latest, parse_dt(gate_comment["updatedAt"] || gate_comment["createdAt"]))
  end

  defp compute_anchor_at(first_policy_dt, timeline_nodes, closed_dt) do
    initial_ready = initial_ready_for_review_dt(timeline_nodes, closed_dt)
    later_dt(first_policy_dt, initial_ready)
  end

  # Only an initial exit from draft (before any ConvertToDraftEvent) should
  # advance the anchor past draft-phase commits; returning to draft later must
  # never erase earlier change requests or review activity.
  defp initial_ready_for_review_dt(timeline_nodes, closed_dt) do
    first_redraft =
      timeline_nodes
      |> Enum.filter(&(&1["__typename"] == "ConvertToDraftEvent"))
      |> Enum.map(&parse_dt(&1["createdAt"]))
      |> Enum.reject(&is_nil/1)
      |> Enum.filter(&at_or_before?(&1, closed_dt))
      |> Enum.reduce(nil, &earlier_dt/2)

    timeline_nodes
    |> Enum.filter(&ready_event?/1)
    |> Enum.map(&parse_dt(&1["createdAt"]))
    |> Enum.reject(&is_nil/1)
    |> Enum.filter(fn dt ->
      at_or_before?(dt, closed_dt) and
        (is_nil(first_redraft) or DateTime.compare(dt, first_redraft) == :lt)
    end)
    |> Enum.reduce(nil, &earlier_dt/2)
  end

  defp ready_event?(%{"__typename" => "ReadyForReviewEvent"}), do: true
  defp ready_event?(%{"__typename" => _}), do: false
  defp ready_event?(%{"createdAt" => _}), do: true
  defp ready_event?(_), do: false

  defp collect_historical_hitl_rules(revisions) do
    revisions
    |> Enum.filter(&(&1.category == :policy_hitl))
    |> Enum.flat_map(fn rev -> rev.meta["reasons"] || [] end)
    |> Enum.flat_map(&Telemetry.normalize_reason/1)
    |> Enum.uniq()
  end

  defp compute_signals(pr, author, first_policy_dt, anchor_at, closed_dt, timeline, reverts, opts) do
    reviews = get_nodes(pr, "reviews")
    comments = get_nodes(pr, "comments")
    commits = get_nodes(pr, "commits")

    %{
      reverted?: reverted_pr?(pr["number"], get_in(pr, ["mergeCommit", "oid"]), reverts),
      changes_requested?:
        Enum.any?(reviews, &human_changes_requested?(&1, first_policy_dt, closed_dt)),
      human_comments:
        count_human_thread_comments(pr, anchor_at, closed_dt) +
          count_human_issue_comments(comments, anchor_at, closed_dt),
      post_commits:
        count_post_gate_commits(
          commits,
          pr_bot_slug(author),
          anchor_at,
          closed_dt,
          timeline,
          opts
        )
    }
  end

  defp human_changes_requested?(review, first_policy_dt, closed_dt) do
    not bot_author?(review["author"]) and review["state"] == "CHANGES_REQUESTED" and
      review_timestamp_in_window?(review["submittedAt"], first_policy_dt, closed_dt)
  end

  defp review_timestamp_in_window?(nil, _anchor_at, _closed_dt), do: true

  defp review_timestamp_in_window?(ts, anchor_at, closed_dt),
    do: in_review_window?(ts, anchor_at, closed_dt)

  defp count_human_thread_comments(pr, anchor_at, closed_dt) do
    pr
    |> get_nodes("reviewThreads")
    |> Enum.flat_map(&get_nodes(&1, "comments"))
    |> Enum.count(fn c ->
      not bot_author?(c["author"]) and
        not approval_only_comment?(c["body"]) and
        in_review_window?(c["createdAt"], anchor_at, closed_dt)
    end)
  end

  defp count_human_issue_comments(comments, anchor_at, closed_dt) do
    Enum.count(comments, fn c ->
      not bot_author?(c["author"]) and
        not approval_only_comment?(c["body"]) and
        in_review_window?(c["createdAt"], anchor_at, closed_dt)
    end)
  end

  defp count_post_gate_commits(commits, pr_bot_slug, anchor_at, closed_dt, timeline, opts) do
    if pure_rebase_only?(commits, timeline, anchor_at, closed_dt, opts[:patch_id]) do
      0
    else
      Enum.count(commits, fn node ->
        commit = node["commit"] || %{}

        in_review_window?(commit["committedDate"], anchor_at, closed_dt) and
          not bot_commit?(commit, pr_bot_slug)
      end)
    end
  end

  defp pure_rebase_only?([single_node], timeline, anchor_at, closed_dt, patch_id_fn)
       when is_function(patch_id_fn, 1) do
    after_oid = get_in(single_node, ["commit", "oid"])
    force_pushes = post_anchor_force_pushes(timeline, anchor_at, closed_dt)

    with [first_fp | _] <- force_pushes,
         last_fp = List.last(force_pushes),
         before_oid when is_binary(before_oid) <- get_in(first_fp, ["beforeCommit", "oid"]),
         ^after_oid when is_binary(after_oid) <- get_in(last_fp, ["afterCommit", "oid"]),
         {:ok, before_pid} <- patch_id_fn.(before_oid),
         {:ok, after_pid} <- patch_id_fn.(after_oid) do
      before_pid != "" and before_pid == after_pid
    else
      _ -> false
    end
  end

  defp pure_rebase_only?(_, _, _, _, _), do: false

  defp post_anchor_force_pushes(timeline, anchor_at, closed_dt) do
    timeline
    |> Enum.filter(fn item ->
      item["__typename"] == "HeadRefForcePushedEvent" and
        in_review_window?(item["createdAt"], anchor_at, closed_dt)
    end)
    |> Enum.sort(&compare_created_at_asc/2)
  end

  defp compare_created_at_asc(a, b) do
    case {parse_dt(a["createdAt"]), parse_dt(b["createdAt"])} do
      {%DateTime{} = da, %DateTime{} = db} -> DateTime.compare(da, db) != :gt
      _ -> true
    end
  end

  defp stale_evaluation?(eval_sha, head_sha, _latest_eval_dt, _commits, _timeline, _closed_dt)
       when is_binary(eval_sha) and is_binary(head_sha) do
    String.downcase(eval_sha) != String.downcase(head_sha)
  end

  defp stale_evaluation?(_eval_sha, _head_sha, nil, _commits, _timeline, _closed_dt), do: false

  defp stale_evaluation?(_eval_sha, _head_sha, latest_eval_dt, commits, timeline, closed_dt) do
    commit_after? =
      Enum.any?(commits, fn node ->
        in_review_window?(get_in(node, ["commit", "committedDate"]), latest_eval_dt, closed_dt)
      end)

    force_push_after? =
      Enum.any?(timeline, fn item ->
        item["__typename"] == "HeadRefForcePushedEvent" and
          in_review_window?(item["createdAt"], latest_eval_dt, closed_dt)
      end)

    commit_after? or force_push_after?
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

  defp later_dt(nil, b), do: b
  defp later_dt(a, nil), do: a
  defp later_dt(a, b), do: if(DateTime.compare(a, b) == :gt, do: a, else: b)

  defp earlier_dt(nil, b), do: b
  defp earlier_dt(a, nil), do: a
  defp earlier_dt(a, b), do: if(DateTime.compare(a, b) == :lt, do: a, else: b)

  defp at_or_before?(_dt, nil), do: true
  defp at_or_before?(dt, bound), do: DateTime.compare(dt, bound) != :gt

  defp in_review_window?(timestamp, anchor_dt, closed_dt) do
    case {parse_dt(timestamp), anchor_dt} do
      {%DateTime{} = ts, %DateTime{} = anchor} ->
        DateTime.compare(ts, anchor) == :gt and at_or_before?(ts, closed_dt)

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
  defp bot_author?(%{"login" => login}), do: bot_login?(login)
  defp bot_author?(_), do: false

  defp pr_bot_slug(author) do
    if bot_author?(author), do: normalize_bot_slug(author["login"])
  end

  # Exempt a post-gate commit only when its author is the PR's own bot and its
  # committer is either GitHub (API/web-flow commit) or that same bot. Missing
  # committer metadata fails closed so human amends can never look clean.
  defp bot_commit?(commit, pr_bot_slug) when is_binary(pr_bot_slug) do
    actor_matches_bot?(commit["author"], pr_bot_slug) and
      committer_matches_bot_or_github?(commit["committer"], pr_bot_slug)
  end

  defp bot_commit?(_commit, _pr_bot_slug), do: false

  defp committer_matches_bot_or_github?(committer, pr_bot_slug) do
    github_web_flow_committer?(committer) or actor_matches_bot?(committer, pr_bot_slug)
  end

  defp github_web_flow_committer?(%{} = committer) do
    name = committer["name"] |> to_string() |> String.trim() |> String.downcase()
    email = committer["email"] |> to_string() |> String.trim() |> String.downcase()
    user_login = get_in(committer, ["user", "login"])

    name == "github" and email == "noreply@github.com" and user_login in [nil, "web-flow"]
  end

  defp github_web_flow_committer?(_), do: false

  defp actor_matches_bot?(%{} = actor, pr_bot_slug) when is_binary(pr_bot_slug) do
    user_login = get_in(actor, ["user", "login"])

    cond do
      is_binary(user_login) ->
        bot_login?(user_login) and normalize_bot_slug(user_login) == pr_bot_slug

      is_nil(user_login) ->
        bot_identity_matches?(actor["name"], actor["email"], pr_bot_slug)

      true ->
        false
    end
  end

  defp actor_matches_bot?(_, _), do: false

  defp bot_identity_matches?(name, email, pr_bot_slug) do
    norm_name = name |> to_string() |> String.trim() |> String.downcase()
    norm_email = email |> to_string() |> String.trim() |> String.downcase()
    escaped = Regex.escape(pr_bot_slug)

    name_matches? = norm_name in [pr_bot_slug, "#{pr_bot_slug}[bot]"]
    noreply_email? = String.ends_with?(norm_email, "@users.noreply.github.com")

    email_matches? =
      Regex.match?(
        ~r/(?:\A|\+)#{escaped}(?:\[bot\])?@users\.noreply\.github\.com\z/,
        norm_email
      )

    name_matches? and (not noreply_email? or email_matches?)
  end

  defp bot_login?(login) when is_binary(login) do
    MapSet.member?(@bot_logins, login) or
      String.ends_with?(login, "[bot]") or
      String.starts_with?(login, "app/")
  end

  defp bot_login?(_), do: false

  defp normalize_bot_slug(login) when is_binary(login) do
    login
    |> String.trim()
    |> String.downcase()
    |> String.trim_leading("app/")
    |> String.trim_trailing("[bot]")
    |> case do
      "" -> nil
      slug -> slug
    end
  end

  defp normalize_bot_slug(_), do: nil

  defp author_login(%{"login" => login}) when is_binary(login), do: login
  defp author_login(_), do: "unknown"

  defp get_nodes(map, key) do
    case get_in(map, [key, "nodes"]) do
      nodes when is_list(nodes) -> Enum.filter(nodes, &is_map/1)
      _ -> []
    end
  end

  defp non_blank(val) when is_binary(val) do
    trimmed = String.trim(val)
    if trimmed == "", do: nil, else: trimmed
  end

  defp non_blank(_), do: nil

  defp within_since?(_pr, nil), do: true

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
    |> Enum.filter(&(&1.gate_category == :policy_hitl or &1.had_policy_hitl?))
    |> Enum.flat_map(fn entry ->
      rules =
        if entry.historical_hitl_rules != [],
          do: entry.historical_hitl_rules,
          else: entry.canonical_rules

      Enum.map(rules, &{&1, entry})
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
          if entry.reasons == [],
            do: "—",
            else: Enum.map_join(entry.reasons, ", ", &"`#{&1}`")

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
