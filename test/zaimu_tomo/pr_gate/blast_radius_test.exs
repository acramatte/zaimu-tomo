defmodule ZaimuTomo.PrGate.BlastRadiusTest do
  use ExUnit.Case, async: true

  alias Mix.Compilers.Elixir, as: CompilerManifest
  alias ZaimuTomo.PrGate.BlastRadius
  alias ZaimuTomo.PrGate.DiffAssembler

  @repo_root Path.expand("../../..", __DIR__)

  setup_all do
    {:ok, graph: BlastRadius.build_dependency_graph(@repo_root)}
  end

  describe "AST reverse-dependency graph on real repo" do
    test "identifies high-fan-in core modules vs low-fan-in leaf LiveViews", %{graph: graph} do
      rev_core =
        BlastRadius.reverse_dependents(graph, [
          "lib/zaimu_tomo/repo.ex",
          "lib/zaimu_tomo/accounts/scope.ex"
        ])

      assert MapSet.size(rev_core.transitive) >= 15

      rev_leaf =
        BlastRadius.reverse_dependents(graph, [
          "lib/zaimu_tomo_web/live/spending_live/index.ex"
        ])

      assert MapSet.size(rev_leaf.transitive) <= 2
      assert MapSet.member?(rev_leaf.transitive, "ZaimuTomoWeb.Router")
    end

    test "ranks Currency, Repo, and Accounts.Scope near the top of codebase fan-in", %{
      graph: graph
    } do
      top_10 = BlastRadius.top_fan_in(graph, 10) |> Enum.map(& &1.path)
      top_20 = BlastRadius.top_fan_in(graph, 20) |> Enum.map(& &1.path)

      assert "lib/zaimu_tomo/currency.ex" in top_10
      assert "lib/zaimu_tomo/repo.ex" in top_10
      assert "lib/zaimu_tomo/accounts/scope.ex" in top_20
    end
  end

  describe "risk zone classification and fail-closed defaults" do
    test "classifies hard-HITL, gray-zone, fast-path, and unknown paths accurately" do
      assert BlastRadius.classify_zone(".github/workflows/ci.yml") == :safety_net
      assert BlastRadius.classify_zone("credo/checks/no_datetime_term_sort.ex") == :safety_net

      assert BlastRadius.classify_zone("priv/repo/migrations/20261207_add.exs") ==
               :database_schema

      assert BlastRadius.classify_zone("lib/zaimu_tomo_web/user_auth.ex") == :auth_and_security
      assert BlastRadius.classify_zone("config/deploy.yml") == :deploy_and_runtime

      assert BlastRadius.classify_zone("lib/zaimu_tomo/accounting.ex") ==
               :ledger_and_state_machines

      assert BlastRadius.classify_zone("lib/zaimu_tomo/llm_client.ex") == :ai_and_datasets

      assert BlastRadius.classify_zone("lib/zaimu_tomo_web/live/spending_live/index.ex") ==
               :web_and_ui

      assert BlastRadius.classify_zone("test/zaimu_tomo/currency_test.exs") == :tests_only
      assert BlastRadius.classify_zone("README.md") == :docs_and_meta
      assert BlastRadius.classify_zone("mix.lock") == :lockfile_only
      assert BlastRadius.classify_zone("CHANGELOG.md") == :release_manifest
      assert BlastRadius.classify_zone("some/unmapped/new_directory/file.ex") == :core_domain
    end
  end

  describe "diff-content and circuit-breaker analysis" do
    test "allows genuine release-please PRs onto Tier-0 fast path", %{graph: graph} do
      facts =
        BlastRadius.analyze(
          %{
            title: "chore(main): release 0.5.1",
            author: "app/github-actions",
            is_fork: false,
            files: [
              %{path: ".release-please-manifest.json", additions: 1, deletions: 1},
              %{path: "CHANGELOG.md", additions: 7, deletions: 0},
              %{
                path: "mix.exs",
                additions: 1,
                deletions: 1,
                patch: """
                @@ -4,7 +4,7 @@
                       app: :zaimu_tomo,
                -      version: "0.5.0",
                +      version: "0.5.1",
                       elixir: "~> 1.15",
                """
              }
            ]
          },
          graph: graph
        )

      assert facts.release_please_only?
      assert facts.fast_path_eligible?
      assert facts.fast_path_reason == :release_please_only
      assert facts.hard_hitl_reasons == []
    end

    test "blocks sneaky mix.exs dependency change disguised as a release PR", %{graph: graph} do
      facts =
        BlastRadius.analyze(
          %{
            title: "chore(main): release 0.5.2",
            author: "app/github-actions",
            is_fork: false,
            files: [
              %{path: ".release-please-manifest.json", additions: 1, deletions: 1},
              %{
                path: "mix.exs",
                additions: 2,
                deletions: 1,
                patch: """
                @@ -60,3 +60,4 @@
                -      version: "0.5.0",
                +      version: "0.5.2",
                +      {:sneaky_pkg, "~> 1.0"},
                """
              }
            ]
          },
          graph: graph
        )

      refute facts.release_please_only?
      refute facts.fast_path_eligible?
      assert :core_domain in facts.zones
    end

    test "catches major security dependency bumps (PR #159) and dependabot migration slips (PR #175)",
         %{graph: graph} do
      pr_159 =
        BlastRadius.analyze(
          %{
            title: "chore(deps): bump bcrypt_elixir from 3.3.2 to 4.0.0",
            author: "dependabot",
            files: [
              %{
                path: "mix.exs",
                additions: 1,
                deletions: 1,
                patch: """
                @@ -62,1 +62,1 @@
                -      {:bcrypt_elixir, "~> 3.0"},
                +      {:bcrypt_elixir, "~> 4.0"},
                """
              },
              %{path: "mix.lock", additions: 1, deletions: 1}
            ]
          },
          graph: graph
        )

      assert pr_159.major_or_security_dep_bump?
      refute pr_159.fast_path_eligible?
      assert "major_or_security_dep_bump" in pr_159.hard_hitl_reasons

      pr_175 =
        BlastRadius.analyze(
          %{
            title: "chore(deps): bump the patch-and-minor group with 2 updates",
            author: "dependabot",
            files: [
              %{path: "mix.lock", additions: 5, deletions: 5},
              %{
                path:
                  "priv/repo/migrations/20261207173621_widen_review_decision_text_columns.exs",
                additions: 10,
                deletions: 0
              }
            ]
          },
          graph: graph
        )

      refute pr_175.fast_path_eligible?
      assert :database_schema in pr_175.hard_hitl_zones
      assert "hard_hitl_zones:database_schema" in pr_175.hard_hitl_reasons
    end

    test "triggers circuit breakers on large prod diffs, 3+ contexts, or high AST fan-in", %{
      graph: graph
    } do
      large =
        BlastRadius.analyze(
          %{
            title: "feat: huge ui update",
            files: [
              %{
                path: "lib/zaimu_tomo_web/live/spending_live/index.ex",
                additions: 300,
                deletions: 120
              }
            ]
          },
          graph: graph
        )

      assert "prod_lines_changed=420>=400" in large.hard_hitl_reasons

      cross_ctx =
        BlastRadius.analyze(
          %{
            title: "fix: small cross-context change",
            files: [
              %{path: "lib/zaimu_tomo/documents.ex", additions: 2, deletions: 1},
              %{path: "lib/zaimu_tomo/activity.ex", additions: 2, deletions: 1},
              %{
                path: "lib/zaimu_tomo_web/live/spending_live/index.ex",
                additions: 2,
                deletions: 1
              }
            ]
          },
          graph: graph
        )

      assert cross_ctx.cross_context_count == 3
      assert "cross_context_count=3>=3" in cross_ctx.hard_hitl_reasons
    end

    test "allows strictly 0-deletion newly added test PRs on fast path and rejects modified tests or deletions",
         %{graph: graph} do
      additive =
        BlastRadius.analyze(
          %{
            title: "test: cover terminal-write row lock",
            files: [
              %{
                path: "test/zaimu_tomo/currency_test.exs",
                change_type: "ADDED",
                additions: 162,
                deletions: 0
              }
            ]
          },
          graph: graph
        )

      assert additive.fast_path_eligible?
      assert additive.fast_path_reason == :additive_tests_only
      refute additive.significant_test_deletions?

      modified_zero =
        BlastRadius.analyze(
          %{
            title: "test: modify existing assertions without deleting lines",
            files: [
              %{
                path: "test/zaimu_tomo/currency_test.exs",
                change_type: "MODIFIED",
                additions: 10,
                deletions: 0
              }
            ]
          },
          graph: graph
        )

      refute modified_zero.fast_path_eligible?

      weakening =
        BlastRadius.analyze(
          %{
            title: "test: tweak assertions",
            files: [
              %{
                path: "test/zaimu_tomo/currency_test.exs",
                change_type: "MODIFIED",
                additions: 2,
                deletions: 5
              }
            ]
          },
          graph: graph
        )

      refute weakening.fast_path_eligible?
      assert weakening.significant_test_deletions?
    end

    test "summarizes Hex package version deltas from mix.lock patches" do
      patch = """
      -  "req_llm": {:hex, :req_llm, "1.30.0", "aaa", [:mix], [], "hexpm", "bbb"},
      +  "req_llm": {:hex, :req_llm, "1.31.0", "ccc", [:mix], [], "hexpm", "ddd"},
      -  "ssl_verify_fun": {:hex, :ssl_verify_fun, "1.1.8", "eee", [:make], [], "hexpm", "fff"},
      +  "ssl_verify_fun": {:hex, :ssl_verify_fun, "1.1.9", "ggg", [:make], [], "hexpm", "hhh"},
      """

      summary = BlastRadius.summarize_lockfile_patch(patch)

      assert summary ==
               "  req_llm: 1.30.0 -> 1.31.0 (minor)\n  ssl_verify_fun: 1.1.8 -> 1.1.9 (patch)"

      assert BlastRadius.summarize_lockfile_patch(nil) == ""
    end

    @tag :tmp_dir
    test "collects diffs cleanly from local git history", %{tmp_dir: tmp_dir} do
      File.mkdir_p!(Path.join(tmp_dir, "lib"))
      sample_file = Path.join(tmp_dir, "lib/sample.ex")
      lock_file = Path.join(tmp_dir, "mix.lock")

      git!(tmp_dir, ["init"])
      git!(tmp_dir, ["config", "user.name", "Test"])
      git!(tmp_dir, ["config", "user.email", "test@example.com"])

      File.write!(sample_file, "defmodule Sample do\n  def v, do: 1\nend\n")

      File.write!(
        lock_file,
        ~s(%{\n  "req": {:hex, :req, "0.5.0", "aaa", [:mix], [], "hexpm", "bbb"},\n}\n)
      )

      git!(tmp_dir, ["add", "."])
      git!(tmp_dir, ["commit", "-m", "initial commit"])

      File.write!(sample_file, "defmodule Sample do\n  def v, do: 2\nend\n")

      File.write!(
        lock_file,
        ~s(%{\n  "req": {:hex, :req, "0.5.1", "ccc", [:mix], [], "hexpm", "ddd"},\n}\n)
      )

      git!(tmp_dir, ["add", "."])
      git!(tmp_dir, ["commit", "-m", "bump req"])

      assert {:ok, git_ctx} = BlastRadius.collect_from_git(tmp_dir, "HEAD~1", "HEAD")
      paths = Enum.map(git_ctx.files, & &1.path)
      assert "lib/sample.ex" in paths
      assert "mix.lock" in paths
      assert git_ctx.diff_body =~ "lib/sample.ex"
      assert git_ctx.diff_body =~ "--- mix.lock (summarized package version deltas)"
      assert git_ctx.diff_body =~ "  req: 0.5.0 -> 0.5.1 (patch)"
      assert git_ctx.diff_complete?
      refute git_ctx.diff_truncated?
    end
  end

  describe "Finding #1: positive-proof lockfile delta classification" do
    test "blocks sensitive advisory patch updates (Phoenix/LiveView, Plug, DBConnection)", %{
      graph: graph
    } do
      phoenix_patch = """
      -  "db_connection": {:hex, :db_connection, "2.8.1", "a", [:mix], [], "hexpm", "b"},
      +  "db_connection": {:hex, :db_connection, "2.8.2", "c", [:mix], [], "hexpm", "d"},
      -  "phoenix": {:hex, :phoenix, "1.8.3", "e", [:mix], [], "hexpm", "f"},
      +  "phoenix": {:hex, :phoenix, "1.8.5", "g", [:mix], [], "hexpm", "h"},
      -  "phoenix_live_view": {:hex, :phoenix_live_view, "1.1.24", "i", [:mix], [], "hexpm", "j"},
      +  "phoenix_live_view": {:hex, :phoenix_live_view, "1.1.28", "k", [:mix], [], "hexpm", "l"},
      """

      phoenix_facts =
        BlastRadius.analyze(
          %{
            title: "chore(deps): bump phoenix and live_view advisories",
            files: [%{path: "mix.lock", additions: 3, deletions: 3, patch: phoenix_patch}]
          },
          graph: graph
        )

      assert phoenix_facts.major_or_security_dep_bump?
      refute phoenix_facts.fast_path_eligible?

      plug_patch = """
      -  "plug": {:hex, :plug, "1.18.0", "a", [:mix], [], "hexpm", "b"},
      +  "plug": {:hex, :plug, "1.18.1", "c", [:mix], [], "hexpm", "d"},
      """

      plug_facts =
        BlastRadius.analyze(
          %{
            title: "chore(deps): bump plug",
            files: [%{path: "mix.lock", additions: 1, deletions: 1, patch: plug_patch}]
          },
          graph: graph
        )

      assert plug_facts.major_or_security_dep_bump?
      refute plug_facts.fast_path_eligible?
    end

    test "blocks minor bumps (Ecto 3.14.3 -> 3.15.0, decimal 3.1.1 -> 3.2.0), unparseable lines, and npm lockfiles",
         %{graph: graph} do
      ecto_patch = """
      -  "ecto": {:hex, :ecto, "3.14.3", "a", [:mix], [], "hexpm", "b"},
      +  "ecto": {:hex, :ecto, "3.15.0", "c", [:mix], [], "hexpm", "d"},
      -  "postgrex": {:hex, :postgrex, "0.22.4", "e", [:mix], [], "hexpm", "f"},
      +  "postgrex": {:hex, :postgrex, "0.23.0", "g", [:mix], [], "hexpm", "h"},
      """

      ecto_facts =
        BlastRadius.analyze(
          %{
            title: "chore(deps): bump ecto and postgrex",
            files: [%{path: "mix.lock", additions: 2, deletions: 2, patch: ecto_patch}]
          },
          graph: graph
        )

      assert ecto_facts.major_or_security_dep_bump?
      refute ecto_facts.fast_path_eligible?

      decimal_patch = """
      -  "decimal": {:hex, :decimal, "3.1.1", "a", [:mix], [], "hexpm", "b"},
      +  "decimal": {:hex, :decimal, "3.2.0", "c", [:mix], [], "hexpm", "d"},
      """

      decimal_facts =
        BlastRadius.analyze(
          %{
            title: "chore(deps): bump decimal",
            files: [%{path: "mix.lock", additions: 1, deletions: 1, patch: decimal_patch}]
          },
          graph: graph
        )

      refute decimal_facts.fast_path_eligible?

      git_dep_patch = """
      -  "custom_dep": {:git, "https://example.com/repo.git", "abc", []},
      +  "custom_dep": {:git, "https://example.com/repo.git", "def", []},
      """

      unparseable =
        BlastRadius.analyze(
          %{
            title: "chore(deps): bump git dep",
            files: [%{path: "mix.lock", additions: 1, deletions: 1, patch: git_dep_patch}]
          },
          graph: graph
        )

      refute unparseable.fast_path_eligible?

      missing_patch =
        BlastRadius.analyze(
          %{
            title: "chore(deps): unknown mix.lock diff",
            files: [%{path: "mix.lock", additions: 2, deletions: 2}]
          },
          graph: graph
        )

      refute missing_patch.fast_path_eligible?

      npm_lock =
        BlastRadius.analyze(
          %{
            title: "chore(deps): bump assets/package-lock.json",
            files: [
              %{path: "assets/package-lock.json", additions: 10, deletions: 10, patch: "ok"}
            ]
          },
          graph: graph
        )

      refute npm_lock.fast_path_eligible?
      refute npm_lock.diff_complete?
    end

    test "approves strictly patch-only non-sensitive mix.lock bumps on Tier-0 fast path", %{
      graph: graph
    } do
      safe_patch = """
      -  "lazy_html": {:hex, :lazy_html, "0.1.14", "a", [:mix], [], "hexpm", "b"},
      +  "lazy_html": {:hex, :lazy_html, "0.1.16", "c", [:mix], [], "hexpm", "d"},
      """

      safe_facts =
        BlastRadius.analyze(
          %{
            title: "chore(deps): bump lazy_html from 0.1.14 to 0.1.16",
            files: [%{path: "mix.lock", additions: 1, deletions: 1, patch: safe_patch}]
          },
          graph: graph
        )

      refute safe_facts.major_or_security_dep_bump?
      assert safe_facts.fast_path_eligible?
      assert safe_facts.fast_path_reason == :lockfile_patch_bump
    end
  end

  describe "Finding #2: remote-call AST walker and compiler-manifest graph" do
    test "recovers fully qualified OcrWorker -> TypeSafeVerification edge in both AST-only and compiler modes",
         %{graph: graph} do
      ast_only = BlastRadius.build_dependency_graph(@repo_root, include_compiler_manifest: false)

      for candidate_graph <- [ast_only, graph] do
        rev_verif =
          BlastRadius.reverse_dependents(candidate_graph, [
            "lib/zaimu_tomo/type_safe_verification.ex"
          ])

        rev_client =
          BlastRadius.reverse_dependents(candidate_graph, ["lib/zaimu_tomo/type_safe_client.ex"])

        assert MapSet.member?(
                 rev_verif.transitive,
                 "ZaimuTomo.DocumentProcessing.Worker"
               )

        assert MapSet.size(rev_verif.transitive) >= 15
        assert MapSet.size(rev_client.transitive) >= 15
      end

      rev_core_components =
        BlastRadius.reverse_dependents(graph, ["lib/zaimu_tomo_web/components/core_components.ex"])

      assert MapSet.size(rev_core_components.transitive) >= 15
    end

    test "agrees with Mix compiler manifest for all lib/*.ex application dependencies", %{
      graph: graph
    } do
      manifest = Path.join(Mix.Project.manifest_path(), "compile.elixir")

      if File.exists?(manifest) do
        {_mods, sources} = CompilerManifest.read_manifest(manifest)

        missing_edges =
          for {file, tuple} <- sources,
              is_binary(file) and String.starts_with?(file, "lib/") and elem(tuple, 0) == :source,
              caller_mod <- List.wrap(elem(tuple, tuple_size(tuple) - 1)),
              caller = module_to_name(caller_mod),
              caller != "",
              dep_idx <- [4, 5, 6],
              dep_mod <- List.wrap(elem(tuple, dep_idx)),
              dep = module_to_name(dep_mod),
              app_module?(dep) and dep != caller,
              not MapSet.member?(Map.get(graph.dependencies, caller, MapSet.new()), dep) do
            {file, caller, dep}
          end

        assert missing_edges == []
      end
    end
  end

  describe "Finding #4: priority-ordered diff assembly and completeness tracking" do
    test "prioritizes production and test patches ahead of docs and keeps marker on truncation" do
      doc_patch = "@@ -1 +1 @@\n" <> String.duplicate("+doc line\n", 1_500)
      prod_patch = "@@ -1 +1 @@\n+  def fix, do: :ok\n"
      test_patch = "@@ -1 +1 @@\n+  test \"works\", do: assert true\n"

      files = [
        %{path: "docs/huge_guide.md", additions: 1500, deletions: 0, patch: doc_patch},
        %{
          path: "lib/zaimu_tomo_web/live/spending_live/index.ex",
          additions: 1,
          deletions: 0,
          patch: prod_patch
        },
        %{
          path: "test/zaimu_tomo/spending_test.exs",
          additions: 1,
          deletions: 0,
          patch: test_patch
        }
      ]

      zones_by_file = Map.new(files, &{&1.path, BlastRadius.classify_zone(&1.path)})

      full = DiffAssembler.assemble_diff(files, zones_by_file, 32_000)
      assert full.diff_complete?
      refute full.diff_truncated?
      assert full.diff_omitted_files == []

      {prod_pos, _} =
        :binary.match(full.diff_body, "--- lib/zaimu_tomo_web/live/spending_live/index.ex")

      {test_pos, _} = :binary.match(full.diff_body, "--- test/zaimu_tomo/spending_test.exs")
      {doc_pos, _} = :binary.match(full.diff_body, "--- docs/huge_guide.md")
      assert prod_pos < test_pos
      assert test_pos < doc_pos

      tiny = DiffAssembler.assemble_diff(files, zones_by_file, 400)
      refute tiny.diff_complete?
      assert tiny.diff_truncated?
      assert "docs/huge_guide.md" in tiny.diff_omitted_files
      assert tiny.diff_sent_chars <= 400
      assert tiny.diff_body =~ "[TRUNCATED:"
    end
  end

  describe "Finding #5: test infrastructure separation" do
    test "classifies shared test config/helpers/fixtures as :test_infra hard-HITL and keeps them off fast path",
         %{graph: graph} do
      for path <- [
            "config/test.exs",
            "test/test_helper.exs",
            "test/support/data_case.ex",
            "test/e2e/fixtures/sample.json"
          ] do
        assert BlastRadius.classify_zone(path) == :test_infra

        facts =
          BlastRadius.analyze(
            %{
              title: "test: adjust test infra",
              files: [%{path: path, change_type: "ADDED", additions: 15, deletions: 0}]
            },
            graph: graph
          )

        refute facts.fast_path_eligible?
        assert :test_infra in facts.hard_hitl_zones
        assert "hard_hitl_zones:test_infra" in facts.hard_hitl_reasons
      end
    end
  end

  defp module_to_name(mod) when is_atom(mod) do
    case Atom.to_string(mod) do
      "Elixir." <> rest -> rest
      _ -> ""
    end
  end

  defp module_to_name(_), do: ""

  defp app_module?(mod) do
    mod == "ZaimuTomo" or mod == "ZaimuTomoWeb" or
      String.starts_with?(mod, "ZaimuTomo.") or String.starts_with?(mod, "ZaimuTomoWeb.")
  end

  defp git!(dir, args) do
    {output, 0} = System.cmd("git", args, cd: dir, stderr_to_stdout: true)
    output
  end
end
