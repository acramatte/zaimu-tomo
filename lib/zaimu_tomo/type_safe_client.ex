defmodule ZaimuTomo.TypeSafeClient do
  @moduledoc """
  Shadow verification of extracted invoice fields with TypeSafe System One.

  The generative verifier remains authoritative while this client records Jev's
  independent per-field error probabilities for evaluation. Shared questions,
  state projections, and shadow result schema live in `ZaimuTomo.DecisionSpec`.
  """

  alias ZaimuTomo.DecisionEvaluation
  alias ZaimuTomo.DecisionSpec

  # Pinned rather than `jev-latest`: jev-1.16.0 is TypeSafe's 24-month LTSafe
  # release, and the review threshold is tuned against one version.
  @default_model "jev-1.16.0"

  # TypeSafe serves every versioned Jev ID, but ReqLLM's catalog lags its
  # releases (jev-1.16.0 is not listed) and refuses string specs it does not
  # know. Versioned IDs outside the catalog go as an inline spec instead.
  @versioned_model ~r/\Ajev-\d+\.\d+\.\d+\z/

  @type extraction_payload :: DecisionSpec.extraction_payload()
  @type shadow_result :: DecisionSpec.shadow_result()

  @spec enabled?() :: boolean()
  def enabled?, do: Keyword.get(config(), :enabled, false)

  @doc "Current revision identifier for Jev evaluation questions and state projection."
  @spec prompt_version() :: String.t()
  def prompt_version, do: DecisionSpec.prompt_version(:ocr)

  @doc false
  @spec verification_payload(String.t(), extraction_payload(), String.t()) ::
          {:ok,
           %{
             state: map(),
             questions: map(),
             field_by_question: %{String.t() => String.t()},
             prompt_version: String.t()
           }}
          | {:error, term()}
  def verification_payload(markdown, extracted_data, currency_hint) do
    DecisionSpec.verification_payload(markdown, extracted_data, currency_hint)
  end

  @spec verify_extraction(String.t(), extraction_payload(), String.t(), keyword()) ::
          {:ok, shadow_result()} | {:error, term()} | :disabled
  def verify_extraction(markdown, extracted_data, currency_hint, config_overrides \\ [])

  def verify_extraction(markdown, extracted_data, currency_hint, config_overrides)
      when is_binary(markdown) and is_binary(currency_hint) and is_list(config_overrides) do
    config = Keyword.merge(config(), config_overrides)

    if Keyword.get(config, :enabled, false) do
      with {:ok, api_key} <- api_key(config),
           {:ok, threshold} <- review_threshold(config),
           {:ok, payload} <- verification_payload(markdown, extracted_data, currency_hint) do
        DecisionEvaluation.run(model_spec(config), payload, threshold, options(api_key, config))
      end
    else
      :disabled
    end
  end

  def verify_extraction(_markdown, _extracted_data, _currency_hint, _config_overrides),
    do: {:error, :invalid_input}

  @doc false
  def evaluate(state, questions, config) do
    with {:ok, key} <- api_key(config) do
      DecisionEvaluation.request(model_spec(config), state, questions, options(key, config))
    end
  end

  defp options(api_key, config) do
    [
      evaluator: Keyword.get(config, :evaluator, &ReqLLM.evaluate/4),
      api_key: api_key,
      base_url: Keyword.get(config, :base_url, "https://api.typesafe.ai"),
      receive_timeout: Keyword.get(config, :receive_timeout, 30_000),
      total_timeout: Keyword.get(config, :total_timeout, 10_000),
      max_retries: Keyword.get(config, :max_retries, 0),
      req_http_options: Keyword.get(config, :req_http_options, [])
    ]
  end

  @doc false
  @spec error_probability(number()) :: float()
  def error_probability(support_probability),
    do: DecisionSpec.error_probability(support_probability)

  @doc false
  @spec compose_shadow_result(String.t(), %{String.t() => float()}, float(), term()) ::
          shadow_result()
  def compose_shadow_result(model, probabilities, threshold, usage) do
    DecisionSpec.compose_shadow_result(model, probabilities, threshold, usage)
  end

  @doc "Returns the default TypeSafe model ID."
  @spec default_model() :: String.t()
  def default_model, do: @default_model

  @doc """
  Returns true when `model` (with or without the `typesafe:` prefix) can be
  called: a TypeSafe ID in `ReqLLM.evaluation_models/0` or any versioned
  `jev-X.Y.Z` ID.
  """
  @spec callable_model?(String.t()) :: boolean()
  def callable_model?(model) when is_binary(model) do
    id = String.replace_prefix(model, "typesafe:", "")
    Regex.match?(@versioned_model, id) or ("typesafe:" <> id) in ReqLLM.evaluation_models()
  end

  @doc false
  @spec model_spec(keyword()) :: String.t() | map()
  def model_spec(config) do
    id = config |> Keyword.get(:model, @default_model) |> String.replace_prefix("typesafe:", "")
    spec = "typesafe:" <> id

    if Regex.match?(@versioned_model, id) and spec not in ReqLLM.evaluation_models(),
      do: inline_model_spec(id),
      else: spec
  end

  # Same System One contract ReqLLM's catalog declares for its listed Jev IDs.
  defp inline_model_spec(id) do
    %{
      provider: :typesafe,
      id: id,
      capabilities: %{evaluate: true},
      execution: %{
        evaluate: %{
          supported: true,
          family: "typesafe_systemone",
          wire_protocol: "typesafe_systemone",
          path: "/v1/systemone",
          provider_model_id: id
        }
      }
    }
  end

  defp api_key(config) do
    case Keyword.get(config, :api_key) do
      api_key when is_binary(api_key) and byte_size(api_key) > 0 -> {:ok, api_key}
      _api_key -> {:error, :missing_api_key}
    end
  end

  defp review_threshold(config) do
    case Keyword.get(config, :review_threshold, 0.8) do
      threshold when is_number(threshold) and threshold >= 0 and threshold <= 1 ->
        {:ok, threshold / 1}

      _threshold ->
        {:error, :invalid_configuration}
    end
  end

  defp config, do: Application.fetch_env!(:zaimu_tomo, :typesafe)
end
