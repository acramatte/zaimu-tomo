defmodule ZaimuTomo.PrGate.JevClient do
  @moduledoc """
  Calls TypeSafe System One (Jev) via `ReqLLM.evaluate/4` to assess semantic
  blast radius and hidden PR risks on gray-zone pull requests.
  """

  alias ZaimuTomo.PrGate.DiffAssembler

  @default_base_url "https://api.typesafe.ai"
  @default_model "jev-latest"
  @max_diff_chars 32_000
  @max_body_chars 2_000
  @valid_choices MapSet.new(["auto_merge", "ai_rubric_review", "human_review"])

  @questions %{
    "blast_radius" => %{
      "type" => "score",
      "instructions" =>
        "Based on the diff and metrics, how large is the blast radius if this has a subtle bug?",
      "criteria" => [
        "Isolated cosmetic or single-leaf UI copy change; zero data impact.",
        "Localized domain or UI change within one feature; clean rollback.",
        "Cross-module flows, background jobs, AI prompts, or multiple live screens.",
        "Shared core contracts, persistent data risk, auth boundary, or irreversible state change."
      ]
    },
    "hidden_risk" => %{
      type: :boolean,
      instructions:
        "Does the diff add subtle behavioral risks (races, missing auth filters, silent fallbacks, or secrets)?",
      criteria: %{
        true: "Concrete risky pattern present in the diff.",
        false: "Clean and self-contained without sneaky side effects."
      }
    },
    "test_integrity_risk" => %{
      type: :boolean,
      instructions:
        "Does this PR weaken, delete, or skip meaningful test assertions or add brittle workarounds?",
      criteria: %{
        true: "Deletes/relaxes assertions, skips tests, or stubs validation.",
        false: "Preserves existing guarantees proportionate to change."
      }
    },
    "intent_mismatch" => %{
      type: :boolean,
      instructions:
        "Does the diff implement behavior or scope creep contradicting the PR title and description?",
      criteria: %{
        true: "Unexpected out-of-scope or contradictory changes present.",
        false: "Changes align with the stated PR title and summary."
      }
    },
    "recommended_gate" => %{
      "type" => "choice",
      "instructions" => "Which PR review gate best fits this change given the facts and diff?",
      "criteria" => %{
        "auto_merge" => "Low-risk localized change aligned with intent and tested.",
        "ai_rubric_review" =>
          "Semantic, prompt, dataset, or medium change needing AI rubric review.",
        "human_review" =>
          "High-risk, ambiguous, poorly tested, or security/data-sensitive change."
      }
    }
  }

  @doc "Returns the static System One question specification sent to Jev."
  def questions, do: @questions

  @doc "Evaluates a PR's structured state and diff via `ReqLLM.evaluate/4`."
  @spec evaluate(map(), map(), keyword()) :: {:ok, map()} | {:error, term()}
  def evaluate(pr_input, facts, opts \\ []) when is_map(pr_input) and is_map(facts) do
    case Keyword.get(opts, :api_key) do
      key when is_binary(key) and byte_size(key) > 0 ->
        run_eval(key, pr_input, facts, opts)

      _ ->
        {:error, :missing_api_key}
    end
  end

  @doc "Builds the JSON-serializable state payload sent to TypeSafe Jev."
  @spec build_state(map(), map()) :: map()
  def build_state(pr_in, facts) do
    %{
      "title" => to_string(gk(pr_in, :title) || ""),
      "body" => pr_in |> gk(:body) |> to_string() |> String.slice(0, @max_body_chars),
      "changed_files" => Map.get(facts, :changed_files, []),
      "risk_zones" => Enum.map(Map.get(facts, :zones, []), &Atom.to_string/1),
      "metrics" => %{
        "prod_files_changed" => Map.get(facts, :prod_files_changed, 0),
        "prod_lines_changed" => Map.get(facts, :prod_lines_changed, 0),
        "test_files_changed" => Map.get(facts, :test_files_changed, 0),
        "test_lines_deleted" => Map.get(facts, :test_lines_deleted, 0),
        "cross_context_count" => Map.get(facts, :cross_context_count, 0),
        "direct_dependents_count" => Map.get(facts, :direct_dependents_count, 0),
        "transitive_dependents_count" => Map.get(facts, :transitive_dependents_count, 0),
        "lib_without_tests" => Map.get(facts, :lib_without_tests?, false),
        "diff_complete" => Map.get(facts, :diff_complete?, true),
        "diff_truncated" => Map.get(facts, :diff_truncated?, false),
        "diff_omitted_files" => Map.get(facts, :diff_omitted_files, [])
      },
      "diff" => resolve_diff_body(pr_in, facts)
    }
  end

  @doc "Rehydrates a serialized Jev assessment map (e.g. from `--jev-json`) into atom keys."
  @spec deserialize_assessment(map()) :: {:ok, map()} | {:error, :invalid_response}
  def deserialize_assessment(map) when is_map(map),
    do: parse_map(map, gk(map, :model), gk(map, :usage), false)

  def deserialize_assessment(_), do: {:error, :invalid_response}

  defp run_eval(key, pr_in, facts, opts) do
    model = Keyword.get(opts, :model, @default_model)
    spec = if String.starts_with?(model, "typesafe:"), do: model, else: "typesafe:#{model}"
    evaluator = Keyword.get(opts, :evaluator, &ReqLLM.evaluate/4)

    req_opts = [
      api_key: key,
      base_url: Keyword.get(opts, :base_url, @default_base_url),
      receive_timeout: Keyword.get(opts, :receive_timeout, 30_000),
      total_timeout: Keyword.get(opts, :total_timeout, 30_000),
      max_retries: Keyword.get(opts, :max_retries, 0),
      req_http_options: Keyword.get(opts, :req_http_options, [])
    ]

    case evaluator.(spec, build_state(pr_in, facts), @questions, req_opts) do
      {:ok, %ReqLLM.Response{object: a} = r} when is_map(a) ->
        parse_map(a, r.model, r.usage, true)

      {:error, reason} ->
        {:error, classify_error(reason)}

      _ ->
        {:error, :invalid_response}
    end
  end

  defp resolve_diff_body(pr_in, facts) do
    raw = to_string(gk(pr_in, :diff_body) || "")

    if String.trim(raw) != "" do
      DiffAssembler.truncate_with_marker(
        raw,
        @max_diff_chars,
        Map.get(facts, :diff_omitted_files, [])
      )
    else
      files = pr_in |> gk(:files) |> List.wrap() |> Enum.map(&norm_file/1)

      DiffAssembler.assemble_diff(files, Map.get(facts, :zones_by_file, %{}), @max_diff_chars).diff_body
    end
  end

  defp norm_file(f) do
    add = gk(f, :additions)
    del = gk(f, :deletions)

    %{
      path: to_string(gk(f, :path) || ""),
      additions: if(is_integer(add), do: add, else: 0),
      deletions: if(is_integer(del), do: del, else: 0),
      patch: gk(f, :patch)
    }
  end

  defp gk(map, atom_k) when is_map(map) do
    str_k = Atom.to_string(atom_k)
    if Map.has_key?(map, atom_k), do: map[atom_k], else: map[str_k]
  end

  defp gk(_, _), do: nil

  defp parse_map(map, model, usage, strict?) do
    with {:ok, br} <- parse_score(gk(map, :blast_radius), strict?),
         {:ok, hid} <- parse_prob(gk(map, :hidden_risk), strict?),
         {:ok, tst} <- parse_prob(gk(map, :test_integrity_risk), strict?),
         {:ok, int} <- parse_prob(gk(map, :intent_mismatch), strict?),
         {:ok, gate} <- parse_choice(gk(map, :recommended_gate), strict?) do
      {:ok,
       %{
         model: model,
         usage: norm_usage(usage),
         blast_radius: br,
         hidden_risk: hid,
         test_integrity_risk: tst,
         intent_mismatch: int,
         recommended_gate: gate
       }}
    end
  end

  defp parse_score(m, strict?) when is_map(m) do
    type_ok = not strict? or gk(m, :type) == "score"
    score = gk(m, :score)
    conf = gk(m, :confidence)
    probs = gk(m, :probabilities)

    if type_ok and is_number(score) and score >= 0 and score <= 3 and prob?(conf) and
         prob_map?(probs) do
      {:ok,
       %{
         score: score / 1,
         normalized_score: score / 3.0,
         confidence: conf / 1,
         probabilities: str_probs(probs)
       }}
    else
      {:error, :invalid_response}
    end
  end

  defp parse_score(_, _), do: {:error, :invalid_response}

  defp parse_prob(%{"type" => "boolean", "probability" => p}, true)
       when is_number(p) and p >= 0 and p <= 1, do: {:ok, p / 1}

  defp parse_prob(p, false) when is_number(p) and p >= 0 and p <= 1, do: {:ok, p / 1}
  defp parse_prob(_, _), do: {:error, :invalid_response}

  @choice_atoms %{
    "auto_merge" => :auto_merge,
    "ai_rubric_review" => :ai_rubric_review,
    "human_review" => :human_review
  }

  defp parse_choice(m, strict?) when is_map(m) do
    type_ok = not strict? or gk(m, :type) == "choice"
    choice = gk(m, :choice)
    conf = gk(m, :confidence)
    probs = gk(m, :probabilities)

    if type_ok and MapSet.member?(@valid_choices, choice) and prob?(conf) and prob_map?(probs) and
         Enum.all?(@choice_atoms, fn {s, a} ->
           Map.has_key?(probs, s) or Map.has_key?(probs, a)
         end) do
      {:ok, %{choice: choice, confidence: conf / 1, probabilities: str_probs(probs)}}
    else
      {:error, :invalid_response}
    end
  end

  defp parse_choice(_, _), do: {:error, :invalid_response}

  defp prob?(v), do: is_number(v) and v >= 0 and v <= 1
  defp prob_map?(p), do: is_map(p) and map_size(p) > 0 and Enum.all?(p, fn {_, v} -> prob?(v) end)
  defp str_probs(p), do: Map.new(p, fn {k, v} -> {to_string(k), v / 1} end)

  defp norm_usage(u) when is_map(u),
    do: %{
      input_tokens: gk(u, :input_tokens) || 0,
      output_tokens: gk(u, :output_tokens) || 0,
      total_tokens: gk(u, :total_tokens) || 0
    }

  defp norm_usage(_), do: %{input_tokens: 0, output_tokens: 0, total_tokens: 0}

  defp classify_error(%ReqLLM.Error.API.Timeout{}), do: :timeout

  defp classify_error(%ReqLLM.Error.API.Request{status: s})
       when is_integer(s) and s not in 200..299, do: {:http, s}

  defp classify_error(%ReqLLM.Error.API.Request{cause: %ReqLLM.Error.API.Response{status: s}})
       when is_integer(s) and s not in 200..299, do: {:http, s}

  defp classify_error(%ReqLLM.Error.API.Request{cause: %ReqLLM.Error.API.Response{status: s}})
       when s in 200..299, do: :invalid_response

  defp classify_error(%ReqLLM.Error.API.Request{cause: %{reason: :timeout}}), do: :timeout

  defp classify_error(%ReqLLM.Error.API.Request{cause: %{__struct__: m}})
       when m in [Req.TransportError, Finch.TransportError, Mint.TransportError], do: :transport

  defp classify_error(%ReqLLM.Error.API.Response{}), do: :invalid_response
  defp classify_error(_), do: :request_failed
end
