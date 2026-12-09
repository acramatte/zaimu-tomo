defmodule ZaimuTomo.DocumentEvidenceTest do
  use ZaimuTomo.DataCase, async: true

  import ZaimuTomo.AccountsFixtures, only: [user_scope_fixture: 0]
  import ZaimuTomo.DocumentsFixtures, only: [document_fixture: 2]
  import ZaimuTomo.IntelligenceFixtures
  import ZaimuTomo.ReviewFixtures, only: [extracted_content_fixture: 3]

  alias ZaimuTomo.DocumentEvidence
  alias ZaimuTomo.DocumentEvidence.DocumentText
  alias ZaimuTomo.DocumentEvidence.DocumentTextExcerpt
  alias ZaimuTomo.DocumentEvidence.Segmenter
  alias ZaimuTomo.DocumentProcessing.DocumentOCR

  setup :disable_langfuse

  describe "Segmenter.build/2" do
    test "produces exact byte offsets, page numbers, and never spans page boundaries" do
      raw =
        ocr_response([
          "Steueramt der Stadt Zürich\n\nDefinitive Veranlagung 2025.\n\nCHF 1'240.00 fällig.",
          "Seite 2: Zahlungsdetails\n\nIBAN CH93 0076 2011 6238 5295 7"
        ])

      assert {:ok, segmented} = Segmenter.build(raw)
      assert {:ok, expected_body, _} = DocumentOCR.extract_markdown(raw)
      assert segmented.body == expected_body
      assert length(segmented.page_offsets) == 2
      assert segmented.checksum == Segmenter.checksum(expected_body)

      page2_start = Enum.at(segmented.page_offsets, 1)

      for excerpt <- segmented.excerpts do
        # Exact UTF-8 byte offset invariant
        sliced =
          :binary.part(
            segmented.body,
            excerpt.start_offset,
            excerpt.end_offset - excerpt.start_offset
          )

        assert sliced == excerpt.body
        assert excerpt.token_estimate > 0

        if excerpt.page_number == 1 do
          assert excerpt.end_offset <= page2_start
        else
          assert excerpt.start_offset >= page2_start
        end
      end
    end

    test "splits oversized paragraphs safely on UTF-8 boundaries without exceeding max_bytes" do
      # Multibyte umlauts/accents repeated past the excerpt byte limit
      long_para = String.duplicate("Zürich Steuererklärung été naïve ", 200)
      raw = ocr_response([long_para])

      assert {:ok, segmented} = Segmenter.build(raw, target_bytes: 500, max_bytes: 500)
      assert length(segmented.excerpts) > 5

      for excerpt <- segmented.excerpts do
        assert byte_size(excerpt.body) <= 500
        assert String.valid?(excerpt.body)

        assert :binary.part(
                 segmented.body,
                 excerpt.start_offset,
                 excerpt.end_offset - excerpt.start_offset
               ) == excerpt.body
      end
    end

    test "returns deterministic excerpts across repeated runs" do
      raw = ocr_response(["Paragraph one.\n\nParagraph two.", "Page two text."])
      assert Segmenter.build(raw) == Segmenter.build(raw)
    end

    test "rejects missing pages or blank OCR text" do
      assert {:error, :no_ocr_pages} = Segmenter.build(%{"amount" => 100})
      assert {:error, :empty_ocr_text} = Segmenter.build(ocr_response(["   \n\n  "]))
    end
  end

  describe "persistence, idempotency, and versioning" do
    test "persists OCR text and excerpts idempotently per extraction attempt" do
      scope = user_scope_fixture()
      raw = ocr_response(["Page one content", "Page two content"])
      doc = document_fixture(scope, %{filename: "letter.pdf"})
      ec = extracted_content_fixture(doc, scope.user, %{status: "failed", raw_llm_response: raw})

      assert {:ok, first} = DocumentEvidence.persist_from_ocr_response(ec, raw)
      assert {:ok, second} = DocumentEvidence.persist_from_ocr_response(ec, raw)

      assert first.id == second.id
      assert Enum.map(first.excerpts, & &1.id) == Enum.map(second.excerpts, & &1.id)
      assert length(first.excerpts) == 2
    end

    test "supports multiple text versions per document and returns latest without mutating older excerpts" do
      scope = user_scope_fixture()
      doc = document_fixture(scope, %{filename: "reprocessed.pdf"})

      raw_v1 = ocr_response(["Original OCR scan v1"])

      ec1 =
        extracted_content_fixture(doc, scope.user, %{status: "failed", raw_llm_response: raw_v1})

      {:ok, text_v1} = DocumentEvidence.persist_from_ocr_response(ec1, raw_v1)

      raw_v2 = ocr_response(["Improved OCR scan v2"])

      ec2 =
        extracted_content_fixture(doc, scope.user, %{status: "success", raw_llm_response: raw_v2})

      {:ok, text_v2} = DocumentEvidence.persist_from_ocr_response(ec2, raw_v2)

      assert text_v1.id != text_v2.id
      assert {:ok, latest} = DocumentEvidence.fetch_text(scope, doc.id)
      assert latest.id == text_v2.id
      assert latest.body == "Improved OCR scan v2"

      # Earlier excerpts remain intact in Postgres for historical provenance
      [v1_excerpt] = text_v1.excerpts
      assert Repo.get!(DocumentTextExcerpt, v1_excerpt.id).body == "Original OCR scan v1"
    end
  end

  describe "scoping and accent-insensitive PostgreSQL FTS" do
    test "finds multilingual/accented terms for current user and never leaks identical foreign text" do
      owner = user_scope_fixture()
      other = user_scope_fixture()

      %{document: owner_doc} =
        document_with_ocr_fixture(
          owner,
          ["Steueramt der Stadt Zürich — Décompte définitif 2025 — Referenz ZH-9988"],
          filename: "owner-tax.pdf"
        )

      %{document: foreign_doc, excerpts: [foreign_excerpt]} =
        document_with_ocr_fixture(
          other,
          ["Steueramt der Stadt Zürich — Décompte définitif 2025 — Referenz ZH-9988"],
          filename: "foreign-tax.pdf"
        )

      # Accent-insensitive query ("Zurich decompte") finds owner's document only
      results = DocumentEvidence.search_texts(owner, "Zurich decompte ZH-9988")
      assert Enum.map(results, & &1.document_id) == [owner_doc.id]

      # Scoped text & excerpt lookups treat foreign IDs as missing
      assert {:error, :not_found} = DocumentEvidence.fetch_text(owner, foreign_doc.id)
      assert [] == DocumentEvidence.fetch_excerpts_by_ids(owner, [foreign_excerpt.id])
    end

    test "respects exclude_document_id and limit options" do
      scope = user_scope_fixture()
      %{document: doc1} = document_with_ocr_fixture(scope, ["UniqueTermAlpha invoice one"])
      %{document: doc2} = document_with_ocr_fixture(scope, ["UniqueTermAlpha invoice two"])

      results =
        DocumentEvidence.search_texts(scope, "UniqueTermAlpha",
          exclude_document_id: doc1.id,
          limit: 1
        )

      assert Enum.map(results, & &1.document_id) == [doc2.id]
    end
  end

  describe "backfill_from_extractions/1" do
    test "is idempotent and produces the exact same body and checksum as a live write" do
      scope = user_scope_fixture()
      raw = ocr_response(["Page 1: Canton de Vaud", "Page 2: Impôt 2025"])

      doc_live = document_fixture(scope, %{filename: "live.pdf"})
      ec_live = extracted_content_fixture(doc_live, scope.user, %{raw_llm_response: raw})
      {:ok, live_text} = DocumentEvidence.persist_from_ocr_response(ec_live, raw)

      doc_legacy = document_fixture(scope, %{filename: "legacy.pdf"})
      ec_legacy = extracted_content_fixture(doc_legacy, scope.user, %{raw_llm_response: raw})

      # Dry run counts without writing
      assert {:ok, dry} = DocumentEvidence.backfill_from_extractions(dry_run: true)
      assert dry.dry_run == true
      assert dry.created == 1
      assert Repo.get_by(DocumentText, extracted_content_id: ec_legacy.id) == nil

      # Real backfill creates the missing row identically
      assert {:ok, first_run} = DocumentEvidence.backfill_from_extractions(batch_size: 10)
      assert first_run.created == 1
      assert first_run.failed == 0

      backfilled = Repo.get_by!(DocumentText, extracted_content_id: ec_legacy.id)
      assert backfilled.body == live_text.body
      assert backfilled.checksum == live_text.checksum
      assert backfilled.page_offsets == live_text.page_offsets

      # Second run is a clean idempotent no-op
      assert {:ok, second_run} = DocumentEvidence.backfill_from_extractions()
      assert second_run.scanned == 0
      assert second_run.created == 0
    end
  end
end
