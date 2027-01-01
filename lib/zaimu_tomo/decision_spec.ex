defmodule ZaimuTomo.DecisionSpec do
  @moduledoc """
  Shared, provider-neutral specification for System One invoice verification.

  Defines the canonical `v3` (OCR text), `v3-doc` (direct PDF or image
  document), and `v3-doc-ocr` (document plus auxiliary OCR markdown) evaluation
  questions, state/context projections, protocol-specific criteria translations,
  and shadow result composition so Jev, Clef-2, Gemini Decision 2, OpenRouter,
  and OpenAI Decisions benchmark apples-to-apples without prompt drift.
  """

  alias ReqLLM.Context
  alias ReqLLM.Message.ContentPart
  alias ZaimuTomo.DocumentProcessing.ExtractedData

  @ocr_prompt_version "v3"
  @document_prompt_version "v3-doc"
  @document_and_ocr_prompt_version "v3-doc-ocr"

  @max_pdf_bytes 50 * 1024 * 1024
  @max_image_bytes 100 * 1024 * 1024
  @allowed_image_mimes ~w(image/png image/jpeg image/webp image/gif image/heic image/heif)
  @allowed_resolutions ~w(low medium high ultra_high)

  @ocr_questions %{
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
        "Does `extracted.issuer` contain only the name of the merchant, vendor, or organization issuing the invoice in `ocr_markdown`?",
      criteria: %{
        true:
          "The value in `extracted.issuer` is only the name of the seller, provider, or billing " <>
            "organization shown on the document (minor legal-suffix or spacing differences are acceptable), " <>
            "without appended street address, postal code, city, country, or contact/payment details.",
        false:
          "The value appends a street address, postal code, city, country, VAT/UID, phone, email, or IBAN " <>
            "to the name; refers to the customer or recipient instead of the seller; names a different " <>
            "organization; or cannot be identified from the document."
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
          "The value cannot be found in the document, is altered, or copies a customer/member/policy/account " <>
            "number or payment reference (such as N° de référence or a 27-digit Swiss QR-bill/ISR bank reference) " <>
            "when the document prints a shorter invoice, bill, receipt, order, or transaction ID " <>
            "(such as N° de facture, Invoice Number, Rechnungsnummer, or Order/Bestellnummer)."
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

  # An optional field the extractor left empty has nothing to judge, and
  # checking support for a missing value would flag the absence itself.
  @optional_field_questions %{
    "invoice_number" => "invoice_number_supported",
    "reason_for_payment" => "reason_for_payment_supported"
  }

  @type input_mode ::
          :ocr | :pdf | :pdf_ocr | :image | :image_ocr | :document | :document_ocr
  @type extraction_payload :: ExtractedData.t() | map()
  @type shadow_result :: %{String.t() => term()}

  @modes [
    ocr: {:text, true},
    pdf: {:pdf, false},
    pdf_ocr: {:pdf, true},
    image: {:image, false},
    image_ocr: {:image, true},
    document: {:document, false},
    document_ocr: {:document, true}
  ]
  @names Map.new(@modes, fn {name, _} -> {to_string(name), name} end)
         |> Map.merge(%{
           "" => :ocr,
           "pdf_and_ocr" => :pdf_ocr,
           "document_and_ocr" => :document_ocr
         })

  def input_modes, do: Keyword.keys(@modes)
  def requires_ocr?(mode), do: elem(Keyword.fetch!(@modes, mode), 1)
  def evidence(mode), do: elem(Keyword.fetch!(@modes, mode), 0)
  def normalize_input_mode(nil), do: {:ok, :ocr}

  def normalize_input_mode(mode) when is_atom(mode) or is_binary(mode) do
    case Map.fetch(@names, String.downcase(String.trim(to_string(mode)))) do
      {:ok, normalized} -> {:ok, normalized}
      :error -> {:error, {:invalid_input_mode, mode}}
    end
  end

  def normalize_input_mode(other), do: {:error, {:invalid_input_mode, other}}

  def prompt_version(mode \\ :ocr)
  def prompt_version(:ocr), do: @ocr_prompt_version

  def prompt_version(mode),
    do:
      if(requires_ocr?(mode),
        do: @document_and_ocr_prompt_version,
        else: @document_prompt_version
      )

  def field_by_question, do: @field_by_question
  def field_order, do: @field_order

  @doc "Builds the OCR-text state and `v3` verification questions."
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
         questions: filter_questions(@ocr_questions, extracted),
         field_by_question: @field_by_question,
         prompt_version: @ocr_prompt_version
       }}
    end
  end

  def verification_payload(_markdown, _extracted_data, _currency_hint),
    do: {:error, :invalid_input}

  @doc "Build the same invoice questions with a document as primary evidence."
  def document_verification_payload(doc, extracted, currency, opts \\ [])

  def document_verification_payload(doc, extracted, currency, opts) when is_map(doc) do
    doc = Map.new(doc, fn {key, value} -> {to_string(key), value} end)
    bytes = doc["bytes"]
    mime = doc["mime_type"]
    markdown = opts[:ocr_markdown] || doc["ocr_markdown"] || doc["markdown"]

    with {:ok, mode} <- normalize_input_mode(Keyword.get(opts, :input_mode, :pdf)),
         {:ok, resolution} <- resolution(opts[:image_resolution]),
         :ok <- validate_media(mode, mime, bytes),
         :ok <- validate_ocr(mode, markdown),
         {:ok, payload} <- verification_payload(markdown || "", extracted, currency) do
      auxiliary = requires_ocr?(mode)
      state = if auxiliary, do: payload.state, else: Map.delete(payload.state, "ocr_markdown")
      media = build_media_part(bytes, mime, doc["filename"], resolution)
      message = Context.user([media, ContentPart.text("\n" <> Jason.encode!(state))])
      questions = document_questions(payload.questions, auxiliary)

      {:ok,
       %{
         payload
         | state: Context.new([message]),
           questions: questions,
           prompt_version: prompt_version(mode)
       }}
    end
  end

  def document_verification_payload(_, _, _, _), do: {:error, :invalid_input}

  defp document_questions(questions, auxiliary) do
    suffix = if auxiliary, do: " (with `ocr_markdown` included as auxiliary OCR text)", else: ""

    Map.new(questions, fn {id, q} ->
      text =
        String.replace(
          q.instructions,
          "in `ocr_markdown`",
          "in the attached invoice document" <> suffix
        )

      {id, %{q | instructions: text}}
    end)
  end

  def resolution(nil), do: {:ok, nil}

  def resolution(value) when is_binary(value) or is_atom(value) do
    case String.downcase(String.trim(to_string(value))) do
      "" -> {:ok, nil}
      hint when hint in @allowed_resolutions -> {:ok, hint}
      _ -> {:error, {:invalid_image_resolution, value}}
    end
  end

  def resolution(value), do: {:error, {:invalid_image_resolution, value}}

  def supports_mime?(mode, "application/pdf"), do: evidence(mode) in [:pdf, :document]

  def supports_mime?(mode, mime),
    do: evidence(mode) in [:image, :document] and mime in @allowed_image_mimes

  defp validate_media(mode, mime, bytes) do
    limit = if mime == "application/pdf", do: @max_pdf_bytes, else: @max_image_bytes

    cond do
      mode == :ocr -> {:error, {:invalid_input_mode, mode}}
      not is_binary(bytes) or bytes == "" -> {:error, :empty_document}
      not supports_mime?(mode, mime) -> {:error, {:unsupported_document_mime, mime}}
      byte_size(bytes) > limit -> {:error, :document_too_large}
      true -> :ok
    end
  end

  defp validate_ocr(mode, text) do
    if requires_ocr?(mode) and (not is_binary(text) or String.trim(text) == ""),
      do: {:error, :missing_ocr_markdown},
      else: :ok
  end

  defp build_media_part(bytes, "application/pdf", name, _) do
    filename =
      if is_binary(name) and String.trim(name) != "", do: String.trim(name), else: "invoice.pdf"

    ContentPart.file(bytes, filename, "application/pdf")
  end

  defp build_media_part(bytes, mime_type, _filename, nil),
    do: ContentPart.image(bytes, mime_type, %{})

  defp build_media_part(bytes, mime_type, _filename, resolution),
    do: ContentPart.image(bytes, mime_type, %{resolution: resolution})

  def format_questions_for_protocol(questions, protocol) do
    Map.new(questions, fn {id, question} -> {id, translate(question, protocol)} end)
  end

  defp translate(%{criteria: c} = q, "google_decisions"),
    do: %{q | criteria: %{"true_description" => c.true, "false_description" => c.false}}

  defp translate(%{criteria: c} = q, "openai_decisions") do
    text = q.instructions <> "\nTrue when: #{c.true}\nFalse when: #{c.false}"
    %{q | instructions: text} |> Map.delete(:criteria)
  end

  defp translate(q, _protocol), do: q

  @doc "Converts a positive support probability in `0..1` into a bounded error probability."
  @spec error_probability(number()) :: float()
  def error_probability(support_probability) do
    (1.0 - support_probability / 1)
    |> Float.round(6)
    |> max(0.0)
    |> min(1.0)
  end

  @doc "Composes a shadow result map compatible with `typesafe_shadow` storage and sweep reports."
  @spec compose_shadow_result(String.t(), %{String.t() => float()}, float(), term(), keyword()) ::
          shadow_result()
  def compose_shadow_result(model, probabilities, threshold, usage, opts \\ [])
      when is_list(opts) do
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
      "prompt_version" => Keyword.get(opts, :prompt_version, @ocr_prompt_version),
      "usage" => usage
    }
    |> maybe_put_field_issues(issues)
    |> maybe_put_meta("provider", Keyword.get(opts, :provider))
    |> maybe_put_meta("input_mode", Keyword.get(opts, :input_mode))
    |> maybe_put_meta("latency_ms", Keyword.get(opts, :latency_ms))
  end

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

  defp filter_questions(base_questions, extracted) do
    for {field, question} <- @optional_field_questions,
        Map.get(extracted, field) in [nil, ""],
        reduce: base_questions,
        do: (questions -> Map.delete(questions, question))
  end

  defp maybe_put_field_issues(result, []), do: result

  defp maybe_put_field_issues(result, issues),
    do: Map.put(result, "field_issues", Enum.join(issues, ","))

  defp maybe_put_meta(result, _key, nil), do: result

  defp maybe_put_meta(result, key, val) when is_atom(val),
    do: Map.put(result, key, Atom.to_string(val))

  defp maybe_put_meta(result, key, val), do: Map.put(result, key, val)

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
end
