defmodule ZaimuTomo.IntelligenceFixtures do
  @moduledoc """
  Shared test fixtures and Langfuse-disabling setup helper for Document
  Evidence, Document Intelligence, and Matters tests.
  """

  alias ZaimuTomo.DocumentEvidence
  alias ZaimuTomo.DocumentIntelligence
  alias ZaimuTomo.DocumentsFixtures
  alias ZaimuTomo.Matters
  alias ZaimuTomo.ReviewFixtures

  @doc """
  Pins `:langfuse` to `enabled: false` for the current test and restores its
  prior value on exit.
  """
  def disable_langfuse(_context \\ %{}) do
    original = Application.get_env(:zaimu_tomo, :langfuse)
    Application.put_env(:zaimu_tomo, :langfuse, enabled: false, environment: "test")

    ExUnit.Callbacks.on_exit(fn ->
      if original do
        Application.put_env(:zaimu_tomo, :langfuse, original)
      else
        Application.delete_env(:zaimu_tomo, :langfuse)
      end
    end)

    :ok
  end

  @doc "Builds a Mistral-shaped raw OCR response from a list of page markdown strings."
  def ocr_response(pages) when is_list(pages) do
    %{
      "model" => "mistral-ocr-2505",
      "pages" =>
        pages
        |> Enum.with_index(0)
        |> Enum.map(fn {markdown, idx} -> %{"index" => idx, "markdown" => markdown} end)
    }
  end

  @doc """
  Creates a document, an extraction row (success or failed), and persisted
  `DocumentText` + deterministic `DocumentTextExcerpt` rows.
  """
  def document_with_ocr_fixture(scope, pages, opts \\ []) when is_list(pages) do
    filename = Keyword.get(opts, :filename, "doc-#{System.unique_integer([:positive])}.pdf")
    status = Keyword.get(opts, :extraction_status, "success")
    raw_ocr = ocr_response(pages)

    doc_attrs =
      %{
        filename: filename,
        object_key: "documents/#{System.unique_integer([:positive])}-#{filename}"
      }
      |> maybe_put(:content_sha256, Keyword.get(opts, :content_sha256))

    document = DocumentsFixtures.document_fixture(scope, doc_attrs)

    ec_attrs =
      %{status: status, raw_llm_response: raw_ocr}
      |> maybe_put(:extracted_data, Keyword.get(opts, :extracted_data))

    ec = ReviewFixtures.extracted_content_fixture(document, scope.user, ec_attrs)
    {:ok, doc_text} = DocumentEvidence.persist_from_ocr_response(ec, raw_ocr)

    %{
      document: document,
      extracted_content: ec,
      document_text: doc_text,
      excerpts: doc_text.excerpts
    }
  end

  @doc "Persists a machine interpretation for a `DocumentText`."
  def machine_interpretation_fixture(doc_text, attrs \\ %{}) do
    defaults = %{
      "document_role" => "invoice",
      "document_date" => "2026-01-15",
      "issuer" => "Steueramt Zürich",
      "subject_label" => "Alex Example",
      "reference_numbers" => [%{"kind" => "dossier_number", "value" => "ZH-2026-001"}],
      "periods" => [
        %{
          "kind" => "tax_year",
          "start_date" => "2026-01-01",
          "end_date" => "2026-12-31",
          "label" => "Tax year 2026"
        }
      ],
      "obligations" => [],
      "confidence" => 0.9
    }

    {:ok, interp} =
      DocumentIntelligence.record_machine_interpretation(
        doc_text,
        Map.merge(defaults, stringify_keys(attrs)),
        %{"interpreter_model" => "test-interpreter", "prompt_version" => 0}
      )

    interp
  end

  @doc "Creates a user-owned matter."
  def matter_fixture(scope, attrs \\ %{}) do
    defaults = %{
      "title" => "Zurich Income Tax #{System.unique_integer([:positive])}",
      "kind" => "tax",
      "issuer" => "Steueramt der Stadt Zürich",
      "subject_label" => "Alex Example"
    }

    {:ok, matter} = Matters.create_matter(scope, Map.merge(defaults, stringify_keys(attrs)))
    matter
  end

  @doc """
  Creates the Swiss tax separation evaluation fixture: a 2025 final
  assessment/reconciliation and a 2026 provisional tax bill for the same
  issuer and taxpayer, grouped into one matter.
  """
  def swiss_tax_corpus_fixture(scope) do
    final_2025 =
      document_with_ocr_fixture(
        scope,
        [
          "Steueramt der Stadt Zürich\nSchlussrechnung / Definitive Veranlagung 2025\nSteuerpflichtige Person: Alex Example\nReferenz: ZH-ST-2025-8841\nSteuerperiode: 01.01.2025 - 31.12.2025\nRestbetrag zu bezahlen: CHF 1'240.00 bis 2026-04-30"
        ],
        filename: "zh-tax-2025-reconciliation.pdf",
        extraction_status: "failed"
      )

    provisional_2026 =
      document_with_ocr_fixture(
        scope,
        [
          "Steueramt der Stadt Zürich\nProvisorische Steuerrechnung 2026 (Rate 1)\nSteuerpflichtige Person: Alex Example\nReferenz: ZH-ST-2026-1001\nSteuerperiode: 01.01.2026 - 31.12.2026\nAkontobetrag: CHF 2'500.00 fällig 2026-06-30"
        ],
        filename: "zh-tax-2026-provisional.pdf"
      )

    machine_interpretation_fixture(final_2025.document_text, %{
      document_role: "reconciliation",
      document_date: "2026-03-15",
      issuer: "Steueramt der Stadt Zürich",
      subject_label: "Alex Example",
      reference_numbers: [%{kind: "assessment_number", value: "ZH-ST-2025-8841"}],
      periods: [
        %{
          kind: "tax_year",
          start_date: "2025-01-01",
          end_date: "2025-12-31",
          label: "Tax year 2025"
        }
      ],
      obligations: [
        %{
          amount_cents: 124_000,
          currency: "CHF",
          due_date: "2026-04-30",
          reference: "ZH-ST-2025-8841"
        }
      ]
    })

    machine_interpretation_fixture(provisional_2026.document_text, %{
      document_role: "provisional_tax_bill",
      document_date: "2026-05-01",
      issuer: "Steueramt der Stadt Zürich",
      subject_label: "Alex Example",
      reference_numbers: [%{kind: "invoice_number", value: "ZH-ST-2026-1001"}],
      periods: [
        %{
          kind: "tax_year",
          start_date: "2026-01-01",
          end_date: "2026-12-31",
          label: "Tax year 2026"
        }
      ],
      obligations: [
        %{
          amount_cents: 250_000,
          currency: "CHF",
          due_date: "2026-06-30",
          reference: "ZH-ST-2026-1001"
        }
      ]
    })

    matter = matter_fixture(scope, %{title: "Zurich Taxes 2025–2026", kind: "tax"})

    {:ok, _} =
      Matters.link_document(scope, matter.id, final_2025.document.id, %{role: "reconciliation"})

    {:ok, _} =
      Matters.link_document(scope, matter.id, provisional_2026.document.id, %{
        role: "provisional_tax_bill"
      })

    %{matter: matter, final_2025: final_2025, provisional_2026: provisional_2026}
  end

  @doc """
  Builds a contract-valid explainer brief payload citing `{doc_id, excerpt_id}`,
  merged with optional `overrides` so tests never repeat large JSON literals.
  """
  def valid_brief_payload(doc_id, excerpt_id, overrides \\ %{}) do
    defaults = %{
      "summary" => "2025 final reconciliation from Steueramt Zürich requesting CHF 1,240.00.",
      "summary_citation_excerpt_ids" => [excerpt_id],
      "current_document_role" => "reconciliation",
      "issuer" => "Steueramt Zürich",
      "subject_label" => "Alex Example",
      "periods" => [
        %{
          "kind" => "tax_year",
          "label" => "Tax year 2025",
          "start_date" => "2025-01-01",
          "end_date" => "2025-12-31",
          "citation_excerpt_ids" => [excerpt_id]
        }
      ],
      "current_obligations" => [
        %{
          "amount_cents" => 124_000,
          "currency" => "CHF",
          "due_date" => "2026-04-30",
          "reference" => "ZH-ST-2025-8841",
          "description" => "Final 2025 balance",
          "citation_excerpt_ids" => [excerpt_id]
        }
      ],
      "relationship_explanations" => [],
      "unknowns" => ["No payment confirmation found."],
      "evidence" => [
        %{
          "document_id" => doc_id,
          "text_excerpt_id" => excerpt_id,
          "claim" => "Final reconciliation CHF 1,240.00",
          "support_level" => "confirmed"
        }
      ]
    }

    Map.merge(defaults, stringify_keys(overrides))
  end

  defp maybe_put(map, _key, nil), do: map
  defp maybe_put(map, key, val), do: Map.put(map, key, val)

  defp stringify_keys(map), do: Map.new(map, fn {k, v} -> {to_string(k), v} end)
end
