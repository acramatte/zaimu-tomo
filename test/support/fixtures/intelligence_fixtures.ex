defmodule ZaimuTomo.IntelligenceFixtures do
  @moduledoc """
  Shared test fixtures and Langfuse-disabling setup helper for Document
  Evidence tests.
  """

  alias ZaimuTomo.DocumentEvidence
  alias ZaimuTomo.DocumentsFixtures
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

  defp maybe_put(map, _key, nil), do: map
  defp maybe_put(map, key, val), do: Map.put(map, key, val)
end
