defmodule ZaimuTomo.PrGate.BlastRadiusTest do
  use ExUnit.Case, async: true

  alias ZaimuTomo.PrGate.BlastRadius

  @repo_root Path.expand("../../..", __DIR__)

  setup_all do
    {:ok, graph: BlastRadius.build_dependency_graph(@repo_root)}
  end

  describe "AST reverse-dependency graph on real repo" do
    test "identifies high-fan-in core modules vs zero-fan-in leaf LiveViews", %{graph: graph} do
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

      assert MapSet.size(rev_leaf.transitive) == 0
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

    test "allows strictly 0-deletion test PRs on fast path and rejects even 5 deleted test lines",
         %{graph: graph} do
      additive =
        BlastRadius.analyze(
          %{
            title: "test: cover terminal-write row lock",
            files: [%{path: "test/zaimu_tomo/currency_test.exs", additions: 162, deletions: 0}]
          },
          graph: graph
        )

      assert additive.fast_path_eligible?
      assert additive.fast_path_reason == :additive_tests_only
      refute additive.significant_test_deletions?

      weakening =
        BlastRadius.analyze(
          %{
            title: "test: tweak assertions",
            files: [%{path: "test/zaimu_tomo/currency_test.exs", additions: 2, deletions: 5}]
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
      assert summary == "  req_llm: 1.30.0 -> 1.31.0\n  ssl_verify_fun: 1.1.8 -> 1.1.9"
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
      assert git_ctx.diff_body =~ "  req: 0.5.0 -> 0.5.1"
    end
  end

  defp git!(dir, args) do
    {output, 0} = System.cmd("git", args, cd: dir, stderr_to_stdout: true)
    output
  end
end
