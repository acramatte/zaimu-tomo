defmodule ZaimuTomo.DocumentProcessing.OCRJobTest do
  use ZaimuTomo.DataCase, async: false
  use Oban.Testing, repo: ZaimuTomo.Repo

  alias ZaimuTomo.DocumentProcessing
  alias ZaimuTomo.DocumentProcessing.ExtractedContent.ExtractedContent
  alias ZaimuTomo.DocumentProcessing.ExtractedContentContext
  alias ZaimuTomo.DocumentProcessing.OCRJob
  alias ZaimuTomo.Documents
  alias ZaimuTomo.Documents.Document
  alias ZaimuTomo.Review.ReviewDecision
  alias ZaimuTomo.Storage
  alias ZaimuTomo.Storage.Memory

  import ZaimuTomo.AccountsFixtures, only: [user_scope_fixture: 0]
  import ZaimuTomo.DocumentsFixtures, only: [document_fixture: 2]
  import ExUnit.CaptureLog

  @req_stub __MODULE__

  setup do
    Memory.reset()
    on_exit(&Memory.reset/0)

    original_langfuse = Application.get_env(:zaimu_tomo, :langfuse)
    Application.put_env(:zaimu_tomo, :langfuse, enabled: false, environment: "test")
    on_exit(fn -> Application.put_env(:zaimu_tomo, :langfuse, original_langfuse) end)

    :ok
  end

  setup {Req.Test, :verify_on_exit!}

  describe "enqueue on upload" do
    test "create_document/2 enqueues exactly one OCR job with the currency snapshot" do
      scope = user_scope_fixture()

      assert {:ok, document} =
               Documents.create_document(scope, %{
                 filename: "a.pdf",
                 object_key: "documents/a.pdf"
               })

      assert_enqueued(worker: OCRJob, args: %{document_id: document.id, currency_hint: "CHF"})
      assert [_] = all_enqueued(worker: OCRJob)
    end

    test "the database refuses a second live job for a document that skips Oban's check" do
      scope = user_scope_fixture()

      {:ok, document} =
        Documents.create_document(scope, %{filename: "a.pdf", object_key: "documents/a.pdf"})

      unchecked =
        document
        |> DocumentProcessing.ocr_job("CHF", nil)
        |> Ecto.Changeset.put_change(:unique, nil)

      assert {:error, %Ecto.Changeset{errors: [args: {"has already been taken", _}]}} =
               Oban.insert(unchecked)

      Repo.update_all(Oban.Job, set: [state: "completed"])
      assert {:ok, %Oban.Job{conflict?: false}} = Oban.insert(unchecked)
    end

    test "an invalid document enqueues no job and creates no row" do
      scope = user_scope_fixture()

      assert {:error, %Ecto.Changeset{}} =
               Documents.create_document(scope, %{filename: nil, object_key: nil})

      refute_enqueued(worker: OCRJob)
      assert Repo.aggregate(Document, :count) == 0
    end

    test "a failed OCR job insert rolls back the document insert" do
      scope = user_scope_fixture()

      # Make the job insert inside the Multi fail at the database with the
      # max_attempts check violation Oban's job changeset declares.
      fail_inserts!("oban_jobs", Oban.Job.new(%{}, worker: "X"), :max_attempts)

      assert {:error, %Ecto.Changeset{}} =
               Documents.create_document(scope, %{
                 filename: "a.pdf",
                 object_key: "documents/a.pdf"
               })

      assert Repo.aggregate(Document, :count) == 0
    end
  end

  describe "uniqueness" do
    test "a duplicate live job for the same document is a conflict" do
      scope = user_scope_fixture()

      {:ok, document} =
        Documents.create_document(scope, %{filename: "a.pdf", object_key: "documents/a.pdf"})

      assert {:ok, %Oban.Job{conflict?: true}} =
               Oban.insert(DocumentProcessing.ocr_job(document, "CHF", nil))

      assert [_] = all_enqueued(worker: OCRJob)
    end
  end

  describe "perform/1 outcome matrix" do
    test "transient error retries without persisting a failed row or broadcasting a failure" do
      scope = user_scope_fixture()
      document = document_fixture(scope, %{object_key: "documents/invoice.pdf"})
      Storage.put_object("documents/invoice.pdf", "invoice bytes")
      stub_mistral(fn conn -> Plug.Conn.send_resp(conn, 429, "rate limited") end)

      ZaimuTomo.DocumentProcessing.subscribe_events(scope)

      args = args_for(document)
      assert {:error, _reason} = perform_job(OCRJob, args, attempt: 1, max_attempts: 5)

      assert Repo.aggregate(ExtractedContent, :count) == 0
      refute_received %{status: :failed}
    end

    test "the final attempt broadcasts the failure once, not an attempt failure" do
      scope = user_scope_fixture()
      document = document_fixture(scope, %{object_key: "documents/invoice.pdf"})
      Storage.put_object("documents/invoice.pdf", "invoice bytes")
      stub_mistral(fn conn -> Plug.Conn.send_resp(conn, 503, "unavailable") end)
      document_id = document.id

      DocumentProcessing.subscribe_events(scope)

      assert :ok = perform_job(OCRJob, args_for(document), attempt: 5, max_attempts: 5)

      assert_received %{status: :failed, document_id: ^document_id}
      refute_received %{status: :failed}
      refute_received %{status: :attempt_failed}
    end

    test "a transient retry returns and logs only a body-free summary" do
      scope = user_scope_fixture()
      document = document_fixture(scope, %{object_key: "documents/invoice.pdf"})
      Storage.put_object("documents/invoice.pdf", "invoice bytes")
      stub_mistral(fn conn -> Plug.Conn.send_resp(conn, 429, "SECRET-INVOICE-TEXT") end)

      log =
        capture_log(fn ->
          send(
            self(),
            {:perform_result,
             perform_job(OCRJob, args_for(document), attempt: 1, max_attempts: 5)}
          )
        end)

      assert_received {:perform_result, {:error, summary}}
      assert summary == "ocr_upload_failed:http_429"
      refute summary =~ "SECRET-INVOICE-TEXT"

      assert log =~
               ~r/\[Oban\] .*OCRJob job .* attempt 1\/5 failed \(failure\): ocr_upload_failed:http_429/

      refute log =~ "SECRET-INVOICE-TEXT"
    end

    test "an unrecordable failure voids the job instead of completing silently" do
      scope = user_scope_fixture()
      document = document_fixture(scope, %{object_key: "documents/invoice.pdf"})

      # A missing Mistral API key is a permanent config error (needs a deploy),
      # so the job goes straight to recording the failed row.
      original = Application.fetch_env!(:zaimu_tomo, :mistral)
      Application.put_env(:zaimu_tomo, :mistral, Keyword.put(original, :api_key, nil))
      on_exit(fn -> Application.put_env(:zaimu_tomo, :mistral, original) end)

      # Make the failed-row write fail right after the content insert with
      # the extracted_content_id FK violation the review decision changeset
      # declares, so it surfaces as a changeset error.
      fail_inserts!(
        "review_decisions",
        ReviewDecision.changeset_for_create(%{}),
        :extracted_content_id
      )

      log =
        capture_log(fn ->
          send(
            self(),
            {:perform_result,
             perform_job(OCRJob, args_for(document), attempt: 1, max_attempts: 5)}
          )
        end)

      assert_received {:perform_result, {:cancel, {:failure_not_recorded, summary}}}
      assert summary == "extracted_content_id"
      assert log =~ "Could not record failure for document #{document.id}"
      assert Repo.aggregate(ExtractedContent, :count) == 0
      assert Repo.aggregate(ReviewDecision, :count) == 0
    end

    test "the final attempt of a transient error writes exactly one failed row" do
      scope = user_scope_fixture()
      document = document_fixture(scope, %{object_key: "documents/invoice.pdf"})
      Storage.put_object("documents/invoice.pdf", "invoice bytes")
      stub_mistral(fn conn -> Plug.Conn.send_resp(conn, 429, "rate limited") end)

      args = args_for(document)

      for attempt <- 1..4 do
        assert {:error, _reason} = perform_job(OCRJob, args, attempt: attempt, max_attempts: 5)
        assert Repo.aggregate(ExtractedContent, :count) == 0
      end

      assert :ok = perform_job(OCRJob, args, attempt: 5, max_attempts: 5)

      assert [%ExtractedContent{status: "failed"}] = Repo.all(ExtractedContent)
      assert [%ReviewDecision{review_status: "failed"}] = Repo.all(ReviewDecision)
    end

    test "a permanent error writes one failed row on the first attempt" do
      scope = user_scope_fixture()
      document = document_fixture(scope, %{object_key: "documents/invoice.pdf"})
      Storage.put_object("documents/invoice.pdf", "invoice bytes")

      # A missing Mistral API key is a permanent config error (needs a deploy).
      original = Application.fetch_env!(:zaimu_tomo, :mistral)
      Application.put_env(:zaimu_tomo, :mistral, Keyword.put(original, :api_key, nil))
      on_exit(fn -> Application.put_env(:zaimu_tomo, :mistral, original) end)

      log =
        capture_log(fn ->
          assert :ok = perform_job(OCRJob, args_for(document), attempt: 1, max_attempts: 5)
        end)

      assert [%ExtractedContent{status: "failed"}] = Repo.all(ExtractedContent)

      assert log =~
               "[OCR] Processing failed for document #{document.id} (permanent): " <>
                 "ocr_upload_failed:missing_api_key"
    end

    test "a storage :not_found is permanent and writes one failed row" do
      scope = user_scope_fixture()
      document = document_fixture(scope, %{object_key: "documents/missing.pdf"})

      assert :ok = perform_job(OCRJob, args_for(document), attempt: 1, max_attempts: 5)

      assert [%ExtractedContent{status: "failed"}] = Repo.all(ExtractedContent)
    end

    test "a deleted document cancels the job without persisting" do
      scope = user_scope_fixture()
      document = document_fixture(scope, %{object_key: "documents/invoice.pdf"})
      document_id = document.id
      {:ok, _} = Repo.delete(document)

      args = %{document_id: document_id, currency_hint: "CHF", supersedes_extraction_id: nil}
      assert {:cancel, :document_deleted} = perform_job(OCRJob, args, attempt: 1)

      assert Repo.aggregate(ExtractedContent, :count) == 0
    end

    test "a superseded job cancels as already processed" do
      scope = user_scope_fixture()
      document = document_fixture(scope, %{object_key: "documents/invoice.pdf"})

      # Simulate an earlier attempt that already appended a row after enqueue.
      {:ok, _prior} =
        ExtractedContentContext.create_extracted_content(%{
          document_id: document.id,
          user_id: document.user_id,
          extracted_data: %{},
          status: "failed",
          error_details: %{"type" => "prior", "message" => "already recorded"}
        })

      # Args captured supersedes_extraction_id: nil (no extraction at enqueue).
      args = %{document_id: document.id, currency_hint: "CHF", supersedes_extraction_id: nil}
      assert {:cancel, :already_processed} = perform_job(OCRJob, args, attempt: 1)

      # No additional row was appended.
      assert [_] = Repo.all(ExtractedContent)
    end

    test "OCR success followed by extraction validation failure persists OCR text and enqueues intelligence" do
      scope = user_scope_fixture()
      document = document_fixture(scope, %{object_key: "documents/tax-letter.pdf"})
      Storage.put_object("documents/tax-letter.pdf", "letter bytes")

      stub_mistral(fn conn ->
        case conn.request_path do
          "/v1/files" ->
            Req.Test.json(conn, %{"id" => "file-1"})

          "/v1/files/file-1/url" ->
            Req.Test.json(conn, %{"url" => "https://example.test/file-1.pdf"})

          "/v1/ocr" ->
            Req.Test.json(conn, %{
              "model" => "mistral-ocr-2505",
              "pages" => [
                %{
                  "index" => 0,
                  "markdown" => "Steueramt Zürich: Information letter with no payable amount."
                }
              ]
            })
        end
      end)

      original_workflow = Application.fetch_env!(:zaimu_tomo, :ai_workflow)
      original_ollama = Application.fetch_env!(:zaimu_tomo, :ollama)

      Application.put_env(
        :zaimu_tomo,
        :ai_workflow,
        Keyword.put(original_workflow, :extractor, backend: :ollama, model: "letter-fail")
      )

      Application.put_env(
        :zaimu_tomo,
        :ollama,
        Keyword.put(original_ollama, :req_options, plug: {Req.Test, :letter_llm_stub})
      )

      on_exit(fn ->
        Application.put_env(:zaimu_tomo, :ai_workflow, original_workflow)
        Application.put_env(:zaimu_tomo, :ollama, original_ollama)
      end)

      Req.Test.stub(:letter_llm_stub, fn conn ->
        Req.Test.json(conn, %{
          "id" => "resp-1",
          "model" => "letter-fail",
          "choices" => [
            %{
              "index" => 0,
              "message" => %{
                "role" => "assistant",
                "content" => Jason.encode!(%{issuer: "Steueramt Zürich"})
              },
              "finish_reason" => "stop"
            }
          ]
        })
      end)

      assert :ok = perform_job(OCRJob, args_for(document), attempt: 1, max_attempts: 5)

      assert [%ExtractedContent{status: "failed"}] = Repo.all(ExtractedContent)
      assert {:ok, doc_text} = ZaimuTomo.DocumentEvidence.fetch_text(scope, document.id)
      assert doc_text.body =~ "Information letter with no payable amount."

      assert_enqueued(
        worker: ZaimuTomo.DocumentIntelligence.Worker,
        queue: :intelligence,
        args: %{document_id: document.id, user_id: scope.user.id}
      )
    end
  end

  defp args_for(document) do
    %{document_id: document.id, currency_hint: "CHF", supersedes_extraction_id: nil}
  end

  defp stub_mistral(response_fun) do
    original = Application.fetch_env!(:zaimu_tomo, :mistral)

    Application.put_env(
      :zaimu_tomo,
      :mistral,
      Keyword.merge(original, api_key: "test-key", req_options: [plug: {Req.Test, @req_stub}])
    )

    on_exit(fn -> Application.put_env(:zaimu_tomo, :mistral, original) end)
    Req.Test.stub(@req_stub, response_fun)
  end
end
