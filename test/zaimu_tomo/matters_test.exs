defmodule ZaimuTomo.MattersTest do
  use ZaimuTomo.DataCase, async: true

  import ZaimuTomo.AccountsFixtures, only: [user_scope_fixture: 0]
  import ZaimuTomo.DocumentsFixtures, only: [document_fixture: 2]
  import ZaimuTomo.IntelligenceFixtures
  import ZaimuTomo.ReviewFixtures

  alias ZaimuTomo.DocumentIntelligence.Relationships
  alias ZaimuTomo.Documents
  alias ZaimuTomo.Matters
  alias ZaimuTomo.Matters.DocumentRelationship
  alias ZaimuTomo.Matters.MatterDocument
  alias ZaimuTomo.Review

  setup :disable_langfuse

  describe "matter CRUD, text limits, and scoping" do
    test "scopes list, search, fetch, update, delete, and linking to current_scope.user and persists 280-char text fields" do
      owner = user_scope_fixture()
      other = user_scope_fixture()

      long_title = String.duplicate("Zurich Canton Tax ", 15) <> "2026"
      long_issuer = String.duplicate("Steueramt der Stadt Zürich ", 10) <> "Abt"
      long_subject = String.duplicate("Steuerpflichtige Gemeinschaft ", 9) <> "ZH"

      matter =
        matter_fixture(owner, %{
          title: long_title,
          issuer: long_issuer,
          subject_label: long_subject
        })

      assert String.length(matter.title) > 260
      assert String.length(matter.issuer) > 260
      assert String.length(matter.subject_label) > 260

      owner_doc = document_fixture(owner, %{filename: "zh-2026-assessment.pdf"})
      other_doc = document_fixture(other, %{filename: "other.pdf"})

      assert [%{id: id}] = Matters.list_matters(owner)
      assert id == matter.id
      assert [] == Matters.list_matters(other)

      assert [%{id: ^id}] = Matters.search_linkable_matters(owner, [], "Canton Tax")
      assert [] == Matters.search_linkable_matters(owner, [id], "Canton Tax")
      assert [] == Matters.search_linkable_matters(owner, [], "   ")

      assert [%{id: doc_id, filename: "zh-2026-assessment.pdf"}] =
               Documents.search_connectable_documents(owner, other_doc.id, "assessment")

      assert doc_id == owner_doc.id
      assert [] == Documents.search_connectable_documents(owner, owner_doc.id, "assessment")

      assert {:error, :not_found} = Matters.fetch_matter(other, matter.id)
      assert {:error, :not_found} = Matters.update_matter(other, matter, %{title: "Hijack"})
      assert {:error, :not_found} = Matters.delete_matter(other, matter)

      assert {:error, :not_found} = Matters.link_document(owner, matter.id, other_doc.id)
      assert {:error, :not_found} = Matters.link_document(other, matter.id, owner_doc.id)
    end
  end

  describe "database constraints and PostgreSQL state-machine triggers" do
    test "enforces financial_matters and document_relationships initial status and transition triggers" do
      scope = user_scope_fixture()
      d1 = document_fixture(scope, %{filename: "a.pdf"})
      d2 = document_fixture(scope, %{filename: "b.pdf"})
      now = DateTime.utc_now(:second)

      assert_raise Postgrex.Error, ~r/financial_matters_initial_status_check/, fn ->
        Repo.query!(
          """
          INSERT INTO financial_matters (user_id, kind, title, status, inserted_at, updated_at)
          VALUES ($1, 'tax', 'Illegal closed start', 'archived', $2, $2)
          """,
          [scope.user.id, now]
        )
      end

      matter = matter_fixture(scope)
      assert {:ok, archived} = Matters.update_matter(scope, matter, %{status: "archived"})
      assert {:error, cs} = Matters.update_matter(scope, archived, %{status: "settled"})
      assert "cannot transition from archived to settled" in errors_on(cs).status

      assert_raise Postgrex.Error, ~r/financial_matters_transition_check/, fn ->
        Repo.query!(
          "UPDATE financial_matters SET status = 'settled' WHERE id = $1",
          [archived.id]
        )
      end

      assert_raise Postgrex.Error, ~r/document_relationships_initial_status_check/, fn ->
        Repo.query!(
          """
          INSERT INTO document_relationships
            (source_document_id, target_document_id, user_id, relationship_type, source, status, evidence, inserted_at, updated_at)
          VALUES ($1, $2, $3, 'references', 'machine', 'confirmed', '{}'::jsonb, $4, $4)
          """,
          [d1.id, d2.id, scope.user.id, now]
        )
      end

      {:ok, suggested} =
        Matters.suggest_relationship(scope, %{
          source_document_id: d1.id,
          target_document_id: d2.id,
          relationship_type: "references",
          evidence: %{"signal" => "exact_reference", "matched_value" => "ref1"}
        })

      {:ok, rejected} = Matters.reject_relationship(scope, suggested.id)
      assert {:error, rel_cs} = Matters.confirm_relationship(scope, rejected.id)
      assert "cannot confirm from rejected" in errors_on(rel_cs).status

      assert_raise Postgrex.Error, ~r/document_relationships_transition_check/, fn ->
        Repo.query!(
          "UPDATE document_relationships SET status = 'confirmed', confirmed_at = $2 WHERE id = $1",
          [rejected.id, now]
        )
      end
    end

    test "rejects self-referencing relationships, contradictory matter_documents timestamps, and formats direction-aware labels" do
      scope = user_scope_fixture()
      d1 = document_fixture(scope, %{filename: "old.pdf"})
      d2 = document_fixture(scope, %{filename: "new.pdf"})
      matter = matter_fixture(scope)
      now = DateTime.utc_now(:second)

      assert {:error, self_cs} =
               Matters.create_relationship(scope, %{
                 source_document_id: d1.id,
                 target_document_id: d1.id,
                 relationship_type: "references"
               })

      assert "cannot reference the same document" in errors_on(self_cs).target_document_id

      md_cs =
        MatterDocument.changeset(%MatterDocument{}, %{
          matter_id: matter.id,
          document_id: d1.id,
          user_id: scope.user.id,
          role: "invoice",
          link_source: "user",
          confirmed_at: now,
          rejected_at: now
        })

      refute md_cs.valid?
      assert "cannot be set together with rejected_at" in errors_on(md_cs).confirmed_at

      {:ok, rel} =
        Matters.create_relationship(scope, %{
          source_document_id: d2.id,
          target_document_id: d1.id,
          relationship_type: "supersedes"
        })

      # Shown on d2 (source): "Supersedes" (old.pdf)
      assert DocumentRelationship.label_for(rel, d2.id) == "Supersedes"
      # Shown on d1 (target): "Superseded by" (new.pdf) — never backwards!
      assert DocumentRelationship.label_for(rel, d1.id) == "Superseded by"
    end
  end

  describe "rejection precedence across re-OCR and reverse direction (Bug 5)" do
    test "rejected suggestion never returns after re-OCR changes excerpt IDs or when queried as B -> A, unless matched signal/value changes" do
      scope = user_scope_fixture()
      d1 = document_fixture(scope, %{filename: "a.pdf"})
      d2 = document_fixture(scope, %{filename: "b.pdf"})

      assert {:ok, suggested} =
               Matters.suggest_relationship(scope, %{
                 source_document_id: d1.id,
                 target_document_id: d2.id,
                 relationship_type: "references",
                 evidence: %{
                   "signal" => "exact_reference",
                   "matched_value" => "REF-1",
                   "source_excerpt_ids" => [10],
                   "target_excerpt_ids" => [20]
                 }
               })

      assert {:ok, rejected} = Matters.reject_relationship(scope, suggested.id)

      # Re-OCR produces completely new excerpt row IDs for the same signal + matched_value
      assert {:skip, :rejected} =
               Matters.suggest_relationship(scope, %{
                 source_document_id: d1.id,
                 target_document_id: d2.id,
                 relationship_type: "references",
                 evidence: %{
                   "signal" => "exact_reference",
                   "matched_value" => "REF-1",
                   "source_excerpt_ids" => [999],
                   "target_excerpt_ids" => [1000]
                 }
               })

      # Reverse direction B -> A for the same rejected evidence is also blocked
      assert {:skip, :rejected} =
               Matters.suggest_relationship(scope, %{
                 source_document_id: d2.id,
                 target_document_id: d1.id,
                 relationship_type: "references",
                 evidence: %{
                   "signal" => "exact_reference",
                   "matched_value" => "REF-1",
                   "source_excerpt_ids" => [1000],
                   "target_excerpt_ids" => [999]
                 }
               })

      # Genuinely new matched identifier creates a fresh suggestion while preserving rejected audit row
      assert {:ok, fresh} =
               Matters.suggest_relationship(scope, %{
                 source_document_id: d1.id,
                 target_document_id: d2.id,
                 relationship_type: "references",
                 evidence: %{
                   "signal" => "exact_reference",
                   "matched_value" => "NEW-DOSSIER-2026"
                 }
               })

      assert fresh.id != rejected.id
      assert fresh.status == "suggested"
      assert Repo.get!(DocumentRelationship, rejected.id).status == "rejected"
    end
  end

  describe "matter_timeline/2" do
    test "orders documents chronologically by document_date when known, otherwise upload_date, and marks ordering basis" do
      scope = user_scope_fixture()

      %{matter: matter, final_2025: final_2025, provisional_2026: provisional_2026} =
        swiss_tax_corpus_fixture(scope)

      uninterpreted = document_fixture(scope, %{filename: "scan-no-date.pdf"})

      {:ok, _} =
        Matters.suggest_matter_document(scope, matter.id, uninterpreted.id, %{
          role: "correspondence"
        })

      timeline = Matters.matter_timeline(scope, matter.id)
      assert length(timeline) == 3

      [first, second, third] = timeline
      assert first.document.id == final_2025.document.id
      assert first.timeline_date == ~D[2026-03-15]
      assert first.ordering_basis == :document_date
      assert first.link_state == :confirmed

      assert second.document.id == provisional_2026.document.id
      assert second.timeline_date == ~D[2026-05-01]
      assert second.ordering_basis == :document_date
      assert second.link_state == :confirmed

      assert third.document.id == uninterpreted.id
      assert third.ordering_basis == :upload_date
      assert third.link_state == :suggested
    end
  end

  describe "Relationships.refresh_suggestions/2" do
    test "does not conflate 2025 reconciliation and 2026 provisional tax bill into same_obligation_as" do
      scope = user_scope_fixture()

      %{final_2025: final_2025, provisional_2026: provisional_2026} =
        swiss_tax_corpus_fixture(scope)

      assert {:ok, created} =
               Relationships.refresh_suggestions(scope, provisional_2026.document.id)

      refute Enum.any?(created, &(&1.target_document_id == final_2025.document.id))
    end

    test "finds exact reference match across >100 peer interpretations and suggests open matters" do
      scope = user_scope_fixture()

      %{document: oldest_doc, document_text: oldest_text} =
        document_with_ocr_fixture(scope, ["Invoice INV-ARCHIVE-001 CHF 120.00"],
          filename: "oldest-inv.pdf"
        )

      machine_interpretation_fixture(oldest_text, %{
        document_role: "invoice",
        issuer: "Digitec Galaxus AG",
        subject_label: "Alex Example",
        reference_numbers: [%{kind: "invoice_number", value: "INV-ARCHIVE-001"}]
      })

      open_matter =
        matter_fixture(scope, %{
          title: "Digitec Hardware Orders",
          kind: "supplier",
          issuer: "Digitec Galaxus AG",
          subject_label: "Alex Example"
        })

      # Bulk-insert 105 newer unrelated interpreted documents so a 100-row scan cap would miss oldest_doc
      now = DateTime.utc_now(:second)

      {_count, noise_docs} =
        Repo.insert_all(
          ZaimuTomo.Documents.Document,
          for idx <- 1..105 do
            %{
              user_id: scope.user.id,
              filename: "noise-#{idx}.pdf",
              object_key: "documents/noise-#{idx}.pdf",
              inserted_at: now,
              updated_at: now
            }
          end,
          returning: [:id]
        )

      Repo.insert_all(
        "document_interpretations",
        for {%{id: doc_id}, idx} <- Enum.with_index(noise_docs, 1) do
          %{
            document_id: doc_id,
            document_text_id: oldest_text.id,
            user_id: scope.user.id,
            source: "machine",
            status: "ready",
            document_role: "correspondence",
            issuer: "Other Sender #{idx}",
            reference_numbers: [
              %{
                "kind" => "dossier_number",
                "value" => "NOISE-#{idx}",
                "normalized" => "noise#{idx}"
              }
            ],
            periods: [],
            obligations: [],
            inserted_at: now,
            updated_at: now
          }
        end
      )

      %{document: cn_doc, document_text: cn_text} =
        document_with_ocr_fixture(scope, ["Credit note referencing inv archive 001 -CHF 40.00"],
          filename: "credit-note.pdf"
        )

      machine_interpretation_fixture(cn_text, %{
        document_role: "credit_note",
        issuer: "Digitec Galaxus AG",
        subject_label: "Alex Example",
        reference_numbers: [%{kind: "invoice_number", value: "inv archive 001"}]
      })

      assert {:ok, [rel]} = Relationships.refresh_suggestions(scope, cn_doc.id)
      assert rel.source_document_id == cn_doc.id
      assert rel.target_document_id == oldest_doc.id
      assert rel.relationship_type == "corrects"
      assert rel.status == "suggested"

      # Also auto-suggested the matching open matter via Matters.suggest_matter_document/4!
      assert [%{matter: %{id: matter_id}, link: suggested_link, link_state: :suggested}] =
               Matters.list_matters_for_document(scope, cn_doc.id)

      assert matter_id == open_matter.id
      assert suggested_link.link_source == "system_suggestion"

      # Rejecting the suggested matter link prevents refresh_suggestions from re-suggesting it
      assert {:ok, _} = Matters.reject_matter_document(scope, suggested_link.id)
      assert {:ok, []} = Relationships.refresh_suggestions(scope, cn_doc.id)
      assert [] == Matters.list_matters_for_document(scope, cn_doc.id)
    end

    test "seeds duplicate_of suggestions from Accounting.duplicate_check/3 and ignores source_file_reuse_confirmed" do
      scope = user_scope_fixture()
      sha = String.duplicate("b", 64)

      orig_doc = document_fixture(scope, %{filename: "orig.pdf", content_sha256: sha})

      orig_ec =
        extracted_content_fixture(orig_doc, scope.user, %{
          extracted_data: %{
            amount_to_pay_cents: 9_900,
            invoice_date: "2026-04-01",
            invoice_number: "DUP-100",
            currency: "CHF",
            reason_for_payment: "Hosting",
            issuer: "Hetzner"
          }
        })

      {:ok, _} = Review.create_initial_decision(orig_ec)
      {:ok, _} = Review.approve_invoice(orig_ec.id, scope.user.id)

      dup_doc = document_fixture(scope, %{filename: "dup.pdf", content_sha256: sha})

      _dup_ec =
        extracted_content_fixture(dup_doc, scope.user, %{
          extracted_data: %{
            amount_to_pay_cents: 9_900,
            invoice_date: "2026-04-01",
            invoice_number: "DUP-100",
            currency: "CHF",
            reason_for_payment: "Hosting",
            issuer: "Hetzner"
          }
        })

      assert {:ok, [rel]} = Relationships.refresh_suggestions(scope, dup_doc.id)
      assert rel.relationship_type == "duplicate_of"
      assert rel.source == "machine"
      assert rel.status == "suggested"
      assert rel.target_document_id == orig_doc.id
      assert rel.evidence["matched_value"] == sha

      reuse_doc = document_fixture(scope, %{filename: "qr-may.pdf", content_sha256: sha})

      reuse_ec =
        extracted_content_fixture(reuse_doc, scope.user, %{
          extracted_data: %{
            amount_to_pay_cents: 9_900,
            invoice_date: "2026-05-01",
            invoice_number: "DUP-200",
            currency: "CHF",
            reason_for_payment: "May hosting",
            issuer: "Hetzner"
          }
        })

      {:ok, _} = Review.create_initial_decision(reuse_ec)
      {:ok, _} = Review.approve_invoice(reuse_ec.id, scope.user.id, nil, confirm: :file_reuse)

      assert {:ok, []} = Relationships.refresh_suggestions(scope, reuse_doc.id)
    end
  end
end
