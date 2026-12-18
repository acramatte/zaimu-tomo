defmodule ZaimuTomo.ClefClientTest do
  use ExUnit.Case, async: false

  alias ZaimuTomo.ClefClient
  alias ZaimuTomo.TypeSafeClient

  @req_stub __MODULE__

  @extracted %{
    "amount_to_pay_cents" => 1_000,
    "invoice_date" => "2026-09-02",
    "invoice_number" => "INV-42",
    "currency" => "CHF",
    "reason_for_payment" => "Hosting",
    "issuer" => "Northwind AG"
  }

  setup {Req.Test, :verify_on_exit!}

  setup do
    original = Application.get_env(:zaimu_tomo, :cloudflare)

    Application.put_env(:zaimu_tomo, :cloudflare,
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
        Application.put_env(:zaimu_tomo, :cloudflare, original)
      else
        Application.delete_env(:zaimu_tomo, :cloudflare)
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
    assert shadow["review_threshold"] == 0.55
    assert shadow["model"] == "clef-2"
    assert shadow["prompt_version"] == TypeSafeClient.prompt_version()
    assert shadow["usage"] == %{"input_tokens" => 412, "output_tokens" => 0}
  end

  test "omits optional empty fields and normalizes full @cf/cloudflare/ model IDs" do
    Req.Test.expect(@req_stub, fn conn ->
      assert conn.request_path == "/client/v4/accounts/acct-clef/ai/run/@cf/cloudflare/clef-flash"

      request = conn |> Req.Test.raw_body() |> Jason.decode!()
      assert request["model"] == "clef-flash"
      refute Map.has_key?(request, "images")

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
               model: "@cf/cloudflare/clef-flash"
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
    assert {:error, :invalid_total_timeout} = ClefClient.validate_config(total_timeout: 0)
  end

  test "enabled?/0, configured_model/0, and total_timeout/0 reflect :cloudflare application config" do
    assert ClefClient.enabled?()
    assert ClefClient.configured_model() == "clef-2"
    assert ClefClient.total_timeout() == 10_000

    Application.put_env(:zaimu_tomo, :cloudflare,
      enabled: false,
      model: "@cf/cloudflare/clef-flash",
      total_timeout: 4_500
    )

    refute ClefClient.enabled?()
    assert ClefClient.configured_model() == "clef-flash"
    assert ClefClient.total_timeout() == 4_500

    Application.put_env(:zaimu_tomo, :cloudflare, account_id: "", api_token: "tok")
    refute ClefClient.enabled?()
  end

  test "does not sleep past total_timeout when Cloudflare returns a long Retry-After" do
    expect_retry_after(429, "20")
    started_ms = System.monotonic_time(:millisecond)

    assert {:error, {:http, 429}} =
             ClefClient.verify_extraction("Total CHF 10.00", @extracted, "CHF",
               max_retries: 1,
               receive_timeout: 5_000,
               total_timeout: 1_000
             )

    assert System.monotonic_time(:millisecond) - started_ms < 500
  end

  test "retries transient 503 within total_timeout budget and succeeds" do
    Req.Test.expect(@req_stub, 1, fn conn ->
      json_response(conn, 503, %{"success" => false})
    end)

    expect_all_supported()

    assert {:ok, shadow} =
             ClefClient.verify_extraction("Total CHF 10.00", @extracted, "CHF",
               max_retries: 1,
               retry_delay_ms: 10,
               total_timeout: 2_000
             )

    assert shadow["status"] == "verified"
    assert shadow["attempts"] == 2
  end

  test "verify_extraction_with_meta/4 reports exhausted HTTP attempt counts on failure while verify_extraction/4 keeps 2-tuple errors" do
    Req.Test.expect(@req_stub, 2, fn conn ->
      json_response(conn, 503, %{"success" => false})
    end)

    assert {:error, {:http, 503}, %{attempts: 2}} =
             ClefClient.verify_extraction_with_meta("Total CHF 10.00", @extracted, "CHF",
               max_retries: 1,
               retry_delay_ms: 10,
               total_timeout: 2_000
             )

    Req.Test.expect(@req_stub, 2, fn conn ->
      json_response(conn, 503, %{"success" => false})
    end)

    assert {:error, {:http, 503}} =
             ClefClient.verify_extraction("Total CHF 10.00", @extracted, "CHF",
               max_retries: 1,
               retry_delay_ms: 10,
               total_timeout: 2_000
             )
  end

  test "total_timeout bounds the whole call when a 200 body trickles in slowly" do
    # Headers arrive at once and each chunk well inside receive_timeout, so only
    # a wall-clock bound stops the call; the full body would take ~2.4 s.
    base_url =
      ZaimuTomo.TrickleBodyPlug.start!(
        &start_supervised!/1,
        clef_envelope("clef-2", all_supported()),
        chunks: 8,
        interval_ms: 300
      )

    started_ms = System.monotonic_time(:millisecond)

    assert {:error, :timeout} =
             ClefClient.verify_extraction("Total CHF 10.00", @extracted, "CHF",
               base_url: base_url,
               receive_timeout: 5_000,
               total_timeout: 500,
               req_options: []
             )

    elapsed_ms = System.monotonic_time(:millisecond) - started_ms
    assert elapsed_ms < 1_000, "expected the call to stop near 500 ms, took #{elapsed_ms} ms"
  end

  test "a Retry-After HTTP-date gives up past the budget and retries promptly once passed" do
    # An hour ahead behaves like "3600": over budget, so one request, no retry.
    expect_retry_after(429, http_date_in(3_600))
    started_ms = System.monotonic_time(:millisecond)

    assert {:error, {:http, 429}} =
             ClefClient.verify_extraction("Total CHF 10.00", @extracted, "CHF",
               max_retries: 1,
               retry_delay_ms: 10,
               total_timeout: 1_000
             )

    assert System.monotonic_time(:millisecond) - started_ms < 500

    # A past date retries now; the 2 s base backoff would fail the time check.
    expect_retry_after(503, http_date_in(-60))
    expect_all_supported()
    started_ms = System.monotonic_time(:millisecond)

    assert {:ok, %{"status" => "verified"}} =
             ClefClient.verify_extraction("Total CHF 10.00", @extracted, "CHF",
               max_retries: 1,
               retry_delay_ms: 2_000,
               total_timeout: 3_000
             )

    assert System.monotonic_time(:millisecond) - started_ms < 500
  end

  defp http_date_in(seconds) do
    Req.Utils.format_http_date(DateTime.add(DateTime.utc_now(), seconds))
  end

  defp expect_retry_after(status, retry_after) do
    Req.Test.expect(@req_stub, 1, fn conn ->
      conn
      |> Plug.Conn.put_resp_header("retry-after", retry_after)
      |> json_response(status, %{"success" => false, "errors" => [%{"code" => status}]})
    end)
  end

  defp expect_all_supported do
    Req.Test.expect(@req_stub, 1, fn conn ->
      json_response(conn, 200, clef_envelope("clef-2", all_supported()))
    end)
  end

  defp all_supported do
    %{
      "amount_supported" => 0.99,
      "invoice_date_supported" => 0.98,
      "currency_supported" => 0.99,
      "reason_for_payment_supported" => 0.97,
      "issuer_supported" => 0.99,
      "invoice_number_supported" => 0.98
    }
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
