defmodule ZaimuTomo.TypeSafeVerificationWorkerTest do
  use ZaimuTomo.DataCase, async: false
  use Oban.Testing, repo: ZaimuTomo.Repo

  alias ReqLLM.Response
  alias ZaimuTomo.DocumentProcessing.ExtractedContentContext
  alias ZaimuTomo.TypeSafeVerification
  alias ZaimuTomo.TypeSafeVerification.Worker

  defmodule SensitiveEvaluator do
    def evaluate(:never, _state, _questions, _options), do: :ok
  end

  import ExUnit.CaptureLog
  import ZaimuTomo.AccountsFixtures
  import ZaimuTomo.DocumentsFixtures
  import ZaimuTomo.ReviewFixtures

  setup do
    original_workflow = Application.fetch_env!(:zaimu_tomo, :ai_workflow)
    original_config = Application.fetch_env!(:zaimu_tomo, :typesafe)
    original_cloudflare = Application.get_env(:zaimu_tomo, :cloudflare)
    original_langfuse = Application.get_env(:zaimu_tomo, :langfuse)
    test_pid = self()

    Application.put_env(:zaimu_tomo, :langfuse, enabled: false, environment: "test")

    Application.put_env(
      :zaimu_tomo,
      :ai_workflow,
      Keyword.put(original_workflow, :decision, backend: "typesafe")
    )

    Application.put_env(:zaimu_tomo, :typesafe,
      enabled: true,
      api_key: "test-api-key",
      model: "jev-latest",
      review_threshold: 0.7,
      receive_timeout: 1_000,
      total_timeout: 250,
      max_retries: 0,
      evaluator: fn model, state, questions, options ->
        send(test_pid, {:evaluation, model, state, options})

        answers =
          Map.new(questions, fn {id, _question} ->
            {id, %{"type" => "boolean", "probability" => 0.9}}
          end)

        {:ok,
         %Response{
           id: "eval-test",
           model: "jev-latest",
           context: ReqLLM.Context.new(),
           object: answers,
           usage: %{}
         }}
      end
    )

    on_exit(fn ->
      Application.put_env(:zaimu_tomo, :ai_workflow, original_workflow)
      Application.put_env(:zaimu_tomo, :typesafe, original_config)

      if original_cloudflare do
        Application.put_env(:zaimu_tomo, :cloudflare, original_cloudflare)
      else
        Application.delete_env(:zaimu_tomo, :cloudflare)
      end

      if original_langfuse do
        Application.put_env(:zaimu_tomo, :langfuse, original_langfuse)
      else
        Application.delete_env(:zaimu_tomo, :langfuse)
      end
    end)
  end

  test "re-derives markdown from the row and persists the shadow result" do
    extracted_content = extracted_content_fixture_with_markdown()

    assert :ok =
             perform_job(Worker, %{
               extracted_content_id: extracted_content.id,
               currency_hint: "CHF",
               traceparent: nil
             })

    assert_received {:evaluation, "typesafe:jev-latest", state, options}
    assert state["ocr_markdown"] == "Invoice total: CHF 42.00"
    assert state["currency_hint"] == "CHF"
    assert options[:total_timeout] == 250
    assert options[:max_retries] == 0

    updated = ExtractedContentContext.get_by_id(extracted_content.id)
    assert updated.analysis["verification"]["status"] == "verified"
    assert updated.analysis["verification"]["typesafe_shadow"]["status"] == "verified"
  end

  test "a client failure writes a verification_failed shadow and returns :ok" do
    config = Application.fetch_env!(:zaimu_tomo, :typesafe)

    Application.put_env(
      :zaimu_tomo,
      :typesafe,
      Keyword.put(config, :evaluator, fn _model, _state, _questions, _options ->
        {:error, struct(ReqLLM.Error.API.Timeout, kind: :total, timeout: 250)}
      end)
    )

    extracted_content = extracted_content_fixture_with_markdown()

    log =
      capture_log(fn ->
        assert :ok =
                 perform_job(Worker, %{
                   extracted_content_id: extracted_content.id,
                   currency_hint: "CHF",
                   traceparent: nil
                 })
      end)

    assert log =~ "Shadow verification failed class=timeout"

    updated = ExtractedContentContext.get_by_id(extracted_content.id)

    assert updated.analysis["verification"]["typesafe_shadow"] == %{
             "status" => "verification_failed",
             "error" => "timeout"
           }
  end

  test "an unexpected raw body writes a markdown_unavailable shadow" do
    user = user_fixture()
    scope = user_scope_fixture(user)
    document = document_fixture(scope)

    extracted_content =
      extracted_content_fixture(document, user, %{
        raw_llm_response: %{"unexpected" => true},
        analysis: %{
          "verification" => %{"status" => "verified", "reason" => "All fields match."}
        }
      })

    assert :ok =
             perform_job(Worker, %{
               extracted_content_id: extracted_content.id,
               currency_hint: "CHF",
               traceparent: nil
             })

    refute_received {:evaluation, _model, _state, _options}

    updated = ExtractedContentContext.get_by_id(extracted_content.id)

    assert updated.analysis["verification"]["typesafe_shadow"] == %{
             "status" => "verification_failed",
             "error" => "markdown_unavailable"
           }
  end

  test "a missing content row cancels the job" do
    assert {:cancel, :extracted_content_deleted} =
             perform_job(Worker, %{
               extracted_content_id: -1,
               currency_hint: "CHF",
               traceparent: nil
             })

    refute_received {:evaluation, _model, _state, _options}
  end

  test "persists unexpected exceptions and logs a sanitized stacktrace" do
    config = Application.fetch_env!(:zaimu_tomo, :typesafe)

    Application.put_env(
      :zaimu_tomo,
      :typesafe,
      Keyword.put(config, :evaluator, fn model, state, questions, options ->
        SensitiveEvaluator.evaluate(model, state, questions, options)
      end)
    )

    extracted_content =
      extracted_content_fixture_with_markdown("OCR markdown must not appear in logs")

    log =
      capture_log(fn ->
        assert :ok =
                 perform_job(Worker, %{
                   extracted_content_id: extracted_content.id,
                   currency_hint: "CHF",
                   traceparent: nil
                 })
      end)

    assert log =~ "class=exception:Elixir.FunctionClauseError"
    assert log =~ "SensitiveEvaluator.evaluate/4"
    refute log =~ "OCR markdown must not appear in logs"
    refute log =~ "test-api-key"

    updated = ExtractedContentContext.get_by_id(extracted_content.id)

    assert updated.analysis["verification"]["typesafe_shadow"] == %{
             "status" => "verification_failed",
             "error" => "exception:Elixir.FunctionClauseError"
           }
  end

  test "links the job traceparent to the enqueue-time span and attaches it in perform" do
    original_extractor = :opentelemetry.get_text_map_extractor()
    original_injector = :opentelemetry.get_text_map_injector()
    :opentelemetry.set_text_map_propagator(:otel_propagator_trace_context)

    on_exit(fn ->
      :opentelemetry.set_text_map_extractor(original_extractor)
      :opentelemetry.set_text_map_injector(original_injector)
    end)

    test_pid = self()
    config = Application.fetch_env!(:zaimu_tomo, :typesafe)

    Application.put_env(
      :zaimu_tomo,
      :typesafe,
      Keyword.put(config, :evaluator, fn model, state, questions, options ->
        inside_trace_id =
          case :otel_tracer.current_span_ctx() do
            :undefined -> nil
            span_ctx -> :otel_span.hex_trace_id(span_ctx)
          end

        send(test_pid, {:evaluation, model, state, options})
        send(test_pid, {:inside_trace_id, inside_trace_id})

        answers =
          Map.new(questions, fn {id, _question} ->
            {id, %{"type" => "boolean", "probability" => 0.1}}
          end)

        {:ok,
         %Response{
           id: "eval-test",
           model: "jev-latest",
           context: ReqLLM.Context.new(),
           object: answers,
           usage: %{}
         }}
      end)
    )

    extracted_content = extracted_content_fixture_with_markdown()
    tracer = :otel_tracer_provider.get_tracer(:zaimu_tomo, "0.0.0", "")

    job =
      :otel_tracer.with_span(tracer, "test-enqueue", %{}, fn _span ->
        active_trace_id = :otel_span.hex_trace_id(:otel_tracer.current_span_ctx())

        assert {:ok, job} =
                 TypeSafeVerification.enqueue(%{
                   extracted_content_id: extracted_content.id,
                   currency_hint: "CHF"
                 })

        # Reload the job like production perform sees it: the freshly inserted
        # struct keeps atom-keyed args, the persisted row has string keys.
        persisted_job = Repo.get!(Oban.Job, job.id)
        traceparent = persisted_job.args["traceparent"]
        assert is_binary(traceparent)
        assert ["00", ^active_trace_id, _span_id, _flags] = String.split(traceparent, "-")
        persisted_job
      end)

    # The job runs later with no enqueue-time span active: the extracted
    # traceparent must reproduce the same trace id inside perform.
    assert :ok = perform_job(Worker, job.args)

    ["00", enqueued_trace_id, _span_id, _flags] = String.split(job.args["traceparent"], "-")
    assert_received {:inside_trace_id, ^enqueued_trace_id}
  end

  test "dispatches through Cloudflare Clef-2 when decision backend is cloudflare" do
    stub = :clef_shadow_worker_ok
    Req.Test.set_req_test_to_shared(%{})

    workflow = Application.fetch_env!(:zaimu_tomo, :ai_workflow)

    Application.put_env(
      :zaimu_tomo,
      :ai_workflow,
      Keyword.put(workflow, :decision, backend: "cloudflare")
    )

    Application.put_env(:zaimu_tomo, :typesafe, enabled: false)

    Application.put_env(:zaimu_tomo, :cloudflare,
      enabled: true,
      base_url: "https://api.cloudflare.test/client/v4",
      account_id: "acct-worker",
      api_token: "cf-worker-token",
      model: "clef-2",
      review_threshold: 0.55,
      max_retries: 0,
      req_options: [plug: {Req.Test, stub}]
    )

    Req.Test.expect(stub, fn conn ->
      assert conn.request_path == "/client/v4/accounts/acct-worker/ai/run/@cf/cloudflare/clef-2"
      req = conn |> Req.Test.raw_body() |> Jason.decode!()
      assert req["model"] == "clef-2"

      answers =
        Map.new(req["questions"], fn {id, _spec} ->
          prob = if id == "amount_supported", do: 0.30, else: 0.96
          {id, %{"type" => "noul", "noul" => prob}}
        end)

      conn
      |> Plug.Conn.put_resp_content_type("application/json")
      |> Plug.Conn.send_resp(
        200,
        Jason.encode!(%{
          "success" => true,
          "result" => %{
            "model" => "clef-2",
            "answers" => answers,
            "usage" => %{"input_tokens" => 310, "output_tokens" => 0}
          },
          "errors" => [],
          "messages" => []
        })
      )
    end)

    extracted_content = extracted_content_fixture_with_markdown()

    assert :ok =
             perform_job(Worker, %{
               extracted_content_id: extracted_content.id,
               currency_hint: "CHF",
               traceparent: nil
             })

    updated = ExtractedContentContext.get_by_id(extracted_content.id)
    shadow = updated.analysis["verification"]["typesafe_shadow"]

    assert shadow["status"] == "needs_review"
    assert shadow["model"] == "clef-2"
    assert shadow["review_threshold"] == 0.55
    assert shadow["field_issues"] == "amount_to_pay_cents"
    assert shadow["max_error_probability"] == 0.7
  end

  test "formats Cloudflare API error codes cleanly and no-ops when Cloudflare is disabled" do
    stub = :clef_shadow_worker_err
    Req.Test.set_req_test_to_shared(%{})

    workflow = Application.fetch_env!(:zaimu_tomo, :ai_workflow)

    Application.put_env(
      :zaimu_tomo,
      :ai_workflow,
      Keyword.put(workflow, :decision, backend: "cloudflare")
    )

    Application.put_env(:zaimu_tomo, :typesafe, enabled: false)

    Application.put_env(:zaimu_tomo, :cloudflare,
      enabled: true,
      base_url: "https://api.cloudflare.test/client/v4",
      account_id: "acct-worker",
      api_token: "cf-worker-token",
      max_retries: 0,
      req_options: [plug: {Req.Test, stub}]
    )

    Req.Test.expect(stub, fn conn ->
      conn
      |> Plug.Conn.put_resp_content_type("application/json")
      |> Plug.Conn.send_resp(
        200,
        Jason.encode!(%{
          "success" => false,
          "errors" => [%{"code" => 5006, "message" => "invalid model"}]
        })
      )
    end)

    extracted_content = extracted_content_fixture_with_markdown()

    log =
      capture_log(fn ->
        assert :ok =
                 perform_job(Worker, %{
                   extracted_content_id: extracted_content.id,
                   currency_hint: "CHF",
                   traceparent: nil
                 })
      end)

    assert log =~ "class=cloudflare_error:5006"

    updated = ExtractedContentContext.get_by_id(extracted_content.id)

    assert updated.analysis["verification"]["typesafe_shadow"] == %{
             "status" => "verification_failed",
             "error" => "cloudflare_error:5006"
           }

    # Disabled Cloudflare leaves the row untouched without issuing HTTP calls.
    Application.put_env(:zaimu_tomo, :cloudflare, enabled: false)
    untouched = extracted_content_fixture_with_markdown()

    assert :ok =
             perform_job(Worker, %{
               extracted_content_id: untouched.id,
               currency_hint: "CHF",
               traceparent: nil
             })

    reloaded = ExtractedContentContext.get_by_id(untouched.id)
    refute Map.has_key?(reloaded.analysis["verification"], "typesafe_shadow")
  end

  test "a Clef body trickling past total_timeout persists a fail-open timeout shadow" do
    # Every chunk lands well inside receive_timeout; the full body takes ~2.4 s.
    base_url =
      ZaimuTomo.TrickleBodyPlug.start!(
        &start_supervised!/1,
        %{"success" => true, "result" => %{"model" => "clef-2", "answers" => %{}}},
        chunks: 8,
        interval_ms: 300
      )

    workflow = Application.fetch_env!(:zaimu_tomo, :ai_workflow)

    Application.put_env(
      :zaimu_tomo,
      :ai_workflow,
      Keyword.put(workflow, :decision, backend: "cloudflare")
    )

    Application.put_env(:zaimu_tomo, :typesafe, enabled: false)

    Application.put_env(:zaimu_tomo, :cloudflare,
      enabled: true,
      base_url: base_url,
      account_id: "acct-worker",
      api_token: "cf-worker-token",
      receive_timeout: 5_000,
      total_timeout: 400,
      max_retries: 1
    )

    extracted_content = extracted_content_fixture_with_markdown()
    started_ms = System.monotonic_time(:millisecond)

    log =
      capture_log(fn ->
        assert :ok =
                 perform_job(Worker, %{
                   extracted_content_id: extracted_content.id,
                   currency_hint: "CHF",
                   traceparent: nil
                 })
      end)

    assert System.monotonic_time(:millisecond) - started_ms < 1_200
    assert log =~ "Shadow verification failed class=timeout"

    updated = ExtractedContentContext.get_by_id(extracted_content.id)

    assert updated.analysis["verification"]["typesafe_shadow"] == %{
             "status" => "verification_failed",
             "error" => "timeout"
           }
  end

  test "timeout/1 caps execution based on the active backend total_timeout" do
    assert Worker.timeout(%Oban.Job{}) == 250 + :timer.seconds(15)

    workflow = Application.fetch_env!(:zaimu_tomo, :ai_workflow)

    Application.put_env(
      :zaimu_tomo,
      :ai_workflow,
      Keyword.put(workflow, :decision, backend: "cloudflare")
    )

    Application.put_env(:zaimu_tomo, :cloudflare, total_timeout: 4_000)
    assert Worker.timeout(%Oban.Job{}) == 4_000 + :timer.seconds(15)
  end

  defp extracted_content_fixture_with_markdown(markdown \\ "Invoice total: CHF 42.00") do
    user = user_fixture()
    scope = user_scope_fixture(user)
    document = document_fixture(scope)

    extracted_content_fixture(document, user, %{
      raw_llm_response: %{"pages" => [%{"markdown" => markdown}]},
      analysis: %{
        "verification" => %{"status" => "verified", "reason" => "All fields match."}
      }
    })
  end
end
