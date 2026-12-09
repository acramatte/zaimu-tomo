defmodule ZaimuTomo.DocumentEvidence.Segmenter do
  @moduledoc """
  Deterministic, page-bounded segmentation of Mistral OCR markdown responses.

  ## Offset convention

  Pages are joined with `"\\n\\n"`, matching `DocumentOCR.extract_markdown/1`, so
  live writes and backfills produce identical `body` strings and checksums.
  Every `page_offsets` entry and every excerpt's `start_offset` / `end_offset`
  is a 0-based UTF-8 byte offset into `body` aligned to a UTF-8 codepoint
  boundary. Consequently:

      :binary.part(body, excerpt.start_offset, excerpt.end_offset - excerpt.start_offset) ==
        excerpt.body

  An excerpt never crosses a page boundary and never exceeds
  `DocumentTextExcerpt.max_excerpt_bytes/0`.
  """

  alias ZaimuTomo.DocumentEvidence.DocumentTextExcerpt
  alias ZaimuTomo.DocumentProcessing.DocumentOCR

  @page_separator "\n\n"
  @target_excerpt_bytes 1_200
  @max_excerpt_bytes DocumentTextExcerpt.max_excerpt_bytes()
  @max_body_bytes 2_000_000
  @max_excerpts 500

  @type excerpt_attrs :: %{
          position: non_neg_integer(),
          page_number: pos_integer(),
          start_offset: non_neg_integer(),
          end_offset: pos_integer(),
          body: String.t(),
          token_estimate: pos_integer()
        }

  @type segmented :: %{
          body: String.t(),
          page_offsets: [non_neg_integer()],
          checksum: String.t(),
          excerpts: [excerpt_attrs()]
        }

  @doc """
  Extracts canonical markdown, page offsets, SHA-256 checksum, and deterministic
  page-bounded excerpts from a raw OCR provider response map.

  Returns `{:error, :no_ocr_pages}` when the map does not contain an OCR
  `"pages"` list, `{:error, :empty_ocr_text}` when all pages are blank, or
  `{:error, :body_too_large}` when the joined markdown exceeds the safety cap.
  """
  @spec build(map() | term(), keyword()) :: {:ok, segmented()} | {:error, atom()}
  def build(raw_ocr_response, opts \\ [])

  def build(%{"pages" => pages} = raw_ocr_response, opts) when is_list(pages) do
    target_bytes = Keyword.get(opts, :target_bytes, @target_excerpt_bytes)
    max_bytes = Keyword.get(opts, :max_bytes, @max_excerpt_bytes)

    with {:ok, body, _raw} <- DocumentOCR.extract_markdown(raw_ocr_response),
         :ok <- validate_body(body) do
      page_strings = DocumentOCR.page_markdowns(raw_ocr_response)
      page_offsets = compute_page_offsets(page_strings)

      excerpts =
        page_strings
        |> Enum.with_index(1)
        |> Enum.zip(page_offsets)
        |> Enum.flat_map(fn {{page_text, page_number}, page_offset} ->
          segment_page(page_text, page_number, page_offset, target_bytes, max_bytes)
        end)
        |> Enum.take(@max_excerpts)
        |> Enum.with_index(0)
        |> Enum.map(fn {excerpt, position} -> Map.put(excerpt, :position, position) end)

      if excerpts == [] do
        {:error, :empty_ocr_text}
      else
        {:ok,
         %{
           body: body,
           page_offsets: page_offsets,
           checksum: checksum(body),
           excerpts: excerpts
         }}
      end
    end
  end

  def build(_other, _opts), do: {:error, :no_ocr_pages}

  @doc """
  Computes a deterministic lowercase SHA-256 hex checksum of the OCR body.
  """
  @spec checksum(String.t()) :: String.t()
  def checksum(body) when is_binary(body) do
    :crypto.hash(:sha256, body) |> Base.encode16(case: :lower)
  end

  @doc """
  Conservative token estimate for prompt budget accounting (~4 bytes/token).
  """
  @spec estimate_tokens(String.t()) :: pos_integer()
  def estimate_tokens(text) when is_binary(text) do
    max(1, div(byte_size(text) + 3, 4))
  end

  defp validate_body(body) do
    cond do
      String.trim(body) == "" -> {:error, :empty_ocr_text}
      byte_size(body) > @max_body_bytes -> {:error, :body_too_large}
      true -> :ok
    end
  end

  defp compute_page_offsets([]), do: []

  defp compute_page_offsets(page_strings) do
    sep_size = byte_size(@page_separator)

    {offsets, _cursor} =
      Enum.map_reduce(page_strings, 0, fn page_text, cursor ->
        {cursor, cursor + byte_size(page_text) + sep_size}
      end)

    offsets
  end

  defp segment_page(page_text, page_number, page_offset, target_bytes, max_bytes) do
    page_text
    |> find_paragraph_spans()
    |> Enum.flat_map(&split_oversized_span(page_text, &1, max_bytes))
    |> pack_spans(page_text, target_bytes, max_bytes)
    |> Enum.map(fn {local_start, local_end} ->
      slice = :binary.part(page_text, local_start, local_end - local_start)

      %{
        page_number: page_number,
        start_offset: page_offset + local_start,
        end_offset: page_offset + local_end,
        body: slice,
        token_estimate: estimate_tokens(slice)
      }
    end)
  end

  # Locates non-blank paragraph spans separated by one or more blank lines,
  # returning exact {byte_start, byte_end} tuples trimmed of outer whitespace.
  defp find_paragraph_spans(text) do
    total = byte_size(text)

    Regex.scan(~r/\r?\n[ \t]*\r?\n/, text, return: :index)
    |> Enum.map(fn [{pos, len}] -> {pos, pos + len} end)
    |> spans_between_breaks(0, total, [])
    |> Enum.map(&trim_span(text, &1))
    |> Enum.reject(&is_nil/1)
  end

  defp spans_between_breaks([], cursor, total, acc) do
    if cursor < total, do: Enum.reverse([{cursor, total} | acc]), else: Enum.reverse(acc)
  end

  defp spans_between_breaks([{break_start, break_end} | rest], cursor, total, acc) do
    acc = if break_start > cursor, do: [{cursor, break_start} | acc], else: acc
    spans_between_breaks(rest, break_end, total, acc)
  end

  defp trim_span(text, {start_off, end_off}) when end_off > start_off do
    raw = :binary.part(text, start_off, end_off - start_off)
    trimmed_leading = String.trim_leading(raw)

    if trimmed_leading == "" do
      nil
    else
      lead_delta = byte_size(raw) - byte_size(trimmed_leading)
      trimmed = String.trim_trailing(trimmed_leading)
      new_start = start_off + lead_delta
      {new_start, new_start + byte_size(trimmed)}
    end
  end

  defp trim_span(_text, _span), do: nil

  defp split_oversized_span(_text, {start_off, end_off}, max_bytes)
       when end_off - start_off <= max_bytes do
    [{start_off, end_off}]
  end

  defp split_oversized_span(text, {start_off, end_off}, max_bytes) do
    do_split_oversized(text, start_off, end_off, max_bytes, [])
  end

  defp do_split_oversized(_text, cursor, end_off, _max_bytes, acc) when cursor >= end_off do
    Enum.reverse(acc)
  end

  defp do_split_oversized(text, cursor, end_off, max_bytes, acc)
       when end_off - cursor <= max_bytes do
    acc =
      case trim_span(text, {cursor, end_off}) do
        nil -> acc
        span -> [span | acc]
      end

    Enum.reverse(acc)
  end

  defp do_split_oversized(text, cursor, end_off, max_bytes, acc) do
    split_at = find_safe_split(text, cursor, min(cursor + max_bytes, end_off))

    acc =
      case trim_span(text, {cursor, split_at}) do
        nil -> acc
        span -> [span | acc]
      end

    next_cursor = advance_past_whitespace(text, split_at, end_off)
    do_split_oversized(text, next_cursor, end_off, max_bytes, acc)
  end

  # Prefers splitting at the last whitespace before limit; falls back to the
  # last valid UTF-8 codepoint boundary <= limit so bytes are never split mid-char.
  defp find_safe_split(text, start_off, limit) do
    candidate = safe_utf8_boundary(text, start_off, limit)
    slice = :binary.part(text, start_off, candidate - start_off)

    case Regex.scan(~r/\s+/, slice, return: :index) |> List.last() do
      [{ws_pos, _len}] when ws_pos > 0 -> start_off + ws_pos
      _ -> candidate
    end
  end

  defp safe_utf8_boundary(text, start_off, limit) do
    raw = :binary.part(text, start_off, limit - start_off)
    valid_bytes = valid_utf8_prefix_size(raw)
    if valid_bytes > 0, do: start_off + valid_bytes, else: limit
  end

  defp valid_utf8_prefix_size(binary) do
    case :unicode.characters_to_binary(binary) do
      bin when is_binary(bin) -> byte_size(bin)
      {:incomplete, valid, _rest} -> byte_size(valid)
      {:error, valid, _rest} -> byte_size(valid)
    end
  end

  defp advance_past_whitespace(text, cursor, end_off) when cursor < end_off do
    rest = :binary.part(text, cursor, end_off - cursor)
    trimmed = String.trim_leading(rest)
    cursor + (byte_size(rest) - byte_size(trimmed))
  end

  defp advance_past_whitespace(_text, cursor, _end_off), do: cursor

  # Packs consecutive paragraphs on the same page into excerpts up to target_bytes
  # (never exceeding max_bytes), keeping contiguous offsets in `body`.
  defp pack_spans([], _text, _target_bytes, _max_bytes), do: []

  defp pack_spans([first | rest], _text, target_bytes, max_bytes) do
    {current, acc} =
      Enum.reduce(rest, {first, []}, fn {s, e}, {{cur_s, cur_e}, done} ->
        combined_len = e - cur_s

        if combined_len <= target_bytes and combined_len <= max_bytes do
          {{cur_s, e}, done}
        else
          {{s, e}, [{cur_s, cur_e} | done]}
        end
      end)

    Enum.reverse([current | acc])
  end
end
