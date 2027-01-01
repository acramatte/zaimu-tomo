defmodule ZaimuTomo.TypeSafeClientTest do
  use ExUnit.Case, async: false

  alias ZaimuTomo.DocumentProcessing.ExtractedData
  alias ZaimuTomo.TypeSafeClient

  @req_stub __MODULE__

  setup {Req.Test, :verify_on_exit!}

  setup do
    original_config = Application.fetch_env!(:zaimu_tomo, :typesafe)

    Application.put_env(:zaimu_tomo, :typesafe,
      enabled: true,
      api_key: "test-api-key",
      base_url: "https://api.typesafe.test",
      model: "jev-latest",
      review_threshold: 0.7,
      req_http_options: [plug: {Req.Test, @req_stub}]
    )

    on_exit(fn -> Application.put_env(:zaimu_tomo, :typesafe, original_config) end)
  end

  test "evaluates structured invoice state with decimal amount and converts support to error probability" do
    Req.Test.expect(@req_stub, fn conn ->
      request = conn |> Req.Test.raw_body() |> Jason.decode!()

      assert request["state"]["ocr_markdown"] == "Invoice INV-42 from Example Ltd for CHF 12.00"
      assert request["state"]["currency_hint"] == "CHF"
      assert request["state"]["extracted"]["amount_to_pay_cents"] == 1200
      assert request["state"]["extracted"]["amount_to_pay"] == "12.00"
      assert request["state"]["extracted"]["invoice_number"] == "INV-42"

      assert Map.keys(request["questions"]) |> Enum.sort() ==
               ~w(amount_supported currency_supported invoice_date_supported invoice_number_supported issuer_supported reason_for_payment_supported)

      json_response(conn, answers_response(%{"invoice_date_supported" => 0.8}))
    end)

    assert {:ok, shadow} =
             TypeSafeClient.verify_extraction(
               "Invoice INV-42 from Example Ltd for CHF 12.00",
               extracted_data(),
               "CHF"
             )

    assert shadow["status"] == "verified"
    assert shadow["max_error_probability"] == 0.2
    assert shadow["field_probabilities"]["invoice_date"] == 0.2
    assert shadow["model"] == "jev-latest"
    assert shadow["prompt_version"] == TypeSafeClient.prompt_version()
    assert shadow["prompt_version"] == "v3"
    assert shadow["usage"].input_tokens == 120
    assert shadow["usage"].output_tokens == 6
    assert shadow["usage"].total_tokens == 126
  end

  test "defaults to pinned jev-1.16.0 and sends it through ReqLLM although its catalog lacks it" do
    refute "typesafe:jev-1.16.0" in ReqLLM.evaluation_models()

    config = Application.fetch_env!(:zaimu_tomo, :typesafe)
    Application.put_env(:zaimu_tomo, :typesafe, Keyword.delete(config, :model))

    Req.Test.expect(@req_stub, fn conn ->
      assert conn.request_path == "/v1/systemone"
      assert (conn |> Req.Test.raw_body() |> Jason.decode!())["model"] == "jev-1.16.0"

      json_response(conn, Map.put(answers_response(), "model", "jev-1.16.0"))
    end)

    assert {:ok, %{"status" => "verified", "model" => "jev-1.16.0"}} =
             TypeSafeClient.verify_extraction("OCR markdown", extracted_data(), "CHF")
  end

  test "sends catalog IDs as string specs and other versioned IDs inline" do
    assert TypeSafeClient.model_spec(model: "jev-latest") == "typesafe:jev-latest"
    assert TypeSafeClient.model_spec(model: "typesafe:jev-1.13.0") == "typesafe:jev-1.13.0"

    assert %{provider: :typesafe, id: "jev-1.16.0", execution: %{evaluate: evaluate}} =
             TypeSafeClient.model_spec(model: "typesafe:jev-1.16.0")

    assert evaluate.provider_model_id == "jev-1.16.0"

    assert TypeSafeClient.callable_model?("jev-1.16.0")
    assert TypeSafeClient.callable_model?("jev-1.14.0")
    assert TypeSafeClient.callable_model?("typesafe:jev-preview")
    refute TypeSafeClient.callable_model?("jev-1.16")
    refute TypeSafeClient.callable_model?("jev-nonexistent")
  end

  test "formats zero and negative credit-note cents cleanly as decimal strings and honors config overrides" do
    test_pid = self()

    put_evaluator(fn model, state, questions, _options ->
      send(test_pid, {:evaluated, model, state["extracted"]["amount_to_pay"]})

      answers =
        Map.new(questions, fn {id, _question} ->
          {id, %{"type" => "boolean", "probability" => 0.95}}
        end)

      {:ok,
       %ReqLLM.Response{
         id: "eval-test",
         model: "jev-1.14.0",
         context: ReqLLM.Context.new(),
         object: answers,
         usage: %{}
       }}
    end)

    for {cents, expected} <- [{0, "0.00"}, {4, "0.04"}, {-4, "-0.04"}, {-23_813, "-238.13"}] do
      data = %{extracted_data() | amount_to_pay_cents: cents}

      assert {:ok, %{"model" => "jev-1.14.0", "max_error_probability" => 0.05}} =
               TypeSafeClient.verify_extraction("OCR markdown", data, "CHF", model: "jev-1.13.0")

      assert_received {:evaluated, "typesafe:jev-1.13.0", ^expected}
    end
  end

  test "flags fields whose error probability meets the review threshold" do
    Req.Test.expect(@req_stub, fn conn ->
      json_response(
        conn,
        answers_response(%{"amount_supported" => 0.09, "issuer_supported" => 0.25})
      )
    end)

    assert {:ok, shadow} =
             TypeSafeClient.verify_extraction("OCR markdown", extracted_data(), "CHF")

    assert shadow["status"] == "needs_review"
    assert shadow["field_issues"] == "amount_to_pay_cents,issuer"
    assert shadow["max_error_probability"] == 0.91
  end

  test "omits the speculative invoice-number judgment when no number was extracted" do
    Req.Test.expect(@req_stub, fn conn ->
      request = conn |> Req.Test.raw_body() |> Jason.decode!()
      refute Map.has_key?(request["questions"], "invoice_number_supported")

      response =
        answers_response()
        |> update_in(["answers"], &Map.delete(&1, "invoice_number_supported"))

      json_response(conn, response)
    end)

    extracted = %{extracted_data() | invoice_number: nil}

    assert {:ok, %{"status" => "verified"}} =
             TypeSafeClient.verify_extraction("OCR markdown", extracted, "CHF")
  end

  test "omits the reason judgment when the extractor found no reason for payment" do
    Req.Test.expect(@req_stub, fn conn ->
      request = conn |> Req.Test.raw_body() |> Jason.decode!()
      refute Map.has_key?(request["questions"], "reason_for_payment_supported")
      assert Map.has_key?(request["questions"], "invoice_number_supported")

      response =
        answers_response()
        |> update_in(["answers"], &Map.delete(&1, "reason_for_payment_supported"))

      json_response(conn, response)
    end)

    extracted = %{extracted_data() | reason_for_payment: nil}

    assert {:ok, %{"status" => "verified"}} =
             TypeSafeClient.verify_extraction("OCR markdown", extracted, "CHF")
  end

  test "rejects review thresholds outside the probability range" do
    config = Application.fetch_env!(:zaimu_tomo, :typesafe)
    Application.put_env(:zaimu_tomo, :typesafe, Keyword.put(config, :review_threshold, 1.1))

    assert {:error, :invalid_configuration} =
             TypeSafeClient.verify_extraction("OCR markdown", extracted_data(), "CHF")
  end

  test "does not flag an omitted optional field at the zero threshold" do
    config = Application.fetch_env!(:zaimu_tomo, :typesafe)
    Application.put_env(:zaimu_tomo, :typesafe, Keyword.put(config, :review_threshold, 0.0))

    Req.Test.expect(@req_stub, fn conn ->
      response =
        answers_response(%{
          "amount_supported" => 1.0,
          "invoice_date_supported" => 1.0,
          "currency_supported" => 1.0,
          "reason_for_payment_supported" => 1.0,
          "issuer_supported" => 1.0
        })
        |> update_in(["answers"], &Map.delete(&1, "invoice_number_supported"))

      json_response(conn, response)
    end)

    extracted = %{extracted_data() | invoice_number: nil}

    assert {:ok, shadow} =
             TypeSafeClient.verify_extraction("OCR markdown", extracted, "CHF")

    assert shadow["field_issues"] ==
             "amount_to_pay_cents,invoice_date,currency,reason_for_payment,issuer"
  end

  test "returns a sanitized error for malformed API answers" do
    Req.Test.expect(@req_stub, fn conn ->
      json_response(conn, %{"model" => "jev-latest", "answers" => %{}})
    end)

    assert {:error, :invalid_response} =
             TypeSafeClient.verify_extraction("OCR markdown", extracted_data(), "CHF")
  end

  test "classifies HTTP failures without retaining provider payloads" do
    put_evaluator(fn _model, _state, _questions, _options ->
      {:error,
       struct(ReqLLM.Error.API.Request,
         cause: struct(ReqLLM.Error.API.Response, status: 429),
         status: 429,
         reason: "response included sensitive details",
         response_body: %{"secret" => "provider payload"}
       )}
    end)

    assert {:error, {:http, 429}} =
             TypeSafeClient.verify_extraction("OCR markdown", extracted_data(), "CHF")

    put_evaluator(fn _model, _state, _questions, _options ->
      {:error,
       struct(ReqLLM.Error.API.Request,
         cause: struct(ReqLLM.Error.API.Response, status: 401),
         reason: "response included sensitive details",
         response_body: %{"secret" => "provider payload"}
       )}
    end)

    assert {:error, {:http, 401}} =
             TypeSafeClient.verify_extraction("OCR markdown", extracted_data(), "CHF")
  end

  test "classifies request timeouts separately from other transport failures" do
    put_evaluator(fn _model, _state, _questions, _options ->
      {:error, struct(ReqLLM.Error.API.Timeout, kind: :total, timeout: 250)}
    end)

    assert {:error, :timeout} =
             TypeSafeClient.verify_extraction("OCR markdown", extracted_data(), "CHF")

    put_evaluator(fn _model, _state, _questions, _options ->
      {:error,
       struct(ReqLLM.Error.API.Request,
         cause: %Req.TransportError{reason: :timeout},
         reason: "request timed out"
       )}
    end)

    assert {:error, :timeout} =
             TypeSafeClient.verify_extraction("OCR markdown", extracted_data(), "CHF")

    put_evaluator(fn _model, _state, _questions, _options ->
      {:error,
       struct(ReqLLM.Error.API.Request,
         cause: %Req.TransportError{reason: :econnrefused},
         reason: "connection refused"
       )}
    end)

    assert {:error, :transport} =
             TypeSafeClient.verify_extraction("OCR markdown", extracted_data(), "CHF")
  end

  test "classifies malformed evaluator returns as invalid responses" do
    put_evaluator(fn _model, _state, _questions, _options -> :malformed end)

    assert {:error, :invalid_response} =
             TypeSafeClient.verify_extraction("OCR markdown", extracted_data(), "CHF")
  end

  test "rejects invalid map payloads before calling TypeSafe" do
    test_pid = self()

    put_evaluator(fn _model, _state, _questions, _options ->
      send(test_pid, :typesafe_called)
      :malformed
    end)

    for payload <- [
          %{},
          %{
            amount_to_pay_cents: "not-an-integer",
            invoice_date: "2026-01-01",
            currency: "CHF",
            reason_for_payment: "Consulting services",
            issuer: "Example Ltd"
          },
          %{
            amount_to_pay_cents: 1200,
            invoice_date: nil,
            currency: "CHF",
            reason_for_payment: "Consulting services",
            issuer: "Example Ltd"
          }
        ] do
      assert {:error, :invalid_extraction_payload} =
               TypeSafeClient.verify_extraction("OCR markdown", payload, "CHF")
    end

    refute_received :typesafe_called
  end

  test "casts and normalizes valid map payloads before evaluation" do
    test_pid = self()

    put_evaluator(fn _model, state, questions, _options ->
      send(test_pid, {:evaluated_state, state})

      answers =
        Map.new(questions, fn {id, _question} ->
          {id, %{"type" => "boolean", "probability" => 0.9}}
        end)

      {:ok,
       %ReqLLM.Response{
         id: "eval-test",
         model: "jev-latest",
         context: ReqLLM.Context.new(),
         object: answers,
         usage: %{}
       }}
    end)

    payload = %{
      "amount_to_pay_cents" => "1200",
      "invoice_date" => "2026-01-01",
      "invoice_number" => "INV-42",
      "currency" => "chf",
      "reason_for_payment" => "Consulting services",
      "issuer" => "Example Ltd",
      "ignored" => "not forwarded"
    }

    assert {:ok, %{"status" => "verified"}} =
             TypeSafeClient.verify_extraction("OCR markdown", payload, "CHF")

    assert_received {:evaluated_state, %{"extracted" => extracted}}
    assert extracted["amount_to_pay_cents"] == 1200
    assert extracted["amount_to_pay"] == "12.00"
    assert extracted["currency"] == "CHF"
    refute Map.has_key?(extracted, "ignored")
  end

  test "does not call the API when shadow verification is disabled" do
    Application.put_env(:zaimu_tomo, :typesafe, enabled: false)

    assert :disabled =
             TypeSafeClient.verify_extraction("OCR markdown", extracted_data(), "CHF")
  end

  defp put_evaluator(evaluator) do
    config = Application.fetch_env!(:zaimu_tomo, :typesafe)
    Application.put_env(:zaimu_tomo, :typesafe, Keyword.put(config, :evaluator, evaluator))
  end

  defp extracted_data do
    %ExtractedData{
      amount_to_pay_cents: 1200,
      invoice_date: "2026-01-01",
      invoice_number: "INV-42",
      currency: "CHF",
      reason_for_payment: "Consulting services",
      issuer: "Example Ltd"
    }
  end

  defp answers_response(overrides \\ %{}) do
    probabilities =
      %{
        "amount_supported" => 0.9,
        "invoice_date_supported" => 0.9,
        "invoice_number_supported" => 0.9,
        "currency_supported" => 0.9,
        "reason_for_payment_supported" => 0.9,
        "issuer_supported" => 0.9
      }
      |> Map.merge(overrides)

    %{
      "model" => "jev-latest",
      "answers" =>
        Map.new(probabilities, fn {id, probability} ->
          {id, %{"type" => "noul", "noul" => probability}}
        end),
      "usage" => %{"input_tokens" => 120, "output_tokens" => 6}
    }
  end

  defp json_response(conn, body) do
    conn
    |> Plug.Conn.put_resp_content_type("application/json")
    |> Plug.Conn.send_resp(200, Jason.encode!(body))
  end
end
