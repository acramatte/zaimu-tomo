defmodule ZaimuTomo.Rubrics.InvariantsTest do
  use ExUnit.Case, async: true

  alias ZaimuTomo.PrGate.BlastRadius

  @repo_root Path.expand("../../..", __DIR__)

  describe "Rubrics safety-net and git hardening invariants" do
    test "rubric definitions, critic task, and invariants test are protected under :safety_net" do
      files = ~w(
        .rubrics/global.yaml
        lib/zaimu_tomo/rubrics.ex
        lib/mix/tasks/zaimu_tomo.rubric_review.ex
        test/zaimu_tomo/rubrics/invariants_test.exs
      )

      for p <- files do
        assert BlastRadius.classify_zone(p) == :safety_net and
                 :safety_net in BlastRadius.hard_hitl_zones()
      end
    end

    test "ZaimuTomo.Rubrics hardens git diff invocation and bounds max_tokens" do
      rubrics_src = File.read!(Path.join(@repo_root, "lib/zaimu_tomo/rubrics.ex"))

      assert String.contains?(rubrics_src, "--no-ext-diff") and
               String.contains?(rubrics_src, "--no-textconv") and
               String.contains?(rubrics_src, "core.hooksPath=/dev/null") and
               String.contains?(rubrics_src, "\"max_tokens\"")
    end
  end
end
