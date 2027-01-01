defmodule ZaimuTomo.PrGate.BlastRadiusTest do
  use ExUnit.Case, async: true

  alias Mix.Compilers.Elixir, as: CompilerManifest
  alias ZaimuTomo.PrGate.{BlastRadius, DiffAssembler}

  @repo_root Path.expand("../../..", __DIR__)
  @ui "lib/zaimu_tomo_web/live/spending_live/index.ex"
  @cur_t "test/zaimu_tomo/currency_test.exs"

  setup_all do
    {:ok, graph: BlastRadius.build_dependency_graph(@repo_root)}
  end

  describe "AST + compiler reverse-dependency graph on real repo" do
    test "identifies high-fan-in core modules vs low-fan-in leaf LiveViews", %{graph: g} do
      rev_core =
        BlastRadius.reverse_dependents(g, [
          "lib/zaimu_tomo/repo.ex",
          "lib/zaimu_tomo/accounts/scope.ex"
        ])

      assert MapSet.size(rev_core.transitive) >= 15

      rev_leaf = BlastRadius.reverse_dependents(g, [@ui])
      assert MapSet.size(rev_leaf.transitive) <= 2
      assert MapSet.member?(rev_leaf.transitive, "ZaimuTomoWeb.Router")
    end

    test "ranks Currency, Repo, and Accounts.Scope near the top of codebase fan-in", %{graph: g} do
      top_10 = g |> BlastRadius.top_fan_in(10) |> Enum.map(& &1.path)
      top_20 = g |> BlastRadius.top_fan_in(20) |> Enum.map(& &1.path)
      assert "lib/zaimu_tomo/currency.ex" in top_10
      assert "lib/zaimu_tomo/repo.ex" in top_10
      assert "lib/zaimu_tomo/accounts/scope.ex" in top_20
    end
  end

  describe "risk zone classification and fail-closed defaults" do
    test "classifies hard-HITL, gray-zone, fast-path, and unknown paths accurately" do
      expected = [
        {".github/workflows/ci.yml", :safety_net},
        {"credo/checks/no_datetime_term_sort.ex", :safety_net},
        {"priv/repo/migrations/20261207_add.exs", :database_schema},
        {"lib/zaimu_tomo_web/user_auth.ex", :auth_and_security},
        {"config/deploy.yml", :deploy_and_runtime},
        {"lib/zaimu_tomo/accounting.ex", :ledger_and_state_machines},
        {"lib/zaimu_tomo/llm_client.ex", :ai_and_datasets},
        {@ui, :web_and_ui},
        {@cur_t, :tests_only},
        {"README.md", :docs_and_meta},
        {"mix.lock", :lockfile_only},
        {"CHANGELOG.md", :release_manifest},
        {"some/unmapped/new_directory/file.ex", :core_domain}
      ]

      for {path, zone} <- expected, do: assert(BlastRadius.classify_zone(path) == zone)
    end
  end

  describe "diff-content and circuit-breaker analysis" do
    test "allows genuine release-please PRs and blocks sneaky mix.exs deps", %{graph: g} do
      valid = "@@ -4,7 +4,7 @@\n-      version: \"0.5.0\",\n+      version: \"0.5.1\",\n"

      rp_files = [
        f(".release-please-manifest.json", 1, 1, patch: ~s(-  ".": "0.5.0"\n+  ".": "0.5.1")),
        f("CHANGELOG.md", 1, 0, patch: "+release"),
        f("mix.exs", 1, 1, patch: valid)
      ]

      ok =
        analyze(g, "chore(main): release 0.5.1", rp_files,
          author: "app/github-actions",
          is_fork: false
        )

      assert ok.release_please_only? and ok.fast_path_eligible? and
               ok.fast_path_reason == :release_please_only

      assert ok.hard_hitl_reasons == []

      title = "chore(main): release 0.5.1"
      refute analyze(g, title, rp_files, author: "contributor").fast_path_eligible?
      refute analyze(g, title, [hd(rp_files)], author: "github-actions[bot]").fast_path_eligible?

      refute analyze(g, "chore(main): release 0.5.2", rp_files, author: "github-actions[bot]").fast_path_eligible?

      sneaky_files = [
        f(".release-please-manifest.json", 1, 1),
        f("mix.exs", 2, 1, patch: valid <> "+      {:sneaky_pkg, \"~> 1.0\"},\n")
      ]

      sneaky =
        analyze(g, "chore(main): release 0.5.2", sneaky_files, author: "app/github-actions")

      refute sneaky.release_please_only? or sneaky.fast_path_eligible?
      assert :core_domain in sneaky.zones
    end

    test "authorizes configured release-please GitHub App bot slug without ever matching human users",
         %{graph: g} do
      valid = "@@ -4,7 +4,7 @@\n-      version: \"0.9.0\",\n+      version: \"0.10.0\",\n"

      rp_files = [
        f(".release-please-manifest.json", 1, 1, patch: ~s(-  ".": "0.9.0"\n+  ".": "0.10.0")),
        f("CHANGELOG.md", 1, 0, patch: "+release"),
        f("mix.exs", 1, 1, patch: valid)
      ]

      title = "chore(main): release 0.10.0"

      # Unconfigured custom App bot stays off the fast path.
      refute analyze(g, title, rp_files, author: "zaimu-tomo-release[bot]").fast_path_eligible?

      for {slug, author} <- [
            {"zaimu-tomo-release", "zaimu-tomo-release[bot]"},
            {"zaimu-tomo-release", "app/zaimu-tomo-release"},
            {"Zaimu-Tomo-Release[bot]", "zaimu-tomo-release[bot]"},
            {"app/zaimu-tomo-release", "zaimu-tomo-release[bot]"}
          ] do
        facts =
          BlastRadius.analyze(%{title: title, files: rp_files, author: author},
            graph: g,
            release_please_app_slug: slug
          )

        assert facts.release_please_only? and facts.fast_path_eligible? and
                 facts.fast_path_reason == :release_please_only
      end

      # Other bots, invalid slugs, and human logins (even matching the slug) never fast-path.
      for {slug, author} <- [
            {"zaimu-tomo-release", "dependabot[bot]"},
            {"zaimu-tomo-release", "other-app[bot]"},
            {"contributor", "contributor"},
            {"bad slug!", "bad slug![bot]"},
            {"", "zaimu-tomo-release[bot]"}
          ] do
        facts =
          BlastRadius.analyze(%{title: title, files: rp_files, author: author},
            graph: g,
            release_please_app_slug: slug
          )

        refute facts.release_please_only? or facts.fast_path_eligible?
      end
    end

    test "catches major security bumps (PR #159) and dependabot migration slips (PR #175)", %{
      graph: g
    } do
      patch = "- {:bcrypt_elixir, \"~> 3.0\"},\n+ {:bcrypt_elixir, \"~> 4.0\"},"

      pr_159 =
        analyze(
          g,
          "chore(deps): bump bcrypt_elixir from 3.3.2 to 4.0.0",
          [f("mix.exs", 1, 1, patch: patch), f("mix.lock", 1, 1)],
          author: "dependabot"
        )

      assert pr_159.major_or_security_dep_bump? and not pr_159.fast_path_eligible?
      assert "major_or_security_dep_bump" in pr_159.hard_hitl_reasons

      files_175 = [f("mix.lock", 5, 5), f("priv/repo/migrations/20261207173621_widen.exs", 10, 0)]

      pr_175 =
        analyze(g, "chore(deps): bump the patch-and-minor group with 2 updates", files_175,
          author: "dependabot"
        )

      assert not pr_175.fast_path_eligible? and :database_schema in pr_175.hard_hitl_zones
      assert "hard_hitl_zones:database_schema" in pr_175.hard_hitl_reasons
    end

    test "triggers circuit breakers on large prod diffs, 3+ contexts, or high fan-in", %{graph: g} do
      large = analyze(g, "feat: huge ui", [f(@ui, 300, 120)])
      assert "prod_lines_changed=420>=400" in large.hard_hitl_reasons

      cross =
        analyze(g, "fix: cross-ctx", [
          f("lib/zaimu_tomo/documents.ex", 2, 1),
          f("lib/zaimu_tomo/activity.ex", 2, 1),
          f(@ui, 2, 1)
        ])

      assert cross.cross_context_count == 3 and
               "cross_context_count=3>=3" in cross.hard_hitl_reasons
    end

    test "new test files are executable code, even without deletions",
         %{graph: g} do
      added = analyze(g, "test: lock", [f(@cur_t, 162, 0, change_type: "ADDED")])
      refute added.fast_path_eligible?

      config =
        f(@cur_t, 1, 0, change_type: "ADDED", patch: "+ExUnit.configure(exclude: [:integration])")

      refute analyze(g, "test: configure", [config]).fast_path_eligible?
      refute added.significant_test_deletions?

      refute analyze(g, "test: skip", [f(@cur_t, 10, 0, change_type: "MODIFIED")]).fast_path_eligible?

      weak = analyze(g, "test: del", [f(@cur_t, 2, 5, change_type: "MODIFIED")])
      assert not weak.fast_path_eligible? and weak.significant_test_deletions?
    end

    test "requires literal, unique Hex entries and exposes unsummarized evidence", %{graph: g} do
      patch = hex_patch([{"foo", "1.0.0", "1.0.1"}])

      for changed <- [
            String.replace(patch, ~s("d"), "checksum()"),
            String.replace(patch, "[:mix]", "[builder()]"),
            patch <> "\n" <> patch,
            patch <> "\n+++ unexpected",
            ~s(-  "foo": {:git, "old"},\n+  "foo": {:git, "new"},)
          ] do
        file = f("mix.lock", 1, 1, patch: changed)
        refute analyze(g, "deps", [file]).fast_path_eligible?
        evidence = DiffAssembler.assemble_diff([file], %{})
        assert not evidence.diff_complete? or evidence.diff_body =~ changed
      end
    end

    @tag :tmp_dir
    test "Git preserves both risk zones on moves and never clears opaque docs", %{
      tmp_dir: dir,
      graph: g
    } do
      git!(dir, ["init"])
      File.mkdir_p!(Path.join(dir, "test"))
      protected = "test/old_invariants_test.exs"
      File.write!(Path.join(dir, protected), "test\n")
      snapshot(dir)
      git!(dir, ["mv", protected, "test/new_test.exs"])
      snapshot(dir)
      assert {:ok, moved} = BlastRadius.collect_from_git(dir, "HEAD~1", "HEAD")
      assert :safety_net in BlastRadius.analyze(moved, graph: g).hard_hitl_zones
      assert moved.diff_complete?

      File.write!(Path.join(dir, "README.md"), <<0, 1>>)
      snapshot(dir)
      assert {:ok, binary} = BlastRadius.collect_from_git(dir, "HEAD~1", "HEAD")
      assert binary.diff_omitted_files == ["README.md"]
      refute binary.diff_complete?
      refute BlastRadius.analyze(binary, graph: g).fast_path_eligible?
    end

    @tag :tmp_dir
    test "stacked PR uses the parent graph without loading its code", %{tmp_dir: dir} do
      File.mkdir_p!(Path.join(dir, "lib"))
      git!(dir, ["init"])
      target = Path.join(dir, "lib/parent.ex")
      File.write!(target, "defmodule ZaimuTomo.Parent do\n  raise :never_run\nend")
      users = Path.join(dir, "lib/users.ex")

      File.write!(
        users,
        Enum.map_join(
          1..15,
          "\n",
          &"defmodule ZaimuTomo.User#{&1} do\n  alias ZaimuTomo.Parent\nend"
        )
      )

      snapshot(dir)
      File.write!(target, "\n# change", [:append])
      snapshot(dir)
      File.rm!(users)
      snapshot(dir)

      assert {:ok, verdict} =
               ZaimuTomo.PrGate.run_git(
                 repo_root: dir,
                 base: "HEAD~2",
                 head: "HEAD~1",
                 dry_run: true
               )

      assert verdict.tier == :hard_hitl
      assert verdict.facts.transitive_dependents_count == 15
    end

    test "summarizes Hex package version deltas from mix.lock patches" do
      patch = hex_patch([{"req_llm", "1.30.0", "1.31.0"}, {"ssl_verify_fun", "1.1.8", "1.1.9"}])
      ecto_patch = hex_patch([{"ecto", "3.14.3", "3.15.0"}, {"foo", "3.14.3", "3.14.2"}])

      assert BlastRadius.summarize_lockfile_patch(patch) ==
               "  req_llm: 1.30.0 -> 1.31.0 (minor)\n  ssl_verify_fun: 1.1.8 -> 1.1.9 (patch)"

      assert BlastRadius.summarize_lockfile_patch(ecto_patch) ==
               "  ecto: 3.14.3 -> 3.15.0 (minor)\n  foo: 3.14.3 -> 3.14.2 (downgrade)"

      assert BlastRadius.summarize_lockfile_patch(nil) == ""
    end

    @tag :tmp_dir
    test "collects diffs cleanly from local git history", %{tmp_dir: dir} do
      File.mkdir_p!(Path.join(dir, "lib"))
      git!(dir, ["init"])
      git!(dir, ["config", "user.name", "Test"])
      git!(dir, ["config", "user.email", "test@example.com"])
      commit_sample(dir, 1, "0.5.0", "aaa", "bbb", "init")
      commit_sample(dir, 2, "0.5.1", "ccc", "ddd", "bump")

      assert {:ok, ctx} = BlastRadius.collect_from_git(dir, "HEAD~1", "HEAD")
      paths = Enum.map(ctx.files, & &1.path)
      assert "lib/sample.ex" in paths and "mix.lock" in paths

      assert ctx.diff_body =~ "lib/sample.ex" and
               ctx.diff_body =~ "--- mix.lock (summarized package version deltas)"

      assert ctx.diff_body =~ "  req: 0.5.0 -> 0.5.1 (patch)"
      assert ctx.diff_complete? and not ctx.diff_truncated?
    end
  end

  describe "Finding #1: positive-proof lockfile delta classification" do
    test "blocks sensitive advisories, minor bumps, unparseable lines, and npm lockfiles; allows pure safe patches",
         %{graph: g} do
      adv =
        hex_patch([
          {"db_connection", "2.8.1", "2.8.2"},
          {"phoenix", "1.8.3", "1.8.5"},
          {"phoenix_live_view", "1.1.24", "1.1.28"}
        ])

      ecto = hex_patch([{"ecto", "3.14.3", "3.15.0"}, {"postgrex", "0.22.4", "0.23.0"}])

      git_d =
        ~s(-  "custom": {:git, "https://example.com/r.git", "a", []},\n+  "custom": {:git, "https://example.com/r.git", "b", []},\n)

      blocked = [
        {"phoenix + live_view + db_connection", adv, true},
        {"plug advisory", hex_patch([{"plug", "1.18.0", "1.18.1"}]), true},
        {"ecto + postgrex", ecto, true},
        {"decimal minor", hex_patch([{"decimal", "3.1.1", "3.2.0"}]), false},
        {"git dep", git_d, false},
        {"missing patch", nil, false}
      ]

      for {label, patch, exp_sec?} <- blocked do
        facts = analyze(g, "deps: #{label}", [f("mix.lock", 2, 2, patch: patch)])
        assert facts.major_or_security_dep_bump? == exp_sec?
        refute facts.fast_path_eligible?
      end

      npm = analyze(g, "npm", [f("assets/package-lock.json", 10, 10, patch: "ok")])
      refute npm.fast_path_eligible? or npm.diff_complete?

      safe =
        analyze(g, "bump lazy_html", [
          f("mix.lock", 1, 1, patch: hex_patch([{"lazy_html", "0.1.14", "0.1.16"}]))
        ])

      assert not safe.major_or_security_dep_bump? and safe.fast_path_eligible? and
               safe.fast_path_reason == :lockfile_patch_bump
    end
  end

  describe "Finding #2: remote-call AST walker and compiler-manifest graph" do
    test "recovers Worker -> TypeSafeVerification edge in both AST-only and compiler modes", %{
      graph: g
    } do
      ast_only = BlastRadius.build_dependency_graph(@repo_root, include_compiler_manifest: false)

      for graph <- [ast_only, g] do
        rev_v =
          BlastRadius.reverse_dependents(graph, ["lib/zaimu_tomo/type_safe_verification.ex"])

        rev_c = BlastRadius.reverse_dependents(graph, ["lib/zaimu_tomo/type_safe_client.ex"])
        assert MapSet.member?(rev_v.transitive, "ZaimuTomo.DocumentProcessing.Worker")
        assert MapSet.size(rev_v.transitive) >= 15 and MapSet.size(rev_c.transitive) >= 15
      end

      assert g
             |> BlastRadius.reverse_dependents([
               "lib/zaimu_tomo_web/components/core_components.ex"
             ])
             |> Map.fetch!(:transitive)
             |> MapSet.size() >= 15
    end

    test "agrees with Mix compiler manifest for all lib/*.ex application dependencies", %{
      graph: g
    } do
      manifest = Path.join(Mix.Project.manifest_path(), "compile.elixir")

      if File.exists?(manifest) do
        {_mods, sources} = CompilerManifest.read_manifest(manifest)

        missing =
          for {file, tuple} <- sources,
              is_binary(file) and String.starts_with?(file, "lib/") and elem(tuple, 0) == :source,
              caller_mod <- List.wrap(elem(tuple, tuple_size(tuple) - 1)),
              caller = mod_name(caller_mod),
              caller != "",
              idx <- [4, 5, 6],
              dep_mod <- List.wrap(elem(tuple, idx)),
              dep = mod_name(dep_mod),
              (dep in ["ZaimuTomo", "ZaimuTomoWeb"] or
                 String.starts_with?(dep, ["ZaimuTomo.", "ZaimuTomoWeb."])) and
                dep != caller,
              not MapSet.member?(Map.get(g.dependencies, caller, MapSet.new()), dep),
              do: {file, caller, dep}

        assert missing == []
      end
    end
  end

  describe "Finding #4 & #5: diff completeness priority and :test_infra Hard-HITL" do
    test "prioritizes prod and test patches ahead of docs and keeps marker on truncation" do
      files = [
        f("docs/huge_guide.md", 1500, 0,
          patch: "@@ -1 +1 @@\n" <> String.duplicate("+doc line\n", 1_500)
        ),
        f("lib/zaimu_tomo_web/live/spending_live/index.ex", 1, 0,
          patch: "@@ -1 +1 @@\n+  def fix, do: :ok\n"
        ),
        f("test/zaimu_tomo/spending_test.exs", 1, 0,
          patch: "@@ -1 +1 @@\n+  test \"ok\", do: assert true\n"
        )
      ]

      zones = Map.new(files, &{&1.path, BlastRadius.classify_zone(&1.path)})
      full = DiffAssembler.assemble_diff(files, zones, 32_000)
      assert full.diff_complete? and not full.diff_truncated? and full.diff_omitted_files == []

      {p, _} = :binary.match(full.diff_body, "--- lib/zaimu_tomo_web/live/spending_live/index.ex")
      {t, _} = :binary.match(full.diff_body, "--- test/zaimu_tomo/spending_test.exs")
      {d, _} = :binary.match(full.diff_body, "--- docs/huge_guide.md")
      assert p < t and t < d

      tiny = DiffAssembler.assemble_diff(files, zones, 400)
      assert not tiny.diff_complete? and tiny.diff_truncated?
      assert "docs/huge_guide.md" in tiny.diff_omitted_files
      assert tiny.diff_sent_chars <= 400 and tiny.diff_body =~ "[TRUNCATED:"
    end

    test "classifies shared test config/helpers/fixtures as :test_infra hard-HITL and keeps off fast path",
         %{graph: g} do
      for path <-
            ~w(config/test.exs test/test_helper.exs test/support/data_case.ex test/e2e/fixtures/sample.json) do
        assert BlastRadius.classify_zone(path) == :test_infra
        facts = analyze(g, "test infra", [f(path, 15, 0, change_type: "ADDED")])
        refute facts.fast_path_eligible?

        assert :test_infra in facts.hard_hitl_zones and
                 "hard_hitl_zones:test_infra" in facts.hard_hitl_reasons
      end
    end
  end

  defp f(path, add, del, extra \\ []),
    do: Map.merge(%{path: path, additions: add, deletions: del}, Map.new(extra))

  defp analyze(g, title, files, extra \\ []),
    do: BlastRadius.analyze(Map.merge(%{title: title, files: files}, Map.new(extra)), graph: g)

  defp hex_patch(bumps) do
    Enum.map_join(bumps, "\n", fn {pkg, from, to} ->
      ~s(-  "#{pkg}": {:hex, :#{pkg}, "#{from}", "a", [:mix], [], "hexpm", "b"},\n+  "#{pkg}": {:hex, :#{pkg}, "#{to}", "c", [:mix], [], "hexpm", "d"},)
    end)
  end

  defp mod_name(mod) when is_atom(mod) do
    case Atom.to_string(mod) do
      "Elixir." <> rest -> rest
      _ -> ""
    end
  end

  defp mod_name(_), do: ""

  defp snapshot(dir) do
    git!(dir, ["add", "."])

    git!(dir, [
      "-c",
      "user.name=Test",
      "-c",
      "user.email=test@example.com",
      "commit",
      "-m",
      "snapshot"
    ])
  end

  defp commit_sample(dir, val, ver, h1, h2, msg) do
    File.write!(
      Path.join(dir, "lib/sample.ex"),
      "defmodule Sample do\n  def v, do: #{val}\nend\n"
    )

    File.write!(
      Path.join(dir, "mix.lock"),
      ~s(%{\n  "req": {:hex, :req, "#{ver}", "#{h1}", [:mix], [], "hexpm", "#{h2}"},\n}\n)
    )

    git!(dir, ["add", "."])
    git!(dir, ["commit", "-m", msg])
  end

  defp git!(dir, args), do: System.cmd("git", args, cd: dir, stderr_to_stdout: true) |> elem(0)
end
