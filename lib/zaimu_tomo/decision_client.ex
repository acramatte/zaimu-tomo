defmodule ZaimuTomo.DecisionClient do
  @moduledoc """
  Unified benchmark and verification client for decision-model providers.

  Supports TypeSafe Jev (`:typesafe`), Cloudflare Clef-2 (`:cloudflare`), Google
  Gemini Decision (`:google`), OpenRouter (`:openrouter`), and OpenAI Decisions
  (`:openai`) through a single shadow-map output contract.
  """

  alias Mint.TransportError, as: MintTransportError
  alias Req.TransportError, as: ReqTransportError
  alias ReqLLM.Error.API.JSONDecode, as: APIJSONDecodeError
  alias ReqLLM.Error.API.Request, as: APIRequestError
  alias ReqLLM.Error.API.Response, as: APIResponseError
  alias ReqLLM.Error.API.Timeout, as: APITimeoutError
  alias ReqLLM.Error.Invalid.Capability, as: InvalidCapabilityError
  alias ReqLLM.Error.Invalid.Parameter, as: InvalidParameterError
  alias ReqLLM.Error.Invalid.Provider, as: InvalidProviderError
  alias ReqLLM.Error.Validation.Error, as: ValidationError
  alias ReqLLM.Response
  alias ZaimuTomo.ClefClient
  alias ZaimuTomo.DecisionSpec

  @providers [:typesafe, :cloudflare, :google, :openrouter, :openai]
  @doc_input_modes [:pdf, :pdf_ocr, :image, :image_ocr, :document, :document_ocr]
  @all_input_modes [:ocr | @doc_input_modes]

  @default_ocr_total_timeout_ms 10_000
  @default_doc_total_timeout_ms 60_000
  @default_receive_timeout_ms 30_000
  @default_review_threshold 0.5
  @default_max_retries 0

  @provider_specs %{
    typesafe: %{
      app_key: :typesafe,
      wire_protocol: "typesafe_systemone",
      evaluate_path: "/v1/systemone",
      env_vars: ["TYPESAFE_API_KEY"],
      default_model: "jev-1.14.0",
      input_modes: [:ocr]
    },
    cloudflare: %{
      app_key: :cloudflare,
      input_modes: [:ocr]
    },
    google: %{
      app_key: :google,
      wire_protocol: "google_decisions",
      evaluate_path: "/v1beta/decisions",
      env_vars: ["GOOGLE_API_KEY", "GEMINI_API_KEY"],
      default_model: "gemini-decision-2",
      input_modes: @all_input_modes
    },
    openrouter: %{
      app_key: :openrouter,
      wire_protocol: "openrouter_decisions",
      evaluate_path: "/api/v1/decisions",
      env_vars: ["OPENROUTER_API_KEY"],
      default_model: "google/gemini-decision-2",
      input_modes: [:ocr]
    },
    openai: %{
      app_key: :openai,
      wire_protocol: "openai_decisions",
      evaluate_path: "/v1/decisions",
      env_vars: ["OPENAI_API_KEY"],
      default_model: "gpt-6-luna",
      input_modes: [:ocr]
    }
  }

  @type provider :: :typesafe | :cloudflare | :google | :openrouter | :openai
  @type input_mode :: DecisionSpec.input_mode()

  @doc """
  Lists all supported decision-model providers in canonical order.
  """
  @spec providers() :: [provider()]
  def providers, do: @providers

  @doc """
  Lists input modes supported by the given provider.
  """
  @spec supported_input_modes(provider() | String.t() | nil) :: [input_mode()]
  def supported_input_modes(provider) do
    case normalize_provider(provider) do
      {:ok, norm_provider} -> Map.fetch!(@provider_specs, norm_provider).input_modes
      {:error, _reason} -> []
    end
  end

  @doc """
  Returns the default model ID for the given provider.
  """
  @spec default_model(provider() | String.t() | nil) :: String.t() | nil
  def default_model(provider) do
    case normalize_provider(provider) do
      {:ok, :cloudflare} ->
        ClefClient.configured_model()

      {:ok, norm_provider} ->
        spec = Map.fetch!(@provider_specs, norm_provider)
        app_cfg = Application.get_env(:zaimu_tomo, spec.app_key, [])
        non_blank_string(Keyword.get(app_cfg, :model)) || spec.default_model

      {:error, _reason} ->
        nil
    end
  end

  @doc """
  Normalizes a provider atom or string into a canonical provider atom.
  """
  @spec normalize_provider(atom() | String.t() | nil) ::
          {:ok, provider()} | {:error, {:invalid_provider, term()}}
  def normalize_provider(nil), do: {:ok, :typesafe}
  def normalize_provider(provider) when provider in @providers, do: {:ok, provider}

  def normalize_provider(provider) when is_binary(provider) do
    case String.downcase(String.trim(provider)) do
      "" -> {:ok, :typesafe}
      "typesafe" -> {:ok, :typesafe}
      "cloudflare" -> {:ok, :cloudflare}
      "google" -> {:ok, :google}
      "openrouter" -> {:ok, :openrouter}
      "openai" -> {:ok, :openai}
      other -> {:error, {:invalid_provider, other}}
    end
  end

  def normalize_provider(other), do: {:error, {:invalid_provider, other}}

  @doc """
  Validates provider credentials, model, and input-mode compatibility.
  """
  @spec validate_config(provider() | String.t() | nil, keyword()) :: :ok | {:error, term()}
  def validate_config(provider, opts \\ []) do
    with {:ok, norm_provider} <- normalize_provider(provider),
         {:ok, norm_input_mode} <- resolve_and_check_input_mode(norm_provider, opts),
         :ok <- check_model_option(Keyword.get(opts, :model)) do
      validate_provider_credentials(norm_provider, norm_input_mode, opts)
    end
  end

  @doc """
  Verifies an OCR markdown extraction against the selected decision provider.
  """
  @spec verify_extraction(String.t() | nil, map(), String.t() | nil, keyword()) ::
          {:ok, map()} | {:error, term()}
  def verify_extraction(markdown, extracted_data, currency_hint, opts \\ []) do
    provider = Keyword.get(opts, :provider, :typesafe)

    with {:ok, norm_provider} <- normalize_provider(provider),
         {:ok, :ocr} <- check_ocr_input_mode(norm_provider, Keyword.get(opts, :input_mode)) do
      run_ocr_verification(norm_provider, markdown, extracted_data, currency_hint, opts)
    end
  end

  @doc """
  Verifies an extraction using direct document bytes (PDF or image) and optional OCR markdown.
  """
  @spec verify_document_extraction(map(), map(), String.t() | nil, keyword()) ::
          {:ok, map()} | {:error, term()}
  def verify_document_extraction(document_input, extracted_data, currency_hint, opts \\ []) do
    provider = Keyword.get(opts, :provider, :google)
    default_mode = Keyword.get(opts, :input_mode) || :pdf

    with {:ok, norm_provider} <- normalize_provider(provider),
         {:ok, norm_mode} <- check_supported_input_mode(norm_provider, default_mode) do
      run_document_verification(
        norm_provider,
        norm_mode,
        document_input,
        extracted_data,
        currency_hint,
        opts
      )
    end
  end

  defp run_ocr_verification(:cloudflare, markdown, extracted_data, currency_hint, opts) do
    cf_opts = normalize_cloudflare_opts(opts)

    with :ok <- validate_provider_credentials(:cloudflare, :ocr, cf_opts) do
      started_ms = System.monotonic_time(:millisecond)

      case ClefClient.verify_extraction(markdown, extracted_data, currency_hint, cf_opts) do
        {:ok, result} ->
          latency_ms = elapsed_ms(started_ms)

          enriched =
            Map.merge(result, %{
              "provider" => "cloudflare",
              "input_mode" => "ocr",
              "latency_ms" => latency_ms
            })

          {:ok, enriched}

        {:error, reason} ->
          {:error, reason}
      end
    end
  end

  defp run_ocr_verification(provider, markdown, extracted_data, currency_hint, opts) do
    with {:ok, config} <- resolve_eval_config(provider, :ocr, opts),
         {:ok, payload} <-
           DecisionSpec.verification_payload(markdown, extracted_data, currency_hint) do
      evaluate_decision(provider, :ocr, payload, config)
    end
  end

  defp normalize_cloudflare_opts(opts) do
    case {Keyword.has_key?(opts, :req_options), Keyword.get(opts, :req_http_options)} do
      {false, http_opts} when is_list(http_opts) -> Keyword.put(opts, :req_options, http_opts)
      _other -> opts
    end
  end

  defp run_document_verification(:cloudflare, :ocr, _doc, _extracted, _currency, _opts) do
    {:error, {:unsupported_input_mode, :cloudflare, :ocr}}
  end

  defp run_document_verification(provider, :ocr, _doc, extracted_data, currency_hint, opts) do
    run_ocr_verification(
      provider,
      Keyword.get(opts, :ocr_markdown),
      extracted_data,
      currency_hint,
      opts
    )
  end

  defp run_document_verification(
         provider,
         input_mode,
         document_input,
         extracted_data,
         currency_hint,
         opts
       ) do
    doc_opts = Keyword.put(opts, :input_mode, input_mode)

    with {:ok, config} <- resolve_eval_config(provider, input_mode, opts),
         {:ok, payload} <-
           DecisionSpec.document_verification_payload(
             document_input,
             extracted_data,
             currency_hint,
             doc_opts
           ) do
      evaluate_decision(provider, input_mode, payload, config)
    end
  end

  defp resolve_and_check_input_mode(provider, opts) do
    case Keyword.get(opts, :input_mode) do
      nil -> {:ok, :ocr}
      mode -> check_supported_input_mode(provider, mode)
    end
  end

  defp check_ocr_input_mode(_provider, nil), do: {:ok, :ocr}

  defp check_ocr_input_mode(provider, input_mode) do
    with {:ok, norm_mode} <- DecisionSpec.normalize_input_mode(input_mode) do
      if norm_mode == :ocr do
        {:ok, :ocr}
      else
        {:error, {:unsupported_input_mode, provider, norm_mode}}
      end
    end
  end

  defp check_supported_input_mode(provider, input_mode) do
    with {:ok, norm_mode} <- DecisionSpec.normalize_input_mode(input_mode) do
      if norm_mode in supported_input_modes(provider) do
        {:ok, norm_mode}
      else
        {:error, {:unsupported_input_mode, provider, norm_mode}}
      end
    end
  end

  defp check_model_option(nil), do: :ok

  defp check_model_option(model) when is_binary(model) do
    if String.trim(model) == "", do: {:error, :invalid_model}, else: :ok
  end

  defp check_model_option(_other), do: {:error, :invalid_model}

  defp validate_provider_credentials(:cloudflare, _input_mode, opts) do
    case ClefClient.validate_config(opts) do
      {:ok, _cfg} -> :ok
      :ok -> :ok
      {:error, reason} -> {:error, reason}
    end
  end

  defp validate_provider_credentials(provider, _input_mode, opts) do
    with {:ok, _api_key} <- resolve_api_key(provider, opts) do
      :ok
    end
  end

  defp resolve_eval_config(provider, input_mode, opts) do
    with :ok <- check_model_option(Keyword.get(opts, :model)),
         {:ok, api_key} <- resolve_api_key(provider, opts) do
      spec = Map.fetch!(@provider_specs, provider)
      app_cfg = Application.get_env(:zaimu_tomo, spec.app_key, [])
      ts_cfg = Application.get_env(:zaimu_tomo, :typesafe, [])

      total_timeout = resolve_total_timeout(input_mode, opts, app_cfg)
      receive_timeout = resolve_receive_timeout(opts, app_cfg, total_timeout)

      {:ok,
       %{
         spec: spec,
         api_key: api_key,
         model: non_blank_string(Keyword.get(opts, :model)) || default_model(provider),
         base_url:
           non_blank_string(Keyword.get(opts, :base_url)) ||
             non_blank_string(Keyword.get(app_cfg, :base_url)),
         review_threshold:
           Keyword.get(opts, :review_threshold) || Keyword.get(ts_cfg, :review_threshold) ||
             @default_review_threshold,
         receive_timeout: receive_timeout,
         total_timeout: total_timeout,
         max_retries: resolve_integer_opt(opts, app_cfg, :max_retries, @default_max_retries),
         zdr: Keyword.get(opts, :zdr, true),
         provider_options: Keyword.get(opts, :provider_options),
         req_http_options: Keyword.get(opts, :req_http_options)
       }}
    end
  end

  defp resolve_api_key(provider, opts) do
    case non_blank_string(Keyword.get(opts, :api_key)) do
      nil ->
        resolve_configured_or_env_api_key(provider)

      api_key ->
        {:ok, api_key}
    end
  end

  defp resolve_configured_or_env_api_key(provider) do
    spec = Map.fetch!(@provider_specs, provider)
    app_cfg = Application.get_env(:zaimu_tomo, spec.app_key, [])

    if Keyword.get(app_cfg, :enabled) == false do
      {:error, :disabled}
    else
      case non_blank_string(Keyword.get(app_cfg, :api_key)) || first_env_var(spec.env_vars) do
        nil -> {:error, :missing_api_key}
        api_key -> {:ok, api_key}
      end
    end
  end

  defp resolve_total_timeout(input_mode, opts, app_cfg) do
    default =
      if input_mode == :ocr do
        @default_ocr_total_timeout_ms
      else
        @default_doc_total_timeout_ms
      end

    resolve_integer_opt(opts, app_cfg, :total_timeout, default)
  end

  defp resolve_receive_timeout(opts, app_cfg, total_timeout) do
    configured = resolve_integer_opt(opts, app_cfg, :receive_timeout, @default_receive_timeout_ms)
    max(configured, total_timeout)
  end

  defp resolve_integer_opt(opts, app_cfg, key, default) do
    case Keyword.get(opts, key) do
      val when is_integer(val) and val >= 0 -> val
      _ -> non_neg_app_int(Keyword.get(app_cfg, key), default)
    end
  end

  defp non_neg_app_int(val, _default) when is_integer(val) and val >= 0, do: val
  defp non_neg_app_int(_val, default), do: default

  defp evaluate_decision(provider, input_mode, payload, config) do
    spec = config.spec
    model_spec = build_model_spec(provider, config.model, spec)
    questions = DecisionSpec.format_questions_for_protocol(payload.questions, spec.wire_protocol)
    eval_opts = build_eval_opts(provider, spec, config)

    started_ms = System.monotonic_time(:millisecond)
    eval_result = ReqLLM.evaluate(model_spec, payload.state, questions, eval_opts)
    latency_ms = elapsed_ms(started_ms)

    handle_evaluate_result(eval_result, provider, input_mode, payload, config, latency_ms)
  end

  defp handle_evaluate_result(
         {:error, error},
         _provider,
         _input_mode,
         _payload,
         _config,
         _latency_ms
       ) do
    {:error, map_error(error)}
  end

  defp handle_evaluate_result(
         {:ok, %Response{error: error}},
         _provider,
         _input_mode,
         _payload,
         _config,
         _latency_ms
       )
       when not is_nil(error) do
    {:error, map_error(error)}
  end

  defp handle_evaluate_result(
         {:ok, %Response{} = response},
         provider,
         input_mode,
         payload,
         config,
         latency_ms
       ) do
    case extract_probabilities(response.object, payload.questions, payload.field_by_question) do
      {:ok, probabilities} ->
        shadow =
          DecisionSpec.compose_shadow_result(
            non_blank_string(response.model) || config.model,
            probabilities,
            config.review_threshold,
            response.usage,
            prompt_version: payload.prompt_version,
            provider: Atom.to_string(provider),
            input_mode: Atom.to_string(input_mode),
            latency_ms: latency_ms
          )

        {:ok, shadow}

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp build_model_spec(provider, model_id, spec) do
    %{
      provider: provider,
      id: model_id,
      capabilities: %{evaluate: true, chat: false},
      execution: %{
        evaluate: %{
          supported: true,
          family: spec.wire_protocol,
          wire_protocol: spec.wire_protocol,
          transport: "http",
          path: spec.evaluate_path,
          provider_model_id: model_id
        }
      }
    }
  end

  defp build_eval_opts(provider, spec, config) do
    [
      api_key: config.api_key,
      evaluate_path: spec.evaluate_path,
      receive_timeout: config.receive_timeout,
      total_timeout: config.total_timeout,
      max_retries: config.max_retries
    ]
    |> maybe_put_opt(:base_url, config.base_url)
    |> maybe_put_opt(:req_http_options, config.req_http_options)
    |> maybe_put_opt(:provider_options, resolve_provider_options(provider, config))
  end

  defp resolve_provider_options(:openrouter, %{zdr: true, provider_options: nil}) do
    [openrouter_provider: %{zdr: true}]
  end

  defp resolve_provider_options(:openrouter, %{zdr: true, provider_options: custom})
       when is_list(custom) do
    Keyword.put_new(custom, :openrouter_provider, %{zdr: true})
  end

  defp resolve_provider_options(_provider, %{provider_options: custom}) when is_list(custom) do
    custom
  end

  defp resolve_provider_options(_provider, _config), do: nil

  defp maybe_put_opt(opts, _key, nil), do: opts
  defp maybe_put_opt(opts, key, value), do: Keyword.put(opts, key, value)

  defp extract_probabilities(object, questions, field_by_question)
       when is_map(object) and is_map(questions) do
    questions
    |> Map.keys()
    |> Enum.reduce_while({:ok, %{}}, fn question_name, {:ok, acc} ->
      case parse_answer_probability(Map.get(object, question_name)) do
        {:ok, prob} ->
          field_name = Map.fetch!(field_by_question, question_name)
          {:cont, {:ok, Map.put(acc, field_name, prob)}}

        :error ->
          {:halt, {:error, :invalid_response}}
      end
    end)
  end

  defp extract_probabilities(_other, _questions, _field_by_question),
    do: {:error, :invalid_response}

  defp parse_answer_probability(%{"probability" => prob})
       when is_number(prob) and prob >= 0 and prob <= 1,
       do: {:ok, DecisionSpec.error_probability(prob)}

  defp parse_answer_probability(%{probability: prob})
       when is_number(prob) and prob >= 0 and prob <= 1,
       do: {:ok, DecisionSpec.error_probability(prob)}

  defp parse_answer_probability(prob)
       when is_number(prob) and prob >= 0 and prob <= 1,
       do: {:ok, DecisionSpec.error_probability(prob)}

  defp parse_answer_probability(_other), do: :error

  defp map_error(%APITimeoutError{}), do: :timeout
  defp map_error(%APIJSONDecodeError{}), do: :invalid_response
  defp map_error(%InvalidParameterError{}), do: :invalid_parameter
  defp map_error(%InvalidCapabilityError{}), do: :invalid_parameter
  defp map_error(%InvalidProviderError{}), do: :invalid_parameter

  defp map_error(%APIResponseError{status: status})
       when is_integer(status) and status not in 200..299,
       do: {:http, status}

  defp map_error(%APIResponseError{}), do: :invalid_response

  defp map_error(%APIRequestError{status: status})
       when is_integer(status) and status not in 200..299,
       do: {:http, status}

  defp map_error(%APIRequestError{cause: %APIResponseError{status: status}})
       when is_integer(status) and status not in 200..299,
       do: {:http, status}

  defp map_error(%APIRequestError{cause: %APIResponseError{}}), do: :invalid_response
  defp map_error(%APIRequestError{kind: :timeout}), do: :timeout

  defp map_error(%APIRequestError{cause: cause, reason: reason}),
    do: map_request_failure(cause, reason)

  defp map_error(%ValidationError{tag: :invalid_response}), do: :invalid_response
  defp map_error(%ValidationError{}), do: :invalid_parameter
  defp map_error(%MintTransportError{reason: :timeout}), do: :timeout
  defp map_error(%MintTransportError{}), do: :transport
  defp map_error(%ReqTransportError{reason: :timeout}), do: :timeout
  defp map_error(%ReqTransportError{}), do: :transport
  defp map_error(:timeout), do: :timeout
  defp map_error(other) when is_atom(other), do: other
  defp map_error(_other), do: :request_failed

  defp map_request_failure(cause, reason) do
    cond do
      timeout_cause?(cause) or reason in [:timeout, :connect_timeout] ->
        :timeout

      transport_cause?(cause) ->
        :transport

      true ->
        :request_failed
    end
  end

  defp timeout_cause?(:timeout), do: true
  defp timeout_cause?(%MintTransportError{reason: :timeout}), do: true
  defp timeout_cause?(%ReqTransportError{reason: :timeout}), do: true
  defp timeout_cause?(%{reason: :timeout}), do: true
  defp timeout_cause?(_other), do: false

  defp transport_cause?(%MintTransportError{}), do: true
  defp transport_cause?(%ReqTransportError{}), do: true
  defp transport_cause?(_other), do: false

  defp first_env_var(env_vars) do
    Enum.find_value(env_vars, fn var ->
      var |> System.get_env() |> non_blank_string()
    end)
  end

  defp non_blank_string(value) when is_binary(value) do
    trimmed = String.trim(value)
    if trimmed == "", do: nil, else: trimmed
  end

  defp non_blank_string(_other), do: nil

  defp elapsed_ms(started_ms) do
    max(System.monotonic_time(:millisecond) - started_ms, 0)
  end
end
