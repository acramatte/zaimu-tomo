defmodule ZaimuTomo.MattersTest do
  use ZaimuTomo.DataCase, async: true

  import ZaimuTomo.AccountsFixtures, only: [user_scope_fixture: 0]
  import ZaimuTomo.DocumentsFixtures, only: [document_fixture: 2]
  import ZaimuTomo.IntelligenceFixtures
  import ZaimuTomo.ReviewFixtures

  alias ZaimuTomo.DocumentIntelligence.Relationships
  alias ZaimuTomo.Matters
  alias ZaimuTomo.Matters.DocumentRelationship
  alias ZaimuTomo.Matters.MatterDocument
  alias ZaimuTomo.Review

  setup :disable_langfuse

  describe "matter CRUD and scoping" do
    test "scopes list, fetch, update, delete, and linking to current_scope.user" do
      owner = user_scope_fixture()
      other = user_scope_fixture()

      matter = matter_fixture(owner, %{title: "Owner Tax Matter"})
      owner_doc = document_fixture(owner, %{filename: "owner.pdf"})
      other_doc = document_fixture(other, %{filename: "other.pdf"})

      assert [%{id: id}] = Matters.list_matters(owner)
      assert id == matter.id
      assert [] == Matters.list_matters(other)

      assert {:error, :not_found} = Matters.fetch_matter(other, matter.id)
      assert {:error, :not_found} = Matters.update_matter(other, matter, %{title: "Hijack"})
      assert {:error, :not_found} = Matters.delete_matter(other, matter)

      # Cross-user document linking is rejected as :not_found
      assert {:error, :not_found} = Matters.link_document(owner, matter.id, other_doc.id)
      assert {:error, :not_found} = Matters.link_document(other, matter.id, owner_doc.id)
    end
  end

  describe "database and schema invariants" do
    test "rejects self-referencing document relationships" do
      scope = user_scope_fixture()
      doc = document_fixture(scope, %{filename: "self.pdf"})

      assert {:error, changeset} =
               Matters.create_relationship(scope, %{
                 source_document_id: doc.id,
                 target_document_id: doc.id,
                 relationship_type: "references"
               })

      assert "cannot reference the same document" in errors_on(changeset).target_document_id
    end

    test "rejects contradictory confirmed_at and rejected_at on matter_documents" do
      scope = user_scope_fixture()
      matter = matter_fixture(scope)
      doc = document_fixture(scope, %{filename: "doc.pdf"})
      now = DateTime.utc_now(:second)

      changeset =
        MatterDocument.changeset(%MatterDocument{}, %{
          matter_id: matter.id,
          document_id: doc.id,
          user_id: scope.user.id,
          role: "invoice",
          link_source: "user",
          confirmed_at: now,
          rejected_at: now
        })

      refute changeset.valid?
      assert "cannot be set together with rejected_at" in errors_on(changeset).confirmed_at
    end

    test "enforces unique (matter_id, document_id) and supports multi-matter membership" do
      scope = user_scope_fixture()
      m1 = matter_fixture(scope, %{title: "Annual Tax"})
      m2 = matter_fixture(scope, %{title: "Property Account"})
      doc = document_fixture(scope, %{filename: "shared-letter.pdf"})

      assert {:ok, _} = Matters.link_document(scope, m1.id, doc.id, %{role: "correspondence"})
      assert {:ok, _} = Matters.link_document(scope, m2.id, doc.id, %{role: "correspondence"})

      matters = Matters.list_matters_for_document(scope, doc.id)
      assert Enum.map(matters, & &1.matter.id) |> MapSet.new() == MapSet.new([m1.id, m2.id])
    end
  end

  describe "rejection precedence and evidence revision" do
    test "rejected machine suggestion does not return for same evidence, but can return for genuinely new evidence" do
      scope = user_scope_fixture()
      d1 = document_fixture(scope, %{filename: "a.pdf"})
      d2 = document_fixture(scope, %{filename: "b.pdf"})

      evidence_v1 = %{
        "signal" => "exact_reference",
        "matched_value" => "REF-1",
        "source_excerpt_ids" => [1]
      }

      assert {:ok, suggested} =
               Matters.suggest_relationship(scope, %{
                 source_document_id: d1.id,
                 target_document_id: d2.id,
                 relationship_type: "references",
                 evidence: evidence_v1
               })

      assert {:ok, rejected} = Matters.reject_relationship(scope, suggested.id)
      assert rejected.status == "rejected"

      # Same evidence does not return as active suggestion
      assert {:skip, :rejected} =
               Matters.suggest_relationship(scope, %{
                 source_document_id: d1.id,
                 target_document_id: d2.id,
                 relationship_type: "references",
                 evidence: evidence_v1
               })

      # Genuinely new evidence can create a fresh suggestion while preserving the rejected row
      evidence_v2 = %{
        "signal" => "exact_reference",
        "matched_value" => "REF-1",
        "source_excerpt_ids" => [99]
      }

      assert {:ok, fresh} =
               Matters.suggest_relationship(scope, %{
                 source_document_id: d1.id,
                 target_document_id: d2.id,
                 relationship_type: "references",
                 evidence: evidence_v2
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
      assert first.link.role == "reconciliation"

      assert second.document.id == provisional_2026.document.id
      assert second.timeline_date == ~D[2026-05-01]
      assert second.ordering_basis == :document_date
      assert second.link_state == :confirmed
      assert second.link.role == "provisional_tax_bill"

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

    test "suggests corrects when a credit note shares an exact normalized reference with an invoice" do
      scope = user_scope_fixture()

      %{document: inv_doc, document_text: inv_text} =
        document_with_ocr_fixture(scope, ["Invoice INV-2026-55 CHF 120.00"], filename: "inv.pdf")

      %{document: cn_doc, document_text: cn_text} =
        document_with_ocr_fixture(scope, ["Credit note referencing inv 2026 55 -CHF 40.00"],
          filename: "credit-note.pdf"
        )

      machine_interpretation_fixture(inv_text, %{
        document_role: "invoice",
        issuer: "Digitec",
        reference_numbers: [%{kind: "invoice_number", value: "INV-2026-55"}]
      })

      machine_interpretation_fixture(cn_text, %{
        document_role: "credit_note",
        issuer: "Digitec",
        reference_numbers: [%{kind: "invoice_number", value: "inv 2026 55"}]
      })

      assert {:ok, [rel]} = Relationships.refresh_suggestions(scope, cn_doc.id)
      assert rel.source_document_id == cn_doc.id
      assert rel.target_document_id == inv_doc.id
      assert rel.relationship_type == "corrects"
      assert rel.source == "machine"
      assert rel.status == "suggested"
    end

    test "seeds duplicate_of suggestions from Accounting.duplicate_check/3 and ignores source_file_reuse_confirmed" do
      scope = user_scope_fixture()
      sha = String.duplicate("b", 64)

      # Posted original invoice with content_sha256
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

      # Second upload of same invoice (unposted duplicate) -> should seed duplicate_of suggestion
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

      # Legitimate QR-bill reuse confirmed with source_file_reuse_confirmed: true must NOT suggest duplicate_of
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
