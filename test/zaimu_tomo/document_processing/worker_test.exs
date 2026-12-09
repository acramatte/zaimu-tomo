defmodule ZaimuTomo.DocumentProcessing.WorkerTest do
  use ZaimuTomo.DataCase, async: false
  use Oban.Testing, repo: ZaimuTomo.Repo

  alias ZaimuTomo.DocumentProcessing.ExtractedContent.ExtractedContent
  alias ZaimuTomo.DocumentProcessing.ExtractedContentContext
  alias ZaimuTomo.DocumentProcessing.ExtractedData
  alias ZaimuTomo.DocumentProcessing.VerificationJob
  alias ZaimuTomo.DocumentProcessing.Worker
  alias ZaimuTomo.Documents.Document
  alias ZaimuTomo.Repo
  alias ZaimuTomo.Review.ReviewDecision
  import ZaimuTomo.AccountsFixtures, only: [user_fixture: 0, user_scope_fixture: 1]
  import Bitwise, only: [band: 2]

  defmodule TemporaryFileStorage do
    @behaviour ZaimuTomo.Storage.Adapter

    @impl true
    def put_object(key, _body, _config), do: {:ok, key}

    @impl true
    def get_object(_key, destination, config) do
      send(
        Keyword.fetch!(config, :test_pid),
        {:document_downloaded, destination, File.stat!(destination),
         File.stat!(Path.dirname(destination))}
      )

      File.write(destination, "invoice bytes")
      {:ok, destination}
    end

    @impl true
    def delete_object(_key, _config), do: :ok

    @impl true
    def read_object(_key, _config), do: {:error, :not_found}

    @impl true
    def head_object(_key, _config), do: :ok
  end

  describe "run/1" do
    test "downloads the object to a private temporary file and removes it after OCR" do
      storage_config = Application.fetch_env!(:zaimu_tomo, :storage)
      mistral_config = Application.fetch_env!(:zaimu_tomo, :mistral)
      langfuse_config = Application.get_env(:zaimu_tomo, :langfuse)

      Application.put_env(:zaimu_tomo, :storage,
        adapter: TemporaryFileStorage,
        test_pid: self()
      )

      Application.put_env(:zaimu_tomo, :mistral, Keyword.put(mistral_config, :api_key, nil))
      Application.put_env(:zaimu_tomo, :langfuse, enabled: false, environment: "test")

      on_exit(fn ->
        Application.put_env(:zaimu_tomo, :storage, storage_config)
        Application.put_env(:zaimu_tomo, :mistral, mistral_config)

        if langfuse_config do
          Application.put_env(:zaimu_tomo, :langfuse, langfuse_config)
        else
          Application.delete_env(:zaimu_tomo, :langfuse)
        end
      end)

      user = user_fixture()
      scope = user_scope_fixture(user)
      document = document_fixture(scope, %{object_key: "documents/invoice.pdf"})

      assert {:error, {:ocr_upload_failed, "Missing Mistral API key"}} =
               Worker.run(%{
                 document: document,
                 currency_hint: "CHF",
                 supersedes_extraction_id: nil
               })

      assert_receive {:document_downloaded, temporary_path, file_stat, directory_stat}
      assert band(file_stat.mode, 0o777) == 0o600
      assert band(directory_stat.mode, 0o777) == 0o700
      refute File.exists?(temporary_path)
    end
  end

  describe "persist_and_emit_success/3" do
    test "includes user_id from document in extracted content and stores raw response" do
      user = user_fixture()
      scope = user_scope_fixture(user)
      document = document_fixture(scope, %{})

      extracted_data = %ExtractedData{
        amount_to_pay_cents: 1000,
        invoice_date: "2024-01-15",
        invoice_number: "INV-001",
        currency: "USD",
        reason_for_payment: "Test payment",
        issuer: "Test Issuer"
      }

      raw_llm_response = %{"amount_to_pay_cents" => 1000, "issuer" => "Test Issuer"}

      {:ok, content} =
        Worker.persist_and_emit_success(
          document,
          extracted_data,
          raw_llm_response,
          nil,
          "CHF",
          %{}
        )

      assert content.user_id == user.id
      assert content.document_id == document.id
      assert content.status == "success"
      assert content.raw_llm_response == raw_llm_response
      assert content.trace_id == nil
    end

    test "persists the Langfuse trace id when provided" do
      user = user_fixture()
      scope = user_scope_fixture(user)
      document = document_fixture(scope, %{})

      extracted_data = %ExtractedData{
        amount_to_pay_cents: 1000,
        invoice_date: "2024-01-15",
        invoice_number: "INV-001",
        currency: "USD",
        reason_for_payment: "Test payment",
        issuer: "Test Issuer"
      }

      {:ok, content} =
        Worker.persist_and_emit_success(
          document,
          extracted_data,
          %{},
          "abc123def456abc123def456abc123def4",
          "CHF",
          %{}
        )

      assert content.trace_id == "abc123def456abc123def456abc123def4"
    end

    test "persists extraction provenance in analysis without copying the redacted fingerprint" do
      user = user_fixture()
      scope = user_scope_fixture(user)
      sha = String.duplicate("a", 64)
      document = document_fixture(scope, %{content_sha256: sha})

      raw_ocr = %{"model" => "mistral-ocr-2505", "pages" => [%{"markdown" => "CHF 42.00"}]}

      extraction_meta = %{
        "extractor_model" => "ibm-granite/granite-4.2-8b",
        "extractor_backend" => "nousresearch",
        "prompt_version" => 2
      }

      {:ok, content} =
        Worker.persist_and_emit_success(
          document,
          extracted_data(),
          raw_ocr,
          nil,
          "CHF",
          extraction_meta,
          nil
        )

      assert content.analysis["extraction"] == %{
               "currency_hint" => "CHF",
               "ocr_model" => "mistral-ocr-2505",
               "extractor_model" => "ibm-granite/granite-4.2-8b",
               "extractor_backend" => "nousresearch",
               "prompt_version" => 2
             }

      refute Map.has_key?(content.analysis["extraction"], "source_content_sha256")

      document_without_model = document_fixture(scope, %{content_sha256: nil})

      {:ok, fallback_content} =
        Worker.persist_and_emit_success(
          document_without_model,
          extracted_data(),
          %{"pages" => []},
          nil,
          "EUR",
          %{}
        )

      assert fallback_content.analysis["extraction"] == %{
               "currency_hint" => "EUR"
             }
    end

    test "saves the verification as pending and enqueues one VerificationJob for the row" do
      scope = user_scope_fixture(user_fixture())
      document = document_fixture(scope, %{})

      {:ok, content} =
        Worker.persist_and_emit_success(
          document,
          extracted_data(),
          %{"pages" => []},
          nil,
          "CHF",
          %{}
        )

      assert content.verification_status == "pending"
      refute Map.has_key?(content.analysis["verification"], "status")

      assert [job] = all_enqueued(worker: VerificationJob)
      assert job.args["extracted_content_id"] == content.id
      assert job.args["document_id"] == document.id
      assert job.queue == "documents"
    end

    test "a refused verification job insert commits the extraction as verification_failed" do
      scope = user_scope_fixture(user_fixture())
      document = document_fixture(scope, %{})

      # The job insert fails in the database with a constraint Oban's job
      # changeset declares, so it comes back as a changeset error.
      fail_inserts!("oban_jobs", Oban.Job.new(%{}, worker: "X"), :max_attempts)

      {:ok, content} =
        Worker.persist_and_emit_success(
          document,
          extracted_data(),
          %{"pages" => []},
          nil,
          "CHF",
          %{}
        )

      content = ExtractedContentContext.get_by_id(content.id)
      assert content.verification_status == "verification_failed"
      assert content.analysis["verification"]["error"] == "enqueue_failed"

      assert Repo.get_by!(ReviewDecision, extracted_content_id: content.id).review_status ==
               "pending"
    end

    test "persists first and enqueues the TypeSafe shadow job with the currency hint" do
      original_typesafe = Application.fetch_env!(:zaimu_tomo, :typesafe)

      Application.put_env(:zaimu_tomo, :typesafe,
        enabled: true,
        api_key: "test-api-key",
        model: "jev-latest",
        review_threshold: 0.7
      )

      on_exit(fn -> Application.put_env(:zaimu_tomo, :typesafe, original_typesafe) end)

      user = user_fixture()
      scope = user_scope_fixture(user)
      document = document_fixture(scope, %{})

      extracted_data = %ExtractedData{
        amount_to_pay_cents: 4200,
        invoice_date: "2026-05-08",
        invoice_number: "INV-42",
        currency: "CHF",
        reason_for_payment: "Consulting services",
        issuer: "Example Ltd"
      }

      assert {:ok, content} =
               Worker.persist_and_emit_success(
                 document,
                 extracted_data,
                 %{"pages" => []},
                 nil,
                 "CHF",
                 %{}
               )

      # Persisted first; the shadow is written when the job runs, not at
      # enqueue time (jobs are manual in tests).
      refute Map.has_key?(content.analysis["verification"], "typesafe_shadow")

      assert_enqueued(
        worker: ZaimuTomo.TypeSafeVerification.Worker,
        args: %{currency_hint: "CHF"}
      )
    end
  end

  describe "persist_and_emit_failure/2" do
    test "persists failed OCR attempts without extracted invoice data" do
      user = user_fixture()
      scope = user_scope_fixture(user)
      document = document_fixture(scope, %{})

      assert {:ok, content} =
               Worker.persist_and_emit_failure(
                 document,
                 {:ocr_upload_failed, "Missing Mistral API key"}
               )

      assert content.user_id == user.id
      assert content.document_id == document.id
      assert content.status == "failed"
      assert content.extracted_data.amount_to_pay_cents == nil
      assert content.extracted_data.invoice_date == nil
      assert content.error_details["type"] == "ocr_upload_failed"
      assert content.error_details["message"] == "Missing Mistral API key"
    end

    test "persists a failed review when the error reason exceeds the review notes limit" do
      user = user_fixture()
      scope = user_scope_fixture(user)
      document = document_fixture(scope, %{})

      assert {:ok, content} =
               Worker.persist_and_emit_failure(
                 document,
                 {:llm_request_failed,
                  %{status: nil, reason: String.duplicate("connection refused ", 100)}}
               )

      review_decision = Repo.get_by!(ReviewDecision, extracted_content_id: content.id)

      assert review_decision.review_notes ==
               "Automatically marked as failed: llm_request_failed"
    end
  end

  describe "terminal-write serialization" do
    test "a stale expected extraction id makes the success persist write no second row" do
      user = user_fixture()
      scope = user_scope_fixture(user)
      document = document_fixture(scope, %{})
      {:ok, stale} = insert_failed_extraction(document)
      {:ok, _newer} = insert_failed_extraction(document)

      ZaimuTomo.DocumentProcessing.subscribe_events(scope)

      assert {:error, :already_processed} =
               Worker.persist_and_emit_success(
                 document,
                 extracted_data(),
                 %{},
                 nil,
                 "CHF",
                 %{},
                 stale.id
               )

      assert Repo.aggregate(ExtractedContent, :count) == 2
      refute_received %{status: :completed}
    end

    test "a stale expected extraction id makes the failure persist write no second row" do
      user = user_fixture()
      scope = user_scope_fixture(user)
      document = document_fixture(scope, %{})
      {:ok, stale} = insert_failed_extraction(document)
      {:ok, _newer} = insert_failed_extraction(document)

      ZaimuTomo.DocumentProcessing.subscribe_events(scope)

      assert {:error, :already_processed} =
               Worker.persist_and_emit_failure(document, {:ocr_upload_failed, :enoent}, stale.id)

      assert Repo.aggregate(ExtractedContent, :count) == 2
      refute_received %{status: :failed}
    end

    test "the expected latest extraction id lets the terminal write proceed" do
      user = user_fixture()
      scope = user_scope_fixture(user)
      document = document_fixture(scope, %{})
      {:ok, expected} = insert_failed_extraction(document)

      assert {:ok, content} =
               Worker.persist_and_emit_failure(
                 document,
                 {:ocr_upload_failed, :enoent},
                 expected.id
               )

      assert content.status == "failed"
      assert Repo.aggregate(ExtractedContent, :count) == 2
    end

    test "a deleted document makes the terminal write a :document_deleted no-op" do
      user = user_fixture()
      scope = user_scope_fixture(user)
      document = document_fixture(scope, %{})
      {:ok, _} = Repo.delete(document)

      assert {:error, :document_deleted} =
               Worker.persist_and_emit_failure(document, {:ocr_upload_failed, :enoent}, nil)

      assert Repo.aggregate(ExtractedContent, :count) == 0
    end
  end

  describe "tenant isolation of processing events" do
    test "a user only receives their own success and failure events" do
      owner = user_scope_fixture(user_fixture())
      other = user_scope_fixture(user_fixture())
      document = document_fixture(owner, %{})
      failing_document = document_fixture(owner, %{})

      # Subscribe from a separate process as the other user so the test
      # process receives only the owner's events.
      parent = self()

      spawn_link(fn ->
        ZaimuTomo.DocumentProcessing.subscribe_events(other)
        send(parent, :spy_ready)

        receive do
          message -> send(parent, {:spy_received, message})
        after
          500 -> :ok
        end
      end)

      assert_receive :spy_ready
      ZaimuTomo.DocumentProcessing.subscribe_events(owner)

      assert {:ok, _} =
               Worker.persist_and_emit_success(
                 document,
                 extracted_data(),
                 %{},
                 nil,
                 "CHF",
                 %{},
                 nil
               )

      assert_receive %{status: :completed, user_id: owner_id}
      assert owner_id == owner.user.id

      assert {:ok, _} =
               Worker.persist_and_emit_failure(
                 failing_document,
                 {:ocr_upload_failed, :enoent},
                 nil
               )

      assert_receive %{status: :failed, user_id: ^owner_id}

      refute_receive {:spy_received, _}, 600
    end
  end

  describe "document evidence persistence and savepoint exception safety" do
    test "persists OCR text and excerpts on extraction success" do
      scope = user_scope_fixture(user_fixture())
      document = document_fixture(scope, %{})

      raw_ocr = %{
        "model" => "mistral-ocr-2505",
        "pages" => [%{"index" => 0, "markdown" => "Invoice #101 total CHF 42.00"}]
      }

      assert {:ok, content} =
               Worker.persist_and_emit_success(
                 document,
                 extracted_data(),
                 raw_ocr,
                 nil,
                 "CHF",
                 %{}
               )

      assert {:ok, doc_text} = ZaimuTomo.DocumentEvidence.fetch_text(scope, document.id)
      assert doc_text.extracted_content_id == content.id
      assert doc_text.body == "Invoice #101 total CHF 42.00"
      assert length(doc_text.excerpts) == 1
      refute_enqueued(worker: ZaimuTomo.DocumentIntelligence.Worker)

      prev = Application.get_env(:zaimu_tomo, :document_intelligence_enabled, false)
      Application.put_env(:zaimu_tomo, :document_intelligence_enabled, true)
      on_exit(fn -> Application.put_env(:zaimu_tomo, :document_intelligence_enabled, prev) end)

      doc_enabled = document_fixture(scope, %{filename: "enabled.pdf"})

      assert {:ok, _} =
               Worker.persist_and_emit_success(
                 doc_enabled,
                 extracted_data(),
                 raw_ocr,
                 nil,
                 "CHF",
                 %{}
               )

      assert_enqueued(
        worker: ZaimuTomo.DocumentIntelligence.Worker,
        args: %{document_id: doc_enabled.id, user_id: scope.user.id}
      )
    end

    test "persists OCR text when invoice extraction fails after OCR succeeded, and skips when OCR itself failed" do
      scope = user_scope_fixture(user_fixture())
      letter = document_fixture(scope, %{filename: "tax-letter.pdf"})
      broken = document_fixture(scope, %{filename: "broken.pdf"})

      raw_ocr = %{
        "model" => "mistral-ocr-2505",
        "pages" => [
          %{"index" => 0, "markdown" => "Steueramt Zürich — Definitive Veranlagung 2025"}
        ]
      }

      assert {:ok, failed_after_ocr} =
               Worker.persist_and_emit_failure(
                 letter,
                 {:validation_failed, %{amount_to_pay_cents: ["can't be blank"]}},
                 nil,
                 raw_ocr_response: raw_ocr
               )

      assert failed_after_ocr.status == "failed"
      assert {:ok, doc_text} = ZaimuTomo.DocumentEvidence.fetch_text(scope, letter.id)
      assert doc_text.extracted_content_id == failed_after_ocr.id
      assert doc_text.body =~ "Definitive Veranlagung 2025"

      assert {:ok, _failed_before_ocr} =
               Worker.persist_and_emit_failure(broken, {:ocr_upload_failed, :enoent})

      assert {:error, :not_found} = ZaimuTomo.DocumentEvidence.fetch_text(scope, broken.id)
    end

    test "commits extraction and review decision even if evidence persistence raises or aborts a Postgres query" do
      scope = user_scope_fixture(user_fixture())
      doc_pg_err = document_fixture(scope, %{filename: "pg-err.pdf"})
      doc_raise = document_fixture(scope, %{filename: "raise.pdf"})

      raw_ocr = %{
        "model" => "mistral-ocr-2505",
        "pages" => [%{"index" => 0, "markdown" => "Invoice #102 total CHF 99.00"}]
      }

      # 1. Real Postgrex exception raised inside DocumentEvidence.persist_from_ocr_response/2
      #    (aborts the PostgreSQL subtransaction; savepoint rollback must recover outer tx)
      Repo.query!("""
      CREATE FUNCTION pg_temp.crash_document_texts_insert() RETURNS trigger AS $$
      BEGIN
        RAISE EXCEPTION 'simulated evidence storage crash' USING ERRCODE = 'division_by_zero';
      END
      $$ LANGUAGE plpgsql
      """)

      Repo.query!(
        "CREATE TRIGGER crash_document_texts_insert BEFORE INSERT ON document_texts " <>
          "FOR EACH ROW EXECUTE FUNCTION pg_temp.crash_document_texts_insert()"
      )

      assert {:ok, content_1} =
               Worker.persist_and_emit_success(
                 doc_pg_err,
                 extracted_data(),
                 raw_ocr,
                 nil,
                 "CHF",
                 %{}
               )

      assert Repo.get!(ExtractedContent, content_1.id).status == "success"
      assert Repo.get_by!(ReviewDecision, extracted_content_id: content_1.id)
      assert {:error, :not_found} = ZaimuTomo.DocumentEvidence.fetch_text(scope, doc_pg_err.id)

      Repo.query!("DROP TRIGGER crash_document_texts_insert ON document_texts")

      # 2. Pure Elixir RuntimeError inside savepoint must also roll back to savepoint and commit
      assert {:ok, content_2} =
               Worker.persist_and_emit_failure(
                 doc_raise,
                 {:validation_failed, %{currency: ["can't be blank"]}},
                 nil,
                 raw_ocr_response: raw_ocr,
                 persist_evidence_fn: fn _content, _raw ->
                   raise "unexpected segmenter crash"
                 end
               )

      assert Repo.get!(ExtractedContent, content_2.id).status == "failed"
      assert Repo.get_by!(ReviewDecision, extracted_content_id: content_2.id)
      assert {:error, :not_found} = ZaimuTomo.DocumentEvidence.fetch_text(scope, doc_raise.id)
    end
  end

  defp insert_failed_extraction(document) do
    ExtractedContentContext.create_extracted_content(%{
      document_id: document.id,
      user_id: document.user_id,
      extracted_data: %{},
      status: "failed",
      error_details: %{"type" => "prior", "message" => "already recorded"}
    })
  end

  defp extracted_data do
    %ExtractedData{
      amount_to_pay_cents: 1000,
      invoice_date: "2024-01-15",
      invoice_number: "INV-001",
      currency: "USD",
      reason_for_payment: "Test payment",
      issuer: "Test Issuer"
    }
  end

  defp document_fixture(scope, attrs) do
    attrs =
      Enum.into(attrs, %{
        filename: "some filename",
        object_key: "documents/some-file.pdf",
        user_id: scope.user.id
      })

    Repo.insert!(struct!(Document, attrs))
  end
end
