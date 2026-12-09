defmodule ZaimuTomo.DocumentIntelligence.BriefsTest do
  use ZaimuTomo.DataCase, async: false
  use Oban.Testing, repo: ZaimuTomo.Repo

  import ZaimuTomo.AccountsFixtures, only: [user_scope_fixture: 0]
  import ZaimuTomo.DocumentsFixtures, only: [document_fixture: 2]
  import ZaimuTomo.IntelligenceFixtures

  alias ZaimuTomo.DocumentIntelligence
  alias ZaimuTomo.DocumentIntelligence.BriefContract
  alias ZaimuTomo.DocumentIntelligence.Briefs
  alias ZaimuTomo.DocumentIntelligence.DocumentBrief
  alias ZaimuTomo.DocumentIntelligence.EvidencePack
  alias ZaimuTomo.DocumentIntelligence.Worker
  alias ZaimuTomo.Documents
  alias ZaimuTomo.Documents.Document
  alias ZaimuTomo.Matters

  setup :disable_langfuse

  describe "EvidencePack.build/3 retrieval scoping, bounds, and excerpt scoring" do
    test "enforces strict user scoping and hard candidate/excerpt/token caps" do
      owner = user_scope_fixture()
      foreign = user_scope_fixture()

      %{document: foreign_doc, document_text: foreign_text} =
        document_with_ocr_fixture(
          foreign,
          ["SECRET FOREIGN DOSSIER ZH-2026-SHARED CHF 999'999.00"],
          filename: "foreign-secret.pdf"
        )

      machine_interpretation_fixture(foreign_text, %{
        issuer: "Steueramt der Stadt Zürich",
        subject_label: "Alex Example",
        reference_numbers: [%{kind: "dossier_number", value: "ZH-2026-SHARED"}]
      })

      %{document: target_doc, document_text: target_text} =
        document_with_ocr_fixture(
          owner,
          ["Steueramt der Stadt Zürich — Dossier ZH-2026-SHARED — Target"],
          filename: "owner-target.pdf"
        )

      machine_interpretation_fixture(target_text, %{
        issuer: "Steueramt der Stadt Zürich",
        subject_label: "Alex Example",
        reference_numbers: [%{kind: "dossier_number", value: "ZH-2026-SHARED"}]
      })

      for idx <- 1..8 do
        %{document_text: peer_text} =
          document_with_ocr_fixture(
            owner,
            ["Peer #{idx} referencing ZH-2026-SHARED\n\nSecond paragraph #{idx}"],
            filename: "peer-#{idx}.pdf"
          )

        machine_interpretation_fixture(peer_text, %{
          issuer: "Steueramt der Stadt Zürich",
          reference_numbers: [%{kind: "dossier_number", value: "ZH-2026-SHARED"}]
        })
      end

      assert {:ok, pack} =
               EvidencePack.build(owner, target_doc.id,
                 max_candidate_documents: 3,
                 max_excerpts: 5
               )

      refute MapSet.member?(pack.allowed_document_ids, foreign_doc.id)
      refute Enum.any?(pack.excerpts, &(&1.document_id == foreign_doc.id))
      assert length(pack.related_documents) <= 3
      assert length(pack.excerpts) <= 5
      assert {:error, :not_found} = EvidencePack.build(foreign, target_doc.id)
    end

    test "retrieves exact reference matches across archives larger than 200 interpretation rows" do
      scope = user_scope_fixture()

      %{document: oldest_match, document_text: oldest_text} =
        document_with_ocr_fixture(scope, ["Historic assessment ZH-ARCHIVE-7788"],
          filename: "historic-match.pdf"
        )

      machine_interpretation_fixture(oldest_text, %{
        issuer: "Kantonales Steueramt",
        reference_numbers: [%{kind: "assessment_number", value: "ZH-ARCHIVE-7788"}]
      })

      bulk_insert_noise_interpretations(scope.user.id, 205)

      %{document: current_doc, document_text: current_text} =
        document_with_ocr_fixture(scope, ["Follow-up letter for ZH-ARCHIVE-7788"],
          filename: "followup.pdf"
        )

      machine_interpretation_fixture(current_text, %{
        issuer: "Kantonales Steueramt",
        reference_numbers: [%{kind: "assessment_number", value: "ZH-ARCHIVE-7788"}]
      })

      assert {:ok, pack} = EvidencePack.build(scope, current_doc.id)

      matched = Enum.find(pack.related_documents, &(&1.document.id == oldest_match.id))
      assert matched != nil
      assert "exact_reference" in matched.reasons
    end

    test "scores related-document excerpts by matching terms instead of taking only the first 4" do
      scope = user_scope_fixture()

      peer_paragraphs = [
        "1. General legal notice about municipal administration and privacy rules.",
        "2. Standard mailing header and generic payment slip instructions.",
        "3. Opening remarks regarding electronic correspondence preferences.",
        "4. General tariff table explanation for cantonal multipliers.",
        "5. Appeal deadline boilerplate under Swiss administrative law.",
        "6. Definitive reconciliation for ZH-DEEP-2025-9911 (Tax year 2025): balance CHF 1240.00.",
        "7. Closing signature block."
      ]

      %{document: peer_doc, document_text: peer_text, excerpts: peer_excerpts} =
        document_with_ocr_fixture(scope, peer_paragraphs, filename: "long-assessment.pdf")

      assert length(peer_excerpts) == 7
      deep_excerpt = Enum.at(peer_excerpts, 5)
      assert deep_excerpt.body =~ "ZH-DEEP-2025-9911"

      machine_interpretation_fixture(peer_text, %{
        document_role: "reconciliation",
        reference_numbers: [%{kind: "assessment_number", value: "ZH-DEEP-2025-9911"}],
        periods: [
          %{
            kind: "tax_year",
            start_date: "2025-01-01",
            end_date: "2025-12-31",
            label: "Tax year 2025"
          }
        ]
      })

      %{document: target_doc, document_text: target_text} =
        document_with_ocr_fixture(scope, ["Reminder referencing ZH-DEEP-2025-9911"],
          filename: "reminder.pdf"
        )

      machine_interpretation_fixture(target_text, %{
        document_role: "reminder",
        reference_numbers: [%{kind: "assessment_number", value: "ZH-DEEP-2025-9911"}]
      })

      assert {:ok, pack} = EvidencePack.build(scope, target_doc.id)

      peer_selected_ids =
        pack.excerpts
        |> Enum.filter(&(&1.document_id == peer_doc.id))
        |> Enum.map(& &1.text_excerpt_id)

      assert length(peer_selected_ids) == 4
      assert deep_excerpt.id in peer_selected_ids
    end
  end

  describe "BriefContract.validate/2 citation and relationship guardrails" do
    test "rejects uncited summaries, empty evidence, or summaries citing only peer documents (Bug 1)" do
      scope = user_scope_fixture()
      %{final_2025: final_2025, provisional_2026: prov_2026} = swiss_tax_corpus_fixture(scope)
      [source_ex | _] = final_2025.excerpts
      [peer_ex | _] = prov_2026.excerpts

      {:ok, pack} = EvidencePack.build(scope, final_2025.document.id)

      # Exact reviewer counterexample: non-blank summary with empty evidence must fail
      assert {:error, {:invalid_brief, reasons_empty}} =
               BriefContract.validate(
                 %{
                   "summary" => "Paid in full, nothing owed",
                   "current_document_role" => "reconciliation",
                   "evidence" => []
                 },
                 pack
               )

      assert Enum.any?(reasons_empty, &(&1 =~ "evidence must include at least one"))

      # Summary omitting summary_citation_excerpt_ids must fail even when evidence is non-empty
      missing_summary_cite =
        valid_brief_payload(final_2025.document.id, source_ex.id, %{
          "summary_citation_excerpt_ids" => []
        })

      assert {:error, {:invalid_brief, reasons_no_sum}} =
               BriefContract.validate(missing_summary_cite, pack)

      assert Enum.any?(reasons_no_sum, &(&1 =~ "summary must include at least one"))

      # Summary citing only a peer document (not the source document) must fail
      peer_only_summary =
        valid_brief_payload(final_2025.document.id, source_ex.id, %{
          "summary_citation_excerpt_ids" => [peer_ex.id],
          "evidence" => [
            %{
              "document_id" => prov_2026.document.id,
              "text_excerpt_id" => peer_ex.id,
              "claim" => "2026 provisional tax bill",
              "support_level" => "confirmed"
            }
          ],
          "periods" => [],
          "current_obligations" => []
        })

      assert {:error, {:invalid_brief, reasons_peer_only}} =
               BriefContract.validate(peer_only_summary, pack)

      assert Enum.any?(reasons_peer_only, &(&1 =~ "source document"))
    end

    test "rejects confirmed relationship claims for mere matter co-members or mismatched types (Bug 1)" do
      scope = user_scope_fixture()
      %{final_2025: final_2025, provisional_2026: prov_2026} = swiss_tax_corpus_fixture(scope)
      [source_ex | _] = final_2025.excerpts
      [peer_ex | _] = prov_2026.excerpts

      # Both docs are confirmed co-members of the same matter, with NO confirmed settles edge
      {:ok, pack_co_member} = EvidencePack.build(scope, final_2025.document.id)

      base_evidence = [
        %{
          "document_id" => final_2025.document.id,
          "text_excerpt_id" => source_ex.id,
          "claim" => "2025 final reconciliation CHF 1,240.00",
          "support_level" => "confirmed"
        },
        %{
          "document_id" => prov_2026.document.id,
          "text_excerpt_id" => peer_ex.id,
          "claim" => "2026 provisional bill CHF 2,500.00",
          "support_level" => "confirmed"
        }
      ]

      false_confirmed =
        valid_brief_payload(final_2025.document.id, source_ex.id, %{
          "evidence" => base_evidence,
          "relationship_explanations" => [
            %{
              "related_document_id" => prov_2026.document.id,
              "relationship_type" => "settles",
              "support_level" => "confirmed",
              "explanation" => "Falsely claiming confirmed settlement across tax years.",
              "citation_excerpt_ids" => [source_ex.id, peer_ex.id]
            }
          ]
        })

      assert {:error, {:invalid_brief, reasons}} =
               BriefContract.validate(false_confirmed, pack_co_member)

      assert Enum.any?(reasons, &(&1 =~ "without a matching user-confirmed relationship"))

      # Inferred explanation is allowed for a matter co-member
      inferred_payload =
        put_in(
          false_confirmed,
          ["relationship_explanations", Access.at(0), "support_level"],
          "inferred"
        )

      assert {:ok, _} = BriefContract.validate(inferred_payload, pack_co_member)

      # Once the user confirms a specific relationship type, only that type validates as confirmed
      {:ok, _rel} =
        Matters.create_relationship(scope, %{
          "source_document_id" => prov_2026.document.id,
          "target_document_id" => final_2025.document.id,
          "relationship_type" => "references"
        })

      {:ok, pack_with_ref} = EvidencePack.build(scope, final_2025.document.id)
      assert {:error, _} = BriefContract.validate(false_confirmed, pack_with_ref)

      confirmed_ref =
        put_in(
          false_confirmed,
          ["relationship_explanations", Access.at(0), "relationship_type"],
          "references"
        )

      assert {:ok, validated} = BriefContract.validate(confirmed_ref, pack_with_ref)
      assert hd(validated["relationship_explanations"])["support_level"] == "confirmed"
    end

    test "rejects fabricated excerpt IDs and uncited obligations" do
      scope = user_scope_fixture()
      %{document: doc, excerpts: [ex]} = document_with_ocr_fixture(scope, ["Bill CHF 80.00"])
      {:ok, pack} = EvidencePack.build(scope, doc.id)

      bad_excerpt =
        valid_brief_payload(doc.id, ex.id, %{
          "evidence" => [
            %{
              "document_id" => doc.id,
              "text_excerpt_id" => ex.id + 99_999,
              "claim" => "Fabricated",
              "support_level" => "confirmed"
            }
          ]
        })

      assert {:error, {:invalid_brief, [msg]}} = BriefContract.validate(bad_excerpt, pack)
      assert msg =~ "not in the scoped evidence pack"

      uncited_ob =
        valid_brief_payload(doc.id, ex.id, %{
          "current_obligations" => [
            %{
              "amount_cents" => 8_000,
              "currency" => "CHF",
              "citation_excerpt_ids" => []
            }
          ]
        })

      assert {:error, {:invalid_brief, [ob_msg]}} = BriefContract.validate(uncited_ob, pack)
      assert ob_msg =~ "current_obligations[1] must include at least one"
    end
  end

  describe "DocumentBrief PostgreSQL triggers" do
    test "rejects direct insert outside pending and invalid stale -> ready transition" do
      scope = user_scope_fixture()
      doc = document_fixture(scope, %{filename: "brief-trigger.pdf"})
      now = DateTime.utc_now(:second)

      assert_raise Postgrex.Error, ~r/document_briefs_initial_status_check/, fn ->
        Repo.query!(
          """
          INSERT INTO document_briefs
            (document_id, user_id, status, generation, content, retrieval_snapshot, inserted_at, updated_at)
          VALUES ($1, $2, 'ready', 1, '{"summary":"x"}'::jsonb, '{}'::jsonb, $3, $3)
          """,
          [doc.id, scope.user.id, now]
        )
      end

      assert {:ok, pending} = Briefs.mark_pending(scope, doc.id)
      assert pending.status == "pending"
      assert [doc.id] == Briefs.mark_stale_for_document(doc.id)

      assert_raise Postgrex.Error, ~r/document_briefs_transition_check/, fn ->
        Repo.query!(
          """
          UPDATE document_briefs
             SET status = 'ready', content = '{"summary":"x"}'::jsonb
           WHERE id = $1
          """,
          [pending.id]
        )
      end
    end
  end

  describe "Briefs.generate_brief/3, mid-flight generation locking, and Worker recovery" do
    test "returns insufficient-evidence brief without calling the LLM when no OCR text exists" do
      scope = user_scope_fixture()
      doc = document_fixture(scope, %{filename: "empty-scan.pdf"})

      assert {:ok, brief} =
               Briefs.generate_brief(scope, doc.id,
                 explainer_fn: fn _ -> flunk("LLM should not be called without OCR excerpts") end
               )

      assert brief.status == "ready"
      assert brief.content["summary"] == BriefContract.insufficient_evidence_message()
      assert brief.content["evidence"] == []
    end

    test "Oban uniqueness allows enqueuing a follow-up job while one is :executing (Bug 2a)" do
      scope = user_scope_fixture()
      doc = document_fixture(scope, %{filename: "inflight.pdf"})

      assert {:ok, first_job} =
               DocumentIntelligence.enqueue_for_document(doc.id, scope.user.id, force: true)

      Repo.query!("UPDATE oban_jobs SET state = 'executing' WHERE id = $1", [first_job.id])

      assert {:ok, second_job} =
               DocumentIntelligence.enqueue_for_document(doc.id, scope.user.id,
                 force: true,
                 skip_interpretation: true
               )

      assert second_job.id != first_job.id
      assert second_job.state == "available"
      assert second_job.args["skip_interpretation"] == true
    end

    test "mid-flight edit marking brief stale is never overwritten by pre-edit LLM output (Bug 2b)" do
      scope = user_scope_fixture()

      %{document: doc, document_text: doc_text, excerpts: [ex]} =
        document_with_ocr_fixture(scope, ["Steueramt Zürich — CHF 1'240.00"])

      machine_interpretation_fixture(doc_text)

      {:ok, result} =
        Briefs.generate_brief(scope, doc.id,
          explainer_fn: fn _payload ->
            # User edits interpretation while the explainer HTTP call is in flight
            {:ok, _} =
              DocumentIntelligence.save_user_interpretation(
                scope,
                doc.id,
                %{"document_role" => "reminder"},
                enqueue_brief: false
              )

            {:ok, valid_brief_payload(doc.id, ex.id), %{"explainer_model" => "pre-edit"}}
          end
        )

      assert result.status == "stale"
      persisted = Repo.get_by!(DocumentBrief, document_id: doc.id)
      assert persisted.status == "stale"
      assert persisted.content == nil
    end

    test "Worker.run_pipeline/3 transitions pending brief to failed on unexpected exception (Bug 3)" do
      scope = user_scope_fixture()
      %{document: doc} = document_with_ocr_fixture(scope, ["Steueramt Zürich — CHF 500.00"])

      assert {:ok, pending} = Briefs.mark_pending(scope, doc.id)
      assert pending.status == "pending"

      # Pass a non-keyword-list opts value inside run_pipeline after mark_pending to force a rescue
      assert :ok =
               Worker.run_pipeline(scope, doc.id,
                 interpreter_fn: fn _ -> {:ok, %{"document_role" => "invoice"}, %{}} end,
                 evidence_pack_opts: :crash_keyword_get
               )

      failed = Repo.get_by!(DocumentBrief, document_id: doc.id)
      assert failed.status == "failed"
      assert failed.error_details["type"] == "pipeline_exception"
    end

    test "matter & relationship mutations invalidate briefs and auto-enqueue when enabled, and peer deletion leaves no broken citations" do
      scope = user_scope_fixture()

      %{document: doc_a, excerpts: [ex_a]} =
        document_with_ocr_fixture(scope, ["Assessment 2025 CHF 1'240.00"], filename: "a.pdf")

      %{document: doc_b, excerpts: [ex_b]} =
        document_with_ocr_fixture(scope, ["Provisional 2026 CHF 2'500.00"], filename: "b.pdf")

      {:ok, rel} =
        Matters.suggest_relationship(scope, %{
          "source_document_id" => doc_a.id,
          "target_document_id" => doc_b.id,
          "relationship_type" => "references",
          "evidence" => %{"signal" => "exact_reference", "matched_value" => "zh1"},
          "rationale" => "Shared ref"
        })

      {:ok, ready} =
        Briefs.generate_brief(scope, doc_a.id,
          explainer_fn: fn _ ->
            {:ok,
             valid_brief_payload(doc_a.id, ex_a.id, %{
               "evidence" => [
                 %{
                   "document_id" => doc_a.id,
                   "text_excerpt_id" => ex_a.id,
                   "claim" => "Doc A claim",
                   "support_level" => "confirmed"
                 },
                 %{
                   "document_id" => doc_b.id,
                   "text_excerpt_id" => ex_b.id,
                   "claim" => "Doc B claim",
                   "support_level" => "inferred"
                 }
               ]
             }), %{}}
          end
        )

      assert ready.status == "ready"

      with_intelligence_enabled(fn ->
        {:ok, _} = Matters.confirm_relationship(scope, rel.id)
      end)

      assert Briefs.get_brief(scope, doc_a.id).brief.status == "stale"

      assert_enqueued(
        worker: Worker,
        args: %{document_id: doc_a.id, user_id: scope.user.id, skip_interpretation: true}
      )

      # Re-generate ready brief citing doc_b, then delete doc_b: doc_a's brief must become stale
      {:ok, _} =
        Briefs.generate_brief(scope, doc_a.id,
          explainer_fn: fn _ ->
            {:ok,
             valid_brief_payload(doc_a.id, ex_a.id, %{
               "evidence" => [
                 %{
                   "document_id" => doc_a.id,
                   "text_excerpt_id" => ex_a.id,
                   "claim" => "Doc A claim",
                   "support_level" => "confirmed"
                 },
                 %{
                   "document_id" => doc_b.id,
                   "text_excerpt_id" => ex_b.id,
                   "claim" => "Doc B claim",
                   "support_level" => "confirmed"
                 }
               ]
             }), %{}}
          end
        )

      {:ok, _} = Documents.delete_document(scope, doc_b)
      after_delete = Briefs.get_brief(scope, doc_a.id)
      assert after_delete.brief.status == "stale"
      assert after_delete.brief.content == nil
      assert after_delete.citations_by_excerpt_id == %{}
    end

    test "record_feedback/3 enforces user scoping and emits Langfuse score when trace_id is present" do
      owner = user_scope_fixture()
      other = user_scope_fixture()
      %{document: doc, excerpts: [ex]} = document_with_ocr_fixture(owner, ["Bill CHF 40.00"])

      {:ok, _} =
        Briefs.generate_brief(owner, doc.id,
          explainer_fn: fn _ ->
            {:ok, valid_brief_payload(doc.id, ex.id), %{"trace_id" => "trace-brief-99"}}
          end
        )

      assert {:error, :not_found} = Briefs.record_feedback(other, doc.id, true)

      parent = self()

      Application.put_env(:zaimu_tomo, :langfuse,
        enabled: true,
        environment: "test",
        score_sender: fn payload ->
          send(parent, {:brief_score, payload})
          {:ok, %{status: 200}}
        end
      )

      assert {:ok, updated} = Briefs.record_feedback(owner, doc.id, false)
      assert updated.feedback_helpful == false

      assert_received {:brief_score,
                       %{name: "user-brief-helpful", traceId: "trace-brief-99", value: 0}}
    end
  end

  defp with_intelligence_enabled(fun) do
    prev = Application.get_env(:zaimu_tomo, :document_intelligence_enabled, false)
    Application.put_env(:zaimu_tomo, :document_intelligence_enabled, true)

    try do
      fun.()
    after
      Application.put_env(:zaimu_tomo, :document_intelligence_enabled, prev)
    end
  end

  defp bulk_insert_noise_interpretations(user_id, count) do
    now = DateTime.utc_now(:second)

    doc_rows =
      for idx <- 1..count do
        %{
          filename: "noise-#{idx}.pdf",
          object_key: "documents/noise-#{System.unique_integer([:positive])}-#{idx}.pdf",
          user_id: user_id,
          inserted_at: now,
          updated_at: now
        }
      end

    {_n, inserted_docs} = Repo.insert_all(Document, doc_rows, returning: [:id])

    interp_rows =
      Enum.with_index(inserted_docs, 1)
      |> Enum.map(fn {%{id: doc_id}, idx} ->
        %{
          document_id: doc_id,
          user_id: user_id,
          source: "machine",
          status: "ready",
          document_role: "invoice",
          issuer: "Other Issuer #{idx}",
          reference_numbers: [
            %{
              "kind" => "invoice_number",
              "value" => "NOISE-#{idx}",
              "normalized" => "noise#{idx}"
            }
          ],
          periods: [],
          obligations: [],
          inserted_at: now,
          updated_at: now
        }
      end)

    Repo.insert_all("document_interpretations", interp_rows)
  end
end
