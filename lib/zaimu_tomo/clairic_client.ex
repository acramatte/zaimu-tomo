defmodule ZaimuTomo.ClairicClient do
  @moduledoc """
  HTTP client for Cloudflare Clairic's System One extraction interface over `Req`.

  Supports two endpoint styles so the same extraction contract works against
  Cloudflare Workers AI (`:cloudflare`) and a self-hosted or Hugging Face
  Dedicated Inference Endpoint (`:direct`):

    * `:cloudflare` — posts `{state, fields, ...}` to
      `{base_url}/accounts/{account_id}/ai/run/{model}` and unwraps the
      Cloudflare `%{"success" => true, "result" => ...}` envelope.
    * `:direct` — posts `{state, fields, ...}` (plus optional `"model"` when
      explicitly configured) to `base_url` directly and reads the canonical
      `systemone` payload without an envelope.

  Monetary totals are extracted in major currency units (`decimals: 2`) and
  converted to integer cents with `Decimal` in Elixir so the model never has to
  multiply by 100. Error returns are body-free so raw provider payloads never
  leak into logs or reports.
  """

  alias ZaimuTomo.ClairicClient.Harness
  alias ZaimuTomo.DocumentProcessing.ExtractedData

  @schema_version 2
  @default_cloudflare_url "https://api.cloudflare.com/client/v4"
  @default_model "@cf/cloudflare/clairic"
  @default_receive_timeout 120_000
  @default_max_retries 0

  @currency_codes ~w(
    CHF EUR USD GBP JPY CAD AUD NZD
    SEK NOK DKK PLN CZK HUF RON BGN ISK TRY
    SGD HKD CNY KRW INR THB TWD BRL MXN ZAR AED ILS
  )

  @field_map [
    {"amount_to_pay", "amount_to_pay_cents"},
    {"invoice_date", "invoice_date"},
    {"invoice_number", "invoice_number"},
    {"currency", "currency"},
    {"reason_for_payment", "reason_for_payment"},
    {"issuer", "issuer"}
  ]

  @type endpoint_style :: :cloudflare | :direct

  @type field_meta :: %{
          optional(String.t()) => term()
        }

  @type extraction_result :: %{
          extracted_data: ExtractedData.t(),
          model: String.t(),
          schema_version: pos_integer(),
          fields: %{String.t() => field_meta()},
          guesses: %{String.t() => term()},
          harness_interventions: [String.t()],
          truncated: boolean(),
          usage: map(),
          latency_ms: non_neg_integer()
        }

  @doc "Version of the Clairic invoice field specification emitted by this client."
  @spec schema_version() :: pos_integer()
  def schema_version, do: @schema_version

  @doc """
  Builds the Clairic `fields` specification for invoice extraction.

  Keeps Clairic focused on narrow, literal extraction aligned with
  `ZaimuTomo.TypeSafeClient` v2 while delegating conditional `currency_hint`
  fallback/tie-breaking, European dot-date swap repair, and calibrated
  `invoice_number` `p_null` recovery to `ZaimuTomo.ClairicClient.Harness`.
  """
  @spec invoice_fields(String.t()) :: %{String.t() => map()}
  def invoice_fields(currency_hint) when is_binary(currency_hint) do
    hint = String.trim(currency_hint)

    %{
      "amount_to_pay" => %{
        "type" => "number",
        "decimals" => 2,
        "nullable" => false,
        "instructions" =>
          "The invoice grand total including VAT in major currency units (for example the " <>
            "'Total de tous les services et livraisons' line). Ignore subtotals, VAT lines, " <>
            "payment lines ('Paiement effectué'), and the 'Montant dû' balance even if 0.00. " <>
            "If the total line has no amount, sum the incl.-VAT line items. Return 0 for a " <>
            "zero-total invoice and a negative number for a credit note or refund."
      },
      # Disable Clairic's automatic `source_only: true` override on
      # `invoice_date`: its printed-temporal parser only recognizes English
      # month names and rejects ambiguous DD.MM.YYYY / MM.DD.YYYY dates
      # (day <= 12) as null.
      "invoice_date" => %{
        "type" => "date",
        "nullable" => false,
        "source_only" => false,
        "instructions" =>
          "The invoice, issue, billing, or receipt date in ISO 8601 YYYY-MM-DD format " <>
            "(not the payment due date, service period date, or print date). " <>
            "Interpret dot-separated dates (DD.MM.YYYY) and dates on Swiss or European " <>
            "invoices (DE/FR/IT or CHF/EUR) as day-first unless US month-first formatting " <>
            "is explicitly indicated."
      },
      "invoice_number" => %{
        "type" => "text",
        "nullable" => true,
        "instructions" =>
          "The document's invoice, bill, receipt, order, booking, or ticket number as printed " <>
            "(such as Invoice Number, N° de facture, Rechnungsnummer, Order/Bestellnummer, " <>
            "Ticket/Quittungsnummer, or a document reference when no separate invoice number " <>
            "is printed). Ignore customer/member/account numbers, IBANs, and payment reference " <>
            "lines (such as N° de référence) when a distinct invoice number is printed. " <>
            "Return null only if no such identifier appears."
      },
      # Keep `currency` literal and nullable so Clairic reports only what is
      # explicitly printed on the grand total; `ClairicClient.Harness` applies
      # `currency_hint` fallback and multi-currency tie-breaking deterministically.
      "currency" => %{
        "type" => "enum",
        "enum" => currency_enum(hint),
        "nullable" => true,
        "instructions" =>
          "The 3-letter ISO 4217 currency code explicitly printed for the invoice grand total " <>
            "(map local symbols such as Fr./SFr. to CHF, € to EUR, and $ with USD context to USD; " <>
            "ignore unrelated currencies in legal footers such as company share capital). " <>
            "Return null if no currency is printed for the grand total."
      },
      "reason_for_payment" => %{
        "type" => "text",
        "nullable" => true,
        "instructions" =>
          "A short phrase copied or condensed from the billed goods or services descriptions. " <>
            "Return null if there is none. Never invent one."
      },
      "issuer" => %{
        "type" => "text",
        "nullable" => false,
        "instructions" =>
          "The full legal name of the company, vendor, or billing entity that issued the " <>
            "invoice (including legal suffixes like AG, SA, GmbH, Ltd, Inc, or LLC when " <>
            "printed, not just a short logo or brand abbreviation)."
      }
    }
  end

  @doc """
  Extracts structured invoice fields from OCR markdown (and optional embedded
  media) using Clairic and applies `ZaimuTomo.ClairicClient.Harness`.

  ## Options

    * `:endpoint_style` — `:cloudflare` or `:direct` (string or atom).
    * `:base_url` — Cloudflare API base URL or full direct endpoint URL.
    * `:account_id` — Cloudflare account ID (required for `:cloudflare`).
    * `:api_token` — Bearer token (Cloudflare API token or HF endpoint token).
    * `:model` — model identifier (defaults to `"@cf/cloudflare/clairic"` in
      `:cloudflare` mode; omitted in `:direct` mode unless explicitly set).
    * `:receive_timeout` — HTTP receive timeout in ms (default `120_000`).
    * `:max_retries` — `Req` transient retry count (default `0`).
    * `:images` — optional list of embedded base64 images / data URIs.
    * `:documents` — optional list of embedded PDF data URIs / objects.
    * `:reference_date` — optional ISO date for relative date instructions.
    * `:invoice_number_p_null_threshold` — optional `0.0..1.0` threshold; when
      set and `invoice_number` is `nil` with `p_null <= threshold`, recovers
      Clairic's `guess` if confidence meets `:invoice_number_min_confidence`.
    * `:invoice_number_min_confidence` — minimum confidence floor for
      `invoice_number` guess recovery (default `0.5`).
    * `:currency_p_null_threshold` — `p_null` cutoff above which `currency_hint`
      fallback applies (default `0.5`).
    * `:currency_tiebreak_confidence` — confidence below which a multi-currency
      hint tie-break applies when `currency_hint` is present with an amount
      (default `0.9`).
    * `:req_options` — extra `Req` options (such as `plug: {Req.Test, stub}`).
  """
  @spec extract_invoice(String.t(), String.t(), keyword()) ::
          {:ok, extraction_result()} | {:error, term()}
  def extract_invoice(markdown, currency_hint, opts \\ [])

  def extract_invoice(markdown, currency_hint, opts)
      when is_binary(markdown) and is_binary(currency_hint) and is_list(opts) do
    with {:ok, cfg} <- resolve_config(opts),
         {:ok, url} <- build_url(cfg),
         payload = build_payload(markdown, currency_hint, cfg, opts),
         {latency_ms, response} <- timed_post(url, payload, cfg),
         {:ok, body} <- decode_response(response, cfg.endpoint_style) do
      parse_systemone_response(body, cfg, markdown, currency_hint, latency_ms)
    end
  end

  def extract_invoice(_markdown, _currency_hint, _opts), do: {:error, :invalid_input}

  @doc """
  Validates effective Clairic configuration without issuing an HTTP request.
  """
  @spec validate_config(keyword()) :: {:ok, map()} | {:error, atom()}
  def validate_config(opts \\ []) when is_list(opts) do
    with {:ok, cfg} <- resolve_config(opts),
         {:ok, url} <- build_url(cfg) do
      {:ok, Map.put(cfg, :url, url)}
    end
  end

  defp resolve_config(opts) do
    base = app_config()
    base_style = Keyword.get(base, :endpoint_style, :cloudflare)
    requested_style = Keyword.get(opts, :endpoint_style, base_style)

    with {:ok, style} <- normalize_endpoint_style(requested_style),
         merged = merge_for_style(base, base_style, style, opts),
         {:ok, api_token} <-
           require_non_empty(Keyword.get(merged, :api_token), :missing_api_token),
         {:ok, base_url} <- resolve_base_url(style, Keyword.get(merged, :base_url)),
         {:ok, account_id} <- resolve_account_id(style, Keyword.get(merged, :account_id)),
         {:ok, model} <- resolve_model(style, Keyword.get(merged, :model)),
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
           ),
         {:ok, harness_opts} <- resolve_harness_opts(merged) do
      {:ok,
       %{
         endpoint_style: style,
         base_url: base_url,
         account_id: account_id,
         api_token: api_token,
         model: model,
         receive_timeout: receive_timeout,
         max_retries: max_retries,
         harness: harness_opts,
         req_options: Keyword.get(merged, :req_options, [])
       }}
    end
  end

  # When caller overrides `:endpoint_style` to a different style than app config,
  # do not inherit style-specific URL, account_id, or model from the other style
  # (e.g. overriding to `:direct` must not silently post to Cloudflare's URL or
  # forward `@cf/cloudflare/clairic` to a Hugging Face endpoint).
  defp merge_for_style(base, base_style, style, opts) do
    same_style? = match?({:ok, ^style}, normalize_endpoint_style(base_style))

    inherited =
      if same_style? do
        base
      else
        Keyword.drop(base, [:base_url, :account_id, :model])
      end

    Keyword.merge(inherited, opts)
  end

  defp normalize_endpoint_style(nil), do: {:ok, :cloudflare}
  defp normalize_endpoint_style(style) when style in [:cloudflare, :direct], do: {:ok, style}

  defp normalize_endpoint_style(style) when is_binary(style) do
    case String.downcase(String.trim(style)) do
      "" -> {:ok, :cloudflare}
      "cloudflare" -> {:ok, :cloudflare}
      "direct" -> {:ok, :direct}
      _other -> {:error, :invalid_endpoint_style}
    end
  end

  defp normalize_endpoint_style(_other), do: {:error, :invalid_endpoint_style}

  defp resolve_base_url(:cloudflare, url) when is_binary(url) do
    case String.trim(url) do
      "" -> {:ok, @default_cloudflare_url}
      trimmed -> {:ok, String.trim_trailing(trimmed, "/")}
    end
  end

  defp resolve_base_url(:cloudflare, nil), do: {:ok, @default_cloudflare_url}
  defp resolve_base_url(:cloudflare, _other), do: {:error, :missing_base_url}

  defp resolve_base_url(:direct, url), do: require_non_empty(url, :missing_base_url)

  defp resolve_account_id(:cloudflare, account_id),
    do: require_non_empty(account_id, :missing_account_id)

  defp resolve_account_id(:direct, _account_id), do: {:ok, nil}

  defp resolve_model(:cloudflare, nil), do: {:ok, @default_model}

  defp resolve_model(:cloudflare, model) when is_binary(model) do
    case String.trim(model) do
      "" -> {:ok, @default_model}
      trimmed -> {:ok, trimmed}
    end
  end

  defp resolve_model(:cloudflare, _other), do: {:error, :missing_model}

  defp resolve_model(:direct, nil), do: {:ok, nil}

  defp resolve_model(:direct, model) when is_binary(model) do
    case String.trim(model) do
      "" -> {:ok, nil}
      trimmed -> {:ok, trimmed}
    end
  end

  defp resolve_model(:direct, _other), do: {:error, :missing_model}

  defp require_non_empty(value, error_atom) when is_binary(value) do
    case String.trim(value) do
      "" -> {:error, error_atom}
      trimmed -> {:ok, trimmed}
    end
  end

  defp require_non_empty(_value, error_atom), do: {:error, error_atom}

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

  defp build_url(%{
         endpoint_style: :cloudflare,
         base_url: base_url,
         account_id: account_id,
         model: model
       }) do
    clean_model = String.trim(model, "/")
    {:ok, "#{base_url}/accounts/#{URI.encode(account_id)}/ai/run/#{clean_model}"}
  end

  defp build_url(%{endpoint_style: :direct, base_url: base_url}), do: {:ok, base_url}

  defp build_payload(markdown, currency_hint, cfg, opts) do
    %{
      "state" => markdown,
      "fields" => invoice_fields(currency_hint)
    }
    |> maybe_put_direct_model(cfg)
    |> maybe_put_non_empty("images", Keyword.get(opts, :images))
    |> maybe_put_non_empty("documents", Keyword.get(opts, :documents))
    |> maybe_put_non_empty("reference_date", Keyword.get(opts, :reference_date))
  end

  defp maybe_put_direct_model(payload, %{endpoint_style: :direct, model: model})
       when is_binary(model) and model != "",
       do: Map.put(payload, "model", model)

  defp maybe_put_direct_model(payload, _cfg), do: payload

  defp maybe_put_non_empty(payload, _key, nil), do: payload
  defp maybe_put_non_empty(payload, _key, []), do: payload
  defp maybe_put_non_empty(payload, _key, ""), do: payload
  defp maybe_put_non_empty(payload, key, value), do: Map.put(payload, key, value)

  defp timed_post(url, payload, cfg) do
    started = System.monotonic_time(:millisecond)

    req_opts =
      Keyword.merge(cfg.req_options,
        json: payload,
        headers: [{"authorization", "Bearer #{cfg.api_token}"}],
        receive_timeout: cfg.receive_timeout,
        retry: retry_policy(cfg.max_retries),
        max_retries: cfg.max_retries
      )

    result = Req.post(url, req_opts)
    latency_ms = max(System.monotonic_time(:millisecond) - started, 0)
    {latency_ms, result}
  end

  defp retry_policy(0), do: false
  defp retry_policy(_count), do: :transient

  defp decode_response({:ok, %Req.Response{status: status, body: body}}, style)
       when status in 200..299 do
    unwrap_body(style, body)
  end

  defp decode_response({:ok, %Req.Response{status: status}}, _style),
    do: {:error, {:http, status}}

  defp decode_response({:error, %Req.TransportError{reason: :timeout}}, _style),
    do: {:error, :timeout}

  defp decode_response({:error, %Req.TransportError{}}, _style),
    do: {:error, :transport}

  defp decode_response({:error, _reason}, _style),
    do: {:error, :request_failed}

  defp unwrap_body(:cloudflare, %{"success" => true, "result" => result}) when is_map(result),
    do: {:ok, result}

  defp unwrap_body(:cloudflare, %{"success" => false, "errors" => errors}) when is_list(errors) do
    codes =
      Enum.flat_map(errors, fn
        %{"code" => code} when is_integer(code) -> [code]
        _other -> []
      end)

    {:error, {:cloudflare_error, codes}}
  end

  defp unwrap_body(:cloudflare, _body), do: {:error, :invalid_response}
  defp unwrap_body(:direct, body) when is_map(body), do: {:ok, body}
  defp unwrap_body(:direct, _body), do: {:error, :invalid_response}

  defp parse_systemone_response(
         %{"answers" => answers} = body,
         cfg,
         markdown,
         currency_hint,
         latency_ms
       )
       when is_map(answers) do
    with {:ok, raw_attrs, raw_meta, guesses} <- map_answers(answers),
         {attrs, fields_meta, interventions} =
           Harness.apply(raw_attrs, raw_meta, guesses, markdown, currency_hint, cfg.harness),
         {:ok, extracted_data} <- validate_extracted_data(attrs) do
      {:ok,
       %{
         extracted_data: extracted_data,
         model: response_model(body, cfg.model),
         schema_version: @schema_version,
         fields: fields_meta,
         guesses: guesses,
         harness_interventions: interventions,
         truncated: Map.get(body, "truncated") == true,
         usage: normalize_usage(Map.get(body, "usage")),
         latency_ms: latency_ms
       }}
    end
  end

  defp parse_systemone_response(_body, _cfg, _markdown, _currency_hint, _latency_ms),
    do: {:error, :invalid_response}

  defp map_answers(answers) do
    Enum.reduce_while(@field_map, {:ok, %{}, %{}, %{}}, fn keys, {:ok, attrs, meta, guesses} ->
      map_answer_entry(answers, keys, attrs, meta, guesses)
    end)
  end

  defp map_answer_entry(answers, {clairic_key, target_key}, attrs, meta, guesses) do
    with {:ok, %{} = answer} <- Map.fetch(answers, clairic_key),
         {:ok, value} <- convert_field_value(clairic_key, Map.get(answer, "value")) do
      guess = normalize_guess(clairic_key, Map.get(answer, "guess"))
      field_meta = extract_field_meta(answer, guess)
      next_guesses = if is_nil(guess), do: guesses, else: Map.put(guesses, target_key, guess)

      {:cont,
       {:ok, Map.put(attrs, target_key, value), Map.put(meta, target_key, field_meta),
        next_guesses}}
    else
      :error ->
        {:halt, {:error, :invalid_response}}

      {:ok, _non_map} ->
        {:halt, {:error, :invalid_response}}

      {:error, reason} ->
        {:halt, {:error, {:validation_failed, %{target_key => [Atom.to_string(reason)]}}}}
    end
  end

  defp convert_field_value("amount_to_pay", nil), do: {:ok, nil}
  defp convert_field_value("amount_to_pay", value), do: amount_to_cents(value)
  defp convert_field_value(_key, value) when is_binary(value), do: {:ok, blank_to_nil(value)}
  defp convert_field_value(_key, nil), do: {:ok, nil}
  defp convert_field_value(_key, _other), do: {:error, :invalid_type}

  defp normalize_guess("amount_to_pay", value) when is_number(value) do
    {:ok, cents} = amount_to_cents(value)
    cents
  end

  defp normalize_guess(_key, value) when is_binary(value), do: blank_to_nil(value)
  defp normalize_guess(_key, _other), do: nil

  defp amount_to_cents(value) when is_integer(value), do: {:ok, value * 100}

  defp amount_to_cents(value) when is_float(value) do
    cents =
      value
      |> Decimal.from_float()
      |> Decimal.mult(100)
      |> Decimal.round(0, :half_up)
      |> Decimal.to_integer()

    {:ok, cents}
  end

  defp amount_to_cents(_other), do: {:error, :invalid_amount}

  defp blank_to_nil(value) do
    case String.trim(value) do
      "" -> nil
      trimmed -> trimmed
    end
  end

  # Keep only numeric/boolean scoring signals and numeric character offset pairs
  # so OCR text excerpts can never leak through `fields`.
  defp extract_field_meta(answer, guess) do
    answer
    |> Map.take(["confidence", "p_null", "valid", "complete"])
    |> maybe_put_has_guess(guess)
    |> maybe_put_spans(Map.get(answer, "spans") || normalize_single_span(Map.get(answer, "span")))
    |> Map.reject(fn {_k, v} -> is_nil(v) end)
  end

  defp maybe_put_has_guess(meta, nil), do: meta
  defp maybe_put_has_guess(meta, _guess), do: Map.put(meta, "has_guess", true)

  defp normalize_single_span([s, e])
       when is_integer(s) and is_integer(e) and s >= 0 and e >= s,
       do: [[s, e]]

  defp normalize_single_span(_other), do: nil

  defp maybe_put_spans(meta, spans) when is_list(spans) do
    cleaned =
      Enum.filter(spans, fn
        [s, e] when is_integer(s) and is_integer(e) and s >= 0 and e >= s -> true
        _other -> false
      end)

    if cleaned == [], do: meta, else: Map.put(meta, "spans", cleaned)
  end

  defp maybe_put_spans(meta, _other), do: meta

  defp resolve_harness_opts(merged) do
    defaults = Harness.defaults()

    with {:ok, currency_p_null} <-
           parse_prob_opt(
             Keyword.get(merged, :currency_p_null_threshold),
             defaults.currency_p_null_threshold,
             false,
             :invalid_currency_p_null_threshold
           ),
         {:ok, currency_tiebreak} <-
           parse_prob_opt(
             Keyword.get(merged, :currency_tiebreak_confidence),
             defaults.currency_tiebreak_confidence,
             false,
             :invalid_currency_tiebreak_confidence
           ),
         {:ok, inv_p_null} <-
           parse_prob_opt(
             Keyword.get(merged, :invoice_number_p_null_threshold),
             defaults.invoice_number_p_null_threshold,
             true,
             :invalid_invoice_number_p_null_threshold
           ),
         {:ok, inv_min_conf} <-
           parse_prob_opt(
             Keyword.get(merged, :invoice_number_min_confidence),
             defaults.invoice_number_min_confidence,
             false,
             :invalid_invoice_number_min_confidence
           ) do
      {:ok,
       %{
         currency_p_null_threshold: currency_p_null,
         currency_tiebreak_confidence: currency_tiebreak,
         invoice_number_p_null_threshold: inv_p_null,
         invoice_number_min_confidence: inv_min_conf
       }}
    end
  end

  defp parse_prob_opt(nil, default, _allow_nil?, _error), do: {:ok, default}
  defp parse_prob_opt("", default, _allow_nil?, _error), do: {:ok, default}

  defp parse_prob_opt(val, _default, _allow_nil?, _error)
       when is_number(val) and val >= 0 and val <= 1,
       do: {:ok, val / 1}

  defp parse_prob_opt(val, _default, _allow_nil?, error) when is_binary(val) do
    case Float.parse(String.trim(val)) do
      {num, ""} when num >= 0 and num <= 1 -> {:ok, num}
      _invalid -> {:error, error}
    end
  end

  defp parse_prob_opt(_val, _default, _allow_nil?, error), do: {:error, error}

  defp validate_extracted_data(attrs) do
    case ExtractedData.changeset(attrs) |> Ecto.Changeset.apply_action(:parse) do
      {:ok, extracted_data} -> {:ok, extracted_data}
      {:error, changeset} -> {:error, {:validation_failed, changeset_errors(changeset)}}
    end
  end

  defp changeset_errors(changeset) do
    Ecto.Changeset.traverse_errors(changeset, fn {msg, opts} ->
      Regex.replace(~r"%\{(\w+)\}", msg, fn _, key ->
        opts |> Keyword.get(String.to_existing_atom(key), key) |> to_string()
      end)
    end)
  end

  defp response_model(%{"model" => model}, _fallback) when is_binary(model) and model != "",
    do: model

  defp response_model(_body, fallback) when is_binary(fallback), do: fallback
  defp response_model(_body, _fallback), do: "clairic"

  defp normalize_usage(usage) when is_map(usage) do
    Map.take(usage, [
      "state_tokens",
      "image_tokens",
      "schema_tokens",
      "input_tokens",
      "output_tokens",
      "passes"
    ])
  end

  defp normalize_usage(_other), do: %{}

  defp app_config, do: Application.get_env(:zaimu_tomo, :clairic, [])

  defp currency_enum(hint) do
    normalized = String.upcase(hint)

    if normalized =~ ~r/\A[A-Z]{3}\z/ and normalized not in @currency_codes do
      [normalized | @currency_codes]
    else
      @currency_codes
    end
  end
end
