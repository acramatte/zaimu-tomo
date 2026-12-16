defmodule ZaimuTomo.TypeSafeClient do
  @moduledoc """
  Shadow verification of extracted invoice fields with TypeSafe System One.

  The generative verifier remains authoritative while this client records Jev's
  independent per-field error probabilities for evaluation. Each field is asked
  as a direct positive support Noul (avoiding negated/compound phrasing) and
  converted to an error probability (`1 - p`) for thresholding and reporting.
  """

  alias ZaimuTomo.DocumentProcessing.ExtractedData

  # Bump whenever `@questions` or the `state/3` projection changes so offline
  # sweeps and historical analytics can isolate scores from each prompt revision.
  # Shadows recorded before prompt versioning was introduced have
  # `prompt_version: nil`.
  @prompt_version "v2"

  # Pinned rather than `jev-latest`: the alias moves to each new release, and
  # the review threshold is tuned against one version.
  @default_model "jev-1.14.0"

  # TypeSafe serves every versioned Jev ID, but ReqLLM's catalog lags its
  # releases (jev-1.14.0 is not listed) and refuses string specs it does not
  # know. Versioned IDs outside the catalog go as an inline spec instead.
  @versioned_model ~r/\Ajev-\d+\.\d+\.\d+\z/

  @questions %{
    "amount_supported" => %{
      type: :boolean,
      instructions:
        "Does `extracted.amount_to_pay` match the invoice grand total including VAT in `ocr_markdown`?",
      criteria: %{
        true:
          "The decimal value in `extracted.amount_to_pay` matches the invoice grand total including VAT " <>
            "(or the sum of incl.-VAT line items if no total is printed; negative for a credit note or refund). " <>
            "Already-paid receipts showing a 0.00 balance due (such as 'Montant dû 0.00' after 'Paiement effectué') " <>
            "still match when `extracted.amount_to_pay` equals the invoice grand total. " <>
            "Ordinary formatting differences (spaces, apostrophes, commas, trailing decimals) are equivalent.",
        false:
          "The value in `extracted.amount_to_pay` is a subtotal, tax line, single line item, " <>
            "balance due instead of the grand total, wrong number, wrong sign, or absent from the document."
      }
    },
    "invoice_date_supported" => %{
      type: :boolean,
      instructions:
        "Does `extracted.invoice_date` match the invoice or receipt date in `ocr_markdown`?",
      criteria: %{
        true:
          "The YYYY-MM-DD date in `extracted.invoice_date` represents the same calendar date as the " <>
            "invoice, issue, billing, or receipt date in the document (allowing DD.MM.YYYY, DD/MM/YYYY, " <>
            "Month DD YYYY, and similar formats).",
        false:
          "The date conflicts with the document's invoice date (for example, uses a due date, " <>
            "service period date, or wrong date) or cannot be found in the document."
      }
    },
    "currency_supported" => %{
      type: :boolean,
      instructions:
        "Is `extracted.currency` the currency of the invoice grand total in `ocr_markdown` " <>
          "(falling back to `currency_hint` only if no currency is printed for the total)?",
      criteria: %{
        true:
          "The invoice grand total is denominated in `extracted.currency` (including local symbols " <>
            "or abbreviations such as Fr./SFr. for CHF, € for EUR, or $ with USD context for USD), " <>
            "or the document prints no currency for the total and `extracted.currency` matches `currency_hint`. " <>
            "Ignore unrelated currencies in legal footers such as company share capital.",
        false:
          "The invoice grand total is clearly denominated in a different currency than `extracted.currency` " <>
            "(for example, USD/$ amounts extracted as CHF)."
      }
    },
    "reason_for_payment_supported" => %{
      type: :boolean,
      instructions:
        "Does `extracted.reason_for_payment` accurately describe the billed goods or services in `ocr_markdown`?",
      criteria: %{
        true:
          "The phrase faithfully names, condenses, or translates the specific goods, services, " <>
            "subscription, or membership billed in the document.",
        false:
          "The phrase is generic boilerplate not grounded in the line items (such as 'Invoice for " <>
            "products and services'), misstates what was billed, or invents items absent from the document."
      }
    },
    "issuer_supported" => %{
      type: :boolean,
      instructions:
        "Does `extracted.issuer` identify the merchant, vendor, or organization issuing the invoice in `ocr_markdown`?",
      criteria: %{
        true:
          "The name in `extracted.issuer` accurately identifies the seller, provider, or billing " <>
            "organization shown on the document (minor legal-suffix or spacing differences are acceptable).",
        false:
          "The name refers to the customer or recipient instead of the seller, names a different " <>
            "organization, or cannot be identified from the document."
      }
    },
    "invoice_number_supported" => %{
      type: :boolean,
      instructions:
        "Does `extracted.invoice_number` match the document's invoice, order, ticket, or receipt identifier in `ocr_markdown`?",
      criteria: %{
        true:
          "The value in `extracted.invoice_number` appears in the document as the invoice, bill, " <>
            "receipt, order, booking, or ticket number (such as Invoice Number, N° de facture, " <>
            "Rechnungsnummer, Order/Bestellnummer, Ticket/Quittungsnummer, or a document reference " <>
            "when no separate invoice number is printed; minor case or spacing differences are acceptable).",
        false:
          "The value cannot be found in the document, is altered, or copies a customer/member/account " <>
            "number or payment reference (such as N° de référence) even though the document prints a " <>
            "different explicit invoice number (such as N° de facture or Invoice Number)."
      }
    }
  }

  @field_by_question %{
    "amount_supported" => "amount_to_pay_cents",
    "invoice_date_supported" => "invoice_date",
    "currency_supported" => "currency",
    "reason_for_payment_supported" => "reason_for_payment",
    "issuer_supported" => "issuer",
    "invoice_number_supported" => "invoice_number"
  }

  @field_order [
    "amount_to_pay_cents",
    "invoice_date",
    "currency",
    "reason_for_payment",
    "issuer",
    "invoice_number"
  ]

  @type extraction_payload :: ExtractedData.t() | map()
  @type shadow_result :: %{String.t() => term()}

  @spec enabled?() :: boolean()
  def enabled?, do: Keyword.get(config(), :enabled, false)

  @doc "Current revision identifier for Jev evaluation questions and state projection."
  @spec prompt_version() :: String.t()
  def prompt_version, do: @prompt_version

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
  def verification_payload(markdown, extracted_data, currency_hint)
      when is_binary(markdown) and is_binary(currency_hint) do
    with {:ok, extracted} <- normalize_extracted_data(extracted_data) do
      {:ok,
       %{
         state: state(markdown, extracted, currency_hint),
         questions: questions(extracted),
         field_by_question: @field_by_question,
         prompt_version: @prompt_version
       }}
    end
  end

  def verification_payload(_markdown, _extracted_data, _currency_hint),
    do: {:error, :invalid_input}

  @spec verify_extraction(String.t(), extraction_payload(), String.t(), keyword()) ::
          {:ok, shadow_result()} | {:error, term()} | :disabled
  def verify_extraction(markdown, extracted_data, currency_hint, config_overrides \\ [])

  def verify_extraction(markdown, extracted_data, currency_hint, config_overrides)
      when is_binary(markdown) and is_binary(currency_hint) and is_list(config_overrides) do
    config = Keyword.merge(config(), config_overrides)

    if Keyword.get(config, :enabled, false) do
      with {:ok, api_key} <- api_key(config),
           {:ok, threshold} <- review_threshold(config),
           {:ok, %{state: state, questions: questions}} <-
             verification_payload(markdown, extracted_data, currency_hint),
           {:ok, response} <- request(state, questions, api_key, config),
           {:ok, probabilities} <- parse_probabilities(response, questions) do
        {:ok, compose_shadow_result(response.model, probabilities, threshold, response.usage)}
      end
    else
      :disabled
    end
  end

  def verify_extraction(_markdown, _extracted_data, _currency_hint, _config_overrides),
    do: {:error, :invalid_input}

  defp state(markdown, extracted, currency_hint) do
    %{
      "ocr_markdown" => markdown,
      "extracted" => put_decimal_amount(extracted),
      "currency_hint" => currency_hint
    }
  end

  defp put_decimal_amount(%{"amount_to_pay_cents" => cents} = extracted) when is_integer(cents) do
    Map.put(extracted, "amount_to_pay", format_cents(cents))
  end

  defp put_decimal_amount(extracted), do: extracted

  defp format_cents(cents) when is_integer(cents) do
    sign = if cents < 0, do: "-", else: ""
    abs_cents = abs(cents)
    whole = div(abs_cents, 100)
    frac = abs_cents |> rem(100) |> Integer.to_string() |> String.pad_leading(2, "0")
    "#{sign}#{whole}.#{frac}"
  end

  # An optional field the extractor left empty has nothing to judge, and
  # checking support for a missing value would flag the absence itself.
  @optional_field_questions %{
    "invoice_number" => "invoice_number_supported",
    "reason_for_payment" => "reason_for_payment_supported"
  }

  defp questions(extracted) do
    for {field, question} <- @optional_field_questions,
        Map.get(extracted, field) in [nil, ""],
        reduce: @questions,
        do: (questions -> Map.delete(questions, question))
  end

  defp request(state, questions, api_key, config) do
    options = [
      api_key: api_key,
      base_url: Keyword.get(config, :base_url, "https://api.typesafe.ai"),
      receive_timeout: Keyword.get(config, :receive_timeout, 30_000),
      total_timeout: Keyword.get(config, :total_timeout, 10_000),
      max_retries: Keyword.get(config, :max_retries, 0),
      req_http_options: Keyword.get(config, :req_http_options, [])
    ]

    evaluator = Keyword.get(config, :evaluator, &ReqLLM.evaluate/4)

    case evaluator.(model_spec(config), state, questions, options) do
      {:ok, response} ->
        {:ok, response}

      {:error, reason} ->
        {:error, classify_request_error(reason)}

      _invalid_response ->
        {:error, :invalid_response}
    end
  end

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

  defp parse_probabilities(%ReqLLM.Response{object: answers}, questions) when is_map(answers) do
    questions
    |> Map.keys()
    |> Enum.reduce_while({:ok, %{}}, fn id, {:ok, probabilities} ->
      case answers[id] do
        %{"type" => "boolean", "probability" => probability}
        when is_number(probability) and probability >= 0 and probability <= 1 ->
          field = field_for_question(id)
          {:cont, {:ok, Map.put(probabilities, field, error_probability(probability))}}

        _other ->
          {:halt, {:error, :invalid_response}}
      end
    end)
  end

  defp parse_probabilities(_response, _questions), do: {:error, :invalid_response}

  @doc false
  @spec error_probability(number()) :: float()
  def error_probability(support_probability) do
    (1.0 - support_probability / 1)
    |> Float.round(6)
    |> max(0.0)
    |> min(1.0)
  end

  @doc false
  @spec compose_shadow_result(String.t(), %{String.t() => float()}, float(), term()) ::
          shadow_result()
  def compose_shadow_result(model, probabilities, threshold, usage) do
    issues =
      @field_order
      |> Enum.filter(fn field ->
        case Map.fetch(probabilities, field) do
          {:ok, probability} -> probability >= threshold
          :error -> false
        end
      end)

    %{
      "status" => if(issues == [], do: "verified", else: "needs_review"),
      "field_probabilities" => probabilities,
      "max_error_probability" => probabilities |> Map.values() |> Enum.max(),
      "review_threshold" => threshold,
      "model" => model,
      "prompt_version" => @prompt_version,
      "usage" => usage
    }
    |> maybe_put_field_issues(issues)
  end

  defp maybe_put_field_issues(result, []), do: result

  defp maybe_put_field_issues(result, issues),
    do: Map.put(result, "field_issues", Enum.join(issues, ","))

  defp normalize_extracted_data(%ExtractedData{} = extracted_data) do
    {:ok, extracted_data |> Map.from_struct() |> normalize_extracted_map()}
  end

  defp normalize_extracted_data(extracted_data) when is_map(extracted_data) do
    changeset = ExtractedData.embedded_changeset(%ExtractedData{}, extracted_data)

    case Ecto.Changeset.apply_action(changeset, :validate) do
      {:ok, validated_data} -> normalize_extracted_data(validated_data)
      {:error, _changeset} -> {:error, :invalid_extraction_payload}
    end
  end

  defp normalize_extracted_data(_extracted_data), do: {:error, :invalid_extraction_payload}

  defp normalize_extracted_map(map) do
    fields = Enum.map(ExtractedData.fields(), &Atom.to_string/1)
    map |> stringify_keys() |> Map.take(fields)
  end

  defp stringify_keys(map) do
    Map.new(map, fn
      {key, value} when is_atom(key) -> {Atom.to_string(key), value}
      {key, value} -> {key, value}
    end)
  end

  defp field_for_question(question_id), do: Map.fetch!(@field_by_question, question_id)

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
    case Keyword.get(config, :review_threshold, 0.5) do
      threshold when is_number(threshold) and threshold >= 0 and threshold <= 1 ->
        {:ok, threshold / 1}

      _threshold ->
        {:error, :invalid_configuration}
    end
  end

  defp config, do: Application.fetch_env!(:zaimu_tomo, :typesafe)
end
