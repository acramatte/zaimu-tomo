defmodule ZaimuTomo.LLMClientTest do
  use ExUnit.Case, async: false

  alias ReqLLM.Message
  alias ReqLLM.Message.ContentPart
  alias ReqLLM.Response
  alias ReqLLM.ToolCall
  alias ZaimuTomo.DocumentProcessing.ErrorClassification
  alias ZaimuTomo.LLMClient

  @nous_extractor_model "test-vendor/extractor-model"
  @nous_verifier_model "test-vendor/verifier-model"

  defmodule StalledStub do
    def init(test_pid), do: test_pid

    def call(conn, test_pid) do
      send(test_pid, :stalled_request)
      Process.sleep(1_000)
      Plug.Conn.send_resp(conn, 200, "{}")
    end
  end

  defmodule OllamaStub do
    def init(test_pid), do: test_pid

    def call(conn, test_pid) do
      {:ok, body, conn} = Plug.Conn.read_body(conn)
      request = Jason.decode!(body)
      send(test_pid, {:ollama_request, conn.request_path, conn.req_headers, request})

      content =
        case request["model"] do
          "extractor" ->
            Jason.encode!(%{
              amount_to_pay_cents: 1200,
              invoice_date: "2026-01-01",
              currency: "CHF",
              reason_for_payment: "Services",
              issuer: "Example Ltd"
            })

          # Production EWZ response from granite-4.2-8b: it ignored the forced
          # structured_output tool call and answered with JSON message text.
          "extractor-text-only" ->
            Jason.encode!(%{
              amount_to_pay_cents: 6995,
              invoice_date: "2026-09-25",
              invoice_number: "14 000 269 053",
              currency: "CHF",
              reason_for_payment: "Electricity bill payment",
              issuer: "Elektrizitätswerk der Stadt Zürich"
            })

          "extractor-no-reason" ->
            Jason.encode!(%{
              amount_to_pay_cents: 13_940,
              invoice_date: "2026-07-18",
              currency: "CHF",
              reason_for_payment: nil,
              issuer: "Coop Genossenschaft"
            })

          "extractor-zero" ->
            Jason.encode!(%{
              amount_to_pay_cents: 0,
              invoice_date: "2026-10-29",
              invoice_number: "Q9AXHSIV-0001",
              currency: "USD",
              reason_for_payment: nil,
              issuer: "Namespace Labs"
            })

          "extractor-credit-note" ->
            Jason.encode!(%{
              amount_to_pay_cents: -4500,
              invoice_date: "2026-11-10",
              invoice_number: "CN-42",
              currency: "CHF",
              reason_for_payment: "Returned item credit note",
              issuer: "Digitec Galaxus AG"
            })

          _verifier ->
            Jason.encode!(%{status: "verified", reason: "All fields match."})
        end

      response = %{
        id: "test-response",
        model: request["model"],
        choices: [
          %{
            index: 0,
            message: %{role: "assistant", content: content},
            finish_reason: "stop"
          }
        ],
        usage: %{prompt_tokens: 10, completion_tokens: 10, total_tokens: 20}
      }

      conn
      |> Plug.Conn.put_resp_content_type("application/json")
      |> Plug.Conn.send_resp(200, Jason.encode!(response))
    end
  end

  setup do
    original_workflow = Application.fetch_env!(:zaimu_tomo, :ai_workflow)

    on_exit(fn ->
      Application.put_env(:zaimu_tomo, :ai_workflow, original_workflow)
    end)
  end

  describe "verification_result/1" do
    test "accepts structured verified response with explanation" do
      assert {:ok,
              %{
                "status" => "verified",
                "reason" => "All fields are grounded in OCR text.",
                "raw_response" => %{
                  "status" => "verified",
                  "reason" => "All fields are grounded in OCR text."
                }
              }} =
               LLMClient.verification_result(%{
                 "status" => "verified",
                 "reason" => "All fields are grounded in OCR text."
               })
    end

    test "normalizes structured needs review response and keeps field issues" do
      assert {:ok,
              %{
                "status" => "needs_review",
                "reason" => "Invoice date is ambiguous.",
                "field_issues" => "invoice_date"
              }} =
               LLMClient.verification_result(%{
                 status: "needs review",
                 reason: "Invoice date is ambiguous.",
                 field_issues: "invoice_date"
               })
    end

    test "rejects plain text responses" do
      assert LLMClient.verification_result("VERIFIED") == {:error, :verification_failed}
    end

    test "rejects missing result" do
      assert LLMClient.verification_result(nil) == {:error, :verification_failed}
    end

    test "rejects unknown statuses instead of normalizing them into a valid one" do
      assert {:error, :verification_failed} =
               LLMClient.verification_result(%{"status" => "looks_good", "reason" => "Fine"})

      assert {:error, :verification_failed} =
               LLMClient.verification_result(%{"status" => "verified"})
    end
  end

  describe "verifier_object/1" do
    test "recovers structured output from a tool call when the response object is absent" do
      response = %Response{
        id: "resp-1",
        model: "gemma4-it:e4b",
        context: nil,
        message: %Message{
          role: :assistant,
          content: [],
          tool_calls: [
            ToolCall.new(
              "call-1",
              "structured_output",
              ~s({"status":"needs_review","reason":"The invoice amount is 0.00.","field_issues":"amount_to_pay_cents"})
            )
          ]
        },
        object: nil,
        finish_reason: :tool_calls,
        provider_meta: %{},
        usage: %{}
      }

      assert {:ok, %{"status" => "needs_review", "field_issues" => "amount_to_pay_cents"}} =
               LLMClient.verifier_object(response)
    end

    test "recovers structured output containing Gemma's invalid markdown escapes" do
      response = %Response{
        id: "resp-1",
        model: "gemma4-it:e4b",
        context: nil,
        message: %Message{
          role: :assistant,
          content: [],
          tool_calls: [
            ToolCall.new(
              "call-1",
              "structured_output",
              ~s({"status":"needs_review","reason":"The invoice\\_date is ambiguous.","field_issues":"invoice_date"})
            )
          ]
        },
        object: nil,
        finish_reason: :tool_calls,
        provider_meta: %{},
        usage: %{}
      }

      assert {:ok, %{"reason" => "The invoice_date is ambiguous."}} =
               LLMClient.verifier_object(response)
    end

    test "recovers structured output from plain text wrapped in markdown code fences" do
      response = %Response{
        id: "resp-1",
        model: "phi4-mini-it:4b",
        context: nil,
        message: %Message{
          role: :assistant,
          content: [
            ContentPart.text(~S"""

            ```json
            {
              "status": "verified",
              "reason": "All extracted values are directly supported by the source OCR markdown.",
              "field_issues": ""
            }
            ```
            """)
          ],
          tool_calls: []
        },
        object: nil,
        finish_reason: :stop,
        provider_meta: %{},
        usage: %{}
      }

      assert {:ok, %{"status" => "verified"} = verification} = LLMClient.verifier_object(response)

      # empty field_issues is dropped by VerificationResult, so it is absent
      assert verification["reason"] ==
               "All extracted values are directly supported by the source OCR markdown."

      refute Map.has_key?(verification, "field_issues")
    end

    test "accepts a native response.object with a valid verifier object" do
      response = %Response{
        id: "resp-1",
        model: "phi4-mini-it:4b",
        context: nil,
        message: %Message{role: :assistant, content: [], tool_calls: []},
        object: %{"status" => "verified", "reason" => "All fields grounded."},
        finish_reason: :stop,
        provider_meta: %{},
        usage: %{}
      }

      assert {:ok, %{"status" => "verified", "reason" => "All fields grounded."}} =
               LLMClient.verifier_object(response)
    end

    test "accepts needs_review and rejected statuses" do
      for status <- ["needs_review", "rejected"] do
        response = %Response{
          id: "resp-1",
          model: "phi4-mini-it:4b",
          context: nil,
          message: %Message{role: :assistant, content: [], tool_calls: []},
          object: %{"status" => status, "reason" => "For a reason."},
          finish_reason: :stop,
          provider_meta: %{},
          usage: %{}
        }

        assert {:ok, %{"status" => ^status}} = LLMClient.verifier_object(response)
      end
    end

    test "recovers plain-text JSON via unwrap_object" do
      response = %Response{
        id: "resp-1",
        model: "phi4-mini-it:4b",
        context: nil,
        message: %Message{
          role: :assistant,
          content: [
            ContentPart.text(
              ~s({"status":"needs_review","reason":"Ambiguous amount.","field_issues":"amount"})
            )
          ],
          tool_calls: []
        },
        object: nil,
        finish_reason: :stop,
        provider_meta: %{},
        usage: %{}
      }

      assert {:ok, %{"status" => "needs_review"}} = LLMClient.verifier_object(response)
    end

    test "rejects an unknown status even when it decoded successfully" do
      response = %Response{
        id: "resp-1",
        model: "phi4-mini-it:4b",
        context: nil,
        message: %Message{role: :assistant, content: [], tool_calls: []},
        object: %{"status" => "looks_good", "reason" => "Fine"},
        finish_reason: :stop,
        provider_meta: %{},
        usage: %{}
      }

      assert {:error, :invalid_verifier_output} = LLMClient.verifier_object(response)
    end

    test "rejects a missing required reason" do
      response = %Response{
        id: "resp-1",
        model: "phi4-mini-it:4b",
        context: nil,
        message: %Message{role: :assistant, content: [], tool_calls: []},
        object: %{"status" => "verified"},
        finish_reason: :stop,
        provider_meta: %{},
        usage: %{}
      }

      assert {:error, :invalid_verifier_output} = LLMClient.verifier_object(response)
    end

    test "does not accept a repaired object that fails the verifier contract" do
      response = %Response{
        id: "resp-1",
        model: "phi4-mini-it:4b",
        context: nil,
        message: %Message{
          role: :assistant,
          content: [
            ContentPart.text(~S"""

            ```json
            {"status": "looks_good", "reason": "Fine"}
            ```
            """)
          ],
          tool_calls: []
        },
        object: nil,
        finish_reason: :stop,
        provider_meta: %{},
        usage: %{}
      }

      assert {:error, :invalid_verifier_output} = LLMClient.verifier_object(response)
    end

    test "returns :no_structured_output when nothing usable is present" do
      response = %Response{
        id: "resp-1",
        model: "phi4-mini-it:4b",
        context: nil,
        message: %Message{
          role: :assistant,
          content: [ContentPart.text("I cannot verify this.")],
          tool_calls: []
        },
        object: nil,
        finish_reason: :stop,
        provider_meta: %{},
        usage: %{}
      }

      assert {:error, :no_structured_output} = LLMClient.verifier_object(response)
    end

    test "recovers the verdict from labeled prose without JSON" do
      response = %Response{
        id: "resp-1",
        model: "phi4-mini-it:4b",
        context: nil,
        message: %Message{
          role: :assistant,
          content: [
            ContentPart.text("""
            Status: verified
            Reason: All extracted values are directly supported by the source OCR markdown.
            Field Issues: None.
            """)
          ],
          tool_calls: []
        },
        object: nil,
        finish_reason: :stop,
        provider_meta: %{},
        usage: %{}
      }

      assert {:ok, verification} = LLMClient.verifier_object(response)
      assert verification["status"] == "verified"

      assert verification["reason"] ==
               "All extracted values are directly supported by the source OCR markdown."

      assert verification["field_issues"] == "None."
    end

    test "rejects prose whose status is not a verifier status" do
      response = %Response{
        id: "resp-1",
        model: "phi4-mini-it:4b",
        context: nil,
        message: %Message{
          role: :assistant,
          content: [ContentPart.text("Status: looks_good\nReason: Fine.")],
          tool_calls: []
        },
        object: nil,
        finish_reason: :stop,
        provider_meta: %{},
        usage: %{}
      }

      assert {:error, :invalid_verifier_output} = LLMClient.verifier_object(response)
    end

    test "returns :no_structured_output for prose without a status label" do
      response = %Response{
        id: "resp-1",
        model: "phi4-mini-it:4b",
        context: nil,
        message: %Message{
          role: :assistant,
          content: [ContentPart.text("Reason: Everything matches the OCR markdown.")],
          tool_calls: []
        },
        object: nil,
        finish_reason: :stop,
        provider_meta: %{},
        usage: %{}
      }

      assert {:error, :no_structured_output} = LLMClient.verifier_object(response)
    end
  end

  describe "verify_extraction/2" do
    test "rejects unsupported extraction payloads before calling the LLM" do
      assert LLMClient.verify_extraction("ocr markdown", "not json data") ==
               {:error, :invalid_extraction_payload}
    end
  end

  describe "request_failure/1" do
    test "does not retain provider request bodies in request failures" do
      error =
        struct(ReqLLM.Error.API.Request,
          reason: "connection refused",
          request_body: "OCR text containing sensitive document data"
        )

      assert LLMClient.request_failure(error) ==
               {:llm_request_failed, %{status: nil, reason: "connection refused"}}
    end
  end

  describe "backend credentials" do
    test "rejects a selected backend without an API key before issuing a request" do
      original_backend_config = Application.fetch_env!(:zaimu_tomo, :nousresearch)

      Application.put_env(:zaimu_tomo, :ai_workflow,
        extractor: [backend: :nousresearch, model: @nous_extractor_model],
        verifier: [backend: :flm, model: "phi4-mini-it:4b"]
      )

      Application.put_env(:zaimu_tomo, :nousresearch, api_key: nil)
      on_exit(fn -> Application.put_env(:zaimu_tomo, :nousresearch, original_backend_config) end)

      assert_raise ArgumentError, ~r/AI backend :nousresearch requires a non-empty api_key/, fn ->
        LLMClient.extract_invoice("Invoice total: CHF 12.00", "CHF")
      end
    end

    test "extracts and verifies through Ollama without credentials" do
      original_config = Application.fetch_env!(:zaimu_tomo, :ollama)
      original_langfuse = Application.fetch_env!(:zaimu_tomo, :langfuse)

      on_exit(fn ->
        Application.put_env(:zaimu_tomo, :ollama, original_config)
        Application.put_env(:zaimu_tomo, :langfuse, original_langfuse)
      end)

      server =
        start_supervised!({Bandit, plug: {OllamaStub, self()}, ip: {127, 0, 0, 1}, port: 0})

      {:ok, {_address, port}} = ThousandIsland.listener_info(server)
      Application.put_env(:zaimu_tomo, :langfuse, enabled: false)

      Application.put_env(:zaimu_tomo, :ollama,
        provider: :ollama,
        base_url: "http://127.0.0.1:#{port}/v1"
      )

      Application.put_env(:zaimu_tomo, :ai_workflow,
        extractor: [backend: :ollama, model: "extractor"],
        verifier: [backend: :ollama, model: "verifier"]
      )

      assert {:ok, extracted} = LLMClient.extract_invoice("Invoice total: CHF 12.00", "CHF")
      assert extracted.amount_to_pay_cents == 1200

      assert {:ok, %{"status" => "verified", "verifier_model" => "verifier"} = verdict} =
               LLMClient.verify_extraction("Invoice total: CHF 12.00", extracted)

      assert is_integer(verdict["prompt_version"])

      for model <- ["extractor", "verifier"] do
        assert_receive {:ollama_request, "/v1/chat/completions", headers, body}
        refute List.keymember?(headers, "authorization", 0)
        assert body["model"] == model
        assert body["messages"] != []
        assert body["response_format"]["type"] == "json_schema"
        assert is_map(body["response_format"]["json_schema"]["schema"]["properties"])
      end
    end

    test "extracts an invoice an OpenAI-compatible model returned as text instead of a tool call" do
      use_openai_stub_extractor("extractor-text-only")

      assert {:ok, extracted} = LLMClient.extract_invoice("EWZ invoice", "CHF")

      assert extracted.amount_to_pay_cents == 6995
      assert extracted.invoice_date == "2026-09-25"
      assert extracted.invoice_number == "14 000 269 053"
      assert extracted.issuer == "Elektrizitätswerk der Stadt Zürich"
      assert_receive {:ollama_request, "/v1/chat/completions", _headers, body}
      assert body["tool_choice"]["function"]["name"] == "structured_output"
    end

    test "extracts an invoice whose items give no reason for payment" do
      use_openai_stub_extractor("extractor-no-reason")

      assert {:ok, extracted} = LLMClient.extract_invoice("Coop invoice", "CHF")

      assert extracted.amount_to_pay_cents == 13_940
      assert extracted.reason_for_payment == nil
      assert extracted.issuer == "Coop Genossenschaft"
    end

    test "extracts zero-amount invoices and negative credit notes and returns run metadata" do
      use_openai_stub_extractor("extractor-zero")

      assert {:ok, extracted, meta} =
               LLMClient.extract_invoice_with_meta("Total amount due: $0.00 USD", "CHF")

      assert extracted.amount_to_pay_cents == 0
      assert extracted.currency == "USD"

      assert meta == %{
               "extractor_model" => "extractor-zero",
               "extractor_backend" => "nousresearch",
               "prompt_version" => 0
             }

      use_openai_stub_extractor("extractor-credit-note")

      assert {:ok, credit_note} =
               LLMClient.extract_invoice("Credit note: CHF -45.00", "CHF")

      assert credit_note.amount_to_pay_cents == -4500
    end

    test "sends native json_schema with strict nullable fields and verifier status enum when configured" do
      original_config = Application.fetch_env!(:zaimu_tomo, :nousresearch)
      original_langfuse = Application.fetch_env!(:zaimu_tomo, :langfuse)

      on_exit(fn ->
        Application.put_env(:zaimu_tomo, :nousresearch, original_config)
        Application.put_env(:zaimu_tomo, :langfuse, original_langfuse)
      end)

      assert Keyword.get(original_config, :structured_output_mode) == :json_schema

      server =
        start_supervised!({Bandit, plug: {OllamaStub, self()}, ip: {127, 0, 0, 1}, port: 0})

      {:ok, {_address, port}} = ThousandIsland.listener_info(server)
      Application.put_env(:zaimu_tomo, :langfuse, enabled: false)

      Application.put_env(:zaimu_tomo, :nousresearch,
        provider: :openai,
        base_url: "http://127.0.0.1:#{port}/v1",
        api_key: "test-key",
        structured_output_mode: :json_schema
      )

      Application.put_env(:zaimu_tomo, :ai_workflow,
        extractor: [backend: :nousresearch, model: "extractor-no-reason"],
        verifier: [backend: :nousresearch, model: "verifier"]
      )

      assert {:ok, extracted} = LLMClient.extract_invoice("Coop invoice", "CHF")
      assert extracted.reason_for_payment == nil

      assert_receive {:ollama_request, "/v1/chat/completions", _headers, extractor_body}
      refute Map.has_key?(extractor_body, "tool_choice")
      refute Map.has_key?(extractor_body, "tools")
      assert extractor_body["response_format"]["type"] == "json_schema"
      assert extractor_body["response_format"]["json_schema"]["strict"] == true
      extractor_props = extractor_body["response_format"]["json_schema"]["schema"]["properties"]
      assert extractor_props["invoice_number"]["type"] == ["string", "null"]
      assert extractor_props["reason_for_payment"]["type"] == ["string", "null"]

      assert {:ok, %{"status" => "verified"}} =
               LLMClient.verify_extraction("Coop invoice", extracted, temperature: 0.2)

      assert_receive {:ollama_request, "/v1/chat/completions", _headers, verifier_body}
      refute Map.has_key?(verifier_body, "tool_choice")
      refute Map.has_key?(verifier_body, "tools")
      assert verifier_body["temperature"] == 0.2
      assert verifier_body["response_format"]["type"] == "json_schema"
      assert verifier_body["response_format"]["json_schema"]["strict"] == true
      verifier_props = verifier_body["response_format"]["json_schema"]["schema"]["properties"]

      assert verifier_props["status"]["enum"] == ["verified", "needs_review", "rejected"]
      assert verifier_props["field_issues"]["type"] == ["string", "null"]
    end

    test "retains decoded raw_object when verifier response fails contract validation" do
      original_config = Application.fetch_env!(:zaimu_tomo, :nousresearch)
      original_langfuse = Application.fetch_env!(:zaimu_tomo, :langfuse)

      on_exit(fn ->
        Application.put_env(:zaimu_tomo, :nousresearch, original_config)
        Application.put_env(:zaimu_tomo, :langfuse, original_langfuse)
      end)

      Application.put_env(:zaimu_tomo, :langfuse, enabled: false)

      Application.put_env(:zaimu_tomo, :nousresearch,
        provider: :openai,
        base_url: "http://llm.test/v1",
        api_key: "test-key",
        structured_output_mode: :json_schema,
        req_options: [plug: {Req.Test, __MODULE__}, retry: false]
      )

      Application.put_env(:zaimu_tomo, :ai_workflow,
        extractor: [backend: :nousresearch, model: @nous_extractor_model],
        verifier: [backend: :nousresearch, model: @nous_verifier_model]
      )

      garbled = %{
        "status" => "verified\n</parameter Registering Renewal Fee\"",
        "reason" => "All extracted values match.",
        "field_issues" => ""
      }

      Req.Test.stub(__MODULE__, fn conn ->
        Req.Test.json(conn, %{
          id: "test",
          model: @nous_verifier_model,
          choices: [
            %{
              index: 0,
              message: %{role: "assistant", content: Jason.encode!(garbled)},
              finish_reason: "stop"
            }
          ],
          usage: %{prompt_tokens: 10, completion_tokens: 10, total_tokens: 20}
        })
      end)

      ExUnit.CaptureLog.capture_log(fn ->
        assert {:error, {:invalid_verifier_output, %{"raw_object" => ^garbled}}} =
                 LLMClient.verify_extraction("Invoice total: CHF 12.00", %{
                   "amount_to_pay_cents" => 1200
                 })
      end)
    end
  end

  defp use_openai_stub_extractor(model) do
    original_config = Application.fetch_env!(:zaimu_tomo, :nousresearch)
    original_langfuse = Application.fetch_env!(:zaimu_tomo, :langfuse)

    on_exit(fn ->
      Application.put_env(:zaimu_tomo, :nousresearch, original_config)
      Application.put_env(:zaimu_tomo, :langfuse, original_langfuse)
    end)

    server =
      start_supervised!({Bandit, plug: {OllamaStub, self()}, ip: {127, 0, 0, 1}, port: 0})

    {:ok, {_address, port}} = ThousandIsland.listener_info(server)
    Application.put_env(:zaimu_tomo, :langfuse, enabled: false)

    Application.put_env(:zaimu_tomo, :nousresearch,
      provider: :openai,
      base_url: "http://127.0.0.1:#{port}/v1",
      api_key: "test-key"
    )

    Application.put_env(:zaimu_tomo, :ai_workflow,
      extractor: [backend: :nousresearch, model: model],
      verifier: [backend: :nousresearch, model: "verifier"]
    )
  end

  describe "extract_statement_page/2" do
    setup do
      for key <- [:ollama, :langfuse] do
        original = Application.fetch_env!(:zaimu_tomo, key)
        on_exit(fn -> Application.put_env(:zaimu_tomo, key, original) end)
      end

      Application.put_env(:zaimu_tomo, :langfuse, enabled: false)

      Application.put_env(:zaimu_tomo, :ollama,
        provider: :ollama,
        base_url: "http://llm.test/v1",
        req_options: [plug: {Req.Test, __MODULE__}, retry: false]
      )

      Application.put_env(:zaimu_tomo, :ai_workflow,
        extractor: [backend: :ollama, model: "extractor"],
        verifier: [backend: :ollama, model: "verifier"]
      )

      :ok
    end

    @context %{
      page: 2,
      pages: 3,
      account_type: :credit_card,
      currency: "CHF",
      period: {~D[2026-10-01], ~D[2026-10-31]}
    }

    defp stub_completion(content) do
      test_pid = self()

      Req.Test.stub(__MODULE__, fn conn ->
        {:ok, body, conn} = Plug.Conn.read_body(conn)
        send(test_pid, {:llm_request, Jason.decode!(body)})

        Req.Test.json(conn, %{
          id: "test",
          model: "extractor",
          choices: [
            %{index: 0, message: %{role: "assistant", content: content}, finish_reason: "stop"}
          ],
          usage: %{prompt_tokens: 1, completion_tokens: 1, total_tokens: 2}
        })
      end)
    end

    test "asks for one page with the local prompt and a list-of-lines schema, and types the answer" do
      stub_completion(
        Jason.encode!(%{
          "closing_balance_cents" => -6_700,
          "lines" => [
            %{
              "booking_date" => "2026-10-20",
              "description" => "Hotel Roma",
              "amount_cents" => 2_500,
              "direction" => "debit"
            }
          ]
        })
      )

      assert {:ok,
              %{
                closing_balance_cents: -6_700,
                period_start: nil,
                lines: [%{booking_date: ~D[2026-10-20], amount_cents: 2_500, direction: :debit}]
              }} = LLMClient.extract_statement_page("| 20.10 | Hotel Roma | 25.00 |", @context)

      assert_receive {:llm_request, body}
      [%{"content" => prompt}] = body["messages"]
      assert prompt =~ "This is page 2 of 3. The account is a credit card account in CHF."
      assert prompt =~ "Statement period printed on an earlier page: 2026-10-01 to 2026-10-31."
      assert prompt =~ "| 20.10 | Hotel Roma | 25.00 |"

      line_schema = body["response_format"]["json_schema"]["schema"]["properties"]["lines"]
      assert line_schema["type"] == "array"
      assert line_schema["items"]["properties"]["direction"]["enum"] == ["debit", "credit"]
      assert "amount_cents" in line_schema["items"]["required"]
    end

    test "tells the first page that no period is known yet" do
      stub_completion(Jason.encode!(%{"lines" => []}))
      LLMClient.extract_statement_page("page", %{@context | page: 1, period: nil})

      assert_receive {:llm_request, %{"messages" => [%{"content" => prompt}]}}
      assert prompt =~ "Statement period printed on an earlier page: none yet."
    end

    test "refuses an answer that does not parse as a page" do
      stub_completion(Jason.encode!(%{"lines" => [%{"booking_date" => "20.10.2026"}]}))

      log =
        ExUnit.CaptureLog.capture_log(fn ->
          assert {:error, {:validation_failed, %{"lines.0.booking_date" => "is invalid"}}} =
                   LLMClient.extract_statement_page("page", @context)
        end)

      assert log =~ "Statement page failed schema validation"
      assert log =~ "lines.0.booking_date"
    end

    test "logs and returns prompt fetch failures before calling the LLM" do
      Application.put_env(:zaimu_tomo, :langfuse,
        enabled: true,
        environment: "test",
        prompt_fetcher: fn "extract-statement-page", "production" ->
          {:error, {:prompt_fetch_failed, 503}}
        end
      )

      Req.Test.stub(__MODULE__, fn _conn -> flunk("unexpected HTTP request") end)

      log =
        ExUnit.CaptureLog.capture_log(fn ->
          assert {:error, {:prompt_fetch_failed, 503}} =
                   LLMClient.extract_statement_page("page", @context)
        end)

      assert log =~ "Statement page prompt fetch failed"
    end

    test "returns a refused request as a request failure with its status" do
      Req.Test.stub(__MODULE__, &Plug.Conn.send_resp(&1, 400, "bad request"))

      capture_log =
        ExUnit.CaptureLog.capture_log(fn ->
          assert {:error, {:llm_request_failed, %{status: 400}}} =
                   LLMClient.extract_statement_page("page", @context)
        end)

      assert capture_log =~ "Statement page request failed"
    end

    test "sends the extractor's configured max tokens" do
      Application.put_env(:zaimu_tomo, :ai_workflow,
        extractor: [backend: :ollama, model: "extractor", max_tokens: 6000],
        verifier: [backend: :ollama, model: "verifier"]
      )

      stub_completion(Jason.encode!(%{"lines" => []}))
      LLMClient.extract_statement_page("page", @context)

      assert_receive {:llm_request, body}
      assert body["max_tokens"] == 6000
    end

    test "times out after one request instead of retrying inside ReqLLM" do
      server =
        start_supervised!({Bandit, plug: {StalledStub, self()}, ip: {127, 0, 0, 1}, port: 0})

      {:ok, {_address, port}} = ThousandIsland.listener_info(server)

      Application.put_env(:zaimu_tomo, :ollama,
        provider: :ollama,
        base_url: "http://127.0.0.1:#{port}/v1"
      )

      Application.put_env(:zaimu_tomo, :ai_workflow,
        extractor: [backend: :ollama, model: "extractor", receive_timeout: 100],
        verifier: [backend: :ollama, model: "verifier"]
      )

      ExUnit.CaptureLog.capture_log(fn ->
        assert {:error, {:llm_request_failed, %{status: nil, reason: "timeout"}}} =
                 LLMClient.extract_statement_page("page", @context)
      end)

      assert_received :stalled_request
      refute_receive :stalled_request, 300
    end

    test "rejects invalid page contexts before issuing an HTTP request" do
      Req.Test.stub(__MODULE__, fn _conn -> flunk("unexpected HTTP request") end)

      invalid_contexts = [
        %{@context | page: 0},
        %{@context | page: 4},
        %{@context | account_type: "credit card"},
        %{@context | account_type: :unknown},
        %{@context | currency: "CH"},
        %{@context | period: :bad},
        %{@context | period: {~D[2026-10-01], "2026-10-31"}}
      ]

      for invalid_context <- invalid_contexts do
        assert_raise FunctionClauseError, fn ->
          LLMClient.extract_statement_page("page", invalid_context)
        end
      end
    end
  end

  describe "model_for/1" do
    test "uses independently configured models for roles sharing a backend" do
      Application.put_env(:zaimu_tomo, :ai_workflow,
        extractor: [backend: "flm", model: "qwen3.5:9b"],
        verifier: [backend: "flm", model: "phi4-mini-it:4b"]
      )

      assert LLMClient.model_for(:extractor) == "qwen3.5:9b"
      assert LLMClient.model_for(:verifier) == "phi4-mini-it:4b"
    end

    test "resolves independently configured nousresearch models" do
      Application.put_env(:zaimu_tomo, :ai_workflow,
        extractor: [backend: "nousresearch", model: @nous_extractor_model],
        verifier: [backend: "nousresearch", model: @nous_verifier_model]
      )

      assert LLMClient.model_for(:extractor) == @nous_extractor_model
      assert LLMClient.model_for(:verifier) == @nous_verifier_model
    end

    test "requires every role to configure its model" do
      Application.put_env(:zaimu_tomo, :ai_workflow,
        extractor: [backend: "flm"],
        verifier: [backend: "flm", model: "phi4-mini-it:4b"]
      )

      assert_raise KeyError, fn -> LLMClient.model_for(:extractor) end
    end
  end

  describe "extractor_max_tokens/0" do
    test "reads the per-role max_tokens when configured" do
      Application.put_env(:zaimu_tomo, :ai_workflow,
        extractor: [backend: :nousresearch, model: @nous_extractor_model, max_tokens: 6000],
        verifier: [backend: :flm, model: "phi4-mini-it:4b"]
      )

      assert LLMClient.extractor_max_tokens() == 6000
    end

    test "falls back to a reasoning-friendly default when max_tokens is unset" do
      Application.put_env(:zaimu_tomo, :ai_workflow,
        extractor: [backend: :flm, model: "gemma4-it:e4b"],
        verifier: [backend: :flm, model: "phi4-mini-it:4b"]
      )

      assert LLMClient.extractor_max_tokens() == 8192
    end
  end

  describe "extract_invoice/2 against a stalled endpoint" do
    test "times out after one request instead of retrying inside ReqLLM" do
      original_config = Application.fetch_env!(:zaimu_tomo, :ollama)
      original_langfuse = Application.fetch_env!(:zaimu_tomo, :langfuse)

      on_exit(fn ->
        Application.put_env(:zaimu_tomo, :ollama, original_config)
        Application.put_env(:zaimu_tomo, :langfuse, original_langfuse)
      end)

      server =
        start_supervised!({Bandit, plug: {StalledStub, self()}, ip: {127, 0, 0, 1}, port: 0})

      {:ok, {_address, port}} = ThousandIsland.listener_info(server)
      Application.put_env(:zaimu_tomo, :langfuse, enabled: false)

      Application.put_env(:zaimu_tomo, :ollama,
        provider: :ollama,
        base_url: "http://127.0.0.1:#{port}/v1"
      )

      Application.put_env(:zaimu_tomo, :ai_workflow,
        extractor: [backend: :ollama, model: "extractor", receive_timeout: 100],
        verifier: [backend: :ollama, model: "verifier"]
      )

      assert {:error, {:llm_request_failed, %{status: nil, reason: "timeout"}}} =
               LLMClient.extract_invoice("Invoice total: CHF 12.00", "CHF")

      assert_received :stalled_request
      refute_receive :stalled_request, 300
    end
  end

  describe "extractor_receive_timeout/0" do
    test "reads the per-role receive_timeout when configured" do
      Application.put_env(:zaimu_tomo, :ai_workflow,
        extractor: [backend: :flm, model: "gemma4-it:e4b", receive_timeout: 90_000],
        verifier: [backend: :flm, model: "phi4-mini-it:4b"]
      )

      assert LLMClient.extractor_receive_timeout() == 90_000
    end

    test "falls back to a window long enough for unstreamed generations" do
      Application.put_env(:zaimu_tomo, :ai_workflow,
        extractor: [backend: :flm, model: "gemma4-it:e4b", receive_timeout: 0],
        verifier: [backend: :flm, model: "phi4-mini-it:4b"]
      )

      assert LLMClient.extractor_receive_timeout() == 120_000
    end
  end

  describe "verify_extraction/2 against a stalled endpoint" do
    test "sends one request and returns the timeout for VerificationJob to retry" do
      original_config = Application.fetch_env!(:zaimu_tomo, :ollama)
      original_langfuse = Application.fetch_env!(:zaimu_tomo, :langfuse)

      on_exit(fn ->
        Application.put_env(:zaimu_tomo, :ollama, original_config)
        Application.put_env(:zaimu_tomo, :langfuse, original_langfuse)
      end)

      server =
        start_supervised!({Bandit, plug: {StalledStub, self()}, ip: {127, 0, 0, 1}, port: 0})

      {:ok, {_address, port}} = ThousandIsland.listener_info(server)
      Application.put_env(:zaimu_tomo, :langfuse, enabled: false)

      Application.put_env(:zaimu_tomo, :ollama,
        provider: :ollama,
        base_url: "http://127.0.0.1:#{port}/v1"
      )

      Application.put_env(:zaimu_tomo, :ai_workflow,
        extractor: [backend: :ollama, model: "extractor"],
        verifier: [backend: :ollama, model: "verifier", receive_timeout: 100]
      )

      assert {:error, {:llm_request_failed, %{status: nil, reason: reason}} = failure} =
               LLMClient.verify_extraction("Invoice total: CHF 12.00", %{
                 "amount_to_pay_cents" => 1200
               })

      assert reason =~ "timeout"
      assert ErrorClassification.classify(failure) == :transient
      assert_received :stalled_request
      refute_receive :stalled_request, 300
    end
  end

  describe "verifier_receive_timeout/0" do
    test "reads the per-role receive_timeout when configured" do
      Application.put_env(:zaimu_tomo, :ai_workflow,
        extractor: [backend: :flm, model: "gemma4-it:e4b"],
        verifier: [backend: :flm, model: "phi4-mini-it:4b", receive_timeout: 90_000]
      )

      assert LLMClient.verifier_receive_timeout() == 90_000
    end

    test "falls back to a window long enough for unstreamed generations" do
      Application.put_env(:zaimu_tomo, :ai_workflow,
        extractor: [backend: :flm, model: "gemma4-it:e4b"],
        verifier: [backend: :flm, model: "phi4-mini-it:4b"]
      )

      assert LLMClient.verifier_receive_timeout() == 120_000
    end
  end

  describe "verifier_max_tokens/0" do
    test "reads the per-role max_tokens when configured" do
      Application.put_env(:zaimu_tomo, :ai_workflow,
        extractor: [backend: :flm, model: "gemma4-it:e4b"],
        verifier: [backend: :nousresearch, model: @nous_verifier_model, max_tokens: 8192]
      )

      assert LLMClient.verifier_max_tokens() == 8192
    end

    test "falls back to a reasoning-friendly default when max_tokens is unset" do
      Application.put_env(:zaimu_tomo, :ai_workflow,
        extractor: [backend: :flm, model: "gemma4-it:e4b"],
        verifier: [backend: :nousresearch, model: @nous_verifier_model]
      )

      assert LLMClient.verifier_max_tokens() == 4096
    end

    test "rejects a non-positive configured max_tokens with the default" do
      Application.put_env(:zaimu_tomo, :ai_workflow,
        extractor: [backend: :flm, model: "gemma4-it:e4b"],
        verifier: [backend: :flm, model: "phi4-mini-it:4b", max_tokens: 0]
      )

      assert LLMClient.verifier_max_tokens() == 4096
    end
  end

  describe "backend_for/1" do
    test "resolves string workflow backend names" do
      Application.put_env(:zaimu_tomo, :ai_workflow,
        extractor: [backend: "ollama", model: "gemma4:e4b"],
        verifier: [backend: "flm", model: "phi4-mini-it:4b"]
      )

      assert LLMClient.backend_for(:extractor) == :ollama
      assert LLMClient.backend_for(:verifier) == :flm
    end

    test "accepts atom workflow backend names" do
      Application.put_env(:zaimu_tomo, :ai_workflow,
        extractor: [backend: :flm, model: "gemma4-it:e4b"],
        verifier: [backend: :ollama, model: "gemma4:e4b"]
      )

      assert LLMClient.backend_for(:extractor) == :flm
      assert LLMClient.backend_for(:verifier) == :ollama
    end

    test "accepts Mistral as extractor and verifier backend" do
      Application.put_env(:zaimu_tomo, :ai_workflow,
        extractor: [backend: "mistral", model: "mistral-small-latest"],
        verifier: [backend: :mistral, model: "mistral-small-latest"]
      )

      assert LLMClient.backend_for(:extractor) == :mistral
      assert LLMClient.backend_for(:verifier) == :mistral
    end

    test "accepts nousresearch as extractor and verifier backend" do
      Application.put_env(:zaimu_tomo, :ai_workflow,
        extractor: [backend: "nousresearch", model: @nous_extractor_model],
        verifier: [backend: :nousresearch, model: @nous_verifier_model]
      )

      assert LLMClient.backend_for(:extractor) == :nousresearch
      assert LLMClient.backend_for(:verifier) == :nousresearch
    end

    test "raises for unknown workflow backends" do
      Application.put_env(:zaimu_tomo, :ai_workflow,
        extractor: [backend: "unknown", model: "unknown"],
        verifier: [backend: "flm", model: "phi4-mini-it:4b"]
      )

      assert_raise ArgumentError, ~r/unknown AI backend/, fn ->
        LLMClient.backend_for(:extractor)
      end
    end
  end

  describe "extract_invoice_for_eval/3 and resolve_eval_config/1" do
    test "uses custom prompt_template, overrides backend/model, bypasses Langfuse, and captures usage" do
      original_langfuse = Application.get_env(:zaimu_tomo, :langfuse, [])

      on_exit(fn ->
        Application.put_env(:zaimu_tomo, :langfuse, original_langfuse)
      end)

      # Even when Langfuse is enabled with a failing prompt_fetcher, offline eval
      # must compile the supplied template locally and never call Langfuse.
      Application.put_env(:zaimu_tomo, :langfuse,
        enabled: true,
        prompt_fetcher: fn _name, _label -> raise "Langfuse must not be called in eval mode" end
      )

      custom_template = """
      CUSTOM EVAL PROMPT (currency={{currency_hint}})
      OCR:
      {{ocr_markdown}}
      """

      assert {:ok, extracted, meta} =
               LLMClient.extract_invoice_for_eval("Total: CHF 12.00", "CHF",
                 backend: :ollama,
                 model: "extractor",
                 prompt_template: custom_template,
                 req_http_options: [plug: {OllamaStub, self()}]
               )

      assert extracted.amount_to_pay_cents == 1200
      assert extracted.issuer == "Example Ltd"
      assert meta["extractor_backend"] == "ollama"
      assert meta["extractor_model"] == "extractor"
      assert meta["usage"]["input_tokens"] == 10
      assert meta["usage"]["output_tokens"] == 10
      assert meta["finish_reason"] == "stop"

      assert_received {:ollama_request, _path, _headers, request}
      [message | _] = request["messages"]
      assert message["content"] =~ "CUSTOM EVAL PROMPT (currency=CHF)"
      assert message["content"] =~ "Total: CHF 12.00"
    end

    test "resolve_eval_config/1 rejects unknown backends, blank models, and missing API keys" do
      assert {:error, {:invalid_backend, "bogus"}} =
               LLMClient.resolve_eval_config(backend: "bogus")

      assert {:error, :invalid_model} =
               LLMClient.resolve_eval_config(backend: :ollama, model: "   ")

      original_nous = Application.fetch_env!(:zaimu_tomo, :nousresearch)

      on_exit(fn ->
        Application.put_env(:zaimu_tomo, :nousresearch, original_nous)
      end)

      Application.put_env(
        :zaimu_tomo,
        :nousresearch,
        Keyword.put(original_nous, :api_key, nil)
      )

      assert {:error, {:missing_api_key, :nousresearch}} =
               LLMClient.resolve_eval_config(backend: :nousresearch, model: "qwen/qwen4-35b-a3b")
    end

    test "preserves usage, cost, and finish_reason on HTTP 200 missing output or invalid currency, and none on HTTP 400" do
      truncated_plug = fn conn ->
        response = %{
          id: "truncated-resp",
          model: "extractor",
          choices: [
            %{
              index: 0,
              message: %{role: "assistant", content: ""},
              finish_reason: "length"
            }
          ],
          usage: %{
            prompt_tokens: 1000,
            completion_tokens: 8192,
            total_tokens: 9192,
            total_cost: 0.0125
          }
        }

        conn
        |> Plug.Conn.put_resp_content_type("application/json")
        |> Plug.Conn.send_resp(200, Jason.encode!(response))
      end

      assert {:error, :missing_structured_output, meta} =
               LLMClient.extract_invoice_for_eval("Total: CHF 10.00", "CHF",
                 backend: :ollama,
                 model: "extractor",
                 req_http_options: [plug: truncated_plug]
               )

      assert meta["extractor_backend"] == "ollama"
      assert meta["extractor_model"] == "extractor"
      assert meta["finish_reason"] == "length"
      assert meta["usage"]["input_tokens"] == 1000
      assert meta["usage"]["output_tokens"] == 8192
      assert meta["usage"]["total_cost"] == 0.0125

      invalid_currency_plug = fn conn ->
        response = %{
          id: "invalid-currency-resp",
          model: "extractor",
          choices: [
            %{
              index: 0,
              message: %{
                role: "assistant",
                content:
                  Jason.encode!(%{
                    amount_to_pay_cents: 1000,
                    invoice_date: "2026-01-02",
                    invoice_number: "A-1",
                    currency: "NOPE",
                    reason_for_payment: nil,
                    issuer: "Example AG"
                  })
              },
              finish_reason: "stop"
            }
          ],
          usage: %{prompt_tokens: 500, completion_tokens: 45, total_tokens: 545}
        }

        conn
        |> Plug.Conn.put_resp_content_type("application/json")
        |> Plug.Conn.send_resp(200, Jason.encode!(response))
      end

      assert {:error, {:validation_failed, _errors}, val_meta} =
               LLMClient.extract_invoice_for_eval("Total: CHF 10.00", "CHF",
                 backend: :ollama,
                 model: "extractor",
                 req_http_options: [plug: invalid_currency_plug]
               )

      assert val_meta["finish_reason"] == "stop"
      assert val_meta["usage"]["input_tokens"] == 500
      assert val_meta["usage"]["output_tokens"] == 45

      http_400_plug = fn conn ->
        conn
        |> Plug.Conn.put_resp_content_type("application/json")
        |> Plug.Conn.send_resp(400, Jason.encode!(%{error: %{message: "bad request"}}))
      end

      assert {:error, {:llm_request_failed, %{status: 400}}} =
               LLMClient.extract_invoice_for_eval("Total: CHF 10.00", "CHF",
                 backend: :ollama,
                 model: "extractor",
                 req_http_options: [plug: http_400_plug]
               )
    end
  end
end
