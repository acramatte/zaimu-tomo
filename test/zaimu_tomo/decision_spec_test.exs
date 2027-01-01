defmodule ZaimuTomo.DecisionSpecTest do
  use ExUnit.Case, async: true

  alias ReqLLM.Context
  alias ReqLLM.Message.ContentPart
  alias ZaimuTomo.DecisionSpec
  alias ZaimuTomo.DocumentProcessing.ExtractedData
  alias ZaimuTomo.TypeSafeClient

  describe "normalize_input_mode/1 and prompt_version/1" do
    test "normalizes canonical modes and legacy aliases" do
      assert DecisionSpec.normalize_input_mode(nil) == {:ok, :ocr}
      assert DecisionSpec.normalize_input_mode("") == {:ok, :ocr}
      assert DecisionSpec.normalize_input_mode("OCR") == {:ok, :ocr}
      assert DecisionSpec.normalize_input_mode(:pdf) == {:ok, :pdf}
      assert DecisionSpec.normalize_input_mode("pdf_ocr") == {:ok, :pdf_ocr}
      assert DecisionSpec.normalize_input_mode(:pdf_and_ocr) == {:ok, :pdf_ocr}
      assert DecisionSpec.normalize_input_mode("pdf_and_ocr") == {:ok, :pdf_ocr}
      assert DecisionSpec.normalize_input_mode("image") == {:ok, :image}
      assert DecisionSpec.normalize_input_mode(:image_ocr) == {:ok, :image_ocr}
      assert DecisionSpec.normalize_input_mode("document") == {:ok, :document}
      assert DecisionSpec.normalize_input_mode(:document_ocr) == {:ok, :document_ocr}
      assert DecisionSpec.normalize_input_mode("document_and_ocr") == {:ok, :document_ocr}

      assert DecisionSpec.normalize_input_mode("audio") ==
               {:error, {:invalid_input_mode, "audio"}}

      assert DecisionSpec.normalize_input_mode(123) == {:error, {:invalid_input_mode, 123}}
    end

    test "maps input modes to canonical prompt versions" do
      assert DecisionSpec.prompt_version() == "v3"
      assert DecisionSpec.prompt_version(:ocr) == "v3"
      assert DecisionSpec.prompt_version(:pdf) == "v3-doc"
      assert DecisionSpec.prompt_version(:image) == "v3-doc"
      assert DecisionSpec.prompt_version(:document) == "v3-doc"
      assert DecisionSpec.prompt_version(:pdf_ocr) == "v3-doc-ocr"
      assert DecisionSpec.prompt_version(:image_ocr) == "v3-doc-ocr"
      assert DecisionSpec.prompt_version(:document_ocr) == "v3-doc-ocr"
    end
  end

  describe "verification_payload/3" do
    test "maintains exact parity with TypeSafeClient.verification_payload/3" do
      extracted = %ExtractedData{
        amount_to_pay_cents: -4505,
        currency: "CHF",
        invoice_date: "2026-03-14",
        invoice_number: nil,
        issuer: "SBB CFF FFS",
        reason_for_payment: ""
      }

      {:ok, spec_payload} =
        DecisionSpec.verification_payload("Credit note text", extracted, "CHF")

      {:ok, ts_payload} =
        TypeSafeClient.verification_payload("Credit note text", extracted, "CHF")

      assert spec_payload == ts_payload
      assert spec_payload.prompt_version == "v3"
      assert spec_payload.state["extracted"]["amount_to_pay"] == "-45.05"
      assert spec_payload.questions["issuer_supported"].criteria.false =~ "street address"
      assert spec_payload.questions["issuer_supported"].criteria.false =~ "postal code"

      refute Map.has_key?(spec_payload.questions, "invoice_number_supported")
      refute Map.has_key?(spec_payload.questions, "reason_for_payment_supported")
      assert Map.has_key?(spec_payload.questions, "amount_supported")
    end

    test "aligns invoice_number_supported negative criterion with extractor precedence rules" do
      extracted = %ExtractedData{
        amount_to_pay_cents: 1200,
        currency: "CHF",
        invoice_date: "2026-03-14",
        invoice_number: "210000000003139471430009017",
        issuer: "Shop AG",
        reason_for_payment: nil
      }

      {:ok, payload} =
        DecisionSpec.verification_payload(
          "Order #ORD-991\nReference: 21 00000 00003 13947 14300 09017",
          extracted,
          "CHF"
        )

      false_criterion = payload.questions["invoice_number_supported"].criteria.false
      assert false_criterion =~ "27-digit Swiss QR-bill/ISR bank reference"
      assert false_criterion =~ "shorter invoice, bill, receipt, order, or transaction ID"
    end
  end

  describe "document_verification_payload/4" do
    test "builds PDF Context without resolution metadata and uses v3-doc" do
      doc = %{bytes: "%PDF-1.4\n%%EOF", mime_type: "application/pdf", filename: "receipt.pdf"}

      assert {:ok, payload} =
               document(doc,
                 input_mode: :pdf,
                 image_resolution: :high
               )

      assert payload.prompt_version == "v3-doc"
      assert %Context{messages: [msg]} = payload.state

      assert [
               %ContentPart{
                 type: :file,
                 data: "%PDF-1.4\n%%EOF",
                 media_type: "application/pdf",
                 metadata: meta
               },
               %ContentPart{type: :text, text: json_text}
             ] = msg.content

      assert meta == %{}
      decoded = json_text |> String.trim() |> Jason.decode!()
      assert decoded["currency_hint"] == "CHF"
      assert decoded["extracted"]["amount_to_pay"] == "12.50"
      refute Map.has_key?(decoded, "ocr_markdown")

      assert String.contains?(
               payload.questions["amount_supported"].instructions,
               "attached invoice document"
             )
    end

    test "builds pdf_ocr Context with auxiliary ocr_markdown and validates non-empty OCR" do
      doc = %{bytes: "%PDF-1.4\n", mime_type: "application/pdf", filename: "inv.pdf"}

      assert {:error, :missing_ocr_markdown} =
               document(doc,
                 input_mode: :pdf_ocr,
                 ocr_markdown: "   "
               )

      assert {:ok, payload} =
               document(doc,
                 input_mode: :pdf_ocr,
                 ocr_markdown: "Total CHF 12.50"
               )

      assert payload.prompt_version == "v3-doc-ocr"
      assert %Context{messages: [msg]} = payload.state
      [_file_part, %ContentPart{type: :text, text: json_text}] = msg.content
      decoded = json_text |> String.trim() |> Jason.decode!()
      assert decoded["ocr_markdown"] == "Total CHF 12.50"
    end

    test "builds image Context with requested resolution metadata" do
      doc = %{bytes: <<0x89, 0x50, 0x4E, 0x47>>, mime_type: "image/png", filename: "scan.png"}

      assert {:ok, payload} =
               DecisionSpec.document_verification_payload(
                 doc,
                 sample_extracted(),
                 "EUR",
                 input_mode: :image,
                 image_resolution: :high
               )

      assert payload.prompt_version == "v3-doc"
      assert %Context{messages: [msg]} = payload.state
      [%ContentPart{type: :image, media_type: "image/png", metadata: meta}, _text] = msg.content
      assert meta == %{resolution: "high"}
    end

    test "rejects empty document bytes and unsupported MIME for pdf mode" do
      assert {:error, :empty_document} =
               document(%{bytes: "", mime_type: "application/pdf"}, input_mode: :pdf)

      assert {:error, {:unsupported_document_mime, "image/png"}} =
               document(%{bytes: "png", mime_type: "image/png"}, input_mode: :pdf)
    end
  end

  describe "format_questions_for_protocol/2" do
    test "translates criteria for google_decisions and openai_decisions while preserving typesafe" do
      {:ok, payload} = DecisionSpec.verification_payload("OCR", sample_extracted(), "CHF")

      google_q = DecisionSpec.format_questions_for_protocol(payload.questions, "google_decisions")

      assert google_q["amount_supported"].criteria == %{
               "true_description" => payload.questions["amount_supported"].criteria.true,
               "false_description" => payload.questions["amount_supported"].criteria.false
             }

      openai_q = DecisionSpec.format_questions_for_protocol(payload.questions, "openai_decisions")
      refute Map.has_key?(openai_q["amount_supported"], :criteria)
      assert openai_q["amount_supported"].instructions =~ "True when:"
      assert openai_q["amount_supported"].instructions =~ "False when:"

      typesafe_q =
        DecisionSpec.format_questions_for_protocol(payload.questions, "typesafe_decisions")

      assert typesafe_q == payload.questions
    end
  end

  describe "compose_shadow_result/5" do
    test "omits optional benchmark metadata unless provided" do
      probs = %{"amount_to_pay_cents" => 0.85, "currency" => 0.1}

      plain = DecisionSpec.compose_shadow_result("jev-latest", probs, 0.7, %{input_tokens: 10})
      assert plain["status"] == "needs_review"
      assert plain["field_issues"] == "amount_to_pay_cents"
      assert plain["prompt_version"] == "v3"
      refute Map.has_key?(plain, "provider")
      refute Map.has_key?(plain, "input_mode")
      refute Map.has_key?(plain, "latency_ms")

      enriched =
        DecisionSpec.compose_shadow_result(
          "gemini-decision-2",
          probs,
          0.9,
          %{input_tokens: 20},
          prompt_version: "v2-doc",
          provider: "google",
          input_mode: "pdf",
          latency_ms: 42
        )

      assert enriched["status"] == "verified"
      assert enriched["prompt_version"] == "v2-doc"
      assert enriched["provider"] == "google"
      assert enriched["input_mode"] == "pdf"
      assert enriched["latency_ms"] == 42
    end
  end

  defp document(doc, opts),
    do: DecisionSpec.document_verification_payload(doc, sample_extracted(), "CHF", opts)

  defp sample_extracted do
    %{
      "amount_to_pay_cents" => 1250,
      "currency" => "CHF",
      "invoice_date" => "2026-03-14",
      "invoice_number" => "INV-9",
      "issuer" => "Coop",
      "reason_for_payment" => "Groceries"
    }
  end
end
