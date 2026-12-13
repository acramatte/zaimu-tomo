defmodule ZaimuTomo.ClefClientTest do
  use ExUnit.Case, async: false

  alias ZaimuTomo.ClefClient
  alias ZaimuTomo.TypeSafeClient

  @req_stub __MODULE__

  setup {Req.Test, :verify_on_exit!}

  setup do
    original = Application.get_env(:zaimu_tomo, :clef)

    Application.put_env(:zaimu_tomo, :clef,
      base_url: "https://api.cloudflare.test/client/v4",
      account_id: "acct-clef",
      api_token: "cf-clef-token",
      model: "clef-2",
      receive_timeout: 30_000,
      max_retries: 0,
      req_options: [plug: {Req.Test, @req_stub}]
    )

    on_exit(fn ->
      if original do
        Application.put_env(:zaimu_tomo, :clef, original)
      else
        Application.delete_env(:zaimu_tomo, :clef)
      end
    end)

    :ok
  end

  test "evaluates TypeSafe v2 Nouls on Workers AI Clef 2 and returns shadow error probabilities" do
    Req.Test.expect(@req_stub, fn conn ->
      assert conn.method == "POST"
      assert conn.request_path == "/client/v4/accounts/acct-clef/ai/run/@cf/cloudflare/clef-2"
      assert Plug.Conn.get_req_header(conn, "authorization") == ["Bearer cf-clef-token"]

      request = conn |> Req.Test.raw_body() |> Jason.decode!()
      assert request["model"] == "clef-2"
      assert request["state"]["ocr_markdown"] == "Invoice INV-42 Total CHF 19.99"
      assert request["state"]["currency_hint"] == "CHF"
      assert request["state"]["extracted"]["amount_to_pay"] == "19.99"

      assert Map.keys(request["questions"]) |> Enum.sort() ==
               ~w(amount_supported currency_supported invoice_date_supported invoice_number_supported issuer_supported reason_for_payment_supported)

      assert request["questions"]["amount_supported"]["type"] == "noul"
      assert is_binary(request["questions"]["amount_supported"]["criteria"]["true"])
      assert is_binary(request["questions"]["amount_supported"]["criteria"]["false"])

      json_response(
        conn,
        200,
        clef_envelope("clef-2", %{
          "amount_supported" => 0.12,
          "invoice_date_supported" => 0.98,
          "currency_supported" => 0.99,
          "reason_for_payment_supported" => 0.95,
          "issuer_supported" => 0.97,
          "invoice_number_supported" => 0.96
        })
      )
    end)

    extracted = %{
      "amount_to_pay_cents" => 1999,
      "invoice_date" => "2026-09-02",
      "invoice_number" => "INV-42",
      "currency" => "CHF",
      "reason_for_payment" => "Cloud hosting",
      "issuer" => "Northwind AG"
    }

    assert {:ok, shadow} =
             ClefClient.verify_extraction("Invoice INV-42 Total CHF 19.99", extracted, "CHF")

    assert shadow["status"] == "needs_review"
    assert shadow["field_issues"] == "amount_to_pay_cents"
    assert shadow["field_probabilities"]["amount_to_pay_cents"] == 0.88
    assert shadow["field_probabilities"]["currency"] == 0.01
    assert shadow["max_error_probability"] == 0.88
    assert shadow["review_threshold"] == 0.5
    assert shadow["model"] == "clef-2"
    assert shadow["prompt_version"] == TypeSafeClient.prompt_version()
    assert shadow["usage"] == %{"input_tokens" => 412, "output_tokens" => 0}
  end

  test "omits optional empty fields, normalizes full @cf/cloudflare/ model IDs, and forwards images" do
    Req.Test.expect(@req_stub, fn conn ->
      assert conn.request_path == "/client/v4/accounts/acct-clef/ai/run/@cf/cloudflare/clef-flash"

      request = conn |> Req.Test.raw_body() |> Jason.decode!()
      assert request["model"] == "clef-flash"
      assert request["images"] == ["data:image/png;base64,abc"]

      refute Map.has_key?(request["questions"], "invoice_number_supported")
      refute Map.has_key?(request["questions"], "reason_for_payment_supported")

      json_response(
        conn,
        200,
        clef_envelope("clef-flash", %{
          "amount_supported" => 0.99,
          "invoice_date_supported" => 0.98,
          "currency_supported" => 0.99,
          "issuer_supported" => 0.97
        })
      )
    end)

    extracted = %{
      "amount_to_pay_cents" => 500,
      "invoice_date" => "2026-09-02",
      "invoice_number" => nil,
      "currency" => "CHF",
      "reason_for_payment" => "",
      "issuer" => "Migros"
    }

    assert {:ok, shadow} =
             ClefClient.verify_extraction(
               "Migros CHF 5.00",
               extracted,
               "CHF",
               model: "@cf/cloudflare/clef-flash",
               images: ["data:image/png;base64,abc"]
             )

    assert shadow["status"] == "verified"
    refute Map.has_key?(shadow, "field_issues")
    assert shadow["model"] == "clef-flash"
  end

  test "returns sanitized errors for HTTP failures, Cloudflare envelope errors, and transport errors" do
    extracted = %{
      "amount_to_pay_cents" => 500,
      "invoice_date" => "2026-09-02",
      "currency" => "CHF",
      "issuer" => "Migros"
    }

    Req.Test.expect(@req_stub, fn conn ->
      json_response(conn, 503, %{"error" => "sensitive upstream detail"})
    end)

    assert {:error, {:http, 503}} = ClefClient.verify_extraction("OCR", extracted, "CHF")

    Req.Test.expect(@req_stub, fn conn ->
      json_response(conn, 200, %{
        "success" => false,
        "errors" => [%{"code" => 5006, "message" => "model mismatch"}]
      })
    end)

    assert {:error, {:cloudflare_error, [5006]}} =
             ClefClient.verify_extraction("OCR", extracted, "CHF")

    Req.Test.expect(@req_stub, fn conn -> Req.Test.transport_error(conn, :timeout) end)
    assert {:error, :timeout} = ClefClient.verify_extraction("OCR", extracted, "CHF")

    Req.Test.expect(@req_stub, fn conn -> Req.Test.transport_error(conn, :econnrefused) end)
    assert {:error, :transport} = ClefClient.verify_extraction("OCR", extracted, "CHF")
  end

  test "validates configuration and model normalization" do
    assert {:ok, {"@cf/cloudflare/clef-2", "clef-2"}} = ClefClient.normalize_model(nil)
    assert {:ok, {"@cf/cloudflare/clef-2", "clef-2"}} = ClefClient.normalize_model("clef-2")

    assert {:ok, {"@cf/cloudflare/clef-2", "clef-2"}} =
             ClefClient.normalize_model("@cf/cloudflare/clef-2")

    assert {:error, :invalid_model} = ClefClient.normalize_model("bad/model/name")
    assert {:error, :missing_account_id} = ClefClient.validate_config(account_id: "")
    assert {:error, :missing_api_token} = ClefClient.validate_config(api_token: nil)
  end

  defp clef_envelope(model, support_probs) do
    answers =
      Map.new(support_probs, fn {id, p} ->
        {id, %{"type" => "noul", "noul" => p}}
      end)

    %{
      "success" => true,
      "result" => %{
        "model" => model,
        "answers" => answers,
        "usage" => %{"input_tokens" => 412, "output_tokens" => 0}
      },
      "errors" => [],
      "messages" => []
    }
  end

  defp json_response(conn, status, body) do
    conn
    |> Plug.Conn.put_resp_content_type("application/json")
    |> Plug.Conn.send_resp(status, Jason.encode!(body))
  end
end
