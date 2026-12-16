defmodule ZaimuTomo.DecisionSpec do
  @moduledoc """
  Shared, provider-neutral specification for System One invoice verification.

  Defines the canonical `v2` (OCR text), `v2-doc` (direct PDF or image
  document), and `v2-doc-ocr` (document plus auxiliary OCR markdown) evaluation
  questions, state/context projections, protocol-specific criteria translations,
  and shadow result composition so Jev, Clef-2, Gemini Decision 2, OpenRouter,
  and OpenAI Decisions benchmark apples-to-apples without prompt drift.
  """

  alias ReqLLM.Context
  alias ReqLLM.Message.ContentPart
  alias ZaimuTomo.DocumentProcessing.ExtractedData

  @ocr_prompt_version "v2"
  @document_prompt_version "v2-doc"
  @document_and_ocr_prompt_version "v2-doc-ocr"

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

  @document_questions Map.new(@ocr_questions, fn {id, spec} ->
                        instructions =
                          String.replace(
                            spec.instructions,
                            "in `ocr_markdown`",
                            "in the attached invoice document"
                          )

                        {id, %{spec | instructions: instructions}}
                      end)

  @document_and_ocr_questions Map.new(@ocr_questions, fn {id, spec} ->
                                instructions =
                                  String.replace(
                                    spec.instructions,
                                    "in `ocr_markdown`",
                                    "in the attached invoice document (with `ocr_markdown` included as auxiliary OCR text)"
                                  )

                                {id, %{spec | instructions: instructions}}
                              end)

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

  @input_mode_atoms %{
    ocr: :ocr,
    pdf: :pdf,
    pdf_ocr: :pdf_ocr,
    pdf_and_ocr: :pdf_ocr,
    image: :image,
    image_ocr: :image_ocr,
    document: :document,
    document_ocr: :document_ocr,
    document_and_ocr: :document_ocr
  }

  @input_mode_strings %{
    "" => :ocr,
    "ocr" => :ocr,
    "pdf" => :pdf,
    "pdf_ocr" => :pdf_ocr,
    "pdf_and_ocr" => :pdf_ocr,
    "image" => :image,
    "image_ocr" => :image_ocr,
    "document" => :document,
    "document_ocr" => :document_ocr,
    "document_and_ocr" => :document_ocr
  }

  @doc "Normalizes an input mode string or atom into a canonical input mode atom."
  @spec normalize_input_mode(atom() | String.t() | nil) ::
          {:ok, input_mode()} | {:error, {:invalid_input_mode, term()}}
  def normalize_input_mode(nil), do: {:ok, :ocr}

  def normalize_input_mode(mode) when is_atom(mode) do
    case Map.fetch(@input_mode_atoms, mode) do
      {:ok, normalized} -> {:ok, normalized}
      :error -> {:error, {:invalid_input_mode, mode}}
    end
  end

  def normalize_input_mode(mode) when is_binary(mode) do
    trimmed = mode |> String.trim() |> String.downcase()

    case Map.fetch(@input_mode_strings, trimmed) do
      {:ok, normalized} -> {:ok, normalized}
      :error -> {:error, {:invalid_input_mode, trimmed}}
    end
  end

  def normalize_input_mode(other), do: {:error, {:invalid_input_mode, other}}

  @doc "Returns the prompt version string for the given input mode."
  @spec prompt_version(input_mode()) :: String.t()
  def prompt_version(mode \\ :ocr)
  def prompt_version(:ocr), do: @ocr_prompt_version
  def prompt_version(mode) when mode in [:pdf, :image, :document], do: @document_prompt_version

  def prompt_version(mode) when mode in [:pdf_ocr, :image_ocr, :document_ocr],
    do: @document_and_ocr_prompt_version

  @doc "Mapping from question IDs to invoice field names."
  @spec field_by_question() :: %{String.t() => String.t()}
  def field_by_question, do: @field_by_question

  @doc "Canonical invoice field order used when joining `field_issues`."
  @spec field_order() :: [String.t()]
  def field_order, do: @field_order

  @doc "Builds the OCR-text state and `v2` verification questions."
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

  @doc """
  Builds a multimodal `ReqLLM.Context` state and document verification questions
  for direct PDF or image evaluation (`:pdf`, `:pdf_ocr`, `:image`, `:image_ocr`,
  `:document`, `:document_ocr`).
  """
  @spec document_verification_payload(map(), extraction_payload(), String.t(), keyword()) ::
          {:ok,
           %{
             state: Context.t(),
             questions: map(),
             field_by_question: %{String.t() => String.t()},
             prompt_version: String.t()
           }}
          | {:error, term()}
  def document_verification_payload(document_input, extracted_data, currency_hint, opts \\ [])

  def document_verification_payload(document_input, extracted_data, currency_hint, opts)
      when is_map(document_input) and is_binary(currency_hint) and is_list(opts) do
    bytes = Map.get(document_input, :bytes) || Map.get(document_input, "bytes")
    mime_type = Map.get(document_input, :mime_type) || Map.get(document_input, "mime_type")
    filename = Map.get(document_input, :filename) || Map.get(document_input, "filename")
    markdown = extract_ocr_markdown(document_input, opts)

    with {:ok, mode} <- normalize_document_mode(Keyword.get(opts, :input_mode, :pdf)),
         {:ok, image_resolution} <-
           normalize_image_resolution(Keyword.get(opts, :image_resolution)),
         :ok <- validate_document_bytes(bytes),
         {:ok, normalized_mime} <-
           validate_document_mime_and_size(mode, mime_type, byte_size(bytes)),
         :ok <- validate_auxiliary_markdown(mode, markdown),
         {:ok, extracted} <- normalize_extracted_data(extracted_data) do
      media_part =
        build_media_part(bytes, normalized_mime, filename, image_resolution)

      context_map = build_document_context_map(extracted, currency_hint, mode, markdown)
      text_part = ContentPart.text("\n" <> Jason.encode!(context_map))
      context = Context.new([Context.user([media_part, text_part])])
      base_questions = base_questions_for_mode(mode)

      {:ok,
       %{
         state: context,
         questions: filter_questions(base_questions, extracted),
         field_by_question: @field_by_question,
         prompt_version: prompt_version(mode)
       }}
    end
  end

  def document_verification_payload(_document_input, _extracted_data, _currency_hint, _opts),
    do: {:error, :invalid_input}

  @doc "Translates neutral `:boolean` questions into protocol-specific criteria shapes."
  @spec format_questions_for_protocol(map(), String.t()) :: map()
  def format_questions_for_protocol(questions, "google_decisions") when is_map(questions) do
    Map.new(questions, fn {id, spec} ->
      {id, translate_google_criteria(spec)}
    end)
  end

  def format_questions_for_protocol(questions, "openai_decisions") when is_map(questions) do
    Map.new(questions, fn {id, spec} ->
      {id, translate_openai_criteria(spec)}
    end)
  end

  def format_questions_for_protocol(questions, _protocol) when is_map(questions), do: questions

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

  defp normalize_document_mode(mode) do
    case normalize_input_mode(mode) do
      {:ok, :ocr} -> {:error, {:invalid_input_mode, :ocr}}
      {:ok, doc_mode} -> {:ok, doc_mode}
      {:error, _reason} = err -> err
    end
  end

  defp normalize_image_resolution(nil), do: {:ok, nil}
  defp normalize_image_resolution(""), do: {:ok, nil}

  defp normalize_image_resolution(res) when is_atom(res) do
    normalize_image_resolution(Atom.to_string(res))
  end

  defp normalize_image_resolution(res) when is_binary(res) do
    trimmed = String.downcase(String.trim(res))

    cond do
      trimmed == "" -> {:ok, nil}
      trimmed in @allowed_resolutions -> {:ok, trimmed}
      true -> {:error, {:invalid_image_resolution, res}}
    end
  end

  defp normalize_image_resolution(other), do: {:error, {:invalid_image_resolution, other}}

  defp validate_document_bytes(bytes) when is_binary(bytes) and byte_size(bytes) > 0, do: :ok
  defp validate_document_bytes(_bytes), do: {:error, :empty_document}

  defp validate_document_mime_and_size(mode, mime_type, size_bytes)
       when is_binary(mime_type) do
    normalized = mime_type |> String.trim() |> String.downcase()
    check_mime_for_mode(mode, normalized, size_bytes, mime_type)
  end

  defp validate_document_mime_and_size(_mode, mime_type, _size_bytes),
    do: {:error, {:unsupported_document_mime, mime_type}}

  defp check_mime_for_mode(mode, "application/pdf", size_bytes, _raw_mime)
       when mode in [:pdf, :pdf_ocr, :document, :document_ocr] do
    check_document_size("application/pdf", size_bytes, @max_pdf_bytes)
  end

  defp check_mime_for_mode(mode, normalized, size_bytes, raw_mime)
       when mode in [:image, :image_ocr, :document, :document_ocr] do
    if normalized in @allowed_image_mimes do
      check_document_size(normalized, size_bytes, @max_image_bytes)
    else
      {:error, {:unsupported_document_mime, raw_mime}}
    end
  end

  defp check_mime_for_mode(_mode, _normalized, _size_bytes, raw_mime),
    do: {:error, {:unsupported_document_mime, raw_mime}}

  defp check_document_size(mime, size_bytes, max_bytes) do
    if size_bytes > max_bytes, do: {:error, :document_too_large}, else: {:ok, mime}
  end

  defp extract_ocr_markdown(document_input, opts) do
    Keyword.get(opts, :ocr_markdown) ||
      Map.get(document_input, :ocr_markdown) ||
      Map.get(document_input, "ocr_markdown") ||
      Map.get(document_input, :markdown) ||
      Map.get(document_input, "markdown")
  end

  defp validate_auxiliary_markdown(mode, markdown)
       when mode in [:pdf_ocr, :image_ocr, :document_ocr] do
    if is_binary(markdown) and String.trim(markdown) != "" do
      :ok
    else
      {:error, :missing_ocr_markdown}
    end
  end

  defp validate_auxiliary_markdown(_mode, _markdown), do: :ok

  defp build_media_part(bytes, "application/pdf", filename, _image_resolution) do
    safe_name =
      case filename do
        name when is_binary(name) ->
          trimmed = String.trim(name)
          if trimmed == "", do: "invoice.pdf", else: trimmed

        _other ->
          "invoice.pdf"
      end

    ContentPart.file(bytes, safe_name, "application/pdf")
  end

  defp build_media_part(bytes, mime_type, _filename, nil),
    do: ContentPart.image(bytes, mime_type, %{})

  defp build_media_part(bytes, mime_type, _filename, resolution),
    do: ContentPart.image(bytes, mime_type, %{resolution: resolution})

  defp build_document_context_map(extracted, currency_hint, mode, markdown) do
    base = %{
      "extracted" => put_decimal_amount(extracted),
      "currency_hint" => currency_hint
    }

    if mode in [:pdf_ocr, :image_ocr, :document_ocr] do
      Map.put(base, "ocr_markdown", markdown)
    else
      base
    end
  end

  defp base_questions_for_mode(mode) when mode in [:pdf, :image, :document],
    do: @document_questions

  defp base_questions_for_mode(mode) when mode in [:pdf_ocr, :image_ocr, :document_ocr],
    do: @document_and_ocr_questions

  defp translate_google_criteria(%{criteria: criteria} = spec) when is_map(criteria) do
    true_desc = Map.get(criteria, true) || Map.get(criteria, "true")
    false_desc = Map.get(criteria, false) || Map.get(criteria, "false")

    google_criteria =
      %{}
      |> maybe_put_string("true_description", true_desc)
      |> maybe_put_string("false_description", false_desc)

    if map_size(google_criteria) == 0 do
      spec
    else
      Map.put(spec, :criteria, google_criteria)
    end
  end

  defp translate_google_criteria(spec), do: spec

  defp translate_openai_criteria(%{criteria: criteria, instructions: instructions} = spec)
       when is_map(criteria) and is_binary(instructions) do
    extra_parts =
      [
        format_criterion_line("True when: ", criteria, true, "true"),
        format_criterion_line("False when: ", criteria, false, "false")
      ]
      |> Enum.reject(&is_nil/1)

    updated_instructions =
      case extra_parts do
        [] -> instructions
        parts -> instructions <> "\n" <> Enum.join(parts, "\n")
      end

    spec
    |> Map.put(:instructions, updated_instructions)
    |> Map.delete(:criteria)
  end

  defp translate_openai_criteria(spec), do: Map.delete(spec, :criteria)

  defp format_criterion_line(prefix, criteria, bool_key, str_key) do
    desc = Map.get(criteria, bool_key) || Map.get(criteria, str_key)
    if is_binary(desc) and desc != "", do: prefix <> desc, else: nil
  end

  defp maybe_put_string(map, _key, nil), do: map
  defp maybe_put_string(map, key, val) when is_binary(val), do: Map.put(map, key, val)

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
