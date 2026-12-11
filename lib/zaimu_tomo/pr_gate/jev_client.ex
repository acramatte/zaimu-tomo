defmodule ZaimuTomo.PrGate.JevClient do
  @moduledoc """
  Calls TypeSafe System One (Jev) via `ReqLLM.evaluate/4` to assess semantic
  blast radius and hidden PR risks on gray-zone pull requests.

  Jev evaluates 5 orthogonal questions in one parallel request:
    * `blast_radius` (`:score`, 0..3 with descriptive levels)
    * `hidden_risk` (`:boolean` / `"noul"`)
    * `test_integrity_risk` (`:boolean` / `"noul"`)
    * `intent_mismatch` (`:boolean` / `"noul"`)
    * `recommended_gate` (`:choice` across `auto_merge`, `ai_rubric_review`, `human_review`)
  """

  alias ZaimuTomo.PrGate.BlastRadius

  @default_base_url "https://api.typesafe.ai"
  @default_model "jev-latest"
  @max_diff_chars 16_000
  @max_body_chars 2_000

  @questions %{
    "blast_radius" => %{
      "type" => "score",
      "instructions" =>
        "Based on the PR diff and dependency metrics, how large is the behavioral blast radius if this change has a subtle bug?",
      "criteria" => [
        "Isolated cosmetic, copy, or single-leaf UI change; easy to revert with zero data impact.",
        "Localized domain or UI behavior change within one feature; bounded user impact and clean rollback.",
        "Affects cross-module flows, background jobs, AI prompts, or multiple live screens; rollback may need coordination.",
        "Wide production impact: shared core contracts, persistent data corruption risk, auth boundary, or irreversible state change."
      ]
    },
    "hidden_risk" => %{
      type: :boolean,
      instructions:
        "Does the diff introduce subtle behavioral risks beyond what the file paths indicate (such as concurrency/race conditions, missing authorization checks, silent error swallowing, or PII/secret exposure)?",
      criteria: %{
        true:
          "Concrete risky pattern present in the diff such as silent fallback, missing scope/auth filter, unguarded race, or secret/PII leak.",
        false:
          "Changes appear clean and self-contained without sneaky side effects or hidden safety regressions."
      }
    },
    "test_integrity_risk" => %{
      type: :boolean,
      instructions:
        "Does this PR weaken, delete, or skip meaningful test assertions or add brittle workarounds instead of fixing root causes?",
      criteria: %{
        true:
          "Deletes or relaxes assertions, skips tests, stubs out real validation, or introduces a brittle test workaround.",
        false:
          "Preserves existing test guarantees and adds or updates assertions proportionate to the code change."
      }
    },
    "intent_mismatch" => %{
      type: :boolean,
      instructions:
        "Does the actual diff implement behavior, scope creep, or unrelated edits that contradict the PR title and description?",
      criteria: %{
        true:
          "Diff contains unexpected out-of-scope changes or contradicts what the PR title and description claim.",
        false: "Code changes align cleanly with the stated PR title and summary."
      }
    },
    "recommended_gate" => %{
      "type" => "choice",
      "instructions" =>
        "Which PR review gate best fits this change given the deterministic facts and diff?",
      "criteria" => %{
        "auto_merge" =>
          "Low-risk localized change clearly aligned with stated intent and verified by tests.",
        "ai_rubric_review" =>
          "Semantic, prompt, dataset, or medium domain change that should pass an AI rubric review before merge.",
        "human_review" =>
          "High-risk, ambiguous, poorly tested, or security/data-sensitive change requiring human maintainer sign-off."
      }
    }
  }

  @valid_choices MapSet.new(["auto_merge", "ai_rubric_review", "human_review"])

  @doc "Returns the static System One question specification sent to Jev."
  @spec questions() :: map()
  def questions, do: @questions

  @doc """
  Evaluates a PR's structured state and diff via `ReqLLM.evaluate/4`.

  Returns `{:ok, assessment}` or `{:error, reason}`.
  """
  @spec evaluate(map(), map(), keyword()) :: {:ok, map()} | {:error, term()}
  def evaluate(pr_input, facts, opts \\ []) when is_map(pr_input) and is_map(facts) do
    with {:ok, api_key} <- fetch_api_key(opts) do
      state = build_state(pr_input, facts)
      options = build_request_options(api_key, opts)
      evaluator = Keyword.get(opts, :evaluator, &ReqLLM.evaluate/4)
      model_spec = model_spec(Keyword.get(opts, :model, @default_model))

      case evaluator.(model_spec, state, @questions, options) do
        {:ok, %ReqLLM.Response{} = response} ->
          parse_response(response)

        {:error, reason} ->
          {:error, classify_request_error(reason)}

        _other ->
          {:error, :invalid_response}
      end
    end
  end

  @doc "Builds the JSON-serializable state payload sent to TypeSafe Jev."
  @spec build_state(map(), map()) :: map()
  def build_state(pr_input, facts) do
    title = to_string(Map.get(pr_input, :title) || Map.get(pr_input, "title") || "")
    body = to_string(Map.get(pr_input, :body) || Map.get(pr_input, "body") || "")
    diff_body = resolve_diff_body(pr_input)

    %{
      "title" => title,
      "body" => String.slice(body, 0, @max_body_chars),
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
        "lib_without_tests" => Map.get(facts, :lib_without_tests?, false)
      },
      "diff" => String.slice(diff_body, 0, @max_diff_chars)
    }
  end

  @doc "Rehydrates a serialized Jev assessment map (e.g. from `--jev-json`) into atom keys."
  @spec deserialize_assessment(map()) :: {:ok, map()} | {:error, :invalid_response}
  def deserialize_assessment(map) when is_map(map) do
    with {:ok, blast_radius} <-
           deserialize_blast_radius(get_key(map, :blast_radius, "blast_radius")),
         {:ok, hidden_risk} <- validate_prob(get_key(map, :hidden_risk, "hidden_risk")),
         {:ok, test_risk} <-
           validate_prob(get_key(map, :test_integrity_risk, "test_integrity_risk")),
         {:ok, intent} <- validate_prob(get_key(map, :intent_mismatch, "intent_mismatch")),
         {:ok, gate} <- deserialize_gate(get_key(map, :recommended_gate, "recommended_gate")) do
      {:ok,
       %{
         model: get_key(map, :model, "model"),
         usage: normalize_usage(get_key(map, :usage, "usage")),
         blast_radius: blast_radius,
         hidden_risk: hidden_risk,
         test_integrity_risk: test_risk,
         intent_mismatch: intent,
         recommended_gate: gate
       }}
    end
  end

  def deserialize_assessment(_), do: {:error, :invalid_response}

  defp resolve_diff_body(pr_input) do
    raw = to_string(Map.get(pr_input, :diff_body) || Map.get(pr_input, "diff_body") || "")

    if String.trim(raw) != "" do
      raw
    else
      pr_input
      |> get_files_field()
      |> assemble_diff_from_files()
    end
  end

  defp get_files_field(pr_input) do
    Map.get(pr_input, :files) || Map.get(pr_input, "files") || []
  end

  defp assemble_diff_from_files(files) when is_list(files) do
    files
    |> Enum.map(&format_file_diff/1)
    |> Enum.reject(&(&1 == ""))
    |> Enum.join("\n")
  end

  defp assemble_diff_from_files(_), do: ""

  defp format_file_diff(file) when is_map(file) do
    path = to_string(Map.get(file, :path) || Map.get(file, "path") || "")
    patch = Map.get(file, :patch) || Map.get(file, "patch")
    format_file_diff(path, patch)
  end

  defp format_file_diff("assets/package-lock.json", _patch), do: ""

  defp format_file_diff("mix.lock", patch) when is_binary(patch) do
    case BlastRadius.summarize_lockfile_patch(patch) do
      "" -> ""
      summary -> "--- mix.lock (summarized package version deltas)\n" <> summary
    end
  end

  defp format_file_diff(path, patch) when is_binary(patch) and patch != "" do
    "--- #{path}\n#{patch}"
  end

  defp format_file_diff(_path, _patch), do: ""

  defp build_request_options(api_key, opts) do
    [
      api_key: api_key,
      base_url: Keyword.get(opts, :base_url, @default_base_url),
      receive_timeout: Keyword.get(opts, :receive_timeout, 30_000),
      total_timeout: Keyword.get(opts, :total_timeout, 30_000),
      max_retries: Keyword.get(opts, :max_retries, 0),
      req_http_options: Keyword.get(opts, :req_http_options, [])
    ]
  end

  defp fetch_api_key(opts) do
    case Keyword.get(opts, :api_key) do
      key when is_binary(key) and byte_size(key) > 0 -> {:ok, key}
      _ -> {:error, :missing_api_key}
    end
  end

  defp model_spec(model) when is_binary(model) do
    if String.starts_with?(model, "typesafe:"), do: model, else: "typesafe:#{model}"
  end

  defp deserialize_blast_radius(br) when is_map(br) do
    parse_score(%{
      "type" => "score",
      "score" => get_key(br, :score, "score"),
      "confidence" => get_key(br, :confidence, "confidence"),
      "probabilities" => get_key(br, :probabilities, "probabilities")
    })
  end

  defp deserialize_blast_radius(_), do: {:error, :invalid_response}

  defp deserialize_gate(gate) when is_map(gate) do
    parse_choice(%{
      "type" => "choice",
      "choice" => get_key(gate, :choice, "choice"),
      "confidence" => get_key(gate, :confidence, "confidence"),
      "probabilities" => get_key(gate, :probabilities, "probabilities")
    })
  end

  defp deserialize_gate(_), do: {:error, :invalid_response}

  defp validate_prob(v) when is_number(v) and v >= 0 and v <= 1, do: {:ok, v / 1}
  defp validate_prob(_), do: {:error, :invalid_response}

  defp get_key(map, atom_key, string_key) do
    cond do
      Map.has_key?(map, atom_key) -> Map.get(map, atom_key)
      Map.has_key?(map, string_key) -> Map.get(map, string_key)
      true -> nil
    end
  end

  defp parse_response(%ReqLLM.Response{object: answers} = response) when is_map(answers) do
    with {:ok, blast_radius} <- parse_score(answers["blast_radius"]),
         {:ok, hidden_risk} <- parse_boolean(answers["hidden_risk"]),
         {:ok, test_integrity_risk} <- parse_boolean(answers["test_integrity_risk"]),
         {:ok, intent_mismatch} <- parse_boolean(answers["intent_mismatch"]),
         {:ok, recommended_gate} <- parse_choice(answers["recommended_gate"]) do
      {:ok,
       %{
         model: response.model,
         usage: normalize_usage(response.usage),
         blast_radius: blast_radius,
         hidden_risk: hidden_risk,
         test_integrity_risk: test_integrity_risk,
         intent_mismatch: intent_mismatch,
         recommended_gate: recommended_gate
       }}
    end
  end

  defp parse_response(_response), do: {:error, :invalid_response}

  defp parse_score(%{
         "type" => "score",
         "score" => score,
         "confidence" => confidence,
         "probabilities" => probs
       })
       when is_number(score) and score >= 0 and score <= 3 and is_number(confidence) and
              confidence >= 0 and confidence <= 1 and is_map(probs) do
    if valid_probability_map?(probs) do
      {:ok,
       %{
         score: score / 1,
         normalized_score: score / 3.0,
         confidence: confidence / 1,
         probabilities: Map.new(probs, fn {k, v} -> {to_string(k), v / 1} end)
       }}
    else
      {:error, :invalid_response}
    end
  end

  defp parse_score(_), do: {:error, :invalid_response}

  defp parse_boolean(%{"type" => "boolean", "probability" => prob})
       when is_number(prob) and prob >= 0 and prob <= 1 do
    {:ok, prob / 1}
  end

  defp parse_boolean(_), do: {:error, :invalid_response}

  defp parse_choice(%{
         "type" => "choice",
         "choice" => choice,
         "confidence" => confidence,
         "probabilities" => probs
       })
       when is_binary(choice) and is_number(confidence) and confidence >= 0 and confidence <= 1 and
              is_map(probs) do
    if MapSet.member?(@valid_choices, choice) and valid_probability_map?(probs) and
         Enum.all?(@valid_choices, &Map.has_key?(probs, &1)) do
      {:ok,
       %{
         choice: choice,
         confidence: confidence / 1,
         probabilities: Map.new(probs, fn {k, v} -> {to_string(k), v / 1} end)
       }}
    else
      {:error, :invalid_response}
    end
  end

  defp parse_choice(_), do: {:error, :invalid_response}

  defp valid_probability_map?(probs) when map_size(probs) > 0 do
    Enum.all?(probs, fn {_k, v} -> is_number(v) and v >= 0 and v <= 1 end)
  end

  defp valid_probability_map?(_), do: false

  defp normalize_usage(usage) when is_map(usage) do
    %{
      input_tokens: Map.get(usage, :input_tokens) || Map.get(usage, "input_tokens") || 0,
      output_tokens: Map.get(usage, :output_tokens) || Map.get(usage, "output_tokens") || 0,
      total_tokens: Map.get(usage, :total_tokens) || Map.get(usage, "total_tokens") || 0
    }
  end

  defp normalize_usage(_), do: %{input_tokens: 0, output_tokens: 0, total_tokens: 0}

  defp classify_request_error(%ReqLLM.Error.API.Timeout{}), do: :timeout

  defp classify_request_error(%ReqLLM.Error.API.Request{status: status})
       when is_integer(status) and status not in 200..299,
       do: {:http, status}

  defp classify_request_error(%ReqLLM.Error.API.Request{
         cause: %ReqLLM.Error.API.Response{status: status}
       })
       when is_integer(status) and status not in 200..299,
       do: {:http, status}

  defp classify_request_error(%ReqLLM.Error.API.Request{
         cause: %ReqLLM.Error.API.Response{status: status}
       })
       when status in 200..299,
       do: :invalid_response

  defp classify_request_error(%ReqLLM.Error.API.Request{cause: %{reason: :timeout}}),
    do: :timeout

  defp classify_request_error(%ReqLLM.Error.API.Request{
         cause: %{__struct__: module, reason: _reason}
       })
       when module in [Req.TransportError, Finch.TransportError, Mint.TransportError],
       do: :transport

  defp classify_request_error(%ReqLLM.Error.API.Response{}), do: :invalid_response
  defp classify_request_error(_reason), do: :request_failed
end
