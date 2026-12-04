defmodule ZaimuTomo.DocumentIntelligenceTest do
  use ZaimuTomo.DataCase, async: true
  use Oban.Testing, repo: ZaimuTomo.Repo

  import ZaimuTomo.AccountsFixtures, only: [user_scope_fixture: 0]
  import ZaimuTomo.IntelligenceFixtures

  alias ZaimuTomo.DocumentIntelligence
  alias ZaimuTomo.DocumentIntelligence.DocumentInterpretation
  alias ZaimuTomo.DocumentIntelligence.Worker

  setup :disable_langfuse

  describe "DocumentInterpretation schema validation" do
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

    test "normalizes reference numbers and currencies" do
      changeset =
        DocumentInterpretation.payload_changeset(%{
          "document_role" => "tax_assessment",
          "document_date" => "2026-03-10",
          "reference_numbers" => [%{"kind" => "assessment_number", "value" => "ZH-2025 / 88-41"}],
          "obligations" => [%{"amount_cents" => 50_000, "currency" => " chf "}]
        })

      assert changeset.valid?
      interp = Ecto.Changeset.apply_changes(changeset)
      assert hd(interp.reference_numbers).normalized == "zh20258841"
      assert hd(interp.obligations).currency == "CHF"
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

      # Enqueues brief regeneration with skip_interpretation: true
      assert_enqueued(
        worker: Worker,
        args: %{document_id: doc.id, user_id: scope.user.id, skip_interpretation: true}
      )

      state = DocumentIntelligence.get_effective_interpretation(scope, doc.id)
      assert state.effective.source == "user"
      assert state.effective.document_role == "reconciliation"
      assert state.effective.subject_label == "Alex & Partner"
      # Unchanged machine fields are preserved on the effective view
      assert state.effective.issuer == "Steueramt Zürich"
      assert state.effective.document_date == ~D[2026-02-01]
      assert length(state.effective.reference_numbers) == 1

      # Machine row stays intact in audit history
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
    test "persists a validated machine interpretation using an injected interpreter" do
      scope = user_scope_fixture()

      %{document: doc, document_text: doc_text} =
        document_with_ocr_fixture(scope, ["Reminder text"])

      interpreter_fn = fn _body ->
        {:ok,
         %{
           "document_role" => "reminder",
           "document_date" => "2026-05-20",
           "issuer" => "Swisscom",
           "confidence" => 0.88
         }, %{"interpreter_model" => "stub-model", "prompt_version" => 1}}
      end

      assert {:ok, interp} =
               DocumentIntelligence.run_interpretation(doc_text, interpreter_fn: interpreter_fn)

      assert interp.status == "ready"
      assert interp.source == "machine"
      assert interp.document_role == "reminder"
      assert interp.model_metadata["interpreter_model"] == "stub-model"

      assert DocumentIntelligence.get_effective_interpretation(scope, doc.id).effective.id ==
               interp.id
    end

    test "records durable failed interpretation when provider fails or returns invalid schema" do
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

      assert invalid.status == "failed"
      assert invalid.error_details["type"] == "validation_failed"

      state = DocumentIntelligence.get_effective_interpretation(scope, doc.id)
      assert state.effective == nil
      assert state.latest_machine.status == "failed"
    end
  end
end
