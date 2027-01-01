defmodule ZaimuTomo.PrGate.BlastRadius do
  @moduledoc """
  Deterministic PR blast-radius analysis: risk zones, positive-proof lockfile
  deltas, diff completeness, and Elixir reverse dependencies.
  """

  alias ZaimuTomo.PrGate.DependencyDiff
  alias ZaimuTomo.PrGate.DependencyGraph
  alias ZaimuTomo.PrGate.DiffAssembler

  @hard_hitl_zones [
    :safety_net,
    :database_schema,
    :auth_and_security,
    :deploy_and_runtime,
    :ledger_and_state_machines,
    :test_infra
  ]

  @zone_rules [
    {:safety_net,
     ~w(.credo.exs .gitignore .formatter.exs .dialyzer_ignore.exs lib/zaimu_tomo/pr_gate.ex lib/mix/tasks/zaimu_tomo.pr_gate.ex lib/zaimu_tomo/rubrics.ex lib/mix/tasks/zaimu_tomo.rubric_review.ex),
     ~w(.github/ credo/ .rubrics/ lib/zaimu_tomo/pr_gate/ lib/zaimu_tomo/rubrics/ lib/mix/tasks/zaimu_tomo.pr_gate.)},
    {:database_schema, ["priv/repo/seeds.exs"], ["priv/repo/migrations/"]},
    {:auth_and_security,
     ~w(lib/zaimu_tomo/accounts.ex lib/zaimu_tomo_web/user_auth.ex lib/zaimu_tomo_web/router.ex lib/zaimu_tomo_web/oban_web_resolver.ex lib/zaimu_tomo_web/controllers/user_session_controller.ex),
     ~w(lib/zaimu_tomo/accounts/ lib/zaimu_tomo_web/live/user_live/)},
    {:deploy_and_runtime,
     ~w(config/deploy.yml config/runtime.exs config/prod.exs config/config.exs config/dev.exs Dockerfile docker-compose.yml mise.toml .agents/setup .agents/resume .agents/install-egm),
     ~w(.kamal/ rel/ scripts/)},
    {:ledger_and_state_machines,
     ~w(lib/zaimu_tomo/accounting.ex lib/zaimu_tomo/review.ex lib/zaimu_tomo/document_processing/extracted_content_context.ex lib/zaimu_tomo/storage.ex),
     ~w(lib/zaimu_tomo/accounting/ lib/zaimu_tomo/review/ lib/zaimu_tomo/document_processing/extracted_content/ lib/zaimu_tomo/storage/)},
    {:ai_and_datasets,
     ~w(lib/zaimu_tomo/document_processing.ex lib/zaimu_tomo/llm_client.ex lib/zaimu_tomo/langfuse.ex lib/zaimu_tomo/type_safe_client.ex lib/zaimu_tomo/type_safe_verification.ex lib/zaimu_tomo/clef_client.ex lib/zaimu_tomo/decision_client.ex lib/zaimu_tomo/decision_evaluation.ex lib/zaimu_tomo/decision_spec.ex lib/zaimu_tomo/statements.ex),
     ~w(lib/zaimu_tomo/document_processing/ lib/zaimu_tomo/type_safe_verification/ lib/zaimu_tomo/statements/ lib/zaimu_tomo/datasets/ lib/mix/tasks/zaimu_tomo.dataset)},
    {:test_infra, ["config/test.exs", "test/test_helper.exs"],
     ["test/support/", "test/e2e/fixtures/"]},
    {:release_manifest, [".release-please-manifest.json", "CHANGELOG.md"], []},
    {:lockfile_only, ["mix.lock", "assets/package-lock.json"], []},
    {:docs_and_meta, ~w(.agents/environment.json .git-blame-ignore-revs LICENSE),
     ["docs/", ".agents/skills/", "priv/gettext/"]}
  ]

  @rp_files MapSet.new([".release-please-manifest.json", "CHANGELOG.md", "mix.exs"])
  @rp_authors MapSet.new(["app/github-actions", "github-actions[bot]"])
  @app_slug_regex ~r/\A[a-z0-9](?:[a-z0-9-]{0,38}[a-z0-9])?\z/

  @prod_line_limit 400
  @prod_file_limit 10
  @cross_ctx_limit 3
  @dep_limit 15
  @lockfile_max_lines 200
  @git_cmd_prefix ["--no-pager", "-c", "core.hooksPath=/dev/null", "-c", "diff.external="]
  @git_diff_flags ["--no-ext-diff", "--no-textconv", "--no-renames"]

  @type zone :: atom()

  @doc "Builds the combined AST + compiler module dependency graph across `lib/**/*.ex`."
  defdelegate build_dependency_graph(repo_root \\ ".", opts \\ []), to: DependencyGraph

  @doc "Computes direct and hub-bounded transitive reverse dependents for `changed_files`."
  defdelegate reverse_dependents(graph, changed_files), to: DependencyGraph

  @doc "Returns the top `limit` production files ranked by transitive fan-in."
  defdelegate top_fan_in(graph, limit \\ 10), to: DependencyGraph

  @doc "Parses a `mix.lock` unified diff patch into structured per-package deltas."
  defdelegate parse_lockfile_deltas(patch), to: DependencyDiff

  @doc "Summarizes Hex package version deltas from a `mix.lock` unified diff patch."
  defdelegate summarize_lockfile_patch(patch), to: DependencyDiff

  @doc "Returns the hard-HITL zone atoms enforced monotonically by policy."
  @spec hard_hitl_zones() :: [zone()]
  def hard_hitl_zones, do: @hard_hitl_zones

  @doc "Classifies a repo-relative file path into a deterministic risk zone."
  @spec classify_zone(String.t()) :: zone()
  def classify_zone(path) when is_binary(path) do
    p = String.trim_leading(path, "./")

    if String.starts_with?(p, "test/") and String.ends_with?(p, "invariants_test.exs") do
      :safety_net
    else
      Enum.find_value(@zone_rules, &match_zone(p, &1)) || classify_special(p)
    end
  end

  defp match_zone(p, {zone, exact, prefixes}) do
    if p in exact or String.starts_with?(p, prefixes), do: zone
  end

  defp classify_special(p) do
    cond do
      p == "lib/zaimu_tomo_web.ex" or String.starts_with?(p, "lib/zaimu_tomo_web/") or
          (String.starts_with?(p, "assets/") and p != "assets/package-lock.json") ->
        :web_and_ui

      String.starts_with?(p, "test/") and String.ends_with?(p, ["_test.exs", "_test.mjs"]) ->
        :tests_only

      String.ends_with?(p, ".md") ->
        :docs_and_meta

      true ->
        :core_domain
    end
  end

  @doc "Analyzes a PR input map into deterministic blast-radius and eligibility facts."
  @spec analyze(map(), keyword()) :: map()
  def analyze(pr_input, opts \\ []) when is_map(pr_input) do
    graph = opts[:graph] || build_dependency_graph(opts[:repo_root] || ".", base: opts[:base])
    files = pr_input |> get_f(:files, []) |> normalize_files()
    title = pr_input |> get_f(:title, "") |> to_string()
    author = pr_input |> get_f(:author, "") |> to_string()
    fork? = pr_input |> get_f(:is_fork, false) |> truthy?()

    paths = Enum.map(files, & &1.path)
    zmap = Map.new(files, &{&1.path, classify_zone(&1.path)})
    zones = zmap |> Map.values() |> Enum.uniq() |> Enum.sort()
    m = compute_metrics(files, zmap, title, author, graph, rp_authors(opts))
    hard_z = Enum.filter(zones, &(&1 in @hard_hitl_zones))
    diff = diff_completeness(pr_input, files, zmap, opts)
    hard_r = build_hard_reasons(Map.merge(m, %{hard_zones: hard_z, fork_pr?: fork?}))

    {fast?, fast_r} =
      if diff.diff_complete?,
        do: fast_path_eligibility(files, zmap, hard_r, m),
        else: {false, nil}

    %{
      changed_files: paths,
      file_count: length(files),
      zones: zones,
      zones_by_file: zmap,
      hard_hitl_zones: hard_z,
      hard_hitl_reasons: hard_r,
      fast_path_eligible?: fast?,
      fast_path_reason: fast_r,
      release_please_only?: m.rp_only?,
      major_or_security_dep_bump?: m.sec_bump?,
      fork_pr?: fork?,
      prod_files_changed: m.prod_files,
      prod_lines_changed: m.prod_lines,
      test_files_changed: m.test_files,
      test_lines_deleted: m.test_del,
      total_lines_changed: m.total_lines,
      contexts_touched: m.contexts,
      cross_context_count: m.cross_ctx,
      direct_dependents_count: m.direct,
      transitive_dependents_count: m.transitive,
      impacted_modules: m.impacted,
      per_file_dependents: m.per_file,
      lib_without_tests?:
        Enum.any?(paths, &String.starts_with?(&1, "lib/")) and m.test_files == 0,
      significant_test_deletions?: m.test_del > 0,
      diff_complete?: diff.diff_complete?,
      diff_truncated?: diff.diff_truncated?,
      diff_omitted_files: diff.diff_omitted_files,
      diff_original_chars: diff.diff_original_chars,
      diff_sent_chars: diff.diff_sent_chars
    }
  end

  @doc "Collects changed file stats, dependency patches, and priority-assembled diff from git."
  @spec collect_from_git(Path.t(), String.t(), String.t(), pos_integer()) ::
          {:ok, map()} | {:error, term()}
  def collect_from_git(root, base, head, max_chars \\ DiffAssembler.default_max_diff_chars()) do
    range = "#{base}...#{head}"

    with {:ok, num_raw} <- git_diff(["--numstat", "-z", range], root),
         {:ok, st_raw} <- git_diff(["--name-status", "-z", range], root),
         {:ok, diff_raw} <-
           git_diff(
             ["--unified=3", range, "--", ".", ":!mix.lock", ":!assets/package-lock.json"],
             root
           ) do
      files = parse_numstat(num_raw, parse_name_status(st_raw), split_diff(diff_raw), root, range)
      zmap = Map.new(files, &{&1.path, classify_zone(&1.path)})
      {:ok, files |> DiffAssembler.assemble_diff(zmap, max_chars) |> Map.put(:files, files)}
    end
  end

  defp diff_completeness(pr_in, files, zmap, opts) do
    max_c = Keyword.get(opts, :max_diff_chars, DiffAssembler.default_max_diff_chars())
    exp = get_f(pr_in, :diff_complete?, "diff_complete", nil)
    len = pr_in |> get_f(:diff_body, "") |> to_string() |> String.length()

    cond do
      is_boolean(exp) ->
        %{
          diff_complete?: exp,
          diff_truncated?: truthy?(get_f(pr_in, :diff_truncated?, "diff_truncated", false)),
          diff_omitted_files: get_f(pr_in, :diff_omitted_files, []),
          diff_original_chars: get_f(pr_in, :diff_original_chars, len),
          diff_sent_chars: get_f(pr_in, :diff_sent_chars, len)
        }

      Enum.any?(files, &(&1.binary? or (is_binary(&1.patch) and &1.patch != ""))) ->
        DiffAssembler.assemble_diff(files, zmap, max_c)

      true ->
        long? = len > max_c

        %{
          diff_complete?: not long?,
          diff_truncated?: long?,
          diff_omitted_files: if(long?, do: ["diff_body"], else: []),
          diff_original_chars: len,
          diff_sent_chars: min(len, max_c)
        }
    end
  end

  defp compute_metrics(files, zmap, title, author, graph, rp_authors) do
    paths = Enum.map(files, & &1.path)
    prod = Enum.filter(files, &prod_file?(&1.path, zmap[&1.path]))
    tests = Enum.filter(files, &(zmap[&1.path] == :tests_only))

    ctxs =
      prod
      |> Enum.map(&ctx_for_path(&1.path))
      |> Enum.reject(&is_nil/1)
      |> Enum.uniq()
      |> Enum.sort()

    rev = reverse_dependents(graph, paths)

    %{
      rp_only?: release_please_only?(files, title, author, rp_authors),
      sec_bump?: DependencyDiff.major_or_security_dep_bump?(files, title),
      prod_files: length(prod),
      prod_lines: Enum.reduce(prod, 0, &(&1.additions + &1.deletions + &2)),
      test_files: length(tests),
      test_del: Enum.reduce(tests, 0, &(&1.deletions + &2)),
      total_lines: Enum.reduce(files, 0, &(&1.additions + &1.deletions + &2)),
      contexts: ctxs,
      cross_ctx: length(ctxs),
      direct: MapSet.size(rev.direct),
      transitive: MapSet.size(rev.transitive),
      impacted: rev.transitive |> MapSet.to_list() |> Enum.sort(),
      per_file: rev.per_file
    }
  end

  # Only bot identities (`<slug>[bot]` and `app/<slug>`) are ever derived from
  # the configured App slug, so a misconfigured value can never match a human user.
  defp rp_authors(opts) do
    case normalize_app_slug(opts[:release_please_app_slug]) do
      nil -> @rp_authors
      slug -> MapSet.union(@rp_authors, MapSet.new(["#{slug}[bot]", "app/#{slug}"]))
    end
  end

  defp normalize_app_slug(slug) when is_binary(slug) do
    normalized =
      slug
      |> String.trim()
      |> String.downcase()
      |> String.trim_leading("app/")
      |> String.trim_trailing("[bot]")

    if Regex.match?(@app_slug_regex, normalized), do: normalized, else: nil
  end

  defp normalize_app_slug(_), do: nil

  defp release_please_only?(files, "chore(main): release " <> version, author, rp_authors) do
    patches = Map.new(files, &{&1.path, &1.patch})

    MapSet.member?(rp_authors, author) and MapSet.new(Map.keys(patches)) == @rp_files and
      match?({:ok, %Version{pre: [], build: nil}}, Version.parse(version)) and
      version_change(patches["mix.exs"], ~r/\Aversion: "(\d+\.\d+\.\d+)",\z/, version) and
      version_change(
        patches[".release-please-manifest.json"],
        ~r/\A"\.": "(\d+\.\d+\.\d+)"\z/,
        version
      )
  end

  defp release_please_only?(_, _, _, _), do: false

  defp version_change(patch, pattern, version) do
    with true <- is_binary(patch),
         ["-" <> old, "+" <> new] <- DependencyDiff.diff_changed_lines(patch),
         [_, from] <- Regex.run(pattern, String.trim(old)),
         [_, ^version] <- Regex.run(pattern, String.trim(new)),
         {:ok, previous} <- Version.parse(from) do
      Version.compare(previous, version) == :lt
    else
      _ -> false
    end
  end

  defp build_hard_reasons(m) do
    checks = [
      {m.hard_zones != [], "hard_hitl_zones:" <> Enum.map_join(m.hard_zones, ",", & &1)},
      {m.fork_pr?, "fork_pr"},
      {m.sec_bump?, "major_or_security_dep_bump"},
      {m.prod_lines >= @prod_line_limit,
       "prod_lines_changed=#{m.prod_lines}>=#{@prod_line_limit}"},
      {m.prod_files >= @prod_file_limit,
       "prod_files_changed=#{m.prod_files}>=#{@prod_file_limit}"},
      {m.cross_ctx >= @cross_ctx_limit,
       "cross_context_count=#{m.cross_ctx}>=#{@cross_ctx_limit}"},
      {m.transitive >= @dep_limit, "transitive_dependents=#{m.transitive}>=#{@dep_limit}"}
    ]

    for {true, reason} <- checks, do: reason
  end

  defp fast_path_eligibility([], _, _, _), do: {false, nil}
  defp fast_path_eligibility(_, _, [_ | _], _), do: {false, nil}

  defp fast_path_eligibility(files, zmap, [], m) do
    zones = Map.values(zmap)

    cond do
      m.rp_only? -> {true, :release_please_only}
      Enum.all?(zones, &(&1 == :docs_and_meta)) -> {true, :docs_only}
      lock_patch?(files, m) -> {true, :lockfile_patch_bump}
      true -> {false, nil}
    end
  end

  defp lock_patch?([%{path: "mix.lock", patch: p}], m),
    do:
      not m.sec_bump? and m.total_lines <= @lockfile_max_lines and
        DependencyDiff.patch_only_non_sensitive_lockfile?(p)

  defp lock_patch?(_, _), do: false

  defp prod_file?(path, z),
    do:
      z not in [:tests_only, :test_infra, :docs_and_meta, :lockfile_only, :release_manifest] and
        not String.starts_with?(path, "test/")

  defp ctx_for_path("lib/zaimu_tomo/" <> rest) do
    case String.split(rest, "/", parts: 2) do
      [single] -> "zaimu_tomo." <> Path.rootname(single)
      [dir | _] -> "zaimu_tomo." <> dir
    end
  end

  defp ctx_for_path("lib/zaimu_tomo_web" <> _), do: "zaimu_tomo_web"
  defp ctx_for_path("lib/mix/" <> _), do: "mix_tasks"
  defp ctx_for_path("lib/" <> _), do: "zaimu_tomo_root"
  defp ctx_for_path(_), do: nil

  defp normalize_files(files) do
    Enum.map(files, fn f ->
      %{
        path: f |> get_f(:path, "") |> to_string(),
        additions: f |> get_f(:additions, 0) |> to_int(),
        deletions: f |> get_f(:deletions, 0) |> to_int(),
        change_type: f |> get_f(:change_type, "MODIFIED") |> to_string(),
        binary?: get_f(f, :binary?, false),
        patch: get_f(f, :patch, nil)
      }
    end)
  end

  defp get_f(map, ak, default), do: get_f(map, ak, Atom.to_string(ak), default)

  defp get_f(map, ak, sk, default) when is_map(map) do
    cond do
      Map.get(map, ak) != nil -> Map.get(map, ak)
      Map.get(map, sk) != nil -> Map.get(map, sk)
      true -> default
    end
  end

  defp to_int(v) when is_integer(v), do: v
  defp to_int(_), do: 0
  defp truthy?(v), do: v in [true, "true", 1]

  defp parse_name_status(raw) do
    raw
    |> String.split("\0", trim: true)
    |> Enum.chunk_every(2)
    |> Map.new(fn [status, path] -> {path, status_label(status)} end)
  end

  defp status_label("A" <> _), do: "ADDED"
  defp status_label("D" <> _), do: "DELETED"
  defp status_label(_), do: "MODIFIED"

  defp split_diff(""), do: %{}

  defp split_diff(raw) do
    for block <- Regex.split(~r/(?=^diff --git )/m, raw, trim: true),
        [_, path] <- [Regex.run(~r/\Adiff --git "?a\/.+?"? "?b\/([^\n"]+)"?\n/, block) || []],
        into: %{},
        do: {path, block}
  end

  defp parse_numstat(raw, status_map, patch_map, root, range) do
    for line <- String.split(raw, "\0", trim: true) do
      [add, del, path] = String.split(line, "\t", parts: 3)
      binary? = add == "-" or del == "-"

      %{
        path: path,
        additions: if(binary?, do: 0, else: String.to_integer(add)),
        deletions: if(binary?, do: 0, else: String.to_integer(del)),
        binary?: binary?,
        change_type: Map.fetch!(status_map, path),
        patch: unless(binary?, do: file_patch(path, patch_map, root, range))
      }
    end
  end

  defp file_patch("assets/package-lock.json", _, _, _), do: nil
  defp file_patch(p, _, r, rng) when p in ["mix.exs", "mix.lock"], do: single_patch(p, r, rng)

  defp file_patch(p, pmap, r, rng),
    do: Map.get(pmap, p) || single_patch(p, r, rng)

  defp single_patch(p, r, rng) do
    case git_diff(["--unified=3", rng, "--", ":(literal)" <> p], r) do
      {:ok, patch} -> patch
      _ -> nil
    end
  end

  defp git_diff(args, root) do
    case System.cmd("git", @git_cmd_prefix ++ ["diff"] ++ @git_diff_flags ++ args,
           cd: root,
           stderr_to_stdout: true
         ) do
      {out, 0} -> {:ok, out}
      {out, code} -> {:error, {:git_failed, code, String.trim(out)}}
    end
  end
end
