defmodule ZaimuTomo.DecisionClient do
  @moduledoc """
  Prepare an evaluator for a dataset replay. Only Jev and Clef are production
  backends. Other credentials and raw document inputs are benchmark-only.
  """
  alias ZaimuTomo.ClefClient
  alias ZaimuTomo.DecisionEvaluation
  alias ZaimuTomo.DecisionSpec
  alias ZaimuTomo.TypeSafeClient

  @providers [:typesafe, :cloudflare, :google, :openrouter, :openai]
  @protocols %{
    google:
      {"gemini-decision-2", "google_decisions", "/v1beta/decisions",
       ~w(GOOGLE_API_KEY GEMINI_API_KEY)},
    openrouter:
      {"google/gemini-decision-2", "openrouter_decisions", "/api/v1/decisions",
       ~w(OPENROUTER_API_KEY)},
    openai: {"gpt-6-luna", "openai_decisions", "/v1/decisions", ~w(OPENAI_API_KEY)}
  }
  @type provider :: :typesafe | :cloudflare | :google | :openrouter | :openai
  def providers, do: @providers

  def supported_input_modes(provider) do
    case normalize_provider(provider) do
      {:ok, :google} -> DecisionSpec.input_modes()
      {:ok, _} -> [:ocr]
      {:error, _} -> []
    end
  end

  def default_model(provider) do
    case normalize_provider(provider) do
      {:ok, :cloudflare} ->
        ClefClient.configured_model()

      {:ok, :typesafe} ->
        non_blank_string(config(:typesafe)[:model]) || TypeSafeClient.default_model()

      {:ok, other} ->
        non_blank_string(config(other)[:model]) || elem(Map.fetch!(@protocols, other), 0)

      {:error, _} ->
        nil
    end
  end

  defp config(provider), do: Application.get_env(:zaimu_tomo, provider, [])

  def normalize_provider(nil), do: {:ok, :typesafe}
  def normalize_provider(provider) when provider in @providers, do: {:ok, provider}

  def normalize_provider(name) when is_binary(name) do
    value = name |> String.trim() |> String.downcase()

    case Enum.find(@providers, &(to_string(&1) == value)) do
      nil when value == "" -> {:ok, :typesafe}
      nil -> {:error, {:invalid_provider, value}}
      provider -> {:ok, provider}
    end
  end

  def normalize_provider(other), do: {:error, {:invalid_provider, other}}

  def validate_config(provider, opts \\ []) do
    with {:ok, _} <- prepare(Keyword.put(opts, :provider, provider)), do: :ok
  end

  def verify_extraction(text, extracted, hint, opts \\ []) do
    with {:ok, :ocr} <- DecisionSpec.normalize_input_mode(opts[:input_mode]),
         {:ok, verify} <- prepare(opts) do
      strip_error_meta(verify.(text, extracted, hint))
    else
      {:ok, mode} -> {:error, {:unsupported_input_mode, opts[:provider], mode}}
      error -> error
    end
  end

  def verify_document_extraction(doc, extracted, hint, opts \\ []) do
    with {:ok, verify} <- prepare(Keyword.merge([provider: :google, input_mode: :pdf], opts)) do
      strip_error_meta(verify.(doc, extracted, hint))
    end
  end

  defp strip_error_meta({:error, reason, _meta}), do: {:error, reason}
  defp strip_error_meta(other), do: other

  def prepare(opts) do
    with {:ok, provider} <- normalize_provider(opts[:provider]),
         {:ok, mode} <- DecisionSpec.normalize_input_mode(opts[:input_mode]),
         :ok <- check_mode(provider, mode),
         :ok <- check_overrides(opts),
         {:ok, resolution} <- DecisionSpec.resolution(opts[:image_resolution]),
         {:ok, verify} <-
           evaluator(provider, mode, Keyword.put(opts, :image_resolution, resolution)) do
      {:ok,
       fn input, extracted, hint ->
         started = System.monotonic_time(:millisecond)

         with {:ok, shadow} <- verify.(input, extracted, hint) do
           metadata = %{
             "model" =>
               non_blank_string(shadow["model"]) || opts[:model] || default_model(provider),
             "provider" => to_string(provider),
             "input_mode" => to_string(mode),
             "latency_ms" => System.monotonic_time(:millisecond) - started
           }

           {:ok, Map.merge(shadow, metadata)}
         end
       end}
    end
  end

  defp check_overrides(opts) do
    valid =
      Enum.all?(opts, fn
        {:review_threshold, t} -> is_number(t) and t >= 0 and t <= 1
        {k, n} when k in [:receive_timeout, :total_timeout] -> is_integer(n) and n > 0
        {:max_retries, n} -> is_integer(n) and n >= 0
        _ -> true
      end)

    if valid, do: :ok, else: {:error, :invalid_configuration}
  end

  def check_mode(provider, mode) do
    if mode in supported_input_modes(provider),
      do: :ok,
      else: {:error, {:unsupported_input_mode, provider, mode}}
  end

  defp evaluator(:cloudflare, _, opts) do
    opts =
      if opts[:req_http_options],
        do: Keyword.put_new(opts, :req_options, opts[:req_http_options]),
        else: opts

    with {:ok, _} <- ClefClient.validate_config(opts),
         do: {:ok, &ClefClient.verify_extraction_with_meta(&1, &2, &3, opts)}
  end

  defp evaluator(:typesafe, _, opts) do
    model = Keyword.get(opts, :model, default_model(:typesafe))

    with {:ok, key} <- api_key(:typesafe, opts, ["TYPESAFE_API_KEY"]),
         true <-
           (is_binary(model) and TypeSafeClient.callable_model?(model)) or
             {:error, :invalid_model} do
      overrides = Keyword.merge(opts, enabled: true, api_key: key)
      {:ok, &TypeSafeClient.verify_extraction(&1, &2, &3, overrides)}
    end
  end

  defp evaluator(provider, mode, opts) do
    {default, protocol, path, keys} = Map.fetch!(@protocols, provider)
    cfg = Keyword.merge(config(provider), opts)
    model = non_blank_string(Keyword.get(cfg, :model, default))
    threshold = Keyword.get(cfg, :review_threshold, 0.5)

    with {:ok, key} <- api_key(provider, opts, keys),
         true <- is_binary(model) or {:error, :invalid_model},
         true <-
           (is_number(threshold) and threshold >= 0 and threshold <= 1) or
             {:error, :invalid_configuration} do
      spec = build_model_spec(provider, model, protocol, path)
      options = request_options(provider, mode, cfg, key, path)

      {:ok,
       fn input, extracted, hint ->
         with {:ok, payload} <- payload(mode, input, extracted, hint, opts) do
           questions = DecisionSpec.format_questions_for_protocol(payload.questions, protocol)
           DecisionEvaluation.run(spec, %{payload | questions: questions}, threshold, options)
         end
       end}
    end
  end

  defp payload(:ocr, text, extracted, hint, _),
    do: DecisionSpec.verification_payload(text, extracted, hint)

  defp payload(mode, doc, extracted, hint, opts),
    do:
      DecisionSpec.document_verification_payload(
        doc,
        extracted,
        hint,
        Keyword.put(opts, :input_mode, mode)
      )

  defp request_options(provider, mode, cfg, key, path) do
    total = Keyword.get(cfg, :total_timeout, if(mode == :ocr, do: 10_000, else: 60_000))
    opts = Keyword.take(cfg, [:base_url, :req_http_options, :provider_options])

    opts =
      if provider == :openrouter and Keyword.get(cfg, :zdr, true),
        do:
          Keyword.put(
            opts,
            :provider_options,
            Keyword.put_new(opts[:provider_options] || [], :openrouter_provider, %{zdr: true})
          ),
        else: opts

    Keyword.merge(opts,
      api_key: key,
      evaluate_path: path,
      total_timeout: total,
      receive_timeout: Keyword.get(cfg, :receive_timeout, max(30_000, total)),
      max_retries: Keyword.get(cfg, :max_retries, 0)
    )
  end

  defp api_key(provider, opts, vars) do
    cfg = config(provider)

    cond do
      key = non_blank_string(opts[:api_key]) -> {:ok, key}
      cfg[:enabled] == false -> {:error, :disabled}
      key = non_blank_string(cfg[:api_key]) || first_env_var(vars) -> {:ok, key}
      true -> {:error, :missing_api_key}
    end
  end

  defp build_model_spec(provider, model_id, protocol, path) do
    %{
      provider: provider,
      id: model_id,
      capabilities: %{evaluate: true, chat: false},
      execution: %{
        evaluate: %{
          supported: true,
          family: protocol,
          wire_protocol: protocol,
          transport: "http",
          path: path,
          provider_model_id: model_id
        }
      }
    }
  end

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
end
