defmodule ZaimuTomo.PrGate.BlastRadius do
  @moduledoc """
  Deterministic static analysis of pull request blast radius, risk zones,
  dependency bumps, and Elixir AST reverse-dependencies.

  All classification and boundary rules here are monotonic and authoritative:
  hard-HITL flags produced by this module cannot be downgraded by downstream
  AI decision or critic models.
  """

  @hard_hitl_zones [
    :safety_net,
    :database_schema,
    :auth_and_security,
    :deploy_and_runtime,
    :ledger_and_state_machines
  ]

  @security_and_core_deps MapSet.new([
                            "bcrypt_elixir",
                            "phoenix",
                            "phoenix_live_view",
                            "ecto_sql",
                            "postgrex",
                            "oban",
                            "bandit",
                            "plug",
                            "aws_signature"
                          ])

  @release_please_files MapSet.new([
                          ".release-please-manifest.json",
                          "CHANGELOG.md",
                          "mix.exs"
                        ])

  @release_please_authors MapSet.new([
                            "github-actions",
                            "app/github-actions",
                            "github-actions[bot]"
                          ])

  @prod_line_threshold 400
  @prod_file_threshold 10
  @cross_context_threshold 3
  @transitive_dependent_threshold 15
  @lockfile_patch_max_lines 200
  @test_deletion_fast_path_limit 0
  @default_max_diff_chars 16_000

  @type zone ::
          :safety_net
          | :database_schema
          | :auth_and_security
          | :deploy_and_runtime
          | :ledger_and_state_machines
          | :ai_and_datasets
          | :web_and_ui
          | :core_domain
          | :tests_only
          | :docs_and_meta
          | :lockfile_only
          | :release_manifest

  @type dependency_graph :: %{
          file_to_modules: %{String.t() => [String.t()]},
          dependencies: %{String.t() => MapSet.t(String.t())}
        }

  @doc "Builds an AST module dependency graph across all `.ex` files under `lib/`."
  @spec build_dependency_graph(Path.t()) :: dependency_graph()
  def build_dependency_graph(repo_root \\ ".") do
    files =
      repo_root
      |> Path.join("lib/**/*.ex")
      |> Path.wildcard()
      |> Enum.sort()

    Enum.reduce(files, %{file_to_modules: %{}, dependencies: %{}}, fn file, acc ->
      rel = Path.relative_to(file, repo_root)
      {mods, deps} = extract_file_modules_and_deps(file, rel)

      acc
      |> put_in([:file_to_modules, rel], mods)
      |> merge_module_deps(mods, deps)
    end)
  end

  @doc "Computes direct and transitive reverse dependents for `changed_files`."
  @spec reverse_dependents(dependency_graph(), [String.t()]) :: map()
  def reverse_dependents(graph, changed_files) do
    reverse_adj = build_reverse_adjacency(graph.dependencies)

    per_file =
      changed_files
      |> Enum.filter(&Map.has_key?(graph.file_to_modules, &1))
      |> Map.new(fn path ->
        mods = Map.fetch!(graph.file_to_modules, path)
        direct = union_direct(reverse_adj, mods)
        transitive = bfs_reverse(reverse_adj, mods)

        {path,
         %{
           modules: mods,
           direct_count: MapSet.size(direct),
           transitive_count: MapSet.size(transitive)
         }}
      end)

    seed_mods =
      changed_files
      |> Enum.flat_map(&Map.get(graph.file_to_modules, &1, []))
      |> MapSet.new()

    all_direct =
      seed_mods
      |> then(&union_direct(reverse_adj, MapSet.to_list(&1)))
      |> MapSet.difference(seed_mods)

    all_transitive =
      seed_mods
      |> MapSet.to_list()
      |> then(&bfs_reverse(reverse_adj, &1))

    %{
      direct: all_direct,
      transitive: all_transitive,
      per_file: per_file
    }
  end

  @doc "Returns the top `limit` production files ranked by transitive AST fan-in."
  @spec top_fan_in(dependency_graph(), pos_integer()) :: [map()]
  def top_fan_in(graph, limit \\ 10) do
    reverse_adj = build_reverse_adjacency(graph.dependencies)

    graph.file_to_modules
    |> Enum.map(fn {path, mods} ->
      direct = union_direct(reverse_adj, mods)
      transitive = bfs_reverse(reverse_adj, mods)

      %{
        path: path,
        modules: mods,
        direct_dependents: MapSet.size(direct),
        transitive_dependents: MapSet.size(transitive)
      }
    end)
    |> Enum.sort_by(&{-&1.transitive_dependents, -&1.direct_dependents, &1.path})
    |> Enum.take(limit)
  end

  @doc "Returns the hard-HITL zone atoms enforced monotonically by policy."
  @spec hard_hitl_zones() :: [zone()]
  def hard_hitl_zones, do: @hard_hitl_zones

  @doc "Classifies a repo-relative file path into a deterministic risk zone."
  @spec classify_zone(String.t()) :: zone()
  def classify_zone(path) when is_binary(path) do
    normalized = String.trim_leading(path, "./")

    zone_matchers()
    |> Enum.find_value(:core_domain, fn {zone, matcher} ->
      if matcher.(normalized), do: zone
    end)
  end

  defp zone_matchers do
    [
      {:safety_net, &safety_net_path?/1},
      {:database_schema, &database_schema_path?/1},
      {:auth_and_security, &auth_and_security_path?/1},
      {:deploy_and_runtime, &deploy_and_runtime_path?/1},
      {:ledger_and_state_machines, &ledger_and_state_machine_path?/1},
      {:ai_and_datasets, &ai_and_datasets_path?/1},
      {:web_and_ui, &web_and_ui_path?/1},
      {:tests_only, &tests_only_path?/1},
      {:release_manifest, &release_manifest_path?/1},
      {:lockfile_only, &lockfile_only_path?/1},
      {:docs_and_meta, &docs_and_meta_path?/1}
    ]
  end

  @doc "Analyzes a PR input map into deterministic blast-radius and eligibility facts."
  @spec analyze(map(), keyword()) :: map()
  def analyze(pr_input, opts \\ []) when is_map(pr_input) do
    graph = opts[:graph] || build_dependency_graph(opts[:repo_root] || ".")
    files = pr_input |> field_get(:files, "files", []) |> normalize_files()
    title = pr_input |> field_get(:title, "title", "") |> to_string()
    author = pr_input |> field_get(:author, "author", "") |> to_string()
    fork_pr? = pr_input |> field_get(:is_fork, "is_fork", false) |> truthy?()

    paths = Enum.map(files, & &1.path)
    zones_by_file = Map.new(files, &{&1.path, classify_zone(&1.path)})
    zones = zones_by_file |> Map.values() |> Enum.uniq() |> Enum.sort()
    metrics = compute_metrics(files, zones_by_file, title, author, graph)
    hard_zones = Enum.filter(zones, &(&1 in @hard_hitl_zones))

    hard_reasons =
      build_hard_reasons(Map.merge(metrics, %{hard_zones: hard_zones, fork_pr?: fork_pr?}))

    {fast_path?, fast_path_reason} =
      fast_path_eligibility(
        Map.merge(metrics, %{
          files: files,
          zones_by_file: zones_by_file,
          hard_reasons: hard_reasons
        })
      )

    %{
      changed_files: paths,
      file_count: length(files),
      zones: zones,
      zones_by_file: zones_by_file,
      hard_hitl_zones: hard_zones,
      hard_hitl_reasons: hard_reasons,
      fast_path_eligible?: fast_path?,
      fast_path_reason: fast_path_reason,
      release_please_only?: metrics.release_please_only?,
      major_or_security_dep_bump?: metrics.major_or_sec_bump?,
      fork_pr?: fork_pr?,
      prod_files_changed: metrics.prod_files_count,
      prod_lines_changed: metrics.prod_lines_changed,
      test_files_changed: metrics.test_files_count,
      test_lines_deleted: metrics.test_lines_deleted,
      total_lines_changed: metrics.total_lines_changed,
      contexts_touched: metrics.contexts,
      cross_context_count: metrics.cross_context_count,
      direct_dependents_count: metrics.direct_count,
      transitive_dependents_count: metrics.transitive_count,
      impacted_modules: metrics.impacted_modules,
      per_file_dependents: metrics.per_file_dependents,
      lib_without_tests?:
        Enum.any?(paths, &String.starts_with?(&1, "lib/")) and metrics.test_files_count == 0,
      significant_test_deletions?: metrics.test_lines_deleted > @test_deletion_fast_path_limit
    }
  end

  defp compute_metrics(files, zones_by_file, title, author, graph) do
    paths = Enum.map(files, & &1.path)
    prod_files = Enum.filter(files, &prod_file?(&1.path, zones_by_file[&1.path]))
    test_files = Enum.filter(files, &(zones_by_file[&1.path] == :tests_only))
    contexts = prod_contexts(prod_files)
    rev_deps = reverse_dependents(graph, paths)

    %{
      release_please_only?: release_please_only?(files, title, author),
      major_or_sec_bump?: major_or_security_dep_bump?(files, title),
      prod_files_count: length(prod_files),
      prod_lines_changed: Enum.reduce(prod_files, 0, &(&1.additions + &1.deletions + &2)),
      test_files_count: length(test_files),
      test_lines_deleted: Enum.reduce(test_files, 0, &(&1.deletions + &2)),
      total_lines_changed: Enum.reduce(files, 0, &(&1.additions + &1.deletions + &2)),
      contexts: contexts,
      cross_context_count: length(contexts),
      direct_count: MapSet.size(rev_deps.direct),
      transitive_count: MapSet.size(rev_deps.transitive),
      impacted_modules: rev_deps.transitive |> MapSet.to_list() |> Enum.sort(),
      per_file_dependents: rev_deps.per_file
    }
  end

  defp prod_contexts(prod_files) do
    prod_files
    |> Enum.map(&context_for_path(&1.path))
    |> Enum.reject(&is_nil/1)
    |> Enum.uniq()
    |> Enum.sort()
  end

  @doc "Summarizes Hex package version deltas from a `mix.lock` unified diff patch."
  @spec summarize_lockfile_patch(String.t() | nil) :: String.t()
  def summarize_lockfile_patch(nil), do: ""

  def summarize_lockfile_patch(patch) when is_binary(patch) do
    lines = diff_changed_lines(patch)
    removed = extract_lock_versions(lines, "-")
    added = extract_lock_versions(lines, "+")

    removed
    |> Map.keys()
    |> Kernel.++(Map.keys(added))
    |> Enum.uniq()
    |> Enum.sort()
    |> Enum.map_join("\n", fn pkg ->
      "  #{pkg}: #{Map.get(removed, pkg, "new")} -> #{Map.get(added, pkg, "removed")}"
    end)
  end

  @doc "Collects changed file stats, dependency patches, and bounded diff from git."
  @spec collect_from_git(Path.t(), String.t(), String.t(), pos_integer()) ::
          {:ok, map()} | {:error, term()}
  def collect_from_git(repo_root, base, head, max_diff_chars \\ @default_max_diff_chars) do
    range = "#{base}...#{head}"

    with {:ok, numstat_raw} <- git_cmd(["diff", "--numstat", range], repo_root),
         {:ok, status_raw} <- git_cmd(["diff", "--name-status", range], repo_root),
         {:ok, diff_raw} <-
           git_cmd(
             [
               "diff",
               "--unified=3",
               range,
               "--",
               ".",
               ":!mix.lock",
               ":!assets/package-lock.json"
             ],
             repo_root
           ) do
      status_map = parse_name_status(status_raw)
      files = parse_numstat(numstat_raw, status_map, repo_root, range)
      diff_with_lock = append_lockfile_summary(diff_raw, files)

      {:ok,
       %{
         files: files,
         diff_body: truncate_diff(diff_with_lock, max_diff_chars)
       }}
    end
  end

  defp append_lockfile_summary(diff_raw, files) do
    with %{patch: patch} when is_binary(patch) <- Enum.find(files, &(&1.path == "mix.lock")),
         summary when summary != "" <- summarize_lockfile_patch(patch) do
      diff_raw <> "\n--- mix.lock (summarized package version deltas)\n" <> summary <> "\n"
    else
      _ -> diff_raw
    end
  end

  defp extract_lock_versions(lines, sign) do
    lines
    |> Enum.filter(&String.starts_with?(&1, sign))
    |> Enum.reduce(%{}, fn line, acc ->
      case Regex.run(~r/"([a-z0-9_]+)":\s*\{:hex,\s*:[a-z0-9_]+,\s*"([^"]+)"/, line) do
        [_, pkg, ver] -> Map.put(acc, pkg, ver)
        _ -> acc
      end
    end)
  end

  # -- Risk zone matchers --

  defp safety_net_path?(path) do
    String.starts_with?(path, ".github/") or
      String.starts_with?(path, "credo/") or
      path == ".credo.exs" or
      path in [
        "test/zaimu_tomo/repo_invariants_test.exs",
        "test/zaimu_tomo/statements/invariants_test.exs"
      ] or
      String.starts_with?(path, ".rubrics/") or
      String.starts_with?(path, "lib/zaimu_tomo/pr_gate/") or
      path in [
        "lib/zaimu_tomo/pr_gate.ex",
        "lib/mix/tasks/zaimu_tomo.pr_gate.ex",
        "lib/zaimu_tomo/rubrics.ex",
        "lib/mix/tasks/zaimu_tomo.rubric_review.ex"
      ] or
      String.starts_with?(path, "lib/zaimu_tomo/rubrics/")
  end

  defp database_schema_path?(path) do
    String.starts_with?(path, "priv/repo/migrations/") or path == "priv/repo/seeds.exs"
  end

  defp auth_and_security_path?(path) do
    path in [
      "lib/zaimu_tomo/accounts.ex",
      "lib/zaimu_tomo_web/user_auth.ex",
      "lib/zaimu_tomo_web/router.ex",
      "lib/zaimu_tomo_web/oban_web_resolver.ex",
      "lib/zaimu_tomo_web/controllers/user_session_controller.ex"
    ] or
      String.starts_with?(path, "lib/zaimu_tomo/accounts/") or
      String.starts_with?(path, "lib/zaimu_tomo_web/live/user_live/")
  end

  defp deploy_and_runtime_path?(path) do
    path in [
      "config/deploy.yml",
      "config/runtime.exs",
      "config/prod.exs",
      "config/config.exs",
      "config/dev.exs",
      "Dockerfile",
      "docker-compose.yml",
      ".agents/setup",
      ".agents/resume",
      ".agents/install-egm"
    ] or
      String.starts_with?(path, ".kamal/") or
      String.starts_with?(path, "rel/") or
      String.starts_with?(path, "scripts/")
  end

  defp ledger_and_state_machine_path?(path) do
    path in [
      "lib/zaimu_tomo/accounting.ex",
      "lib/zaimu_tomo/review.ex",
      "lib/zaimu_tomo/document_processing/extracted_content_context.ex",
      "lib/zaimu_tomo/storage.ex"
    ] or
      String.starts_with?(path, "lib/zaimu_tomo/accounting/") or
      String.starts_with?(path, "lib/zaimu_tomo/review/") or
      String.starts_with?(path, "lib/zaimu_tomo/document_processing/extracted_content/") or
      String.starts_with?(path, "lib/zaimu_tomo/storage/")
  end

  defp ai_and_datasets_path?(path) do
    path in [
      "lib/zaimu_tomo/document_processing.ex",
      "lib/zaimu_tomo/llm_client.ex",
      "lib/zaimu_tomo/langfuse.ex",
      "lib/zaimu_tomo/type_safe_client.ex",
      "lib/zaimu_tomo/type_safe_verification.ex",
      "lib/zaimu_tomo/statements.ex"
    ] or
      String.starts_with?(path, "lib/zaimu_tomo/document_processing/") or
      String.starts_with?(path, "lib/zaimu_tomo/type_safe_verification/") or
      String.starts_with?(path, "lib/zaimu_tomo/statements/") or
      String.starts_with?(path, "lib/zaimu_tomo/datasets/") or
      String.starts_with?(path, "lib/mix/tasks/zaimu_tomo.dataset")
  end

  defp web_and_ui_path?(path) do
    path == "lib/zaimu_tomo_web.ex" or
      String.starts_with?(path, "lib/zaimu_tomo_web/") or
      (String.starts_with?(path, "assets/") and path != "assets/package-lock.json")
  end

  defp tests_only_path?(path) do
    String.starts_with?(path, "test/") or path == "config/test.exs"
  end

  defp release_manifest_path?(path) do
    path in [".release-please-manifest.json", "CHANGELOG.md"]
  end

  defp lockfile_only_path?(path) do
    path in ["mix.lock", "assets/package-lock.json"]
  end

  defp docs_and_meta_path?(path) do
    String.ends_with?(path, ".md") or
      String.starts_with?(path, "docs/") or
      String.starts_with?(path, ".agents/skills/") or
      String.starts_with?(path, "priv/gettext/") or
      path in [
        ".agents/environment.json",
        ".dialyzer_ignore.exs",
        ".gitignore",
        ".formatter.exs",
        ".git-blame-ignore-revs",
        "LICENSE"
      ]
  end

  # -- Diff-content analyzers --

  defp release_please_only?([], _title, _author), do: false

  defp release_please_only?(files, title, author) do
    all_release_files? = Enum.all?(files, &MapSet.member?(@release_please_files, &1.path))

    if all_release_files? do
      case Enum.find(files, &(&1.path == "mix.exs")) do
        nil -> true
        mix_exs -> version_only_mix_exs_change?(mix_exs, title, author)
      end
    else
      false
    end
  end

  defp version_only_mix_exs_change?(%{patch: patch}, _title, _author) when is_binary(patch) do
    changed_lines =
      patch
      |> String.split("\n")
      |> Enum.filter(fn line ->
        (String.starts_with?(line, "+") and not String.starts_with?(line, "+++")) or
          (String.starts_with?(line, "-") and not String.starts_with?(line, "---"))
      end)

    changed_lines != [] and
      Enum.all?(changed_lines, &Regex.match?(~r/^[+-]\s*version:\s*"[^"]+",?\s*$/, &1))
  end

  defp version_only_mix_exs_change?(mix_exs, title, author) do
    mix_exs.additions <= 1 and mix_exs.deletions <= 1 and
      String.starts_with?(title, "chore(") and
      MapSet.member?(@release_please_authors, author)
  end

  defp major_or_security_dep_bump?(files, title) do
    title_major_jump?(title) or Enum.any?(files, &dep_file_risky?/1)
  end

  defp title_major_jump?(title) do
    case Regex.run(~r/\bfrom\s+(\d+)\.\d+\.\d+\s+to\s+(\d+)\.\d+\.\d+\b/i, title) do
      [_, from_major, to_major] -> String.to_integer(to_major) > String.to_integer(from_major)
      _ -> false
    end
  end

  defp dep_file_risky?(%{path: "mix.exs", patch: patch}) when is_binary(patch) do
    changed_lines = diff_changed_lines(patch)
    major_jump_in_lines?(changed_lines) or security_dep_touched?(changed_lines)
  end

  defp dep_file_risky?(%{path: "mix.exs"}), do: false

  defp dep_file_risky?(%{path: "mix.lock", patch: patch}) when is_binary(patch) do
    patch |> diff_changed_lines() |> lockfile_major_jump?()
  end

  defp dep_file_risky?(_file), do: false

  defp diff_changed_lines(patch) do
    patch
    |> String.split("\n")
    |> Enum.filter(fn line ->
      (String.starts_with?(line, "+") and not String.starts_with?(line, "+++")) or
        (String.starts_with?(line, "-") and not String.starts_with?(line, "---"))
    end)
  end

  defp major_jump_in_lines?(lines) do
    removed = extract_mix_dep_majors(lines, "-")
    added = extract_mix_dep_majors(lines, "+")

    Enum.any?(added, fn {dep, new_major} ->
      case Map.get(removed, dep) do
        old_major when is_integer(old_major) -> new_major > old_major
        nil -> false
      end
    end)
  end

  defp extract_mix_dep_majors(lines, sign) do
    extract_major_versions(lines, sign, ~r/\{:([a-z0-9_]+),\s*"[^"]*?(\d+)\.\d+/)
  end

  defp security_dep_touched?(lines) do
    Enum.any?(lines, fn line ->
      case Regex.run(~r/\{:([a-z0-9_]+),/, line) do
        [_, dep] -> MapSet.member?(@security_and_core_deps, dep)
        _ -> false
      end
    end)
  end

  defp lockfile_major_jump?(lines) do
    removed = extract_lock_majors(lines, "-")
    added = extract_lock_majors(lines, "+")

    Enum.any?(added, fn {pkg, new_major} ->
      case Map.get(removed, pkg) do
        old_major when is_integer(old_major) -> new_major > old_major
        nil -> false
      end
    end)
  end

  defp extract_lock_majors(lines, sign) do
    extract_major_versions(
      lines,
      sign,
      ~r/"([a-z0-9_]+)":\s*\{:hex,\s*:[a-z0-9_]+,\s*"(\d+)\.\d+/
    )
  end

  defp extract_major_versions(lines, sign, regex) do
    lines
    |> Enum.filter(&String.starts_with?(&1, sign))
    |> Enum.reduce(%{}, fn line, acc ->
      case Regex.run(regex, line) do
        [_, pkg, major] -> Map.put(acc, pkg, String.to_integer(major))
        _ -> acc
      end
    end)
  end

  defp build_hard_reasons(m) do
    []
    |> add_if(m.hard_zones != [], fn ->
      "hard_hitl_zones:" <> Enum.map_join(m.hard_zones, ",", &Atom.to_string/1)
    end)
    |> add_if(m.fork_pr?, "fork_pr")
    |> add_if(m.major_or_sec_bump?, "major_or_security_dep_bump")
    |> add_if(
      m.prod_lines_changed >= @prod_line_threshold,
      "prod_lines_changed=#{m.prod_lines_changed}>=#{@prod_line_threshold}"
    )
    |> add_if(
      m.prod_files_count >= @prod_file_threshold,
      "prod_files_changed=#{m.prod_files_count}>=#{@prod_file_threshold}"
    )
    |> add_if(
      m.cross_context_count >= @cross_context_threshold,
      "cross_context_count=#{m.cross_context_count}>=#{@cross_context_threshold}"
    )
    |> add_if(
      m.transitive_count >= @transitive_dependent_threshold,
      "transitive_dependents=#{m.transitive_count}>=#{@transitive_dependent_threshold}"
    )
    |> Enum.reverse()
  end

  defp add_if(list, true, reason) when is_function(reason, 0), do: [reason.() | list]
  defp add_if(list, true, reason), do: [reason | list]
  defp add_if(list, false, _reason), do: list

  defp fast_path_eligibility(%{files: []}), do: {false, nil}

  defp fast_path_eligibility(%{hard_reasons: [_ | _]}), do: {false, nil}

  defp fast_path_eligibility(m) do
    zones = Map.values(m.zones_by_file)

    cond do
      m.release_please_only? ->
        {true, :release_please_only}

      Enum.all?(zones, &(&1 == :docs_and_meta)) ->
        {true, :docs_only}

      Enum.all?(zones, &(&1 == :lockfile_only)) and not m.major_or_sec_bump? and
          m.total_lines_changed <= @lockfile_patch_max_lines ->
        {true, :lockfile_patch_bump}

      Enum.all?(zones, &(&1 in [:tests_only, :docs_and_meta])) and
          m.test_lines_deleted == 0 ->
        {true, :additive_tests_only}

      true ->
        {false, nil}
    end
  end

  defp prod_file?(path, zone) do
    zone not in [:tests_only, :docs_and_meta, :lockfile_only, :release_manifest] and
      not String.starts_with?(path, "test/")
  end

  defp context_for_path("lib/zaimu_tomo/" <> rest) do
    case String.split(rest, "/", parts: 2) do
      [single] -> "zaimu_tomo." <> Path.rootname(single)
      [dir | _] -> "zaimu_tomo." <> dir
    end
  end

  defp context_for_path("lib/zaimu_tomo_web" <> _rest), do: "zaimu_tomo_web"
  defp context_for_path("lib/mix/" <> _rest), do: "mix_tasks"
  defp context_for_path("lib/" <> _rest), do: "zaimu_tomo_root"
  defp context_for_path(_other), do: nil

  # -- AST dependency extraction --

  defp extract_file_modules_and_deps(file, _rel) do
    source = File.read!(file)

    case Code.string_to_quoted(source, file: file, warn_on_unnecessary_quotes: false) do
      {:ok, ast} ->
        {mods, deps, _aliases} = walk_ast(ast, {[], MapSet.new(), %{}})
        {Enum.reverse(mods), deps}

      {:error, _reason} ->
        {[], MapSet.new()}
    end
  end

  defp walk_ast({:defmodule, _, [{:__aliases__, _, parts}, [do: body]]}, {mods, deps, aliases}) do
    mod_name = Enum.map_join(parts, ".", &Atom.to_string/1)
    {_body_mods, body_deps, _inner_aliases} = walk_ast(body, {[], deps, %{}})
    {[mod_name | mods], body_deps, aliases}
  end

  defp walk_ast({:alias, _, [arg | opts]}, {mods, deps, aliases}) do
    {new_deps, new_aliases} = register_alias(arg, opts, deps, aliases)
    {mods, new_deps, new_aliases}
  end

  defp walk_ast({directive, _, [{:__aliases__, _, parts} | _]}, {mods, deps, aliases})
       when directive in [:import, :use, :require] do
    mod_name = resolve_alias(parts, aliases)
    {mods, maybe_put_app_dep(deps, mod_name), aliases}
  end

  defp walk_ast({:__aliases__, _, parts}, {mods, deps, aliases}) do
    mod_name = resolve_alias(parts, aliases)
    {mods, maybe_put_app_dep(deps, mod_name), aliases}
  end

  defp walk_ast({_node, _meta, args}, state) when is_list(args) do
    Enum.reduce(args, state, &walk_ast/2)
  end

  defp walk_ast({left, right}, state) do
    state = walk_ast(left, state)
    walk_ast(right, state)
  end

  defp walk_ast(list, state) when is_list(list) do
    Enum.reduce(list, state, &walk_ast/2)
  end

  defp walk_ast(_other, state), do: state

  # Multi-alias: alias Foo.Bar.{Baz, Qux}
  defp register_alias(
         {{:., _, [{:__aliases__, _, prefix_parts}, :{}]}, _, sub_aliases},
         _opts,
         deps,
         aliases
       ) do
    prefix = Enum.map(prefix_parts, &Atom.to_string/1)

    Enum.reduce(sub_aliases, {deps, aliases}, fn {:__aliases__, _, sub_parts}, {d_acc, a_acc} ->
      full_parts = prefix ++ Enum.map(sub_parts, &Atom.to_string/1)
      full_name = Enum.join(full_parts, ".")
      short_name = List.last(full_parts)

      {maybe_put_app_dep(d_acc, full_name), Map.put(a_acc, short_name, full_name)}
    end)
  end

  defp register_alias({:__aliases__, _, parts}, opts, deps, aliases) do
    full_name = resolve_alias(parts, aliases)
    short_name = alias_short_name(opts, full_name)
    {maybe_put_app_dep(deps, full_name), Map.put(aliases, short_name, full_name)}
  end

  defp register_alias(_other, _opts, deps, aliases), do: {deps, aliases}

  defp alias_short_name([[{:as, {:__aliases__, _, [short | _]}}]], _full_name),
    do: Atom.to_string(short)

  defp alias_short_name(_opts, full_name), do: full_name |> String.split(".") |> List.last()

  defp resolve_alias([first | rest], aliases) when is_atom(first) do
    first_str = Atom.to_string(first)

    case Map.get(aliases, first_str) do
      nil ->
        Enum.map_join([first | rest], ".", &Atom.to_string/1)

      resolved when rest == [] ->
        resolved

      resolved ->
        resolved <> "." <> Enum.map_join(rest, ".", &Atom.to_string/1)
    end
  end

  defp resolve_alias(_parts, _aliases), do: ""

  defp maybe_put_app_dep(deps, mod_name) do
    if app_module?(mod_name), do: MapSet.put(deps, mod_name), else: deps
  end

  defp app_module?(mod_name) do
    mod_name == "ZaimuTomo" or
      mod_name == "ZaimuTomoWeb" or
      String.starts_with?(mod_name, "ZaimuTomo.") or
      String.starts_with?(mod_name, "ZaimuTomoWeb.")
  end

  defp merge_module_deps(acc, [], _deps), do: acc

  defp merge_module_deps(acc, mods, deps) do
    Enum.reduce(mods, acc, fn mod, inner ->
      clean_deps = MapSet.delete(deps, mod)

      update_in(inner.dependencies[mod], fn
        nil -> clean_deps
        existing -> MapSet.union(existing, clean_deps)
      end)
    end)
  end

  defp build_reverse_adjacency(dependencies) do
    Enum.reduce(dependencies, %{}, fn {caller, targets}, acc ->
      Enum.reduce(targets, acc, fn target, inner ->
        Map.update(inner, target, MapSet.new([caller]), &MapSet.put(&1, caller))
      end)
    end)
  end

  defp union_direct(reverse_adj, mods) do
    Enum.reduce(mods, MapSet.new(), fn mod, acc ->
      MapSet.union(acc, Map.get(reverse_adj, mod, MapSet.new()))
    end)
  end

  defp bfs_reverse(reverse_adj, seed_mods) do
    seed_set = MapSet.new(seed_mods)
    queue = :queue.from_list(seed_mods)
    do_bfs(queue, seed_set, MapSet.new(), reverse_adj)
  end

  defp do_bfs(queue, visited, discovered, reverse_adj) do
    case :queue.out(queue) do
      {{:value, mod}, rest_queue} ->
        neighbors = Map.get(reverse_adj, mod, MapSet.new())

        {next_queue, next_visited, next_discovered} =
          enqueue_neighbors(neighbors, rest_queue, visited, discovered)

        do_bfs(next_queue, next_visited, next_discovered, reverse_adj)

      {:empty, _} ->
        discovered
    end
  end

  defp enqueue_neighbors(neighbors, queue, visited, discovered) do
    Enum.reduce(neighbors, {queue, visited, discovered}, fn dep, {q, vis, disc} ->
      if MapSet.member?(vis, dep) do
        {q, vis, disc}
      else
        {:queue.in(dep, q), MapSet.put(vis, dep), MapSet.put(disc, dep)}
      end
    end)
  end

  # -- Input normalization & git helpers --

  defp normalize_files(files) do
    Enum.map(files, fn f ->
      %{
        path: f |> field_get(:path, "path", "") |> to_string(),
        additions: f |> field_get(:additions, "additions", 0) |> to_int(),
        deletions: f |> field_get(:deletions, "deletions", 0) |> to_int(),
        change_type: f |> field_get(:change_type, "change_type", "MODIFIED") |> to_string(),
        patch: field_get(f, :patch, "patch", nil)
      }
    end)
  end

  defp field_get(map, atom_key, string_key, default) when is_map(map) do
    cond do
      Map.has_key?(map, atom_key) and not is_nil(Map.get(map, atom_key)) ->
        Map.get(map, atom_key)

      Map.has_key?(map, string_key) and not is_nil(Map.get(map, string_key)) ->
        Map.get(map, string_key)

      true ->
        default
    end
  end

  defp to_int(v) when is_integer(v), do: v
  defp to_int(_), do: 0

  defp truthy?(v) when v in [true, "true", 1], do: true
  defp truthy?(_), do: false

  defp parse_name_status(raw) do
    raw
    |> String.split("\n", trim: true)
    |> Map.new(fn line ->
      case String.split(line, "\t") do
        [status, path] -> {path, normalize_git_status(status)}
        [_status, _old_path, new_path] -> {new_path, "RENAMED"}
        _ -> {"", "MODIFIED"}
      end
    end)
    |> Map.delete("")
  end

  defp normalize_git_status("A" <> _), do: "ADDED"
  defp normalize_git_status("D" <> _), do: "DELETED"
  defp normalize_git_status("R" <> _), do: "RENAMED"
  defp normalize_git_status(_), do: "MODIFIED"

  defp parse_numstat(raw, status_map, repo_root, range) do
    raw
    |> String.split("\n", trim: true)
    |> Enum.map(&parse_numstat_line(&1, status_map, repo_root, range))
    |> Enum.reject(&is_nil/1)
  end

  defp parse_numstat_line(line, status_map, repo_root, range) do
    case String.split(line, "\t") do
      [add_str, del_str, path] ->
        %{
          path: path,
          additions: parse_git_count(add_str),
          deletions: parse_git_count(del_str),
          change_type: Map.get(status_map, path, "MODIFIED"),
          patch: maybe_file_patch(path, repo_root, range)
        }

      _ ->
        nil
    end
  end

  defp parse_git_count("-"), do: 0
  defp parse_git_count(str), do: String.to_integer(str)

  defp maybe_file_patch(path, repo_root, range) when path in ["mix.exs", "mix.lock"] do
    case git_cmd(["diff", "--unified=3", range, "--", path], repo_root) do
      {:ok, patch} -> patch
      _ -> nil
    end
  end

  defp maybe_file_patch(_path, _repo_root, _range), do: nil

  defp git_cmd(args, repo_root) do
    case System.cmd("git", args, cd: repo_root, stderr_to_stdout: true) do
      {output, 0} -> {:ok, output}
      {output, code} -> {:error, {:git_failed, code, String.trim(output)}}
    end
  end

  defp truncate_diff(diff, max_chars) do
    if String.length(diff) > max_chars do
      String.slice(diff, 0, max_chars) <> "\n... [diff truncated at #{max_chars} chars] ...\n"
    else
      diff
    end
  end
end
