defmodule ZaimuTomo.ClairicClientTest do
  use ExUnit.Case, async: false

  alias ZaimuTomo.ClairicClient
  alias ZaimuTomo.DocumentProcessing.ExtractedData

  @req_stub __MODULE__

  setup {Req.Test, :verify_on_exit!}

  setup do
    original_config = Application.get_env(:zaimu_tomo, :clairic)

    Application.put_env(:zaimu_tomo, :clairic,
      endpoint_style: :cloudflare,
      base_url: "https://api.cloudflare.test/client/v4",
      account_id: "acct-123",
      api_token: "cf-test-token",
      model: "@cf/cloudflare/clairic",
      receive_timeout: 30_000,
      max_retries: 0,
      req_options: [plug: {Req.Test, @req_stub}]
    )

    on_exit(fn ->
      if original_config do
        Application.put_env(:zaimu_tomo, :clairic, original_config)
      else
        Application.delete_env(:zaimu_tomo, :clairic)
      end
    end)

    :ok
  end

  test "extracts invoice fields through Cloudflare Workers AI envelope and converts amounts to cents" do
    Req.Test.expect(@req_stub, fn conn ->
      assert conn.method == "POST"
      assert conn.request_path == "/client/v4/accounts/acct-123/ai/run/@cf/cloudflare/clairic"
      assert Plug.Conn.get_req_header(conn, "authorization") == ["Bearer cf-test-token"]

      request = conn |> Req.Test.raw_body() |> Jason.decode!()
      assert request["state"] == "Invoice from Northwind Supply. Total CHF 19.99."
      refute Map.has_key?(request, "model")

      assert Map.keys(request["fields"]) |> Enum.sort() ==
               ~w(amount_to_pay currency invoice_date invoice_number issuer reason_for_payment)

      assert request["fields"]["amount_to_pay"]["type"] == "number"
      assert request["fields"]["amount_to_pay"]["decimals"] == 2
      assert request["fields"]["invoice_date"]["type"] == "date"
      assert request["fields"]["invoice_date"]["source_only"] == false
      assert request["fields"]["invoice_date"]["instructions"] =~ "DD.MM.YYYY"
      assert request["fields"]["invoice_number"]["instructions"] =~ "ticket"
      assert request["fields"]["currency"]["type"] == "enum"
      assert request["fields"]["currency"]["nullable"] == true
      assert "CHF" in request["fields"]["currency"]["enum"]
      assert "USD" in request["fields"]["currency"]["enum"]
      refute Map.has_key?(request["fields"]["currency"], "knowledge")
      refute request["fields"]["currency"]["instructions"] =~ "If several currencies appear"

      json_response(
        conn,
        200,
        cloudflare_envelope(
          systemone_body(%{
            "amount_to_pay" => 19.99,
            "invoice_date" => "2026-09-02",
            "invoice_number" => "INV-42",
            "currency" => "chf",
            "reason_for_payment" => "Office supplies",
            "issuer" => "Northwind Supply"
          })
        )
      )
    end)

    assert {:ok, result} =
             ClairicClient.extract_invoice(
               "Invoice from Northwind Supply. Total CHF 19.99.",
               "CHF"
             )

    assert result.extracted_data == %ExtractedData{
             amount_to_pay_cents: 1999,
             invoice_date: "2026-09-02",
             invoice_number: "INV-42",
             currency: "CHF",
             reason_for_payment: "Office supplies",
             issuer: "Northwind Supply"
           }

    assert result.model == "clairic"
    assert result.schema_version == ClairicClient.schema_version()
    assert result.truncated == false
    assert result.fields["amount_to_pay_cents"]["confidence"] == 0.96
    assert result.fields["amount_to_pay_cents"]["p_null"] == 0.002
    assert result.usage == %{"input_tokens" => 320, "output_tokens" => 0, "passes" => 1}
    assert is_integer(result.latency_ms) and result.latency_ms >= 0
  end

  test "supports direct endpoint mode and omits model when unset even if app config had cloudflare defaults" do
    Req.Test.expect(@req_stub, fn conn ->
      assert conn.method == "POST"
      assert conn.host == "clairic.endpoints.huggingface.test"
      assert conn.request_path == "/predict"
      assert Plug.Conn.get_req_header(conn, "authorization") == ["Bearer hf-test-token"]

      request = conn |> Req.Test.raw_body() |> Jason.decode!()
      refute Map.has_key?(request, "model")
      assert request["reference_date"] == "2026-09-05"
      assert request["images"] == ["data:image/png;base64,abc"]

      json_response(
        conn,
        200,
        systemone_body(
          %{
            "amount_to_pay" => -12.34,
            "invoice_date" => "2026-09-02",
            "invoice_number" => nil,
            "currency" => "EUR",
            "reason_for_payment" => "",
            "issuer" => "Credit Note GmbH"
          },
          model: "clairic-flash",
          truncated: true
        )
      )
    end)

    assert {:ok, result} =
             ClairicClient.extract_invoice("Credit note EUR -12.34", "CHF",
               endpoint_style: :direct,
               base_url: "https://clairic.endpoints.huggingface.test/predict",
               api_token: "hf-test-token",
               reference_date: "2026-09-05",
               images: ["data:image/png;base64,abc"]
             )

    assert result.extracted_data == %ExtractedData{
             amount_to_pay_cents: -1234,
             invoice_date: "2026-09-02",
             invoice_number: nil,
             currency: "EUR",
             reason_for_payment: nil,
             issuer: "Credit Note GmbH"
           }

    assert result.model == "clairic-flash"
    assert result.truncated == true
  end

  test "direct mode forwards model only when explicitly provided" do
    Req.Test.expect(@req_stub, fn conn ->
      request = conn |> Req.Test.raw_body() |> Jason.decode!()
      assert request["model"] == "clairic-flash"

      json_response(
        conn,
        200,
        systemone_body(%{
          "amount_to_pay" => 0,
          "invoice_date" => "2026-09-02",
          "invoice_number" => "ZERO-1",
          "currency" => "USD",
          "reason_for_payment" => "Free tier",
          "issuer" => "Cloud Corp"
        })
      )
    end)

    assert {:ok, %{extracted_data: %ExtractedData{amount_to_pay_cents: 0}}} =
             ClairicClient.extract_invoice("Total $0.00", "CHF",
               endpoint_style: :direct,
               base_url: "https://clairic.endpoints.huggingface.test/predict",
               model: "clairic-flash"
             )
  end

  test "sanitizes spans to numeric offset pairs only" do
    Req.Test.expect(@req_stub, fn conn ->
      body =
        systemone_body(%{
          "amount_to_pay" => 10.0,
          "invoice_date" => "2026-09-02",
          "invoice_number" => "INV-1",
          "currency" => "CHF",
          "reason_for_payment" => "Service",
          "issuer" => "Acme"
        })
        |> put_in(["answers", "issuer", "spans"], [[0, 4], %{"text" => "secret OCR excerpt"}])
        |> put_in(["answers", "currency", "spans"], [%{"text" => "CHF"}])

      json_response(conn, 200, cloudflare_envelope(body))
    end)

    assert {:ok, result} = ClairicClient.extract_invoice("Acme CHF 10.00", "CHF")
    assert result.fields["issuer"]["spans"] == [[0, 4]]
    refute Map.has_key?(result.fields["currency"], "spans")
  end

  test "returns sanitized errors for HTTP failures, Cloudflare envelope errors (including non-map entries), and transport errors" do
    Req.Test.expect(@req_stub, fn conn ->
      json_response(conn, 503, %{"error" => "sensitive upstream detail"})
    end)

    assert {:error, {:http, 503}} = ClairicClient.extract_invoice("OCR text", "CHF")

    Req.Test.expect(@req_stub, fn conn ->
      json_response(conn, 200, %{
        "success" => false,
        "errors" => ["non-map error", %{"code" => 3040, "message" => "internal error text"}]
      })
    end)

    assert {:error, {:cloudflare_error, [3040]}} =
             ClairicClient.extract_invoice("OCR text", "CHF")

    Req.Test.expect(@req_stub, fn conn ->
      Req.Test.transport_error(conn, :timeout)
    end)

    assert {:error, :timeout} = ClairicClient.extract_invoice("OCR text", "CHF")

    Req.Test.expect(@req_stub, fn conn ->
      Req.Test.transport_error(conn, :econnrefused)
    end)

    assert {:error, :transport} = ClairicClient.extract_invoice("OCR text", "CHF")
  end

  test "returns validation errors when required fields are missing or invalid" do
    Req.Test.expect(@req_stub, fn conn ->
      json_response(
        conn,
        200,
        cloudflare_envelope(
          systemone_body(%{
            "amount_to_pay" => 10.0,
            "invoice_date" => "2026-09-02",
            "invoice_number" => nil,
            "currency" => "INVALID",
            "reason_for_payment" => nil,
            "issuer" => nil
          })
        )
      )
    end)

    assert {:error, {:validation_failed, errors}} =
             ClairicClient.extract_invoice("OCR text", "CHF")

    assert Map.has_key?(errors, :currency)
    assert Map.has_key?(errors, :issuer)
  end

  test "returns invalid_response when expected answer keys are missing" do
    Req.Test.expect(@req_stub, fn conn ->
      json_response(conn, 200, cloudflare_envelope(%{"model" => "clairic", "answers" => %{}}))
    end)

    assert {:error, :invalid_response} = ClairicClient.extract_invoice("OCR text", "CHF")
  end

  test "overriding endpoint_style to direct without base_url fails instead of reusing Cloudflare URL or model" do
    # App config is :cloudflare with base_url and model populated.
    assert {:error, :missing_base_url} =
             ClairicClient.validate_config(endpoint_style: "direct")

    assert {:ok, cfg} =
             ClairicClient.validate_config(
               endpoint_style: "direct",
               base_url: "https://hf.example/predict"
             )

    assert cfg.endpoint_style == :direct
    assert cfg.url == "https://hf.example/predict"
    assert cfg.model == nil
    assert cfg.account_id == nil
  end

  test "validates configuration requirements for cloudflare and direct styles" do
    assert {:error, :missing_api_token} = ClairicClient.validate_config(api_token: "")
    assert {:error, :missing_account_id} = ClairicClient.validate_config(account_id: nil)

    assert {:error, :invalid_endpoint_style} =
             ClairicClient.validate_config(endpoint_style: "unknown")

    assert {:error, :invalid_receive_timeout} =
             ClairicClient.validate_config(receive_timeout: "bad")

    assert {:error, :invalid_max_retries} =
             ClairicClient.validate_config(max_retries: "-1")

    assert {:ok, %{model: "@cf/cloudflare/clairic", url: url}} =
             ClairicClient.validate_config(model: nil)

    assert url ==
             "https://api.cloudflare.test/client/v4/accounts/acct-123/ai/run/@cf/cloudflare/clairic"
  end

  test "normalizes raw nil/empty runtime env values with single-source defaults" do
    Application.put_env(:zaimu_tomo, :clairic,
      endpoint_style: nil,
      base_url: nil,
      account_id: "acct-raw",
      api_token: "token-raw",
      model: nil,
      receive_timeout: nil,
      max_retries: nil
    )

    assert {:ok, cfg} = ClairicClient.validate_config()
    assert cfg.endpoint_style == :cloudflare
    assert cfg.model == "@cf/cloudflare/clairic"

    assert cfg.url ==
             "https://api.cloudflare.com/client/v4/accounts/acct-raw/ai/run/@cf/cloudflare/clairic"

    assert cfg.receive_timeout == 120_000
    assert cfg.max_retries == 0

    Application.put_env(:zaimu_tomo, :clairic,
      endpoint_style: "direct",
      base_url: "https://hf.example/predict",
      account_id: nil,
      api_token: "hf-token",
      model: nil,
      receive_timeout: "45000",
      max_retries: "2"
    )

    assert {:ok, direct_cfg} = ClairicClient.validate_config()
    assert direct_cfg.endpoint_style == :direct
    assert direct_cfg.model == nil
    assert direct_cfg.url == "https://hf.example/predict"
    assert direct_cfg.receive_timeout == 45_000
    assert direct_cfg.max_retries == 2
  end

  test "harness falls back to currency_hint when currency is null and breaks dual-currency ties while ignoring share-capital footers" do
    # 1. Missing currency -> hint_fallback
    Req.Test.expect(@req_stub, fn conn ->
      body =
        systemone_body(%{
          "amount_to_pay" => 45.5,
          "invoice_date" => "2026-09-02",
          "invoice_number" => "INV-1",
          "currency" => nil,
          "reason_for_payment" => "Lunch",
          "issuer" => "Bistro"
        })

      json_response(conn, 200, cloudflare_envelope(body))
    end)

    assert {:ok, fallback} = ClairicClient.extract_invoice("Total 45.50", "CHF")
    assert fallback.extracted_data.currency == "CHF"
    assert fallback.fields["currency"]["resolution"] == "hint_fallback"
    assert "currency:hint_fallback" in fallback.harness_interventions

    # 2. Dual-currency total line (EUR + CHF) -> hint_tiebreak
    Req.Test.expect(@req_stub, fn conn ->
      body =
        systemone_body(%{
          "amount_to_pay" => 95.0,
          "invoice_date" => "2026-09-02",
          "invoice_number" => "INV-2",
          "currency" => "EUR",
          "reason_for_payment" => "Cloud",
          "issuer" => "EuroVendor AG"
        })

      json_response(conn, 200, cloudflare_envelope(body))
    end)

    dual_md = "Total EUR 100.00\nTotal CHF 95.00"
    assert {:ok, tiebreak} = ClairicClient.extract_invoice(dual_md, "CHF")
    assert tiebreak.extracted_data.currency == "CHF"
    assert tiebreak.fields["currency"]["resolution"] == "hint_tiebreak"
    assert "currency:hint_tiebreak" in tiebreak.harness_interventions

    # 3. EUR invoice with CHF only in Aktienkapital footer -> keeps EUR
    Req.Test.expect(@req_stub, fn conn ->
      body =
        systemone_body(%{
          "amount_to_pay" => 100.0,
          "invoice_date" => "2026-09-02",
          "invoice_number" => "INV-3",
          "currency" => "EUR",
          "reason_for_payment" => "Consulting",
          "issuer" => "SwissCo AG"
        })

      json_response(conn, 200, cloudflare_envelope(body))
    end)

    footer_md = "Total EUR 100.00\nAktienkapital: CHF 100'000.00"
    assert {:ok, footer_res} = ClairicClient.extract_invoice(footer_md, "CHF")
    assert footer_res.extracted_data.currency == "EUR"
    assert footer_res.fields["currency"]["resolution"] == "extracted"
    assert footer_res.harness_interventions == []
  end

  test "harness repairs swapped DD.MM.YYYY dot-dates without touching valid ISO, English-month, or US slash dates" do
    # Swapped Swiss dot date: 04.03.2026 misparsed as 2026-04-03 -> repaired to 2026-03-04
    Req.Test.expect(@req_stub, fn conn ->
      body =
        systemone_body(%{
          "amount_to_pay" => 25.0,
          "invoice_date" => "2026-04-03",
          "invoice_number" => "INV-D1",
          "currency" => "CHF",
          "reason_for_payment" => "Ticket",
          "issuer" => "ZVV"
        })

      json_response(conn, 200, cloudflare_envelope(body))
    end)

    assert {:ok, fixed} =
             ClairicClient.extract_invoice("Datum: 04.03.2026\nTotal CHF 25.00", "CHF")

    assert fixed.extracted_data.invoice_date == "2026-03-04"
    assert fixed.fields["invoice_date"]["resolution"] == "dd_mm_dot_fix"
    assert "invoice_date:dd_mm_dot_fix" in fixed.harness_interventions

    # Already-correct dot date: 03.04.2026 parsed as 2026-04-03 -> untouched
    Req.Test.expect(@req_stub, fn conn ->
      body =
        systemone_body(%{
          "amount_to_pay" => 25.0,
          "invoice_date" => "2026-04-03",
          "invoice_number" => "INV-D2",
          "currency" => "CHF",
          "reason_for_payment" => "Ticket",
          "issuer" => "ZVV"
        })

      json_response(conn, 200, cloudflare_envelope(body))
    end)

    assert {:ok, ok_dot} =
             ClairicClient.extract_invoice("Datum: 03.04.2026\nTotal CHF 25.00", "CHF")

    assert ok_dot.extracted_data.invoice_date == "2026-04-03"
    assert ok_dot.harness_interventions == []

    # US slash date 04/03/2026 parsed as 2026-04-03 -> untouched (only dot-dates are flipped)
    Req.Test.expect(@req_stub, fn conn ->
      body =
        systemone_body(%{
          "amount_to_pay" => 25.0,
          "invoice_date" => "2026-04-03",
          "invoice_number" => "INV-D3",
          "currency" => "USD",
          "reason_for_payment" => "SaaS",
          "issuer" => "US Corp"
        })

      json_response(conn, 200, cloudflare_envelope(body))
    end)

    assert {:ok, slash_ok} =
             ClairicClient.extract_invoice("Date: 04/03/2026\nTotal $25.00 USD", "CHF")

    assert slash_ok.extracted_data.invoice_date == "2026-04-03"
    assert slash_ok.harness_interventions == []
  end

  test "harness recovers invoice_number guess only when p_null threshold is configured and keeps raw guesses out of fields" do
    build_body = fn p_null, confidence ->
      systemone_body(%{
        "amount_to_pay" => 12.4,
        "invoice_date" => "2026-09-02",
        "invoice_number" => nil,
        "currency" => "CHF",
        "reason_for_payment" => "ZVV day pass",
        "issuer" => "ZVV"
      })
      |> put_in(["answers", "invoice_number", "p_null"], p_null)
      |> put_in(["answers", "invoice_number", "confidence"], confidence)
      |> put_in(["answers", "invoice_number", "guess"], "zvv36128738")
      |> put_in(["answers", "invoice_number", "span"], [10, 21])
    end

    # Default (threshold nil) -> keeps nil, exposes guess separately, never leaks guess into fields
    Req.Test.expect(@req_stub, fn conn ->
      json_response(conn, 200, cloudflare_envelope(build_body.(0.62, 0.91)))
    end)

    assert {:ok, default_res} =
             ClairicClient.extract_invoice("Ticket ID zvv36128738 Total CHF 12.40", "CHF")

    assert default_res.extracted_data.invoice_number == nil
    assert default_res.guesses["invoice_number"] == "zvv36128738"
    assert default_res.fields["invoice_number"]["has_guess"] == true
    assert default_res.fields["invoice_number"]["spans"] == [[10, 21]]
    refute Map.has_key?(default_res.fields["invoice_number"], "guess")

    # Configured threshold 0.75 with p_null 0.62 and conf 0.91 -> recovers guess
    Req.Test.expect(@req_stub, fn conn ->
      json_response(conn, 200, cloudflare_envelope(build_body.(0.62, 0.91)))
    end)

    assert {:ok, recovered} =
             ClairicClient.extract_invoice(
               "Ticket ID zvv36128738 Total CHF 12.40",
               "CHF",
               invoice_number_p_null_threshold: 0.75
             )

    assert recovered.extracted_data.invoice_number == "zvv36128738"
    assert recovered.fields["invoice_number"]["resolution"] == "p_null_guess_recovery"
    assert "invoice_number:p_null_guess_recovery" in recovered.harness_interventions

    # p_null above threshold (0.95 > 0.75) -> stays nil
    Req.Test.expect(@req_stub, fn conn ->
      json_response(conn, 200, cloudflare_envelope(build_body.(0.95, 0.91)))
    end)

    assert {:ok, stayed_nil} =
             ClairicClient.extract_invoice(
               "Receipt Total CHF 12.40",
               "CHF",
               invoice_number_p_null_threshold: 0.75
             )

    assert stayed_nil.extracted_data.invoice_number == nil
    assert stayed_nil.harness_interventions == []
  end

  test "validates harness threshold options" do
    assert {:error, :invalid_invoice_number_p_null_threshold} =
             ClairicClient.validate_config(invoice_number_p_null_threshold: "1.5")

    assert {:error, :invalid_invoice_number_min_confidence} =
             ClairicClient.validate_config(invoice_number_min_confidence: -0.1)

    assert {:error, :invalid_currency_p_null_threshold} =
             ClairicClient.validate_config(currency_p_null_threshold: "bad")

    assert {:error, :invalid_currency_tiebreak_confidence} =
             ClairicClient.validate_config(currency_tiebreak_confidence: 2.0)
  end

  defp cloudflare_envelope(result) do
    %{"success" => true, "result" => result, "errors" => [], "messages" => []}
  end

  defp systemone_body(values, opts \\ []) do
    answers =
      Map.new(values, fn {key, value} ->
        {key,
         %{
           "value" => value,
           "confidence" => 0.96,
           "p_null" => if(is_nil(value), do: 0.92, else: 0.002),
           "valid" => true,
           "complete" => true
         }}
      end)

    %{
      "model" => Keyword.get(opts, :model, "clairic"),
      "answers" => answers,
      "truncated" => Keyword.get(opts, :truncated, false),
      "usage" => %{"input_tokens" => 320, "output_tokens" => 0, "passes" => 1}
    }
  end

  defp json_response(conn, status, body) do
    conn
    |> Plug.Conn.put_resp_content_type("application/json")
    |> Plug.Conn.send_resp(status, Jason.encode!(body))
  end
end
