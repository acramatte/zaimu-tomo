defmodule ZaimuTomo.DocumentIntelligence.DuplicateSeeds do
  @moduledoc """
  Read-only bridge from shipped duplicate-invoice detection
  (`ZaimuTomo.Accounting.duplicate_check/3`) to `duplicate_of` relationship
  candidates.

  Reuses `Accounting.duplicate_check/3` without reimplementing duplicate rules
  and never treats `source_file_reuse_confirmed: true` entries as duplicates.
  Kept separate from modules that write `:status` so the `SingleStatusWriter`
  guardrail remains unambiguous.
  """

  import Ecto.Query, warn: false

  alias ZaimuTomo.Accounting
  alias ZaimuTomo.Accounting.JournalEntry
  alias ZaimuTomo.Accounts.Scope
  alias ZaimuTomo.DocumentProcessing.ExtractedContent.ExtractedContent
  alias ZaimuTomo.DocumentProcessing.ExtractedData
  alias ZaimuTomo.Documents.Document
  alias ZaimuTomo.Repo
  alias ZaimuTomo.Review.ReviewDecision

  @doc """
  Returns scoped duplicate candidate documents for `document_id` based on
  `Accounting.duplicate_check/3`.

  Each candidate is `%{target_document_id: id, reason: match_reason, journal_entry_id: je_id}`.
  Entries where `source_file_reuse_confirmed` is `true` (or where the current
  document's own entry confirmed file reuse) are excluded.
  """
  @spec candidates_for_document(Scope.t(), integer()) :: [map()]
  def candidates_for_document(%Scope{user: %{id: user_id}}, document_id) do
    with %Document{} = document <- Repo.get_by(Document, id: document_id, user_id: user_id),
         %ExtractedContent{status: "success"} = ec <-
           latest_extracted_content(document_id, user_id),
         %ExtractedData{} = data <- effective_extracted_data(ec),
         false <- reuse_confirmed_for_extraction?(ec) do
      %{verdict: verdict, candidates: candidates} =
        Accounting.duplicate_check(user_id, data, document.content_sha256)

      if verdict == :none do
        []
      else
        resolve_target_documents(candidates, document_id, user_id)
      end
    else
      _ -> []
    end
  end

  @doc """
  Reads contextual accounting/tax-claim metadata for a document (read-only) so
  `EvidencePack` can inform briefs without altering accounting or tax workflows.
  """
  @spec contextual_facts(Scope.t(), integer()) :: map() | nil
  def contextual_facts(%Scope{user: %{id: user_id}}, document_id) do
    case latest_extracted_content(document_id, user_id) do
      %ExtractedContent{} = ec -> build_contextual_facts(ec)
      nil -> nil
    end
  end

  defp build_contextual_facts(%ExtractedContent{} = ec) do
    rd = ec.review_decision
    entry = rd && rd.journal_entry
    claim = entry && entry.tax_deduction_claim
    data = effective_extracted_data(ec) || %ExtractedData{}

    %{
      extraction_status: ec.status,
      review_status: field_or_nil(rd, :review_status),
      invoice_date: data.invoice_date,
      invoice_number: data.invoice_number,
      issuer: data.issuer,
      amount_to_pay_cents: data.amount_to_pay_cents,
      currency: data.currency,
      journal_entry_status: field_or_nil(entry, :status),
      source_file_reuse_confirmed: field_or_nil(entry, :source_file_reuse_confirmed) || false,
      tax_deduction_status: field_or_nil(claim, :status),
      tax_year: field_or_nil(claim, :tax_year)
    }
  end

  defp field_or_nil(nil, _field), do: nil
  defp field_or_nil(struct, field), do: Map.get(struct, field)

  defp latest_extracted_content(document_id, user_id) do
    from(ec in ExtractedContent,
      where: ec.document_id == ^document_id and ec.user_id == ^user_id,
      order_by: [desc: ec.inserted_at, desc: ec.id],
      limit: 1,
      preload: [review_decision: [journal_entry: :tax_deduction_claim]]
    )
    |> Repo.one()
  end

  defp effective_extracted_data(%ExtractedContent{review_decision: %ReviewDecision{} = rd}) do
    ReviewDecision.effective_data(rd)
  end

  defp effective_extracted_data(%ExtractedContent{extracted_data: %ExtractedData{} = data}),
    do: data

  defp effective_extracted_data(_ec), do: nil

  defp reuse_confirmed_for_extraction?(%ExtractedContent{
         review_decision: %ReviewDecision{
           journal_entry: %JournalEntry{source_file_reuse_confirmed: true}
         }
       }),
       do: true

  defp reuse_confirmed_for_extraction?(_ec), do: false

  defp resolve_target_documents(candidates, source_document_id, user_id) do
    candidates
    |> Enum.reject(fn %{entry: entry} -> entry.source_file_reuse_confirmed end)
    |> Enum.map(fn %{entry: entry, reason: reason} ->
      {entry.id, reason, entry.review_decision_id}
    end)
    |> resolve_document_ids(source_document_id, user_id)
  end

  defp resolve_document_ids([], _source_document_id, _user_id), do: []

  defp resolve_document_ids(entries, source_document_id, user_id) do
    rd_ids = Enum.map(entries, &elem(&1, 2)) |> Enum.uniq()

    doc_by_rd =
      from(rd in ReviewDecision,
        join: ec in ExtractedContent,
        on: ec.id == rd.extracted_content_id,
        where: rd.id in ^rd_ids and ec.user_id == ^user_id,
        select: {rd.id, ec.document_id}
      )
      |> Repo.all()
      |> Map.new()

    entries
    |> Enum.flat_map(fn {je_id, reason, rd_id} ->
      case Map.get(doc_by_rd, rd_id) do
        target_doc_id
        when is_integer(target_doc_id) and target_doc_id != source_document_id ->
          [
            %{
              target_document_id: target_doc_id,
              reason: reason,
              journal_entry_id: je_id
            }
          ]

        _ ->
          []
      end
    end)
    |> Enum.uniq_by(& &1.target_document_id)
  end
end
