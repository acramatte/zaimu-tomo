defmodule Mix.Tasks.ZaimuTomo.BackfillDocumentTexts do
  @moduledoc """
  Backfills `document_texts` and `document_text_excerpts` from existing
  `extracted_content.raw_llm_response` rows that have OCR pages.

      mix zaimu_tomo.backfill_document_texts
      mix zaimu_tomo.backfill_document_texts --dry-run
      mix zaimu_tomo.backfill_document_texts --batch-size 200
  """
  @shortdoc "Backfills durable OCR text and excerpts from stored extraction responses"

  use Mix.Task

  alias ZaimuTomo.Release

  @impl Mix.Task
  def run(args) do
    {parsed, rest, invalid} =
      OptionParser.parse(args, strict: [dry_run: :boolean, batch_size: :integer])

    if rest != [] or invalid != [] do
      Mix.raise("usage: mix zaimu_tomo.backfill_document_texts [--dry-run] [--batch-size N]")
    end

    Release.backfill_document_texts!(parsed)
  end
end
