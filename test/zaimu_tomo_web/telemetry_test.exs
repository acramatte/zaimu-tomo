defmodule ZaimuTomoWeb.TelemetryTest do
  use ZaimuTomo.DataCase, async: false

  import Telemetry.Metrics
  import ZaimuTomo.AccountsFixtures
  import ZaimuTomo.DocumentsFixtures
  import ZaimuTomo.FinancialAccountsFixtures
  import ZaimuTomo.StatementsFixtures

  alias ZaimuTomo.Accounts.Scope
  alias ZaimuTomo.DocumentProcessing
  alias ZaimuTomo.DocumentProcessing.DocumentOCR
  alias ZaimuTomo.LLMClient
  alias ZaimuTomo.Statements
  alias ZaimuTomo.Storage
  alias ZaimuTomoWeb.Telemetry
  alias ZaimuTomoWeb.Telemetry.MetricsHistory

  describe "MetricsHistory" do
    test "keeps the latest buffer_size datapoints per label oldest-first and caps distinct labels" do
      metric =
        summary("test.history.duration",
          tags: [:outcome],
          unit: {:native, :millisecond}
        )

      server_name = :"metrics_history_test_#{System.unique_integer([:positive])}"

      start_supervised!(
        {MetricsHistory, name: server_name, metrics: [metric], buffer_size: 3, max_labels: 2}
      )

      for idx <- 1..5 do
        :telemetry.execute(
          [:test, :history],
          %{duration: System.convert_time_unit(idx, :millisecond, :native)},
          %{outcome: :ok}
        )
      end

      for idx <- 1..2 do
        :telemetry.execute(
          [:test, :history],
          %{duration: System.convert_time_unit(idx * 10, :millisecond, :native)},
          %{outcome: :error}
        )
      end

      # Third distinct label exceeds max_labels: 2 and must be ignored.
      :telemetry.execute(
        [:test, :history],
        %{duration: System.convert_time_unit(99, :millisecond, :native)},
        %{outcome: :ignored}
      )

      history = MetricsHistory.metrics_history(metric, server_name)

      ok_values =
        history
        |> Enum.filter(&(&1.label == "ok"))
        |> Enum.map(& &1.measurement)

      error_values =
        history
        |> Enum.filter(&(&1.label == "error"))
        |> Enum.map(& &1.measurement)

      ignored_values =
        history
        |> Enum.filter(&(&1.label == "ignored"))
        |> Enum.map(& &1.measurement)

      assert ok_values == [3.0, 4.0, 5.0]
      assert error_values == [10.0, 20.0]
      assert ignored_values == []
      assert MetricsHistory.metrics_history(metric, :nonexistent_metrics_history_server) == []
    end

    test "re-attaches telemetry handlers cleanly after an ungraceful :kill restart" do
      metric = summary("test.restart.duration", unit: {:native, :millisecond})
      server_name = :"metrics_history_restart_#{System.unique_integer([:positive])}"

      pid = start_supervised!({MetricsHistory, name: server_name, metrics: [metric]})
      ref = Process.monitor(pid)
      Process.exit(pid, :kill)
      assert_receive {:DOWN, ^ref, :process, ^pid, :killed}

      # Wait for the ExUnit supervisor to bring the named GenServer back up.
      restarted_pid =
        Enum.find_value(1..50, fn _ ->
          case Process.whereis(server_name) do
            new_pid when is_pid(new_pid) and new_pid != pid -> new_pid
            _ -> Process.sleep(10) && nil
          end
        end)

      assert is_pid(restarted_pid)

      :telemetry.execute(
        [:test, :restart],
        %{duration: System.convert_time_unit(7, :millisecond, :native)},
        %{}
      )

      assert [%{measurement: 7.0}] = MetricsHistory.metrics_history(metric, server_name)
    end
  end

  describe "dispatch_operational_metrics/0" do
    test "emits stuck document count and clears it once a live OCR job is enqueued" do
      test_pid = self()
      handler_id = "telemetry-operational-test-#{System.unique_integer([:positive])}"

      :ok =
        :telemetry.attach(
          handler_id,
          [:zaimu_tomo, :documents, :stuck],
          fn event, measurements, metadata, _config ->
            send(test_pid, {:telemetry_event, event, measurements, metadata})
          end,
          nil
        )

      on_exit(fn -> :telemetry.detach(handler_id) end)

      scope = Scope.for_user(user_fixture())

      stuck_doc =
        document_fixture(scope, %{
          filename: "stuck.pdf",
          object_key: "documents/stuck-#{System.unique_integer([:positive])}.pdf"
        })

      other_doc =
        document_fixture(scope, %{
          filename: "queued.pdf",
          object_key: "documents/queued-#{System.unique_integer([:positive])}.pdf"
        })

      {:ok, _job} =
        other_doc
        |> DocumentProcessing.ocr_job("CHF", nil)
        |> Oban.insert()

      assert :ok = Telemetry.dispatch_operational_metrics()
      assert_received {:telemetry_event, [:zaimu_tomo, :documents, :stuck], %{count: 1}, %{}}

      # Enqueueing a job for the stuck doc clears the stuck gauge on the next poll
      {:ok, _job} =
        stuck_doc
        |> DocumentProcessing.ocr_job("CHF", nil)
        |> Oban.insert()

      assert :ok = Telemetry.dispatch_operational_metrics()
      assert_received {:telemetry_event, [:zaimu_tomo, :documents, :stuck], %{count: 0}, %{}}
    end
  end

  describe "dispatch_os_mon_metrics/0" do
    test "emits host memory and root disk gauges (and CPU load when supported)" do
      test_pid = self()
      handler_id = "telemetry-os-mon-test-#{System.unique_integer([:positive])}"

      :ok =
        :telemetry.attach_many(
          handler_id,
          [
            [:zaimu_tomo, :os_mon, :cpu],
            [:zaimu_tomo, :os_mon, :memory],
            [:zaimu_tomo, :os_mon, :disk]
          ],
          fn event, measurements, metadata, _config ->
            send(test_pid, {:telemetry_event, event, measurements, metadata})
          end,
          nil
        )

      on_exit(fn -> :telemetry.detach(handler_id) end)

      assert :ok = Telemetry.dispatch_os_mon_metrics()

      assert_received {:telemetry_event, [:zaimu_tomo, :os_mon, :memory],
                       %{used_bytes: used_bytes, used_percent: mem_pct}, %{}}

      assert is_integer(used_bytes) and used_bytes >= 0
      assert is_float(mem_pct) and mem_pct >= 0.0 and mem_pct <= 100.0

      assert_received {:telemetry_event, [:zaimu_tomo, :os_mon, :disk], %{used_percent: disk_pct},
                       %{}}

      assert is_number(disk_pct) and disk_pct >= 0 and disk_pct <= 100

      if match?({:unix, :linux}, :os.type()) do
        assert_received {:telemetry_event, [:zaimu_tomo, :os_mon, :cpu],
                         %{load1: load1, load5: load5}, %{}}

        assert is_float(load1) and load1 >= 0.0
        assert is_float(load5) and load5 >= 0.0
      end
    end
  end

  describe "domain telemetry spans" do
    test "Storage emits bounded operation and outcome metadata without object keys" do
      test_pid = self()
      handler_id = "telemetry-storage-test-#{System.unique_integer([:positive])}"

      :ok =
        :telemetry.attach(
          handler_id,
          [:zaimu_tomo, :storage, :stop],
          fn event, measurements, metadata, _config ->
            send(test_pid, {:telemetry_event, event, measurements, metadata})
          end,
          nil
        )

      on_exit(fn -> :telemetry.detach(handler_id) end)

      key = "documents/telemetry-#{System.unique_integer([:positive])}.pdf"
      assert {:ok, ^key} = Storage.put_object(key, "pdf-bytes")
      assert {:ok, "pdf-bytes"} = Storage.read_object(key)
      assert {:error, :not_found} = Storage.head_object("documents/does-not-exist.pdf")
      assert :ok = Storage.delete_object(key)

      assert_received {:telemetry_event, [:zaimu_tomo, :storage, :stop], %{duration: d1},
                       %{operation: :put, outcome: :ok} = meta1}

      assert is_integer(d1) and d1 >= 0
      refute Map.has_key?(meta1, :key)

      assert_received {:telemetry_event, [:zaimu_tomo, :storage, :stop], _,
                       %{operation: :read, outcome: :ok}}

      assert_received {:telemetry_event, [:zaimu_tomo, :storage, :stop], _,
                       %{operation: :head, outcome: :not_found}}

      assert_received {:telemetry_event, [:zaimu_tomo, :storage, :stop], _,
                       %{operation: :delete, outcome: :ok}}
    end

    test "DocumentOCR emits [:zaimu_tomo, :ocr, :stop] with bounded error class on failure" do
      test_pid = self()
      handler_id = "telemetry-ocr-test-#{System.unique_integer([:positive])}"

      :ok =
        :telemetry.attach(
          handler_id,
          [:zaimu_tomo, :ocr, :stop],
          fn event, measurements, metadata, _config ->
            send(test_pid, {:telemetry_event, event, measurements, metadata})
          end,
          nil
        )

      on_exit(fn -> :telemetry.detach(handler_id) end)

      assert {:error, {:ocr_upload_failed, :enoent}} =
               DocumentOCR.process("/tmp/definitely-missing-file-#{System.unique_integer()}.pdf")

      assert_received {:telemetry_event, [:zaimu_tomo, :ocr, :stop], %{duration: duration},
                       %{outcome: :error, error_class: :permanent}}

      assert is_integer(duration) and duration >= 0
    end

    test "LLMClient emits [:zaimu_tomo, :llm, :stop] with error_class and excludes prompt fetch failures" do
      test_pid = self()
      handler_id = "telemetry-llm-test-#{System.unique_integer([:positive])}"
      stub_name = :"llm_telemetry_stub_#{System.unique_integer([:positive])}"

      original_workflow = Application.fetch_env!(:zaimu_tomo, :ai_workflow)
      original_ollama = Application.fetch_env!(:zaimu_tomo, :ollama)
      original_langfuse = Application.fetch_env!(:zaimu_tomo, :langfuse)

      on_exit(fn ->
        :telemetry.detach(handler_id)
        Application.put_env(:zaimu_tomo, :ai_workflow, original_workflow)
        Application.put_env(:zaimu_tomo, :ollama, original_ollama)
        Application.put_env(:zaimu_tomo, :langfuse, original_langfuse)
      end)

      :ok =
        :telemetry.attach_many(
          handler_id,
          [[:zaimu_tomo, :llm, :start], [:zaimu_tomo, :llm, :stop]],
          fn event, measurements, metadata, _config ->
            send(test_pid, {:telemetry_event, event, measurements, metadata})
          end,
          nil
        )

      Req.Test.stub(stub_name, fn conn ->
        Plug.Conn.send_resp(conn, 503, "overloaded")
      end)

      Application.put_env(:zaimu_tomo, :ai_workflow,
        extractor: [backend: :ollama, model: "test-extractor"],
        verifier: [backend: :ollama, model: "test-verifier"]
      )

      Application.put_env(:zaimu_tomo, :ollama,
        provider: :ollama,
        base_url: "http://localhost:11434/v1",
        api_key: nil,
        req_options: [plug: {Req.Test, stub_name}, retry: false]
      )

      # LANGFUSE_* env vars enable Langfuse at runtime; use the local prompts.
      Application.put_env(:zaimu_tomo, :langfuse, enabled: false, environment: "test")

      assert {:error, {:llm_request_failed, %{status: 503}}} =
               LLMClient.extract_invoice_with_meta("Invoice text", "CHF")

      assert_received {:telemetry_event, [:zaimu_tomo, :llm, :start], _,
                       %{operation: :extract_invoice, backend: :ollama, model: "test-extractor"}}

      assert_received {:telemetry_event, [:zaimu_tomo, :llm, :stop], %{duration: duration},
                       %{
                         operation: :extract_invoice,
                         backend: :ollama,
                         model: "test-extractor",
                         outcome: :error,
                         error_class: :transient
                       }}

      assert is_integer(duration) and duration >= 0

      # Prompt-fetch failures happen before the LLM span starts and must not emit LLM telemetry.
      Application.put_env(:zaimu_tomo, :langfuse,
        enabled: true,
        environment: "test",
        public_key: "pk-test",
        secret_key: "sk-test",
        base_url: "http://localhost:9999",
        prompt_fetcher: fn _name -> {:error, {:prompt_fetch_failed, 503}} end
      )

      assert {:error, :prompt_fetcher_failed} =
               LLMClient.extract_invoice_with_meta("Invoice text", "CHF")

      refute_received {:telemetry_event, [:zaimu_tomo, :llm, :start], _, _}
      refute_received {:telemetry_event, [:zaimu_tomo, :llm, :stop], _, _}
    end

    test "Statements.reconcile/2 emits start and stop span events with workload size metrics" do
      test_pid = self()
      handler_id = "telemetry-reconcile-test-#{System.unique_integer([:positive])}"

      :ok =
        :telemetry.attach_many(
          handler_id,
          [[:zaimu_tomo, :reconcile, :start], [:zaimu_tomo, :reconcile, :stop]],
          fn event, measurements, metadata, _config ->
            send(test_pid, {:telemetry_event, event, measurements, metadata})
          end,
          nil
        )

      on_exit(fn -> :telemetry.detach(handler_id) end)

      scope = Scope.for_user(user_fixture())
      account = financial_account_fixture(scope, %{account_type: :current, currency: "CHF"})
      statement = statement_fixture(scope, account)

      put_extraction(statement, %{currency: "CHF"}, [
        {~D[2026-10-10], "Coffee Shop", -1250}
      ])

      result = Statements.reconcile(scope, [statement.id])
      assert Map.has_key?(result, statement.id)

      assert_received {:telemetry_event, [:zaimu_tomo, :reconcile, :start], _, %{}}

      assert_received {:telemetry_event, [:zaimu_tomo, :reconcile, :stop],
                       %{
                         duration: duration,
                         statement_count: 1,
                         group_line_count: 1,
                         amount_key_count: 1
                       }, %{}}

      assert is_integer(duration) and duration >= 0
    end
  end
end
