defmodule ZaimuTomo.PrGate.Telemetry do
  @moduledoc """
  Structured verdict metadata embedded in PR Gate sticky comments, parsing for
  both v1 JSON metadata footers and legacy v0 comments, and canonical reason
  normalization for funnel aggregation.
  """

  @comment_marker "<!-- zaimu-tomo-pr-gate -->"
  @meta_prefix "<!-- zaimu-tomo-pr-gate-meta:"
  @meta_suffix " -->"
  @schema_version 1
  @max_text_length 160
  @hex_sha_regex ~r/\A[0-9a-f]{40}\z/i

  @badge_decisions %{
    "AUTO-MERGE ELIGIBLE" => "auto_merge",
    "TIER-2 RUBRIC REQUIRED" => "ai_rubric_then_auto",
    "HUMAN REVIEW REQUIRED" => "hitl_required",
    "HUMAN REVIEW RECOMMENDED" => "hitl_required"
  }

  @reason_prefixes [
    {"prod_lines_changed=", "limit:prod_lines_changed"},
    {"prod_files_changed=", "limit:prod_files_changed"},
    {"cross_context_count=", "limit:cross_context_count"},
    {"transitive_dependents=", "limit:transitive_dependents"},
    {"jev_blast_radius_score=", "jev:blast_radius_score"},
    {"jev_low_confidence=", "jev:low_confidence"},
    {"jev_hidden_risk=", "jev:hidden_risk"},
    {"jev_test_integrity_risk=", "jev:test_integrity_risk"},
    {"jev_intent_mismatch=", "jev:intent_mismatch"},
    {"jev_recommended_human_review=", "jev:recommended_human_review"},
    {"jev_unavailable:", "unavailable:jev"},
    {"rubric_unavailable:", "unavailable:rubric"},
    {"rubric_score=", "rubric:score"},
    {"rubric_penalties_triggered=", "rubric:penalties"},
    {"rubric_failed_criteria=", "rubric:failed_criteria"}
  ]

  @doc "Returns the HTML comment prefix used for structured PR Gate metadata."
  @spec meta_prefix() :: String.t()
  def meta_prefix, do: @meta_prefix

  @doc """
  Encodes an allowlisted JSON metadata footer for a PR Gate verdict.

  Untrusted filenames, PR titles, and PR bodies are intentionally excluded.
  Angle brackets are JSON-escaped so embedded text cannot close the HTML comment.
  """
  @spec encode_comment_meta(map(), :shadow | :enforce, keyword()) :: String.t()
  def encode_comment_meta(verdict, mode, opts \\ [])
      when is_map(verdict) and mode in [:shadow, :enforce] do
    facts = Map.get(verdict, :facts, %{})

    payload = %{
      "v" => @schema_version,
      "gate_mode" => Atom.to_string(mode),
      "decision" => Atom.to_string(verdict.decision),
      "tier" => Atom.to_string(verdict.tier),
      "reasons" => verdict |> Map.get(:reasons, []) |> Enum.map(&sanitize_text/1),
      "zones" => facts |> Map.get(:zones, []) |> Enum.map(&Atom.to_string/1),
      "hard_hitl_zones" => facts |> Map.get(:hard_hitl_zones, []) |> Enum.map(&Atom.to_string/1),
      "prod_files" => Map.get(facts, :prod_files_changed),
      "prod_lines" => Map.get(facts, :prod_lines_changed),
      "test_files" => Map.get(facts, :test_files_changed),
      "test_lines_deleted" => Map.get(facts, :test_lines_deleted),
      "cross_contexts" => Map.get(facts, :cross_context_count),
      "transitive_dependents" => Map.get(facts, :transitive_dependents_count),
      "diff_complete" => Map.get(facts, :diff_complete?),
      "head_sha" => valid_head_sha(opts[:head_sha] || Map.get(facts, :head_sha)),
      "jev" => encode_jev(Map.get(verdict, :jev)),
      "rubric" => encode_rubric(Map.get(verdict, :rubric))
    }

    safe_json =
      payload
      |> Jason.encode!()
      |> String.replace("<", "\\u003c")
      |> String.replace(">", "\\u003e")

    @meta_prefix <> safe_json <> @meta_suffix
  end

  @doc """
  Parses a PR Gate sticky comment into a normalized metadata map with string keys.

  Prefers the v1 JSON metadata footer and falls back to parsing legacy v0
  Markdown comments rendered before metadata footers existed.
  """
  @spec parse_comment(String.t()) :: {:ok, map()} | :error
  def parse_comment(body) when is_binary(body) do
    case parse_meta_footer(body) do
      {:ok, meta} -> {:ok, meta}
      :error -> parse_legacy_comment(body)
    end
  end

  def parse_comment(_), do: :error

  @doc """
  Maps a raw PR Gate reason string to one or more canonical rule buckets.
  """
  @spec normalize_reason(String.t()) :: [String.t()]
  def normalize_reason("hard_hitl_zones:" <> zones) do
    zones
    |> String.split(",", trim: true)
    |> Enum.map(&String.trim/1)
    |> Enum.reject(&(&1 == ""))
    |> Enum.map(&("zone:" <> &1))
    |> case do
      [] -> ["hard_hitl_zones"]
      list -> list
    end
  end

  def normalize_reason(reason) when is_binary(reason) do
    case Enum.find(@reason_prefixes, fn {prefix, _bucket} ->
           String.starts_with?(reason, prefix)
         end) do
      {_prefix, bucket} -> [bucket]
      nil -> [reason]
    end
  end

  defp parse_meta_footer(body) do
    case Regex.scan(~r/^<!-- zaimu-tomo-pr-gate-meta:(\{[^\r\n]*\}) -->\r?$/m, body)
         |> List.last() do
      [_, json] -> decode_meta_json(json)
      _ -> :error
    end
  end

  defp decode_meta_json(json) do
    with {:ok, raw} when is_map(raw) <- Jason.decode(json),
         decision when is_binary(decision) <- raw["decision"],
         tier when is_binary(tier) <- raw["tier"] do
      {:ok,
       %{
         "schema_version" => if(is_integer(raw["v"]), do: raw["v"], else: @schema_version),
         "gate_mode" => string_or_default(raw["gate_mode"], "unknown"),
         "decision" => decision,
         "tier" => tier,
         "reasons" => string_list(raw["reasons"]),
         "zones" => string_list(raw["zones"]),
         "hard_hitl_zones" => string_list(raw["hard_hitl_zones"]),
         "prod_files" => int_or_nil(raw["prod_files"]),
         "prod_lines" => int_or_nil(raw["prod_lines"]),
         "test_files" => int_or_nil(raw["test_files"]),
         "test_lines_deleted" => int_or_nil(raw["test_lines_deleted"]),
         "cross_contexts" => int_or_nil(raw["cross_contexts"]),
         "transitive_dependents" => int_or_nil(raw["transitive_dependents"]),
         "diff_complete" => bool_or_nil(raw["diff_complete"]),
         "head_sha" => valid_head_sha(raw["head_sha"]),
         "jev" => if(is_map(raw["jev"]), do: raw["jev"]),
         "rubric" => if(is_map(raw["rubric"]), do: raw["rubric"])
       }}
    else
      _ -> :error
    end
  end

  defp parse_legacy_comment(body) do
    with true <- String.starts_with?(body, @comment_marker),
         [_, badge, tier] <-
           Regex.run(~r/^### PR Gate — \*\*([^*]+)\*\* \(`([^`]+)`\)/m, body) do
      {prod_files, test_files} = parse_files_row(body)

      {:ok,
       %{
         "schema_version" => 0,
         "gate_mode" => infer_legacy_mode(body),
         "decision" => Map.get(@badge_decisions, String.trim(badge), "unknown"),
         "tier" => tier,
         "reasons" => parse_legacy_reasons(body),
         "zones" => parse_legacy_zones(body),
         "hard_hitl_zones" => [],
         "prod_files" => prod_files,
         "prod_lines" => parse_int_row(body, "Prod lines changed"),
         "test_files" => test_files,
         "test_lines_deleted" => parse_int_row(body, "Test lines deleted"),
         "cross_contexts" => parse_int_row(body, "Distinct prod contexts"),
         "transitive_dependents" => parse_transitive_row(body),
         "diff_complete" => parse_diff_evidence_row(body),
         "head_sha" => nil,
         "jev" => nil,
         "rubric" => nil
       }}
    else
      _ -> :error
    end
  end

  defp infer_legacy_mode(body) do
    cond do
      String.contains?(body, [
        "PR_GATE_MODE=shadow",
        "HUMAN REVIEW RECOMMENDED",
        "Shadow mode: human review is recommended"
      ]) ->
        "shadow"

      String.contains?(body, ["HUMAN REVIEW REQUIRED", "pr-hitl-approval"]) ->
        "enforce"

      true ->
        "unknown"
    end
  end

  defp parse_legacy_reasons(body) do
    case Regex.run(~r/^\*\*Reasons:\*\*\s*(.+)$/m, body) do
      [_, line] -> Regex.scan(~r/`([^`]+)`/, line) |> Enum.map(fn [_, token] -> token end)
      _ -> []
    end
  end

  defp parse_legacy_zones(body) do
    case Regex.run(~r/^\|\s*Risk zones\s*\|\s*(.+?)\s*\|$/m, body) do
      [_, "_none_"] -> []
      [_, cell] -> Regex.scan(~r/`([^`]+)`/, cell) |> Enum.map(fn [_, zone] -> zone end)
      _ -> []
    end
  end

  defp parse_files_row(body) do
    case Regex.run(
           ~r/^\|\s*Files changed \(prod \/ test\)\s*\|\s*\d+\s*\((\d+)\s*\/\s*(\d+)\)\s*\|$/m,
           body
         ) do
      [_, prod, test] -> {String.to_integer(prod), String.to_integer(test)}
      _ -> {nil, nil}
    end
  end

  defp parse_int_row(body, label) do
    pattern =
      Regex.compile!("^\\|\\s*" <> Regex.escape(label) <> "\\s*\\|\\s*(\\d+)\\s*\\|$", "m")

    case Regex.run(pattern, body) do
      [_, value] -> String.to_integer(value)
      _ -> nil
    end
  end

  defp parse_transitive_row(body) do
    case Regex.run(
           ~r/^\|\s*AST reverse dependents \(direct \/ transitive\)\s*\|\s*\d+\s*\/\s*(\d+)\s*\|$/m,
           body
         ) do
      [_, trans] -> String.to_integer(trans)
      _ -> nil
    end
  end

  defp parse_diff_evidence_row(body) do
    case Regex.run(~r/^\|\s*Diff evidence\s*\|\s*(.+?)\s*\|$/m, body) do
      [_, "Complete"] -> true
      [_, value] -> if(String.starts_with?(value, "Incomplete"), do: false)
      _ -> nil
    end
  end

  defp encode_jev(nil), do: nil

  defp encode_jev(j) when is_map(j) do
    gate = Map.get(j, :recommended_gate, %{})
    br = Map.get(j, :blast_radius, %{})
    probs = Map.get(gate, :probabilities, %{})

    %{
      "model" => sanitize_optional(Map.get(j, :model)),
      "blast_radius_score" => Map.get(br, :score),
      "blast_radius_confidence" => Map.get(br, :confidence),
      "hidden_risk" => Map.get(j, :hidden_risk),
      "test_integrity_risk" => Map.get(j, :test_integrity_risk),
      "intent_mismatch" => Map.get(j, :intent_mismatch),
      "recommended_gate" => sanitize_optional(Map.get(gate, :choice)),
      "human_review_prob" => Map.get(probs, "human_review", 0.0)
    }
  end

  defp encode_rubric(nil), do: nil

  defp encode_rubric(r) when is_map(r) do
    scores = rubric_field(r, :scores, [])
    penalties = rubric_field(r, :penalties_triggered, [])

    %{
      "final_score" => rubric_field(r, :final_score, 0.0),
      "penalties_count" => if(is_list(penalties), do: length(penalties), else: 0),
      "failed_criteria_count" =>
        if(is_list(scores),
          do: Enum.count(scores, &(rubric_field(&1, :status, "") == "fail")),
          else: 0
        )
    }
  end

  defp rubric_field(map, key, default) when is_map(map),
    do: Map.get(map, key) || Map.get(map, Atom.to_string(key), default)

  defp rubric_field(_, _, default), do: default

  defp valid_head_sha(sha) when is_binary(sha) do
    trimmed = String.trim(sha)
    if Regex.match?(@hex_sha_regex, trimmed), do: String.downcase(trimmed)
  end

  defp valid_head_sha(_), do: nil

  defp sanitize_optional(nil), do: nil
  defp sanitize_optional(value), do: sanitize_text(value)

  defp sanitize_text(value) do
    value
    |> to_string()
    |> String.replace_invalid("\u{FFFD}")
    |> String.replace(~r/[\p{Cc}\p{Cf}\p{Zl}\p{Zp}]/u, "\u{FFFD}")
    |> String.slice(0, @max_text_length)
  end

  defp string_list(list) when is_list(list), do: Enum.filter(list, &is_binary/1)
  defp string_list(_), do: []

  defp string_or_default(val, _default) when is_binary(val) and val != "", do: val
  defp string_or_default(_, default), do: default

  defp int_or_nil(val) when is_integer(val), do: val
  defp int_or_nil(_), do: nil

  defp bool_or_nil(val) when is_boolean(val), do: val
  defp bool_or_nil(_), do: nil
end
