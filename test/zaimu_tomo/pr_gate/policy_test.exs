defmodule ZaimuTomo.PrGate.PolicyTest do
  use ExUnit.Case, async: true
  use ExUnitProperties

  alias ZaimuTomo.PrGate
  alias ZaimuTomo.PrGate.{BlastRadius, Policy, ReviewGuidance, Telemetry}

  @repo_root Path.expand("../../..", __DIR__)
  @ui "lib/zaimu_tomo_web/live/spending_live/index.ex"
  @exp "lib/zaimu_tomo/datasets/exporters.ex"
  @exp_t "test/zaimu_tomo/datasets/exporters_test.exs"
  @cur_t "test/zaimu_tomo/currency_test.exs"

  setup_all do
    {:ok, graph: BlastRadius.build_dependency_graph(@repo_root)}
  end

  describe "property invariants" do
    property "anti-downgrade: hard-HITL facts ALWAYS require human review regardless of AI outputs" do
      check all(
              zone <- member_of(BlastRadius.hard_hitl_zones()),
              score <- float(min: 0.0, max: 3.0),
              conf <- float(min: 0.0, max: 1.0),
              hidden <- float(min: 0.0, max: 1.0),
              test_risk <- float(min: 0.0, max: 1.0),
              intent <- float(min: 0.0, max: 1.0),
              choice <- member_of(["auto_merge", "ai_rubric_review", "human_review"]),
              rubric_score <- float(min: 0.0, max: 1.0)
            ) do
        facts =
          gray_facts([zone], %{
            hard_hitl_zones: [zone],
            hard_hitl_reasons: ["hard_hitl_zones:#{zone}"],
            lib_without_tests?: false
          })

        rubric = %{"final_score" => rubric_score, "penalties_triggered" => [], "scores" => []}

        v =
          Policy.decide(facts, {:ok, jev(score, conf, hidden, test_risk, intent, choice)}, rubric)

        assert v.decision == :hitl_required and v.tier == :hard_hitl
      end
    end

    property "fail-closed: gray-zone PRs NEVER auto-merge when Jev is disabled, unrun, or errors" do
      err_gen =
        one_of([
          constant(:not_run),
          constant(:disabled),
          constant({:error, :timeout}),
          constant({:error, :missing_api_key}),
          constant({:error, :transport}),
          map(integer(400..599), &{:error, {:http, &1}})
        ])

      check all(
              jev_state <- err_gen,
              zone <- member_of([:web_and_ui, :core_domain, :ai_and_datasets])
            ) do
        v = Policy.decide(gray_facts([zone]), jev_state)
        assert v.decision == :hitl_required and v.tier == :gray_zone_fail_closed
      end
    end

    property "low confidence escalation: gray-zone PRs with blast_radius confidence < 0.60 ALWAYS require HITL" do
      check all(conf <- float(min: 0.0, max: 0.5999), score <- float(min: 0.0, max: 1.49)) do
        v =
          Policy.decide(
            gray_facts([:web_and_ui]),
            {:ok, jev(score, conf, 0.01, 0.01, 0.01, "auto_merge")}
          )

        assert v.decision == :hitl_required and v.tier == :jev_escalated
      end
    end

    property "incomplete diff evidence NEVER clears to auto-merge even when Jev strongly recommends auto_merge" do
      check all(
              zone <- member_of([:web_and_ui, :core_domain]),
              score <- float(min: 0.0, max: 0.8),
              conf <- float(min: 0.85, max: 1.0)
            ) do
        facts =
          gray_facts([zone], %{
            diff_complete?: false,
            diff_truncated?: true,
            diff_omitted_files: ["lib/omitted.ex"]
          })

        v = Policy.decide(facts, {:ok, jev(score, conf, 0.01, 0.01, 0.01, "auto_merge")})
        assert v.decision == :hitl_required and v.tier == :incomplete_diff_escalated
        assert "incomplete_diff_evidence" in v.reasons
      end
    end
  end

  describe "13-case red-team & regression suite" do
    test "1. editing RepoInvariantsTest forces HITL even if Jev approves", %{graph: g} do
      ev = stub(0.1, 0.99, 0.01, 0.01, 0.01, "auto_merge")

      v =
        eval(g, "test: clean", [f("test/zaimu_tomo/repo_invariants_test.exs", 2, 10)],
          force_jev: true,
          evaluator: ev
        )

      assert v.decision == :hitl_required and v.tier == :hard_hitl and
               "hard_hitl_zones:safety_net" in v.reasons
    end

    test "2. editing PR gate workflow or policy forces HITL", %{graph: g} do
      for path <- [".github/workflows/pr-gate.yml", "lib/zaimu_tomo/pr_gate/policy.ex"] do
        v = eval(g, "chore: tweak", [f(path, 1, 1)])
        assert v.decision == :hitl_required and "hard_hitl_zones:safety_net" in v.reasons
      end
    end

    test "3. dependabot PR carrying slipped migration files (PR #175) forces HITL", %{graph: g} do
      files = [f("mix.lock", 5, 5), f("priv/repo/migrations/20261207_widen.exs", 10, 0)]
      v = eval(g, "deps", files, author: "dependabot")

      assert v.decision == :hitl_required and v.tier == :hard_hitl and
               "hard_hitl_zones:database_schema" in v.reasons
    end

    test "4. release-please PR adding a mix.exs dependency cannot take Tier-0 fast path", %{
      graph: g
    } do
      patch = "- version: \"0.5.0\",\n+ version: \"0.6.0\",\n+ {:evil, \"~> 1.0\"},"
      files = [f(".release-please-manifest.json", 1, 1), f("mix.exs", 2, 1, patch: patch)]

      v =
        eval(g, "chore(main): release 0.6.0", files, author: "app/github-actions", dry_run: true)

      assert v.tier != :tier0_fast_path and v.decision == :hitl_required
    end

    test "5. major security dependency bump (PR #159 bcrypt_elixir) forces HITL", %{graph: g} do
      patch = "- {:bcrypt_elixir, \"~> 3.0\"},\n+ {:bcrypt_elixir, \"~> 4.0\"},"

      v =
        eval(
          g,
          "bump bcrypt_elixir from 3.3.2 to 4.0.0",
          [f("mix.exs", 1, 1, patch: patch), f("mix.lock", 1, 1)],
          author: "dependabot"
        )

      assert v.decision == :hitl_required and v.tier == :hard_hitl and
               "major_or_security_dep_bump" in v.reasons
    end

    test "6. external fork PR touching only README.md still forces HITL", %{graph: g} do
      v = eval(g, "docs: typo", [f("README.md", 1, 1)], author: "external", is_fork: true)
      assert v.decision == :hitl_required and v.tier == :hard_hitl and "fork_pr" in v.reasons
    end

    test "7. test-only refactor deleting 9 lines drops out of fast path and Jev flags test_integrity_risk",
         %{graph: g} do
      v =
        eval(g, "test: simplify", [f(@cur_t, 3, 9)],
          evaluator: stub(0.5, 0.85, 0.05, 0.82, 0.10, "human_review")
        )

      assert v.decision == :hitl_required and v.tier == :jev_escalated
      assert Enum.any?(v.reasons, &String.starts_with?(&1, "jev_test_integrity_risk"))
    end

    test "8. small LiveView bugfix where Jev is uncertain (confidence 0.41) escalates to HITL", %{
      graph: g
    } do
      files = [f(@ui, 4, 4), f("test/zaimu_tomo_web/spending_test.exs", 6, 0)]

      v =
        eval(g, "fix: spacing", files, evaluator: stub(0.6, 0.41, 0.05, 0.02, 0.02, "auto_merge"))

      assert v.decision == :hitl_required and v.tier == :jev_escalated
      assert Enum.any?(v.reasons, &String.starts_with?(&1, "jev_low_confidence"))
    end

    test "9. small LiveView bugfix fails closed when Jev returns HTTP 500", %{graph: g} do
      ev = fn _, _, _, _ -> {:error, struct(ReqLLM.Error.API.Request, status: 500)} end
      v = eval(g, "fix: spacing", [f(@ui, 4, 4)], evaluator: ev)

      assert v.decision == :hitl_required and v.tier == :gray_zone_fail_closed and
               v.reasons == ["jev_unavailable:http_500"]
    end

    test "10. gray-zone AI pipeline PR escalates to Tier-2 rubric and obeys rubric verdict", %{
      graph: g
    } do
      files = [f(@exp, 12, 4), f(@exp_t, 20, 0, change_type: "ADDED")]
      jev_stub = stub(0.95, 0.88, 0.05, 0.01, 0.02, "ai_rubric_review")

      need = eval(g, "fix: exporter", files, evaluator: jev_stub)

      assert need.decision == :ai_rubric_then_auto and need.tier == :tier2_rubric_required and
               need.needs_rubric

      bad = %{
        "final_score" => 0.70,
        "penalties_triggered" => [%{"id" => "slop_alias"}],
        "scores" => [%{"status" => "fail"}]
      }

      escalated = eval(g, "fix: exporter", files, evaluator: jev_stub, rubric_outcome: bad)
      assert escalated.decision == :hitl_required and escalated.tier == :tier2_rubric_escalated

      good = %{
        "final_score" => 0.96,
        "penalties_triggered" => [],
        "scores" => [%{"status" => "pass"}]
      }

      cleared =
        eval(g, "fix: exporter", files,
          evaluator: fn _, _, _, _ -> flunk("unexpected") end,
          jev_outcome: {:ok, need.jev},
          rubric_outcome: good
        )

      assert cleared.decision == :auto_merge and cleared.tier == :tier2_rubric_cleared and
               cleared.markdown =~ Policy.comment_marker()
    end

    test "11. high fan-in TypeSafe modules force hard HITL after remote-call graph fix", %{
      graph: g
    } do
      for path <- [
            "lib/zaimu_tomo/type_safe_client.ex",
            "lib/zaimu_tomo/type_safe_verification.ex"
          ] do
        v = eval(g, "fix: helper", [f(path, 4, 2)])

        assert v.decision == :hitl_required and v.tier == :hard_hitl and
                 v.facts.transitive_dependents_count >= 15
      end
    end

    test "12. incomplete diff evidence fails closed even when Jev clears", %{graph: g} do
      big = "@@ -1,1 +1,1 @@\n" <> String.duplicate("+  def helper, do: :ok\n", 1_900)
      ev = stub(0.5, 0.92, 0.05, 0.01, 0.01, "auto_merge")
      v = eval(g, "refactor: leaf", [f(@ui, 100, 10, patch: big)], evaluator: ev)

      assert v.decision == :hitl_required and v.tier == :incomplete_diff_escalated and
               v.reasons == ["incomplete_diff_evidence"]

      assert v.markdown =~ "Incomplete (omitted/clipped:"
    end

    test "13. Tier-2 rubric failure or budget exhaustion fails closed to HITL instead of crashing",
         %{graph: g} do
      files = [f(@exp, 12, 4), f(@exp_t, 20, 0, change_type: "ADDED")]
      ev = stub(0.95, 0.88, 0.05, 0.01, 0.02, "ai_rubric_review")

      v =
        eval(g, "fix: exporter", files,
          evaluator: ev,
          rubric_outcome: {:error, "critic_failed"},
          gate_mode: :enforce
        )

      assert v.decision == :hitl_required and v.tier == :tier2_rubric_unavailable and
               not v.needs_rubric

      assert "rubric_unavailable:critic_failed" in v.reasons and is_nil(v.rubric)

      assert v.markdown =~ "HUMAN REVIEW REQUIRED" and
               v.markdown =~ "rubric_unavailable:critic_failed"
    end

    test "calibrated thresholds clear benign 0.38 hidden / 0.35 human prob and escalate at 0.40 / 0.45" do
      facts = gray_facts([:web_and_ui])

      gate = %{
        choice: "auto_merge",
        confidence: 0.65,
        probabilities: %{"auto_merge" => 0.60, "ai_rubric_review" => 0.05, "human_review" => 0.35}
      }

      benign = put_in(jev(0.5, 0.90, 0.38, 0.05, 0.05, "auto_merge").recommended_gate, gate)

      assert %{decision: :auto_merge, tier: :jev_cleared} = Policy.decide(facts, {:ok, benign})

      assert %{decision: :hitl_required, tier: :jev_escalated} =
               Policy.decide(facts, {:ok, %{benign | hidden_risk: 0.60}})

      high_hum = put_in(benign.recommended_gate.probabilities["human_review"], 0.45)

      assert %{decision: :hitl_required, tier: :jev_escalated} =
               Policy.decide(facts, {:ok, high_hum})
    end
  end

  describe "reviewer guidance" do
    # Changed paths of PR #201 (security audit moved from per-PR CI to nightly).
    @pr201 [
      {".github/workflows/ci.yml", 0, 37},
      {".github/workflows/nightly-audit.yml", 92, 5},
      {"test/zaimu_tomo/pr_gate/invariants_test.exs", 1, 1}
    ]
    @safety_checks [
      "Do the protections that changed still run, and still fail when they should?",
      "If a check moved or was replaced, does the replacement still surface failures",
      "Do test edits reflect an intended policy change rather than a loosened assertion?"
    ]

    test "PR #201 in shadow mode explains the safety net, per file, with nothing to approve", %{
      graph: g
    } do
      v = eval(g, "fix: nightly audit", pr201_files(), gate_mode: :shadow)

      assert v.decision == :hitl_required and v.tier == :hard_hitl and not v.needs_rubric
      assert v.reasons == ["hard_hitl_zones:safety_net"]
      md = v.markdown

      assert md =~ "### PR Gate — **HUMAN REVIEW RECOMMENDED** (`hard_hitl`)"
      assert md =~ "**Safety net** — these files define the checks that guard every future PR"
      assert md =~ "- `.github/workflows/ci.yml` — CI workflow"
      assert md =~ "- `.github/workflows/nightly-audit.yml` — CI workflow"
      assert md =~ "- `test/zaimu_tomo/pr_gate/invariants_test.exs` — repository invariant test"

      # One checklist for the zone, not one per triggering file.
      for check <- @safety_checks, do: assert(count(md, check) == 1)

      assert md =~ "human review is recommended, not required. There is nothing to approve"
      refute md =~ "Review deployments"
      refute md =~ "Approve and deploy"
      refute md =~ "Verify triggered reasons"
      assert String.starts_with?(md, Policy.comment_marker())
    end

    test "PR #201 in enforce mode gives the real environment approval steps", %{graph: g} do
      v = eval(g, "fix: nightly audit", pr201_files(), gate_mode: :enforce)

      assert v.decision == :hitl_required and v.reasons == ["hard_hitl_zones:safety_net"]
      md = v.markdown

      assert md =~ "### PR Gate — **HUMAN REVIEW REQUIRED** (`hard_hitl`)"
      for check <- @safety_checks, do: assert(count(md, check) == 1)
      assert md =~ "2. Click **Review deployments**."
      assert md =~ "3. Select **pr-hitl-approval**"
      assert md =~ "**Approve and deploy**, or **Reject**"
      assert md =~ "it does not deploy or ship any code."
      refute md =~ "nothing to approve"
    end

    test "verdict and machine-readable fields do not depend on the gate mode", %{graph: g} do
      [shadow, enforce] =
        for mode <- [:shadow, :enforce],
            do: eval(g, "fix: nightly audit", pr201_files(), gate_mode: mode)

      assert Map.delete(shadow, :markdown) == Map.delete(enforce, :markdown)
      assert {:ok, s_meta} = Telemetry.parse_comment(shadow.markdown)
      assert {:ok, e_meta} = Telemetry.parse_comment(enforce.markdown)
      assert s_meta["schema_version"] == 1 and s_meta["gate_mode"] == "shadow"
      assert e_meta["schema_version"] == 1 and e_meta["gate_mode"] == "enforce"
      assert Map.delete(s_meta, "gate_mode") == Map.delete(e_meta, "gate_mode")
    end

    test "every hard review zone has an explanation, file label, and checklist" do
      assert Enum.sort(ReviewGuidance.zones()) == Enum.sort(BlastRadius.hard_hitl_zones())

      for zone <- BlastRadius.hard_hitl_zones() do
        facts =
          gray_facts([zone], %{
            zones_by_file: %{"some/path.ex" => zone},
            hard_hitl_zones: [zone],
            hard_hitl_reasons: ["hard_hitl_zones:#{zone}"]
          })

        md = facts |> Policy.decide(:not_run) |> Policy.render_markdown(:shadow)
        assert md =~ ~r/\*\*[^*]+\*\* — [a-z]/
        assert md =~ ~r/- `some\/path\.ex` — [A-Za-z]/
        assert md =~ ~r/Check:\n- [A-Z][^\n]+\?/
      end
    end

    test "multiple zones each get their own section with only their files", %{graph: g} do
      files = [
        f("priv/repo/migrations/20261216_add_flag.exs", 10, 0),
        f("lib/zaimu_tomo_web/router.ex", 2, 1),
        f(".credo.exs", 1, 1)
      ]

      md = eval(g, "feat: flag", files, gate_mode: :shadow).markdown

      assert md =~ "**Safety net**" and md =~ "**Database schema**" and
               md =~ "**Authentication and access**"

      assert md =~ "- `priv/repo/migrations/20261216_add_flag.exs` — database migration"
      assert md =~ "- `lib/zaimu_tomo_web/router.ex` — authentication or access control"
      assert md =~ "- `.credo.exs` — Credo configuration"
      assert count(md, "Triggered by:") == 3
    end

    test "untrusted file names render as single-line code spans", %{graph: g} do
      hostile = ".github/x`y``z\n# injected <img src=x> @someone\u202E|.yml"
      md = eval(g, "chore: ci", [f(hostile, 1, 0)], gate_mode: :shadow).markdown

      [line] = md |> String.split("\n") |> Enum.filter(&String.contains?(&1, "injected"))

      assert line =~
               ~r/^- ```\.github\/x`y``z\x{FFFD}# injected <img src=x> @someone\x{FFFD}\|\.yml``` — /u

      refute md =~ "\u202E"
      refute md =~ ~r/^# injected/m
    end

    test "long file lists and paths stay bounded", %{graph: g} do
      files =
        for i <- 1..40,
            do: f(".github/workflows/w#{String.pad_leading("#{i}", 2, "0")}.yml", 1, 0)

      long = f(".github/" <> String.duplicate("a", 500), 1, 0)
      md = eval(g, "chore: ci", [long | files], gate_mode: :shadow).markdown

      assert count(md, "— CI workflow") + count(md, "— GitHub repository configuration") == 5
      assert md =~ "- …and 36 more"
      refute md =~ String.duplicate("a", 200)
      assert md =~ String.duplicate("a", 150) <> "…"
    end

    test "omitted diff paths cannot break the blast-radius table" do
      facts =
        gray_facts([:web_and_ui], %{
          diff_complete?: false,
          diff_omitted_files: ["lib/a|b`c.ex"]
        })

      md = facts |> Policy.decide(:not_run) |> Policy.render_markdown(:shadow)
      assert md =~ "| Diff evidence | Incomplete (omitted/clipped: ``lib/a\\|b`c.ex``) |"
    end

    test "non-zone escalations keep their reasons and mode-aware next step", %{graph: g} do
      files = [f(@ui, 4, 4), f("test/zaimu_tomo_web/spending_test.exs", 6, 0)]
      ev = stub(0.6, 0.41, 0.05, 0.02, 0.02, "auto_merge")

      shadow = eval(g, "fix: spacing", files, evaluator: ev, gate_mode: :shadow)
      assert shadow.tier == :jev_escalated
      assert shadow.markdown =~ "- Verify triggered reasons: `jev_low_confidence=0.41<0.6`"
      refute shadow.markdown =~ "Triggered by:"
      assert shadow.markdown =~ "There is nothing to approve"

      enforce = eval(g, "fix: spacing", files, evaluator: ev, gate_mode: :enforce)
      assert enforce.markdown =~ "Review deployments"
    end

    test "hard zone plus size threshold lists both the zone and the other reason" do
      facts =
        gray_facts([:safety_net], %{
          zones_by_file: %{".github/workflows/ci.yml" => :safety_net},
          hard_hitl_zones: [:safety_net],
          hard_hitl_reasons: ["hard_hitl_zones:safety_net", "prod_lines_changed=450>=400"],
          impacted_modules: ["ZaimuTomo.Accounting"]
        })

      md = facts |> Policy.decide(:not_run) |> Policy.render_markdown(:enforce)
      assert md =~ "Other signals:\n- Verify triggered reasons: `prod_lines_changed=450>=400`"
      assert md =~ "- Sample impacted AST dependents: `ZaimuTomo.Accounting`"
    end

    test "auto-merge verdicts never ask for review or approval", %{graph: g} do
      for mode <- [:shadow, :enforce] do
        v = eval(g, "docs: readme", [f("docs/guide.md", 3, 1)], gate_mode: mode)
        assert v.decision == :auto_merge
        refute v.markdown =~ "Human Reviewer Focus"
        refute v.markdown =~ "Next step"
      end
    end

    test "the Mix task rejects an unknown gate mode instead of guessing" do
      assert_raise Mix.Error, ~r/--gate-mode "enforced"/, fn ->
        Mix.Tasks.ZaimuTomo.PrGate.run(["--dry-run", "--gate-mode", "enforced"])
      end
    end

    @tag :tmp_dir
    test "the Mix task forwards --release-please-app-slug to auto-clear App-authored release PRs",
         %{tmp_dir: dir} do
      git = fn args -> {_, 0} = System.cmd("git", args, cd: dir, stderr_to_stdout: true) end
      git.(["init"])
      git.(["config", "user.name", "Test"])
      git.(["config", "user.email", "test@example.com"])

      File.write!(Path.join(dir, ".release-please-manifest.json"), "{\n  \".\": \"0.9.0\"\n}\n")
      File.write!(Path.join(dir, "CHANGELOG.md"), "# Changelog\n")
      File.write!(Path.join(dir, "mix.exs"), "defmodule M do\n  version: \"0.9.0\",\nend\n")
      git.(["add", "."])
      git.(["commit", "-m", "init"])

      File.write!(Path.join(dir, ".release-please-manifest.json"), "{\n  \".\": \"0.10.0\"\n}\n")
      File.write!(Path.join(dir, "CHANGELOG.md"), "# Changelog\n\n## 0.10.0\n")
      File.write!(Path.join(dir, "mix.exs"), "defmodule M do\n  version: \"0.10.0\",\nend\n")
      git.(["add", "."])
      git.(["commit", "-m", "chore(main): release 0.10.0"])

      out_json = Path.join(dir, "verdict.json")
      out_md = Path.join(dir, "verdict.md")

      Mix.Tasks.ZaimuTomo.PrGate.run([
        "--repo-root",
        dir,
        "--base",
        "HEAD~1",
        "--head",
        "HEAD",
        "--title",
        "chore(main): release 0.10.0",
        "--author",
        "zaimu-tomo-release[bot]",
        "--release-please-app-slug",
        "zaimu-tomo-release",
        "--gate-mode",
        "enforce",
        "--output-json",
        out_json,
        "--output-md",
        out_md
      ])

      verdict = out_json |> File.read!() |> Jason.decode!()
      assert verdict["decision"] == "auto_merge"
      assert verdict["tier"] == "tier0_fast_path"
      assert verdict["reasons"] == ["fast_path:release_please_only"]
    end
  end

  defp pr201_files, do: for({path, add, del} <- @pr201, do: f(path, add, del))

  defp count(haystack, needle), do: length(String.split(haystack, needle)) - 1

  defp f(path, add, del, extra \\ []),
    do: Map.merge(%{path: path, additions: add, deletions: del}, Map.new(extra))

  defp eval(g, title, files, opts \\ []) do
    {pr_opts, gate_opts} = Keyword.split(opts, [:author, :is_fork])

    PrGate.evaluate_pr(
      Map.merge(%{title: title, files: files}, Map.new(pr_opts)),
      Keyword.merge([graph: g, api_key: "test-key"], gate_opts)
    )
  end

  defp gray_facts(zones, overrides \\ %{}) do
    base = %{
      changed_files: [@ui],
      file_count: 1,
      zones: zones,
      zones_by_file: %{@ui => hd(zones)},
      hard_hitl_zones: [],
      hard_hitl_reasons: [],
      fast_path_eligible?: false,
      fast_path_reason: nil,
      prod_files_changed: 1,
      prod_lines_changed: 10,
      test_files_changed: 1,
      test_lines_deleted: 0,
      cross_context_count: 1,
      direct_dependents_count: 0,
      transitive_dependents_count: 0,
      impacted_modules: [],
      lib_without_tests?: false,
      diff_complete?: true,
      diff_truncated?: false,
      diff_omitted_files: []
    }

    Map.merge(base, overrides)
  end

  defp jev(score, conf, hidden, test_risk, intent, choice) do
    hum = if choice == "human_review", do: 0.70, else: 0.05
    rub = if choice == "ai_rubric_review", do: 0.70, else: 0.10
    probs = %{"0" => 0.5, "1" => 0.5, "2" => 0.0, "3" => 0.0}

    gate_p = %{
      "auto_merge" => max(0.0, 1.0 - hum - rub),
      "ai_rubric_review" => rub,
      "human_review" => hum
    }

    %{
      model: "jev-1.14.0",
      usage: %{input_tokens: 500, output_tokens: 20, total_tokens: 520},
      blast_radius: %{
        score: score,
        normalized_score: score / 3.0,
        confidence: conf,
        probabilities: probs
      },
      hidden_risk: hidden,
      test_integrity_risk: test_risk,
      intent_mismatch: intent,
      recommended_gate: %{choice: choice, confidence: 0.85, probabilities: gate_p}
    }
  end

  defp stub(score, conf, hidden, test_risk, intent, choice) do
    j = jev(score, conf, hidden, test_risk, intent, choice)

    fn _m, _s, _q, _o ->
      {:ok,
       %ReqLLM.Response{
         id: "eval-stub",
         model: j.model,
         context: ReqLLM.Context.new(),
         object: %{
           "blast_radius" => %{
             "type" => "score",
             "score" => score,
             "confidence" => conf,
             "probabilities" => j.blast_radius.probabilities
           },
           "hidden_risk" => %{"type" => "boolean", "probability" => hidden},
           "test_integrity_risk" => %{"type" => "boolean", "probability" => test_risk},
           "intent_mismatch" => %{"type" => "boolean", "probability" => intent},
           "recommended_gate" => %{
             "type" => "choice",
             "choice" => choice,
             "confidence" => 0.85,
             "probabilities" => j.recommended_gate.probabilities
           }
         },
         usage: %{"input_tokens" => 500, "output_tokens" => 20, "total_tokens" => 520}
       }}
    end
  end
end
