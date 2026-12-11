defmodule ZaimuTomo.PrGate.BlastRadius do
  @moduledoc """
  Deterministic static analysis of pull request blast radius, risk zones,
  structured dependency bumps, diff completeness, and Elixir module reverse
  dependencies.

  All classification and boundary rules here are monotonic and authoritative:
  hard-HITL flags produced by this module cannot be downgraded by downstream
  AI decision or critic models.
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

  @git_safe_prefix ["--no-pager", "-c", "core.hooksPath=/dev/null", "-c", "diff.external="]
  @git_diff_flags ["--no-ext-diff", "--no-textconv"]

  @type zone ::
          :safety_net
          | :database_schema
          | :auth_and_security
          | :deploy_and_runtime
          | :ledger_and_state_machines
          | :ai_and_datasets
          | :web_and_ui
          | :core_domain
          | :test_infra
          | :tests_only
          | :docs_and_meta
          | :lockfile_only
          | :release_manifest

  @doc "Builds the combined AST + compiler module dependency graph across `lib/**/*.ex`."
  @spec build_dependency_graph(Path.t(), keyword()) :: DependencyGraph.graph()
  def build_dependency_graph(repo_root \\ ".", opts \\ []) do
    DependencyGraph.build_dependency_graph(repo_root, opts)
  end

  @doc "Computes direct and hub-bounded transitive reverse dependents for `changed_files`."
  @spec reverse_dependents(DependencyGraph.graph(), [String.t()]) :: map()
  def reverse_dependents(graph, changed_files) do
    DependencyGraph.reverse_dependents(graph, changed_files)
  end

  @doc "Returns the top `limit` production files ranked by transitive fan-in."
  @spec top_fan_in(DependencyGraph.graph(), pos_integer()) :: [map()]
  def top_fan_in(graph, limit \\ 10) do
    DependencyGraph.top_fan_in(graph, limit)
  end

  @doc "Parses a `mix.lock` unified diff patch into structured per-package deltas."
  @spec parse_lockfile_deltas(String.t() | nil) ::
          {:ok, %{deltas: [DependencyDiff.delta()], unparseable_lines: non_neg_integer()}}
          | {:error, :missing_patch}
  def parse_lockfile_deltas(patch), do: DependencyDiff.parse_lockfile_deltas(patch)

  @doc "Summarizes Hex package version deltas from a `mix.lock` unified diff patch."
  @spec summarize_lockfile_patch(String.t() | nil) :: String.t()
  def summarize_lockfile_patch(patch), do: DependencyDiff.summarize_lockfile_patch(patch)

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
      {:test_infra, &test_infra_path?/1},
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
    diff_info = compute_diff_completeness(pr_input, files, zones_by_file, opts)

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
      significant_test_deletions?: metrics.test_lines_deleted > @test_deletion_fast_path_limit,
      diff_complete?: diff_info.diff_complete?,
      diff_truncated?: diff_info.diff_truncated?,
      diff_omitted_files: diff_info.diff_omitted_files,
      diff_original_chars: diff_info.diff_original_chars,
      diff_sent_chars: diff_info.diff_sent_chars
    }
  end

  @doc "Collects changed file stats, dependency patches, and priority-assembled diff from git."
  @spec collect_from_git(Path.t(), String.t(), String.t(), pos_integer()) ::
          {:ok, map()} | {:error, term()}
  def collect_from_git(
        repo_root,
        base,
        head,
        max_diff_chars \\ DiffAssembler.default_max_diff_chars()
      ) do
    range = "#{base}...#{head}"

    with {:ok, numstat_raw} <- git_diff(["--numstat", range], repo_root),
         {:ok, status_raw} <- git_diff(["--name-status", range], repo_root),
         {:ok, diff_raw} <-
           git_diff(
             ["--unified=3", range, "--", ".", ":!mix.lock", ":!assets/package-lock.json"],
             repo_root
           ) do
      status_map = parse_name_status(status_raw)
      patch_map = split_unified_diff(diff_raw)
      files = parse_numstat(numstat_raw, status_map, patch_map, repo_root, range)
      zones_by_file = Map.new(files, &{&1.path, classify_zone(&1.path)})
      assembled = DiffAssembler.assemble_diff(files, zones_by_file, max_diff_chars)

      {:ok, Map.put(assembled, :files, files)}
    end
  end

  # -- Diff completeness & metrics --

  defp compute_diff_completeness(pr_input, files, zones_by_file, opts) do
    max_chars = Keyword.get(opts, :max_diff_chars, DiffAssembler.default_max_diff_chars())
    explicit_complete = field_get(pr_input, :diff_complete?, "diff_complete", nil)

    cond do
      is_boolean(explicit_complete) ->
        diff_body = to_string(field_get(pr_input, :diff_body, "diff_body", ""))

        %{
          diff_complete?: explicit_complete,
          diff_truncated?:
            truthy?(field_get(pr_input, :diff_truncated?, "diff_truncated", false)),
          diff_omitted_files: field_get(pr_input, :diff_omitted_files, "diff_omitted_files", []),
          diff_original_chars:
            field_get(
              pr_input,
              :diff_original_chars,
              "diff_original_chars",
              String.length(diff_body)
            ),
          diff_sent_chars:
            field_get(pr_input, :diff_sent_chars, "diff_sent_chars", String.length(diff_body))
        }

      Enum.any?(files, &(is_binary(&1.patch) and &1.patch != "")) ->
        DiffAssembler.assemble_diff(files, zones_by_file, max_chars)

      true ->
        diff_body = to_string(field_get(pr_input, :diff_body, "diff_body", ""))
        len = String.length(diff_body)
        too_long? = len > max_chars

        %{
          diff_complete?: not too_long?,
          diff_truncated?: too_long?,
          diff_omitted_files: if(too_long?, do: ["diff_body"], else: []),
          diff_original_chars: len,
          diff_sent_chars: min(len, max_chars)
        }
    end
  end

  defp compute_metrics(files, zones_by_file, title, author, graph) do
    paths = Enum.map(files, & &1.path)
    prod_files = Enum.filter(files, &prod_file?(&1.path, zones_by_file[&1.path]))
    test_files = Enum.filter(files, &(zones_by_file[&1.path] == :tests_only))
    contexts = prod_contexts(prod_files)
    rev_deps = reverse_dependents(graph, paths)

    %{
      release_please_only?: release_please_only?(files, title, author),
      major_or_sec_bump?: DependencyDiff.major_or_security_dep_bump?(files, title),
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

  defp test_infra_path?(path) do
    path in ["config/test.exs", "test/test_helper.exs"] or
      String.starts_with?(path, "test/support/") or
      String.starts_with?(path, "test/e2e/fixtures/")
  end

  defp tests_only_path?(path) do
    String.starts_with?(path, "test/") and
      (String.ends_with?(path, "_test.exs") or String.ends_with?(path, "_test.mjs"))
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

  # -- Release-Please check --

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
    changed_lines = DependencyDiff.diff_changed_lines(patch)

    changed_lines != [] and
      Enum.all?(changed_lines, &Regex.match?(~r/^[+-]\s*version:\s*"[^"]+",?\s*$/, &1))
  end

  defp version_only_mix_exs_change?(mix_exs, title, author) do
    mix_exs.additions <= 1 and mix_exs.deletions <= 1 and
      String.starts_with?(title, "chore(") and
      MapSet.member?(@release_please_authors, author)
  end

  # -- Hard reasons & Tier-0 fast paths --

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

      positive_lockfile_patch_bump?(m) ->
        {true, :lockfile_patch_bump}

      additive_new_tests_only?(zones, m) ->
        {true, :additive_tests_only}

      true ->
        {false, nil}
    end
  end

  defp positive_lockfile_patch_bump?(%{files: [%{path: "mix.lock", patch: patch}]} = m) do
    not m.major_or_sec_bump? and
      m.total_lines_changed <= @lockfile_patch_max_lines and
      DependencyDiff.patch_only_non_sensitive_lockfile?(patch)
  end

  defp positive_lockfile_patch_bump?(_m), do: false

  defp additive_new_tests_only?(zones, m) do
    Enum.all?(zones, &(&1 in [:tests_only, :docs_and_meta])) and
      Enum.any?(zones, &(&1 == :tests_only)) and
      m.test_lines_deleted == 0 and
      all_tests_newly_added?(m.files, m.zones_by_file)
  end

  defp all_tests_newly_added?(files, zones_by_file) do
    files
    |> Enum.filter(&(zones_by_file[&1.path] == :tests_only))
    |> Enum.all?(&(&1.change_type == "ADDED"))
  end

  defp prod_file?(path, zone) do
    zone not in [:tests_only, :test_infra, :docs_and_meta, :lockfile_only, :release_manifest] and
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

  # -- Input normalization & hardened git helpers --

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

  defp split_unified_diff(""), do: %{}

  defp split_unified_diff(diff_raw) do
    Regex.split(~r/(?=^diff --git )/m, diff_raw, trim: true)
    |> Enum.reduce(%{}, fn block, acc ->
      case Regex.run(~r/\Adiff --git "?a\/.+?"? "?b\/([^\n"]+)"?\n/, block) do
        [_, path] -> Map.put(acc, path, block)
        _ -> acc
      end
    end)
  end

  defp parse_numstat(raw, status_map, patch_map, repo_root, range) do
    raw
    |> String.split("\n", trim: true)
    |> Enum.map(&parse_numstat_line(&1, status_map, patch_map, repo_root, range))
    |> Enum.reject(&is_nil/1)
  end

  defp parse_numstat_line(line, status_map, patch_map, repo_root, range) do
    case String.split(line, "\t") do
      [add_str, del_str, path] ->
        add = parse_git_count(add_str)
        del = parse_git_count(del_str)

        %{
          path: path,
          additions: add,
          deletions: del,
          change_type: Map.get(status_map, path, "MODIFIED"),
          patch: resolve_file_patch(path, add + del, patch_map, repo_root, range)
        }

      _ ->
        nil
    end
  end

  defp parse_git_count("-"), do: 0
  defp parse_git_count(str), do: String.to_integer(str)

  defp resolve_file_patch(path, _changes, _patch_map, repo_root, range)
       when path in ["mix.exs", "mix.lock"] do
    fetch_single_patch(path, repo_root, range)
  end

  defp resolve_file_patch("assets/package-lock.json", _changes, _patch_map, _repo_root, _range),
    do: nil

  defp resolve_file_patch(path, changes, patch_map, repo_root, range) do
    case Map.get(patch_map, path) do
      patch when is_binary(patch) and patch != "" -> patch
      _ when changes > 0 -> fetch_single_patch(path, repo_root, range)
      _ -> nil
    end
  end

  defp fetch_single_patch(path, repo_root, range) do
    case git_diff(["--unified=3", range, "--", path], repo_root) do
      {:ok, patch} -> patch
      _ -> nil
    end
  end

  defp git_diff(args, repo_root) do
    full_args = @git_safe_prefix ++ ["diff"] ++ @git_diff_flags ++ args

    case System.cmd("git", full_args, cd: repo_root, stderr_to_stdout: true) do
      {output, 0} -> {:ok, output}
      {output, code} -> {:error, {:git_failed, code, String.trim(output)}}
    end
  end
end
