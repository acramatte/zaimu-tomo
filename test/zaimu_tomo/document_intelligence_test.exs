defmodule ZaimuTomo.DocumentIntelligenceTest do
  use ZaimuTomo.DataCase, async: true

  import ZaimuTomo.AccountsFixtures, only: [user_scope_fixture: 0]
  import ZaimuTomo.IntelligenceFixtures

  alias ZaimuTomo.DocumentIntelligence
  alias ZaimuTomo.DocumentIntelligence.DocumentInterpretation

  setup :disable_langfuse

  describe "DocumentInterpretation schema validation and persistence" do
    test "rejects invalid role, inverted period dates, bad currency, and out-of-range confidence" do
      changeset =
        DocumentInterpretation.payload_changeset(%{
          "document_role" => "binding_tax_ruling",
          "confidence" => 1.5,
          "periods" => [
            %{
              "kind" => "tax_year",
              "label" => "2025",
              "start_date" => "2025-12-31",
              "end_date" => "2025-01-01"
            }
          ],
          "obligations" => [
            %{"amount_cents" => 10_000, "currency" => "INVALID"}
          ]
        })

      refute changeset.valid?
      errors = errors_on(changeset)
      assert "is invalid" in errors.document_role
      assert errors.confidence != []
      assert [%{end_date: ["cannot be earlier than start_date"]}] = errors.periods
      assert [%{currency: ["must be a three-letter ISO 4217 code"]}] = errors.obligations
    end

    test "normalizes reference numbers and currencies and persists 280-char issuer and subject_label" do
      scope = user_scope_fixture()
      %{document_text: doc_text} = document_with_ocr_fixture(scope, ["Long header letter"])

      long_issuer = String.duplicate("Kantonales Steueramt ", 13) <> "ZH"
      long_subject = String.duplicate("Gemeinschaft ", 20) <> "AB"
      assert String.length(long_issuer) in 260..300
      assert String.length(long_subject) in 260..300

      assert {:ok, interp} =
               DocumentIntelligence.record_machine_interpretation(doc_text, %{
                 "document_role" => "tax_assessment",
                 "document_date" => "2026-03-10",
                 "issuer" => long_issuer,
                 "subject_label" => long_subject,
                 "reference_numbers" => [
                   %{"kind" => "assessment_number", "value" => "ZH-2025 / 88-41"}
                 ],
                 "obligations" => [%{"amount_cents" => 50_000, "currency" => " chf "}]
               })

      assert interp.issuer == long_issuer
      assert interp.subject_label == long_subject
      assert hd(interp.reference_numbers).normalized == "zh20258841"
      assert hd(interp.obligations).currency == "CHF"
    end

    test "PostgreSQL triggers reject invalid initial status and invalid status transitions" do
      scope = user_scope_fixture()
      %{document: doc, document_text: doc_text} = document_with_ocr_fixture(scope, ["Trigger"])
      now = DateTime.utc_now(:second)

      assert_raise Postgrex.Error, ~r/document_interpretations_initial_status_check/, fn ->
        Repo.query!(
          """
          INSERT INTO document_interpretations
            (document_id, document_text_id, user_id, source, status, inserted_at, updated_at)
          VALUES ($1, $2, $3, 'machine', 'superseded', $4, $4)
          """,
          [doc.id, doc_text.id, scope.user.id, now]
        )
      end

      interp = machine_interpretation_fixture(doc_text)

      assert {:ok, _} =
               DocumentIntelligence.record_machine_interpretation(doc_text, %{
                 "document_role" => "reminder"
               })

      assert Repo.get!(DocumentInterpretation, interp.id).status == "superseded"

      assert_raise Postgrex.Error, ~r/document_interpretations_transition_check/, fn ->
        Repo.query!(
          "UPDATE document_interpretations SET status = 'ready' WHERE id = $1",
          [interp.id]
        )
      end
    end
  end

  describe "effective interpretation precedence and user corrections" do
    test "partial user correction overrides specified fields while preserving unchanged machine fields and audit history" do
      scope = user_scope_fixture()
      %{document: doc, document_text: doc_text} = document_with_ocr_fixture(scope, ["Tax letter"])

      machine =
        machine_interpretation_fixture(doc_text, %{
          document_role: "correspondence",
          document_date: "2026-02-01",
          issuer: "Steueramt Zürich",
          subject_label: "Alex Example",
          reference_numbers: [%{kind: "dossier_number", value: "ZH-123"}]
        })

      assert {:ok, user_interp} =
               DocumentIntelligence.save_user_interpretation(scope, doc.id, %{
                 "document_role" => "reconciliation",
                 "subject_label" => "Alex & Partner"
               })

      assert user_interp.source == "user"
      assert user_interp.status == "ready"

      state = DocumentIntelligence.get_effective_interpretation(scope, doc.id)
      assert state.effective.source == "user"
      assert state.effective.document_role == "reconciliation"
      assert state.effective.subject_label == "Alex & Partner"
      assert state.effective.issuer == "Steueramt Zürich"
      assert state.effective.document_date == ~D[2026-02-01]
      assert length(state.effective.reference_numbers) == 1

      assert state.machine.id == machine.id
      assert state.machine.document_role == "correspondence"
      assert length(DocumentIntelligence.list_interpretations(scope, doc.id)) == 2
    end

    test "enforces strict user scoping on interpretation reads and user corrections" do
      owner = user_scope_fixture()
      other = user_scope_fixture()

      %{document: doc, document_text: doc_text} =
        document_with_ocr_fixture(owner, ["Private doc"])

      machine_interpretation_fixture(doc_text)

      assert %{effective: nil, machine: nil, user: nil} =
               DocumentIntelligence.get_effective_interpretation(other, doc.id)

      assert {:error, :not_found} =
               DocumentIntelligence.save_user_interpretation(other, doc.id, %{
                 "document_role" => "invoice"
               })
    end
  end

  describe "run_interpretation/2 fail-open behavior" do
    test "records durable failed interpretation when provider fails or returns invalid schema and supersedes prior active row" do
      scope = user_scope_fixture()
      %{document: doc, document_text: doc_text} = document_with_ocr_fixture(scope, ["Text"])

      assert {:ok, failed} =
               DocumentIntelligence.run_interpretation(doc_text,
                 interpreter_fn: fn _ -> {:error, {:llm_request_failed, %{status: 503}}} end
               )

      assert failed.status == "failed"
      assert failed.error_details["type"] == "llm_request_failed"

      assert {:ok, invalid} =
               DocumentIntelligence.run_interpretation(doc_text,
                 interpreter_fn: fn _ -> {:ok, %{"document_role" => "unknown_role"}, %{}} end
               )

      assert Repo.get!(DocumentInterpretation, failed.id).status == "superseded"
      assert invalid.status == "failed"
      assert invalid.error_details["type"] == "validation_failed"

      state = DocumentIntelligence.get_effective_interpretation(scope, doc.id)
      assert state.effective == nil
      assert state.latest_machine.id == invalid.id
      assert state.latest_machine.status == "failed"
    end
  end
end
