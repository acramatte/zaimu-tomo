defmodule ZaimuTomo.DecisionClientTest do
  use ExUnit.Case, async: false

  alias ZaimuTomo.DecisionClient

  setup {Req.Test, :verify_on_exit!}

  test "lists supported providers, input modes, and default models" do
    assert DecisionClient.providers() == [:typesafe, :cloudflare, :google, :openrouter, :openai]

    assert DecisionClient.supported_input_modes(:google) == [
             :ocr,
             :pdf,
             :pdf_ocr,
             :image,
             :image_ocr,
             :document,
             :document_ocr
           ]

    assert DecisionClient.supported_input_modes(:typesafe) == [:ocr]
    assert DecisionClient.default_model(:google) == "gemini-decision-2"
    assert DecisionClient.default_model(:openrouter) == "google/gemini-decision-2"
    assert DecisionClient.default_model(:openai) == "gpt-6-luna"
  end

  test "validate_config respects :typesafe enabled: false when api_key opt is omitted" do
    assert {:error, :disabled} = DecisionClient.validate_config(:typesafe)

    assert {:error, {:unsupported_input_mode, :typesafe, :pdf}} =
             DecisionClient.validate_config(:typesafe, input_mode: :pdf, api_key: "explicit-key")

    assert :ok =
             DecisionClient.validate_config(:google, input_mode: :pdf, api_key: "goog-key")
  end

  test "verifies Google OCR with omitted blank optional fields and translates criteria" do
    stub_name = :decision_google_ocr

    Req.Test.expect(stub_name, fn conn ->
      assert conn.request_path == "/v1beta/decisions"
      assert Plug.Conn.get_req_header(conn, "x-goog-api-key") == ["goog-key"]

      body = conn |> Req.Test.raw_body() |> Jason.decode!()
      assert body["model"] == "gemini-decision-2"
      refute Map.has_key?(body["questions"], "invoice_number_supported")
      assert is_binary(body["questions"]["amount_supported"]["criteria"]["true_description"])

      answers =
        Map.new(body["questions"], fn {id, _q} ->
          prob = if id == "amount_supported", do: 0.25, else: 0.95
          {id, %{"type" => "noul", "noul" => prob, "confidence" => 0.98}}
        end)

      json_response(conn, %{
        "answers" => answers,
        "usage" => %{
          "total_input_tokens" => 50,
          "total_output_tokens" => 0,
          "total_tokens" => 50
        }
      })
    end)

    extracted = %{
      "amount_to_pay_cents" => 1500,
      "currency" => "CHF",
      "invoice_date" => "2026-04-01",
      "invoice_number" => "",
      "issuer" => "Migros",
      "reason_for_payment" => "Lunch"
    }

    assert {:ok, shadow} =
             DecisionClient.verify_extraction(
               "Migros receipt CHF 15.00",
               extracted,
               "CHF",
               provider: :google,
               api_key: "goog-key",
               base_url: "https://google.test",
               review_threshold: 0.7,
               req_http_options: [plug: {Req.Test, stub_name}]
             )

    assert shadow["status"] == "needs_review"
    assert shadow["field_issues"] == "amount_to_pay_cents"
    assert shadow["field_probabilities"]["amount_to_pay_cents"] == 0.75
    assert shadow["prompt_version"] == "v2"
    assert shadow["provider"] == "google"
    assert shadow["input_mode"] == "ocr"
    assert is_integer(shadow["latency_ms"])
  end

  test "verifies Google direct PDF and image with high resolution" do
    pdf_stub = :decision_google_pdf
    pdf_bytes = "%PDF-1.4\nhello world\n%%EOF"

    Req.Test.expect(pdf_stub, fn conn ->
      assert conn.request_path == "/v1beta/decisions"
      body = conn |> Req.Test.raw_body() |> Jason.decode!()
      parts = body["input"]

      file_part =
        Enum.find(parts, fn part ->
          part["type"] == "document" and part["mime_type"] == "application/pdf"
        end)

      assert file_part["data"] == Base.encode64(pdf_bytes)

      answers =
        Map.new(body["questions"], fn {id, _q} ->
          {id, %{"type" => "noul", "noul" => 0.96, "confidence" => 0.99}}
        end)

      json_response(conn, %{
        "answers" => answers,
        "usage" => %{
          "total_input_tokens" => 100,
          "total_output_tokens" => 0,
          "total_tokens" => 100
        }
      })
    end)

    doc = %{bytes: pdf_bytes, mime_type: "application/pdf", filename: "inv.pdf"}

    assert {:ok, shadow} =
             DecisionClient.verify_document_extraction(
               doc,
               sample_extracted(),
               "CHF",
               provider: :google,
               input_mode: :pdf,
               api_key: "goog-key",
               base_url: "https://google.test",
               req_http_options: [plug: {Req.Test, pdf_stub}]
             )

    assert shadow["prompt_version"] == "v2-doc"
    assert shadow["input_mode"] == "pdf"
    assert shadow["provider"] == "google"

    img_stub = :decision_google_image
    png_bytes = <<0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A>>

    Req.Test.expect(img_stub, fn conn ->
      body = conn |> Req.Test.raw_body() |> Jason.decode!()
      parts = body["input"]

      image_part =
        Enum.find(parts, fn part ->
          part["type"] == "image" and part["mime_type"] == "image/png"
        end)

      assert image_part["data"] == Base.encode64(png_bytes)
      assert image_part["resolution"] == "high"

      answers =
        Map.new(body["questions"], fn {id, _q} ->
          {id, %{"type" => "noul", "noul" => 0.99, "confidence" => 0.99}}
        end)

      json_response(conn, %{
        "answers" => answers,
        "usage" => %{
          "total_input_tokens" => 80,
          "total_output_tokens" => 0,
          "total_tokens" => 80
        }
      })
    end)

    assert {:ok, img_shadow} =
             DecisionClient.verify_document_extraction(
               %{bytes: png_bytes, mime_type: "image/png", filename: "scan.png"},
               sample_extracted(),
               "CHF",
               provider: :google,
               input_mode: :image_ocr,
               ocr_markdown: "Scan text",
               image_resolution: :high,
               api_key: "goog-key",
               base_url: "https://google.test",
               req_http_options: [plug: {Req.Test, img_stub}]
             )

    assert img_shadow["prompt_version"] == "v2-doc-ocr"
    assert img_shadow["input_mode"] == "image_ocr"
  end

  test "verifies OpenRouter with zdr flag and /api/v1/decisions path" do
    stub_name = :decision_openrouter_ocr

    Req.Test.expect(stub_name, fn conn ->
      assert conn.request_path == "/api/v1/decisions"
      assert Plug.Conn.get_req_header(conn, "authorization") == ["Bearer or-key"]

      body = conn |> Req.Test.raw_body() |> Jason.decode!()
      assert body["model"] == "google/gemini-decision-2"
      assert body["provider"] == %{"zdr" => true}

      answers =
        Map.new(body["questions"], fn {id, _q} ->
          {id, %{"type" => "noul", "noul" => 0.9}}
        end)

      json_response(conn, %{
        "model" => "google/gemini-decision-2",
        "answers" => answers,
        "usage" => %{"input_tokens" => 40, "output_tokens" => 4, "total_tokens" => 44}
      })
    end)

    assert {:ok, shadow} =
             DecisionClient.verify_extraction(
               "Receipt",
               sample_extracted(),
               "CHF",
               provider: :openrouter,
               api_key: "or-key",
               base_url: "https://openrouter.test",
               req_http_options: [plug: {Req.Test, stub_name}]
             )

    assert shadow["provider"] == "openrouter"
    assert shadow["model"] == "google/gemini-decision-2"
    assert shadow["field_probabilities"]["amount_to_pay_cents"] == 0.1
  end

  test "verifies OpenAI gpt-6-luna with predicate encoding and named answers" do
    stub_name = :decision_openai_ocr

    Req.Test.expect(stub_name, fn conn ->
      assert conn.request_path == "/v1/decisions"
      assert Plug.Conn.get_req_header(conn, "authorization") == ["Bearer oa-key"]

      body = conn |> Req.Test.raw_body() |> Jason.decode!()
      assert body["model"] == "gpt-6-luna"

      Enum.each(body["questions"], fn q ->
        assert q["type"] == "predicate"
        refute Map.has_key?(q, "criteria")
      end)

      answers =
        Enum.map(body["questions"], fn %{"name" => name} ->
          %{"name" => name, "type" => "predicate", "probability" => 0.88}
        end)

      json_response(conn, %{
        "model" => "gpt-6-luna",
        "answers" => answers,
        "usage" => %{"input_tokens" => 40, "output_tokens" => 4, "total_tokens" => 44}
      })
    end)

    assert {:ok, shadow} =
             DecisionClient.verify_extraction(
               "Receipt",
               sample_extracted(),
               "CHF",
               provider: :openai,
               api_key: "oa-key",
               base_url: "https://openai.test",
               req_http_options: [plug: {Req.Test, stub_name}]
             )

    assert shadow["provider"] == "openai"
    assert shadow["model"] == "gpt-6-luna"
    assert shadow["field_probabilities"]["amount_to_pay_cents"] == 0.12
  end

  test "delegates :cloudflare requests and attaches unified benchmark metadata" do
    cf_stub = :decision_cloudflare_ocr

    Req.Test.expect(cf_stub, fn conn ->
      assert conn.request_path == "/accounts/acc-1/ai/run/@cf/cloudflare/clef-2"

      question_ids = ~w(
        amount_supported
        currency_supported
        invoice_date_supported
        invoice_number_supported
        issuer_supported
        reason_for_payment_supported
      )

      answers = Map.new(question_ids, fn id -> {id, %{"type" => "noul", "noul" => 0.92}} end)

      json_response(conn, %{
        "success" => true,
        "result" => %{
          "model" => "clef-2",
          "answers" => answers,
          "usage" => %{"input_tokens" => 42, "output_tokens" => 0}
        },
        "errors" => [],
        "messages" => []
      })
    end)

    assert {:ok, shadow} =
             DecisionClient.verify_extraction(
               "Receipt",
               sample_extracted(),
               "CHF",
               provider: :cloudflare,
               account_id: "acc-1",
               api_token: "tok-1",
               base_url: "https://cf.test",
               model: "clef-2",
               req_http_options: [plug: {Req.Test, cf_stub}]
             )

    assert shadow["provider"] == "cloudflare"
    assert shadow["input_mode"] == "ocr"
    assert is_integer(shadow["latency_ms"])
    assert shadow["field_probabilities"]["amount_to_pay_cents"] == 0.08
  end

  test "returns body-free HTTP, invalid_response, and timeout errors" do
    http_stub = :decision_http_error

    Req.Test.expect(http_stub, fn conn ->
      conn
      |> Plug.Conn.put_resp_content_type("application/json")
      |> Plug.Conn.send_resp(429, ~s({"error":"SECRET_BODY_PII_TEXT"}))
    end)

    assert {:error, {:http, 429}} =
             DecisionClient.verify_extraction(
               "Receipt",
               sample_extracted(),
               "CHF",
               provider: :google,
               api_key: "goog-key",
               base_url: "https://google.test",
               req_http_options: [plug: {Req.Test, http_stub}]
             )

    invalid_stub = :decision_invalid_response

    Req.Test.expect(invalid_stub, fn conn ->
      json_response(conn, %{"answers" => %{}})
    end)

    assert {:error, :invalid_response} =
             DecisionClient.verify_extraction(
               "Receipt",
               sample_extracted(),
               "CHF",
               provider: :google,
               api_key: "goog-key",
               base_url: "https://google.test",
               req_http_options: [plug: {Req.Test, invalid_stub}]
             )

    timeout_stub = :decision_timeout_error

    Req.Test.expect(timeout_stub, fn conn ->
      Process.sleep(60)
      json_response(conn, %{"answers" => %{}})
    end)

    assert {:error, :timeout} =
             DecisionClient.verify_extraction(
               "Receipt",
               sample_extracted(),
               "CHF",
               provider: :google,
               api_key: "goog-key",
               base_url: "https://google.test",
               total_timeout: 15,
               req_http_options: [plug: {Req.Test, timeout_stub}]
             )
  end

  test "verifies TypeSafe System One via /v1/systemone and records the model that answered" do
    ts_stub = :decision_typesafe_ocr

    Req.Test.expect(ts_stub, fn conn ->
      assert conn.request_path == "/v1/systemone"
      assert Plug.Conn.get_req_header(conn, "authorization") == ["Bearer ts-key"]

      body = conn |> Req.Test.raw_body() |> Jason.decode!()
      assert body["model"] == "jev-1.14.0"

      answers =
        Map.new(body["questions"], fn {id, _q} ->
          {id, %{"type" => "boolean", "probability" => 0.91}}
        end)

      json_response(conn, %{
        "model" => "jev-1.14.0-20261201",
        "answers" => answers,
        "usage" => %{"input_tokens" => 40, "output_tokens" => 6, "total_tokens" => 46}
      })
    end)

    assert {:ok, shadow} =
             DecisionClient.verify_extraction(
               "Receipt",
               sample_extracted(),
               "CHF",
               provider: :typesafe,
               api_key: "ts-key",
               base_url: "https://typesafe.test",
               req_http_options: [plug: {Req.Test, ts_stub}]
             )

    assert shadow["provider"] == "typesafe"
    assert shadow["model"] == "jev-1.14.0-20261201"
    assert shadow["field_probabilities"]["amount_to_pay_cents"] == 0.09
  end

  defp json_response(conn, body) do
    conn
    |> Plug.Conn.put_resp_content_type("application/json")
    |> Plug.Conn.send_resp(200, Jason.encode!(body))
  end

  defp sample_extracted do
    %{
      "amount_to_pay_cents" => 1500,
      "currency" => "CHF",
      "invoice_date" => "2026-04-01",
      "invoice_number" => "INV-1",
      "issuer" => "Migros",
      "reason_for_payment" => "Lunch"
    }
  end
end
