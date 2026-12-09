defmodule ZaimuTomo.DocumentEvidence do
  @moduledoc """
  Scoped context for durable OCR source text, deterministic page-bounded
  excerpts, and PostgreSQL full-text search.

  Every public retrieval function takes `%ZaimuTomo.Accounts.Scope{}` as its
  first argument and enforces `user_id == scope.user.id` at the query boundary.
  Inaccessible documents and excerpts behave as missing.
  """

  import Ecto.Query, warn: false

  alias ZaimuTomo.Accounts.Scope
  alias ZaimuTomo.DocumentEvidence.DocumentText
  alias ZaimuTomo.DocumentEvidence.DocumentTextExcerpt
  alias ZaimuTomo.DocumentEvidence.Segmenter
  alias ZaimuTomo.DocumentProcessing.ExtractedContent.ExtractedContent
  alias ZaimuTomo.Repo

  @default_search_limit 20
  @max_search_limit 50
  @default_backfill_batch_size 100

  @doc """
  Persists canonical OCR text and deterministic excerpts for one
  `ExtractedContent` row whenever `raw_ocr_response` contains non-blank OCR
  pages.

  Idempotent on `extracted_content_id`: calling it again for an extraction that
  already has a `document_texts` row returns `{:ok, existing}` without mutating
  existing excerpts or citations.
  """
  @spec persist_from_ocr_response(ExtractedContent.t(), map() | nil, keyword()) ::
          {:ok, DocumentText.t()} | {:skip, atom()} | {:error, term()}
  def persist_from_ocr_response(extracted_content, raw_ocr_response, opts \\ [])

  def persist_from_ocr_response(%ExtractedContent{user_id: nil}, _raw_ocr_response, _opts) do
    {:skip, :missing_user}
  end

  def persist_from_ocr_response(%ExtractedContent{} = content, raw_ocr_response, opts) do
    case Repo.get_by(DocumentText, extracted_content_id: content.id) do
      %DocumentText{} = existing ->
        {:ok, Repo.preload(existing, excerpts: ordered_excerpts_query())}

      nil ->
        insert_from_ocr_response(content, raw_ocr_response, opts)
    end
  end

  defp insert_from_ocr_response(content, raw_ocr_response, opts) do
    case Segmenter.build(raw_ocr_response, opts) do
      {:ok, segmented} ->
        insert_segmented(content, segmented)

      {:error, reason} when reason in [:no_ocr_pages, :empty_ocr_text] ->
        {:skip, reason}

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp insert_segmented(content, segmented) do
    attrs = %{
      document_id: content.document_id,
      extracted_content_id: content.id,
      user_id: content.user_id,
      body: segmented.body,
      page_offsets: segmented.page_offsets,
      checksum: segmented.checksum
    }

    with {:ok, doc_text} <- %DocumentText{} |> DocumentText.changeset(attrs) |> Repo.insert(),
         {:ok, excerpts} <- insert_excerpts(doc_text.id, segmented.excerpts) do
      {:ok, %{doc_text | excerpts: excerpts}}
    end
  end

  defp insert_excerpts(document_text_id, excerpt_list) do
    now = DateTime.utc_now(:second)

    rows =
      Enum.map(excerpt_list, fn attrs ->
        changeset =
          %DocumentTextExcerpt{}
          |> DocumentTextExcerpt.changeset(Map.put(attrs, :document_text_id, document_text_id))

        if changeset.valid? do
          attrs
          |> Map.put(:document_text_id, document_text_id)
          |> Map.put(:inserted_at, now)
          |> Map.put(:updated_at, now)
        else
          {:invalid, changeset}
        end
      end)

    case Enum.find(rows, &match?({:invalid, _}, &1)) do
      {:invalid, changeset} ->
        {:error, changeset}

      nil ->
        {_count, inserted} = Repo.insert_all(DocumentTextExcerpt, rows, returning: true)
        {:ok, Enum.sort_by(inserted, & &1.position)}
    end
  end

  @doc "Returns `true` when `document_id` has persisted OCR text owned by `scope.user`."
  @spec has_text?(Scope.t(), integer() | String.t()) :: boolean()
  def has_text?(%Scope{user: %{id: user_id}}, document_id) do
    Repo.exists?(
      from(dt in DocumentText,
        where: dt.user_id == ^user_id and dt.document_id == ^document_id
      )
    )
  end

  @doc """
  Returns the latest `DocumentText` (with ordered `:excerpts`) for a document
  owned by `scope`, or `nil` when absent or inaccessible.
  """
  @spec get_latest_text(Scope.t(), integer() | String.t()) :: DocumentText.t() | nil
  def get_latest_text(%Scope{user: %{id: user_id}}, document_id) do
    from(dt in DocumentText,
      where: dt.user_id == ^user_id and dt.document_id == ^document_id,
      order_by: [desc: dt.extracted_content_id, desc: dt.id],
      limit: 1,
      preload: [excerpts: ^ordered_excerpts_query()]
    )
    |> Repo.one()
  end

  @doc """
  Fetches the latest `DocumentText` for a document owned by `scope`.
  """
  @spec fetch_text(Scope.t(), integer() | String.t()) ::
          {:ok, DocumentText.t()} | {:error, :not_found}
  def fetch_text(%Scope{} = scope, document_id) do
    case get_latest_text(scope, document_id) do
      %DocumentText{} = text -> {:ok, text}
      nil -> {:error, :not_found}
    end
  end

  @doc """
  Returns ordered excerpts for the document's latest `DocumentText`, or `[]`.
  """
  @spec list_excerpts(Scope.t(), integer() | String.t()) :: [DocumentTextExcerpt.t()]
  def list_excerpts(%Scope{} = scope, document_id) do
    case get_latest_text(scope, document_id) do
      %DocumentText{excerpts: excerpts} -> excerpts
      nil -> []
    end
  end

  @doc """
  Fetches excerpts by ID strictly within `scope.user`. Foreign or nonexistent
  IDs are omitted.
  """
  @spec fetch_excerpts_by_ids(Scope.t(), [integer()]) :: [DocumentTextExcerpt.t()]
  def fetch_excerpts_by_ids(%Scope{}, []), do: []

  def fetch_excerpts_by_ids(%Scope{user: %{id: user_id}}, excerpt_ids)
      when is_list(excerpt_ids) do
    from(e in DocumentTextExcerpt,
      join: dt in DocumentText,
      on: dt.id == e.document_text_id,
      where: dt.user_id == ^user_id and e.id in ^excerpt_ids,
      order_by: [asc: e.document_text_id, asc: e.position],
      preload: [document_text: dt]
    )
    |> Repo.all()
  end

  @doc """
  Searches the user's latest persisted OCR text per document using PostgreSQL's
  `simple` + `zaimu_unaccent` full-text search index.

  Options:

    * `:limit` — maximum documents returned (default 20, capped at 50)
    * `:exclude_document_id` — optional document ID to exclude (e.g. the query source)
  """
  @spec search_texts(Scope.t(), String.t(), keyword()) :: [
          %{document_id: integer(), document_text: DocumentText.t(), rank: float()}
        ]
  def search_texts(%Scope{user: %{id: user_id}}, query_text, opts \\ [])
      when is_binary(query_text) do
    trimmed = String.trim(query_text)

    if trimmed == "" do
      []
    else
      limit =
        opts |> Keyword.get(:limit, @default_search_limit) |> min(@max_search_limit) |> max(1)

      exclude_id = Keyword.get(opts, :exclude_document_id)

      latest_ids =
        from(dt in DocumentText,
          where: dt.user_id == ^user_id,
          distinct: dt.document_id,
          order_by: [asc: dt.document_id, desc: dt.extracted_content_id, desc: dt.id],
          select: dt.id
        )

      base =
        from(dt in DocumentText,
          where: dt.id in subquery(latest_ids),
          where: dt.user_id == ^user_id,
          where:
            fragment(
              "search_vector @@ websearch_to_tsquery('simple', zaimu_unaccent(?))",
              ^trimmed
            ),
          select: %{
            document_id: dt.document_id,
            document_text: dt,
            rank:
              fragment(
                "ts_rank_cd(search_vector, websearch_to_tsquery('simple', zaimu_unaccent(?)))",
                ^trimmed
              )
          },
          order_by: [
            desc:
              fragment(
                "ts_rank_cd(search_vector, websearch_to_tsquery('simple', zaimu_unaccent(?)))",
                ^trimmed
              ),
            desc: dt.id
          ],
          limit: ^limit
        )

      base =
        if is_integer(exclude_id),
          do: where(base, [dt], dt.document_id != ^exclude_id),
          else: base

      base
      |> Repo.all()
      |> Enum.map(fn row ->
        %{
          row
          | document_text: Repo.preload(row.document_text, excerpts: ordered_excerpts_query())
        }
      end)
    end
  end

  @doc """
  Idempotent, resumable backfill that derives `document_texts` and
  `document_text_excerpts` from existing `extracted_content.raw_llm_response`
  rows that have OCR `"pages"` and no persisted text yet.

  Options:

    * `:batch_size` — rows scanned per batch (default 100)
    * `:dry_run` — when `true`, counts eligible rows without writing
  """
  @spec backfill_from_extractions(keyword()) ::
          {:ok,
           %{
             scanned: non_neg_integer(),
             created: non_neg_integer(),
             skipped: non_neg_integer(),
             failed: non_neg_integer(),
             dry_run: boolean()
           }}
  def backfill_from_extractions(opts \\ []) do
    batch_size = Keyword.get(opts, :batch_size, @default_backfill_batch_size)
    dry_run? = Keyword.get(opts, :dry_run, false)

    initial = %{scanned: 0, created: 0, skipped: 0, failed: 0, dry_run: dry_run?}
    {:ok, do_backfill(0, batch_size, dry_run?, initial)}
  end

  defp do_backfill(after_id, batch_size, dry_run?, acc) do
    rows =
      from(ec in ExtractedContent,
        left_join: dt in DocumentText,
        on: dt.extracted_content_id == ec.id,
        where: ec.id > ^after_id,
        where: is_nil(dt.id),
        where: not is_nil(ec.raw_llm_response),
        where: not is_nil(ec.user_id),
        order_by: [asc: ec.id],
        limit: ^batch_size
      )
      |> Repo.all()

    case rows do
      [] ->
        acc

      batch ->
        next_acc = Enum.reduce(batch, acc, &backfill_one(&1, dry_run?, &2))
        last_id = List.last(batch).id
        do_backfill(last_id, batch_size, dry_run?, next_acc)
    end
  end

  defp backfill_one(ec, true, acc) do
    acc = %{acc | scanned: acc.scanned + 1}

    case Segmenter.build(ec.raw_llm_response) do
      {:ok, _segmented} -> %{acc | created: acc.created + 1}
      {:error, _reason} -> %{acc | skipped: acc.skipped + 1}
    end
  end

  defp backfill_one(ec, false, acc) do
    acc = %{acc | scanned: acc.scanned + 1}

    case persist_from_ocr_response(ec, ec.raw_llm_response) do
      {:ok, _text} -> %{acc | created: acc.created + 1}
      {:skip, _reason} -> %{acc | skipped: acc.skipped + 1}
      {:error, _reason} -> %{acc | failed: acc.failed + 1}
    end
  end

  @doc "Formats a `backfill_from_extractions/1` summary for CLI output."
  @spec format_backfill_summary(map()) :: String.t()
  def format_backfill_summary(summary) do
    prefix = if summary.dry_run, do: "Dry run: ", else: ""

    "#{prefix}scanned=#{summary.scanned} created=#{summary.created} " <>
      "skipped=#{summary.skipped} failed=#{summary.failed}"
  end

  defp ordered_excerpts_query do
    from(e in DocumentTextExcerpt, order_by: [asc: e.position])
  end
end
