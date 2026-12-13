defmodule ZaimuTomo.ClefClient do
  @moduledoc """
  HTTP client for Cloudflare Workers AI Clef decision models (`clef-2`, `clef`,
  `clef-flash`, `clef-omni`) over `Req`.

  Reuses the exact `state` projection, `v2` positive support Nouls, and shadow
  result schema from `ZaimuTomo.TypeSafeClient` so offline threshold sweeps can
  compare TypeSafe Jev and Cloudflare Clef-2 apples-to-apples with zero prompt
  drift.

  Error returns are body-free so raw upstream payloads and invoice contents
  never leak into logs or reports.
  """

  alias ZaimuTomo.TypeSafeClient

  @default_base_url "https://api.cloudflare.com/client/v4"
  @default_model "clef-2"
  @default_review_threshold 0.5
  @default_receive_timeout 30_000
  @default_max_retries 1

  @type config :: %{
          base_url: String.t(),
          account_id: String.t(),
          api_token: String.t(),
          path_model: String.t(),
          body_model: String.t(),
          review_threshold: float(),
          receive_timeout: pos_integer(),
          max_retries: non_neg_integer(),
          req_options: keyword()
        }

  @doc "Validates effective Cloudflare Clef configuration without issuing an HTTP request."
  @spec validate_config(keyword()) :: {:ok, config()} | {:error, atom()}
  def validate_config(opts \\ []) when is_list(opts) do
    resolve_config(opts)
  end

  @doc """
  Evaluates extracted invoice fields against `ocr_markdown` using a Cloudflare
  Clef decision model (`@cf/cloudflare/clef-2` by default) and returns the same
  shadow map format as `ZaimuTomo.TypeSafeClient.verify_extraction/4`.

  ## Options

    * `:base_url` — Cloudflare API base URL (default `https://api.cloudflare.com/client/v4`).
    * `:account_id` — Cloudflare account ID (or `CLOUDFLARE_ACCOUNT_ID`).
    * `:api_token` — Cloudflare Workers AI Bearer token (or `CLOUDFLARE_API_TOKEN`).
    * `:model` — model selector or full Workers AI ID (`"clef-2"`,
      `"@cf/cloudflare/clef-2"`, `"clef"`, `"clef-flash"`).
    * `:review_threshold` — `0.0..1.0` error probability threshold (default `0.5`).
    * `:receive_timeout` — HTTP receive timeout in ms (default `30_000`).
    * `:max_retries` — transient retry count (default `1`).
    * `:images` — optional list of embedded base64 image data URIs (up to 32 for Clef 2).
    * `:req_options` — extra `Req` options (e.g. `plug: {Req.Test, stub}`).
  """
  @spec verify_extraction(
          String.t(),
          TypeSafeClient.extraction_payload(),
          String.t(),
          keyword()
        ) :: {:ok, TypeSafeClient.shadow_result()} | {:error, term()}
  def verify_extraction(markdown, extracted_data, currency_hint, opts \\ [])

  def verify_extraction(markdown, extracted_data, currency_hint, opts)
      when is_binary(markdown) and is_binary(currency_hint) and is_list(opts) do
    with {:ok, cfg} <- resolve_config(opts),
         {:ok, %{state: state, questions: questions, field_by_question: field_by_question}} <-
           TypeSafeClient.verification_payload(markdown, extracted_data, currency_hint),
         payload = build_payload(cfg.body_model, state, questions, opts),
         {:ok, body} <- post_request(cfg, payload),
         {:ok, probabilities} <- parse_probabilities(body, questions, field_by_question) do
      model = response_model(body, cfg.body_model)
      usage = normalize_usage(Map.get(body, "usage"))

      {:ok,
       TypeSafeClient.compose_shadow_result(
         model,
         probabilities,
         cfg.review_threshold,
         usage
       )}
    end
  end

  def verify_extraction(_markdown, _extracted_data, _currency_hint, _opts),
    do: {:error, :invalid_input}

  @doc "Normalizes a Clef model selector or full Workers AI ID into `{path_model, body_model}`."
  @spec normalize_model(String.t() | nil) :: {:ok, {String.t(), String.t()}} | {:error, atom()}
  def normalize_model(nil), do: normalize_model(@default_model)

  def normalize_model(model) when is_binary(model) do
    trimmed = String.trim(model)

    cond do
      trimmed == "" ->
        normalize_model(@default_model)

      String.starts_with?(trimmed, "@cf/cloudflare/") ->
        selector = String.replace_prefix(trimmed, "@cf/cloudflare/", "")

        if valid_selector?(selector),
          do: {:ok, {trimmed, selector}},
          else: {:error, :invalid_model}

      valid_selector?(trimmed) ->
        {:ok, {"@cf/cloudflare/#{trimmed}", trimmed}}

      true ->
        {:error, :invalid_model}
    end
  end

  def normalize_model(_other), do: {:error, :invalid_model}

  defp valid_selector?(selector), do: selector =~ ~r/\A[a-z0-9][a-z0-9._-]*\z/

  defp resolve_config(opts) do
    merged = Keyword.merge(app_config(), opts)

    with {:ok, account_id} <-
           require_non_empty(Keyword.get(merged, :account_id), :missing_account_id),
         {:ok, api_token} <-
           require_non_empty(Keyword.get(merged, :api_token), :missing_api_token),
         {:ok, base_url} <- resolve_base_url(Keyword.get(merged, :base_url)),
         {:ok, {path_model, body_model}} <- normalize_model(Keyword.get(merged, :model)),
         {:ok, threshold} <- resolve_threshold(Keyword.get(merged, :review_threshold)),
         {:ok, receive_timeout} <-
           parse_int_opt(
             Keyword.get(merged, :receive_timeout),
             @default_receive_timeout,
             1,
             :invalid_receive_timeout
           ),
         {:ok, max_retries} <-
           parse_int_opt(
             Keyword.get(merged, :max_retries),
             @default_max_retries,
             0,
             :invalid_max_retries
           ) do
      {:ok,
       %{
         base_url: base_url,
         account_id: account_id,
         api_token: api_token,
         path_model: path_model,
         body_model: body_model,
         review_threshold: threshold,
         receive_timeout: receive_timeout,
         max_retries: max_retries,
         req_options: Keyword.get(merged, :req_options, [])
       }}
    end
  end

  defp build_payload(body_model, state, questions, opts) do
    payload = %{
      "model" => body_model,
      "state" => state,
      "questions" => encode_questions(questions)
    }

    case Keyword.get(opts, :images) do
      images when is_list(images) and images != [] -> Map.put(payload, "images", images)
      _none -> payload
    end
  end

  defp encode_questions(questions) do
    Map.new(questions, fn {id, spec} ->
      encoded =
        %{
          "type" => encode_question_type(Map.fetch!(spec, :type)),
          "instructions" => Map.fetch!(spec, :instructions)
        }
        |> maybe_put_criteria(Map.get(spec, :criteria))

      {id, encoded}
    end)
  end

  defp encode_question_type(:boolean), do: "noul"
  defp encode_question_type(:noul), do: "noul"
  defp encode_question_type(type) when is_binary(type), do: type

  defp maybe_put_criteria(encoded, nil), do: encoded

  defp maybe_put_criteria(encoded, criteria) when is_map(criteria) do
    stringified =
      Map.new(criteria, fn
        {k, v} when is_atom(k) -> {Atom.to_string(k), v}
        {k, v} -> {k, v}
      end)

    Map.put(encoded, "criteria", stringified)
  end

  defp maybe_put_criteria(encoded, criteria) when is_list(criteria),
    do: Map.put(encoded, "criteria", criteria)

  defp post_request(cfg, payload) do
    url = "#{cfg.base_url}/accounts/#{URI.encode(cfg.account_id)}/ai/run/#{cfg.path_model}"

    req_opts =
      Keyword.merge(cfg.req_options,
        json: payload,
        headers: [{"authorization", "Bearer #{cfg.api_token}"}],
        receive_timeout: cfg.receive_timeout,
        retry: if(cfg.max_retries == 0, do: false, else: :transient),
        max_retries: cfg.max_retries
      )

    url
    |> Req.post(req_opts)
    |> decode_response()
  end

  defp decode_response({:ok, %Req.Response{status: status, body: body}})
       when status in 200..299 do
    unwrap_envelope(body)
  end

  defp decode_response({:ok, %Req.Response{status: status}}), do: {:error, {:http, status}}
  defp decode_response({:error, %Req.TransportError{reason: :timeout}}), do: {:error, :timeout}
  defp decode_response({:error, %Req.TransportError{}}), do: {:error, :transport}
  defp decode_response({:error, _reason}), do: {:error, :request_failed}

  defp unwrap_envelope(%{"success" => true, "result" => result}) when is_map(result),
    do: {:ok, result}

  defp unwrap_envelope(%{"success" => false, "errors" => errors}) when is_list(errors) do
    codes =
      Enum.flat_map(errors, fn
        %{"code" => code} when is_integer(code) -> [code]
        _other -> []
      end)

    {:error, {:cloudflare_error, codes}}
  end

  defp unwrap_envelope(_other), do: {:error, :invalid_response}

  defp parse_probabilities(%{"answers" => answers}, questions, field_by_question)
       when is_map(answers) do
    questions
    |> Map.keys()
    |> Enum.reduce_while({:ok, %{}}, fn id, {:ok, acc} ->
      case extract_noul_probability(answers[id]) do
        {:ok, probability} ->
          field = Map.fetch!(field_by_question, id)
          {:cont, {:ok, Map.put(acc, field, TypeSafeClient.error_probability(probability))}}

        :error ->
          {:halt, {:error, :invalid_response}}
      end
    end)
  end

  defp parse_probabilities(_body, _questions, _field_by_question),
    do: {:error, :invalid_response}

  defp extract_noul_probability(%{"noul" => p}) when is_number(p) and p >= 0 and p <= 1,
    do: {:ok, p}

  defp extract_noul_probability(%{"probability" => p}) when is_number(p) and p >= 0 and p <= 1,
    do: {:ok, p}

  defp extract_noul_probability(_other), do: :error

  defp response_model(%{"model" => model}, _fallback) when is_binary(model) and model != "",
    do: model

  defp response_model(_body, fallback), do: fallback

  defp normalize_usage(usage) when is_map(usage) do
    Map.take(usage, ["input_tokens", "output_tokens", "total_tokens"])
  end

  defp normalize_usage(_other), do: %{}

  defp resolve_base_url(nil), do: {:ok, @default_base_url}

  defp resolve_base_url(url) when is_binary(url) do
    case String.trim(url) do
      "" -> {:ok, @default_base_url}
      trimmed -> {:ok, String.trim_trailing(trimmed, "/")}
    end
  end

  defp resolve_base_url(_other), do: {:error, :invalid_base_url}

  defp resolve_threshold(nil), do: {:ok, @default_review_threshold}

  defp resolve_threshold(val) when is_number(val) and val >= 0 and val <= 1,
    do: {:ok, val / 1}

  defp resolve_threshold(_other), do: {:error, :invalid_configuration}

  defp require_non_empty(val, error) when is_binary(val) do
    case String.trim(val) do
      "" -> {:error, error}
      trimmed -> {:ok, trimmed}
    end
  end

  defp require_non_empty(_val, error), do: {:error, error}

  defp parse_int_opt(nil, default, _min, _error), do: {:ok, default}
  defp parse_int_opt("", default, _min, _error), do: {:ok, default}

  defp parse_int_opt(val, _default, min, _error) when is_integer(val) and val >= min,
    do: {:ok, val}

  defp parse_int_opt(val, _default, min, error) when is_binary(val) do
    case Integer.parse(String.trim(val)) do
      {int, ""} when int >= min -> {:ok, int}
      _invalid -> {:error, error}
    end
  end

  defp parse_int_opt(_val, _default, _min, error), do: {:error, error}

  defp app_config, do: Application.get_env(:zaimu_tomo, :clef, [])
end
