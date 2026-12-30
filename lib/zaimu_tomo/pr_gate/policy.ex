defmodule ZaimuTomo.PrGate.Policy do
  @moduledoc """
  Pure deterministic decision policy combining `ZaimuTomo.PrGate.BlastRadius`
  facts, optional `ZaimuTomo.PrGate.JevClient` probabilities, and optional
  Tier-2 rubric scores into a monotonic merge/HITL gate verdict.
  """

  alias ZaimuTomo.PrGate.ReviewGuidance
  alias ZaimuTomo.PrGate.Telemetry

  @comment_marker "<!-- zaimu-tomo-pr-gate -->"
  @default_thresholds [
    max_blast_radius_score: 1.5,
    min_blast_radius_confidence: 0.60,
    max_hidden_risk: 0.40,
    max_test_integrity_risk: 0.30,
    max_intent_mismatch: 0.35,
    max_human_review_prob: 0.45,
    rubric_blast_radius_score: 0.75,
    min_rubric_score: 0.90
  ]

  @type decision :: :auto_merge | :ai_rubric_then_auto | :hitl_required
  @type tier :: atom()
  @type verdict :: map()

  @doc "Returns the HTML marker used for sticky PR gate comments."
  def comment_marker, do: @comment_marker

  @doc "Returns the default calibrated policy thresholds."
  def default_thresholds, do: @default_thresholds

  @doc "Computes the authoritative PR gate verdict from facts, Jev outcome, and optional rubric."
  @spec decide(map(), term(), map() | {:error, term()} | nil, keyword()) :: verdict()
  def decide(facts, jev_out, rubric_out \\ nil, opts \\ []) when is_map(facts) do
    t = Keyword.merge(@default_thresholds, opts)
    jev = if match?({:ok, _}, jev_out), do: elem(jev_out, 1)
    rubric = if is_map(rubric_out), do: rubric_out

    cond do
      Map.get(facts, :hard_hitl_reasons, []) != [] ->
        verdict(:hitl_required, :hard_hitl, facts.hard_hitl_reasons, facts, jev, rubric)

      Map.get(facts, :fast_path_eligible?, false) ->
        verdict(
          :auto_merge,
          :tier0_fast_path,
          ["fast_path:#{facts.fast_path_reason}"],
          facts,
          jev,
          rubric
        )

      true ->
        decide_gray(facts, jev_out, rubric_out, rubric, t)
    end
  end

  @doc """
  Renders a Markdown summary suitable for sticky PR comments and step summaries.

  `mode` mirrors `PR_GATE_MODE`: `:shadow` recommends human review without an
  approval step; `:enforce` explains the `pr-hitl-approval` environment review.
  """
  @spec render_markdown(verdict(), :shadow | :enforce, keyword()) :: String.t()
  def render_markdown(v, mode, opts \\ []) when is_map(v) and mode in [:shadow, :enforce] do
    f = v.facts
    zones = if f.zones == [], do: "_none_", else: Enum.map_join(f.zones, ", ", &"`#{&1}`")

    badge =
      %{
        auto_merge: "AUTO-MERGE ELIGIBLE",
        ai_rubric_then_auto: "TIER-2 RUBRIC REQUIRED",
        hitl_required:
          if(mode == :enforce, do: "HUMAN REVIEW REQUIRED", else: "HUMAN REVIEW RECOMMENDED")
      }[v.decision]

    rows = [
      {"Risk zones", zones},
      {"Files changed (prod / test)",
       "#{f.file_count} (#{f.prod_files_changed} / #{f.test_files_changed})"},
      {"Prod lines changed", f.prod_lines_changed},
      {"Test lines deleted", f.test_lines_deleted},
      {"Distinct prod contexts", f.cross_context_count},
      {"AST reverse dependents (direct / transitive)",
       "#{f.direct_dependents_count} / #{f.transitive_dependents_count}"},
      {"Diff evidence", diff_evidence(f)}
    ]

    meta_footer = Telemetry.encode_comment_meta(v, mode, opts)

    ([
       @comment_marker,
       "### PR Gate — **#{badge}** (`#{v.tier}`)",
       "",
       "**Reasons:** " <> Enum.map_join(v.reasons, ", ", &"`#{&1}`"),
       "",
       "#### Deterministic Blast Radius",
       "| Metric | Value |",
       "|---|---|"
     ] ++
       Enum.map(rows, fn {k, val} -> "| #{k} | #{val} |" end) ++
       jev_section(v.jev) ++
       rubric_section(v.rubric) ++ hitl_section(v, mode) ++ ["", meta_footer])
    |> Enum.join("\n")
    |> Kernel.<>("\n")
  end

  defp verdict(decision, tier, reasons, facts, jev, rubric, needs_rubric \\ false) do
    %{
      decision: decision,
      tier: tier,
      needs_rubric: needs_rubric,
      reasons: reasons,
      facts: facts,
      jev: jev,
      rubric: rubric
    }
  end

  defp decide_gray(facts, {:ok, jev}, rubric_out, rubric, t) do
    esc = jev_escalations(jev, t)

    cond do
      esc != [] ->
        reasons =
          if Map.get(facts, :diff_complete?, true),
            do: esc,
            else: ["incomplete_diff_evidence" | esc]

        verdict(:hitl_required, :jev_escalated, reasons, facts, jev, rubric)

      not Map.get(facts, :diff_complete?, true) ->
        verdict(
          :hitl_required,
          :incomplete_diff_escalated,
          ["incomplete_diff_evidence"],
          facts,
          jev,
          rubric
        )

      true ->
        decide_rubric(facts, jev, rubric_out, rubric, t)
    end
  end

  defp decide_gray(facts, jev_out, _rubric_out, rubric, _t),
    do:
      verdict(
        :hitl_required,
        :gray_zone_fail_closed,
        [unavail("jev", jev_out)],
        facts,
        nil,
        rubric
      )

  defp decide_rubric(facts, jev, rubric_out, rubric, t) do
    case rubric_triggers(facts, jev, t) do
      [] -> verdict(:auto_merge, :jev_cleared, ["jev_cleared"], facts, jev, rubric)
      triggers -> eval_rubric(facts, jev, rubric_out, triggers, t)
    end
  end

  defp eval_rubric(facts, jev, nil, triggers, _t),
    do: verdict(:ai_rubric_then_auto, :tier2_rubric_required, triggers, facts, jev, nil, true)

  defp eval_rubric(facts, jev, {:error, reason}, triggers, _t),
    do:
      verdict(
        :hitl_required,
        :tier2_rubric_unavailable,
        [unavail("rubric", {:error, reason}) | triggers],
        facts,
        jev,
        nil
      )

  defp eval_rubric(facts, jev, rubric, _triggers, t) when is_map(rubric) do
    case rubric_failures(rubric, t[:min_rubric_score]) do
      [] -> verdict(:auto_merge, :tier2_rubric_cleared, ["rubric_cleared"], facts, jev, rubric)
      fails -> verdict(:hitl_required, :tier2_rubric_escalated, fails, facts, jev, rubric)
    end
  end

  defp jev_escalations(jev, t) do
    br = jev.blast_radius
    gate = jev.recommended_gate
    hum = Map.get(gate.probabilities, "human_review", 0.0)

    checks = [
      {br.score >= t[:max_blast_radius_score],
       "jev_blast_radius_score=#{fmt(br.score)}>=#{t[:max_blast_radius_score]}"},
      {br.confidence < t[:min_blast_radius_confidence],
       "jev_low_confidence=#{fmt(br.confidence)}<#{t[:min_blast_radius_confidence]}"},
      {jev.hidden_risk >= t[:max_hidden_risk],
       "jev_hidden_risk=#{fmt(jev.hidden_risk)}>=#{t[:max_hidden_risk]}"},
      {jev.test_integrity_risk >= t[:max_test_integrity_risk],
       "jev_test_integrity_risk=#{fmt(jev.test_integrity_risk)}>=#{t[:max_test_integrity_risk]}"},
      {jev.intent_mismatch >= t[:max_intent_mismatch],
       "jev_intent_mismatch=#{fmt(jev.intent_mismatch)}>=#{t[:max_intent_mismatch]}"},
      {gate.choice == "human_review" or hum >= t[:max_human_review_prob],
       "jev_recommended_human_review=#{fmt(hum)}"}
    ]

    for {true, msg} <- checks, do: msg
  end

  defp rubric_triggers(facts, jev, t) do
    checks = [
      {jev.recommended_gate.choice == "ai_rubric_review", "jev_requested_ai_rubric"},
      {jev.blast_radius.score >= t[:rubric_blast_radius_score],
       "jev_moderate_blast_radius=#{fmt(jev.blast_radius.score)}"},
      {:ai_and_datasets in Map.get(facts, :zones, []), "zone:ai_and_datasets"},
      {Map.get(facts, :lib_without_tests?, false), "lib_without_tests"}
    ]

    for {true, msg} <- checks, do: msg
  end

  defp rubric_failures(rubric, min_score) do
    score = rf(rubric, :final_score, 0.0)
    pen = rf(rubric, :penalties_triggered, [])
    failed = rubric |> rf(:scores, []) |> Enum.count(&(rf(&1, :status, "") == "fail"))

    checks = [
      {not is_number(score) or score < min_score, "rubric_score=#{fmt(score)}<#{min_score}"},
      {is_list(pen) and pen != [], "rubric_penalties_triggered=#{length(pen)}"},
      {failed > 0, "rubric_failed_criteria=#{failed}"}
    ]

    for {true, msg} <- checks, do: msg
  end

  defp rf(map, k, default) when is_map(map),
    do: Map.get(map, k) || Map.get(map, Atom.to_string(k), default)

  defp rf(_, _, default), do: default

  defp unavail(k, {:error, {:http, s}}), do: "#{k}_unavailable:http_#{s}"
  defp unavail(k, {:error, r}) when is_binary(r) and r != "", do: "#{k}_unavailable:#{r}"
  defp unavail(k, {:error, r}), do: "#{k}_unavailable:#{inspect(r)}"
  defp unavail(k, r), do: "#{k}_unavailable:#{r}"

  # Omitted paths are untrusted and sit in a table cell, so escape pipes too.
  defp diff_evidence(%{diff_complete?: false, diff_omitted_files: [_ | _] = o}) do
    paths = o |> Enum.take(4) |> Enum.map_join(", ", &ReviewGuidance.code/1)
    "Incomplete (omitted/clipped: #{String.replace(paths, "|", "\\|")})"
  end

  defp diff_evidence(%{diff_complete?: false}), do: "Incomplete / truncated"
  defp diff_evidence(_), do: "Complete"

  defp jev_section(nil), do: []

  defp jev_section(j) do
    hum = Map.get(j.recommended_gate.probabilities, "human_review", 0.0)

    [
      "",
      "#### TypeSafe Jev Assessment (`#{j.model}`)",
      "| Signal | Value |",
      "|---|---|",
      "| `blast_radius` score / confidence | #{fmt(j.blast_radius.score)} / #{fmt(j.blast_radius.confidence)} |",
      "| `hidden_risk` probability | #{fmt(j.hidden_risk)} |",
      "| `test_integrity_risk` probability | #{fmt(j.test_integrity_risk)} |",
      "| `intent_mismatch` probability | #{fmt(j.intent_mismatch)} |",
      "| `recommended_gate` (p human_review) | `#{j.recommended_gate.choice}` (#{fmt(hum)}) |"
    ]
  end

  defp rubric_section(nil), do: []

  defp rubric_section(r),
    do: [
      "",
      "#### Tier-2 Rubric Outcome",
      "- **Final score:** #{fmt(rf(r, :final_score, 0.0))} · **Penalties triggered:** #{length(rf(r, :penalties_triggered, []))}"
    ]

  defp hitl_section(%{decision: :hitl_required} = v, mode), do: ReviewGuidance.render(v, mode)
  defp hitl_section(_, _), do: []

  defp fmt(num) when is_number(num), do: :erlang.float_to_binary(num * 1.0, decimals: 2)
  defp fmt(other), do: inspect(other)
end
