defmodule ZaimuTomo.Datasets.DocumentSource do
  @moduledoc """
  Loads raw PDF and image document bytes for offline benchmark replay.

  Supports reading from a local directory (`--documents-dir`, handling both full
  `s3_key` paths and `rclone`-copied flat paths under `documents/`) or directly
  from configured object storage (`--documents-from-s3`). Verifies snapshot flags,
  MIME compatibility with the requested input mode, and `content_sha256` digests.
  """

  alias ZaimuTomo.DecisionSpec
  alias ZaimuTomo.Fingerprint
  alias ZaimuTomo.Storage

  @pdf_mime "application/pdf"
  @supported_image_mimes [
    "image/png",
    "image/jpeg",
    "image/webp",
    "image/gif",
    "image/heic",
    "image/heif"
  ]

  @type document_payload :: %{
          bytes: binary(),
          mime_type: String.t(),
          filename: String.t(),
          s3_key: String.t()
        }

  @type skip_reason ::
          :snapshot_mismatch
          | :no_document_source
          | :non_pdf_document
          | :unsupported_document_mime

  @doc """
  Loads document bytes for a canonical dataset record or flattened eval JSONL row.
  """
  @spec load(map(), keyword()) ::
          {:ok, document_payload()} | {:skip, skip_reason()} | {:error, term()}
  def load(record, opts \\ []) when is_map(record) do
    meta = extract_metadata(record)

    with {:ok, input_mode} <- normalize_document_mode(Keyword.get(opts, :input_mode)),
         :ok <- check_snapshot_integrity(meta.file_matches_posted_snapshot),
         {:ok, s3_key} <- require_s3_key(meta.s3_key),
         {:ok, prechecked_mime} <-
           precheck_mime(meta.mime_type, meta.filename || s3_key, input_mode),
         {:ok, bytes} <- fetch_bytes(s3_key, opts),
         :ok <- verify_sha256(bytes, meta.content_sha256),
         {:ok, mime_type} <- finalize_mime(prechecked_mime, bytes, input_mode) do
      {:ok,
       %{
         bytes: bytes,
         mime_type: mime_type,
         filename: non_blank(meta.filename) || Path.basename(s3_key),
         s3_key: s3_key
       }}
    end
  end

  defp extract_metadata(record) do
    doc =
      case Map.get(record, "document") do
        %{} = map -> map
        _other -> %{}
      end

    %{
      s3_key: fetch_field(doc, record, "s3_key"),
      mime_type: fetch_field(doc, record, "mime_type"),
      filename: fetch_field(doc, record, "filename"),
      content_sha256: fetch_field(doc, record, "content_sha256"),
      file_matches_posted_snapshot: fetch_field(doc, record, "file_matches_posted_snapshot")
    }
  end

  defp fetch_field(doc, record, key) do
    if Map.has_key?(doc, key) do
      Map.get(doc, key)
    else
      Map.get(record, key)
    end
  end

  defp normalize_document_mode(nil), do: {:ok, :pdf}

  defp normalize_document_mode(mode) do
    with {:ok, norm} <- DecisionSpec.normalize_input_mode(mode) do
      if norm in [:pdf, :pdf_ocr, :image, :image_ocr, :document, :document_ocr] do
        {:ok, norm}
      else
        {:error, {:unsupported_input_mode, norm}}
      end
    end
  end

  defp check_snapshot_integrity(false), do: {:skip, :snapshot_mismatch}
  defp check_snapshot_integrity(_other), do: :ok

  defp require_s3_key(s3_key) do
    case non_blank(s3_key) do
      nil -> {:skip, :no_document_source}
      key -> {:ok, key}
    end
  end

  defp precheck_mime(raw_mime, name_hint, input_mode) do
    case resolve_mime_hint(raw_mime, name_hint) do
      nil -> {:ok, nil}
      mime -> validate_mime_for_mode(mime, input_mode)
    end
  end

  defp finalize_mime(mime, _bytes, _input_mode) when is_binary(mime), do: {:ok, mime}

  defp finalize_mime(nil, bytes, input_mode) do
    case sniff_mime(bytes) do
      nil -> reject_mime_for_mode(input_mode)
      mime -> validate_mime_for_mode(mime, input_mode)
    end
  end

  defp resolve_mime_hint(raw_mime, name_hint) do
    case non_blank(raw_mime) do
      nil -> infer_mime_from_name(name_hint)
      mime -> normalize_mime(mime)
    end
  end

  defp normalize_mime(mime) do
    base =
      mime
      |> String.split(";", parts: 2)
      |> hd()
      |> String.trim()
      |> String.downcase()

    if base == "image/jpg", do: "image/jpeg", else: base
  end

  @ext_mimes %{
    ".pdf" => @pdf_mime,
    ".png" => "image/png",
    ".jpg" => "image/jpeg",
    ".jpeg" => "image/jpeg",
    ".webp" => "image/webp",
    ".gif" => "image/gif",
    ".heic" => "image/heic",
    ".heif" => "image/heif"
  }

  defp infer_mime_from_name(name) when is_binary(name) do
    Map.get(@ext_mimes, name |> Path.extname() |> String.downcase())
  end

  defp infer_mime_from_name(_other), do: nil

  defp sniff_mime(<<"%PDF-", _rest::binary>>), do: @pdf_mime

  defp sniff_mime(<<0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A, _rest::binary>>),
    do: "image/png"

  defp sniff_mime(<<0xFF, 0xD8, 0xFF, _rest::binary>>), do: "image/jpeg"
  defp sniff_mime(<<"RIFF", _size::binary-size(4), "WEBP", _rest::binary>>), do: "image/webp"
  defp sniff_mime(<<"GIF8", _rest::binary>>), do: "image/gif"
  defp sniff_mime(_bytes), do: nil

  defp validate_mime_for_mode(mime, mode) when mode in [:pdf, :pdf_ocr] do
    if mime == @pdf_mime, do: {:ok, mime}, else: {:skip, :non_pdf_document}
  end

  defp validate_mime_for_mode(mime, mode) when mode in [:image, :image_ocr] do
    if mime in @supported_image_mimes, do: {:ok, mime}, else: {:skip, :unsupported_document_mime}
  end

  defp validate_mime_for_mode(mime, mode) when mode in [:document, :document_ocr] do
    if mime == @pdf_mime or mime in @supported_image_mimes do
      {:ok, mime}
    else
      {:skip, :unsupported_document_mime}
    end
  end

  defp reject_mime_for_mode(mode) when mode in [:pdf, :pdf_ocr], do: {:skip, :non_pdf_document}

  defp reject_mime_for_mode(mode) when mode in [:image, :image_ocr, :document, :document_ocr],
    do: {:skip, :unsupported_document_mime}

  defp fetch_bytes(s3_key, opts) do
    dir = non_blank(Keyword.get(opts, :documents_dir))
    from_s3 = Keyword.get(opts, :documents_from_s3, false)

    cond do
      dir != nil ->
        fetch_from_dir_or_s3(dir, s3_key, from_s3)

      from_s3 == true ->
        read_from_s3(s3_key)

      true ->
        {:error, :no_document_source}
    end
  end

  defp fetch_from_dir_or_s3(dir, s3_key, from_s3) do
    case read_from_local_dir(dir, s3_key) do
      {:ok, bytes} ->
        {:ok, bytes}

      {:error, :document_not_found} when from_s3 == true ->
        read_from_s3(s3_key)

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp read_from_local_dir(dir, s3_key) do
    with {:ok, candidates} <- safe_candidate_paths(dir, s3_key) do
      find_first_regular_file(candidates)
    end
  end

  defp safe_candidate_paths(dir, s3_key) do
    root = Path.expand(dir)
    root_prefix = if String.ends_with?(root, "/"), do: root, else: root <> "/"

    with :ok <- validate_relative_key(s3_key) do
      primary = Path.expand(s3_key, root)

      candidates =
        case stripped_documents_key(s3_key) do
          nil -> [primary]
          stripped -> [primary, Path.expand(stripped, root)]
        end

      if Enum.all?(candidates, &String.starts_with?(&1, root_prefix)) do
        {:ok, Enum.uniq(candidates)}
      else
        {:error, :unsafe_document_path}
      end
    end
  end

  defp validate_relative_key(s3_key) do
    cond do
      String.contains?(s3_key, <<0>>) -> {:error, :unsafe_document_path}
      Path.type(s3_key) != :relative -> {:error, :unsafe_document_path}
      ".." in Path.split(s3_key) -> {:error, :unsafe_document_path}
      true -> :ok
    end
  end

  defp stripped_documents_key("documents/" <> rest) when rest != "", do: rest
  defp stripped_documents_key(_other), do: nil

  defp find_first_regular_file([]), do: {:error, :document_not_found}

  defp find_first_regular_file([path | rest]) do
    case File.read(path) do
      {:ok, bytes} -> {:ok, bytes}
      {:error, :enoent} -> find_first_regular_file(rest)
      {:error, reason} -> {:error, {:file_read_error, reason}}
    end
  end

  defp read_from_s3(s3_key) do
    case Storage.read_object(s3_key) do
      {:ok, bytes} -> {:ok, bytes}
      {:error, :not_found} -> {:error, :document_not_found}
      {:error, reason} -> {:error, {:storage_error, reason}}
    end
  end

  defp verify_sha256(bytes, expected_sha) do
    case non_blank(expected_sha) do
      nil ->
        :ok

      sha ->
        actual = Fingerprint.sha256(bytes)

        if actual == String.downcase(sha) do
          :ok
        else
          {:error, :sha256_mismatch}
        end
    end
  end

  defp non_blank(value) when is_binary(value) do
    trimmed = String.trim(value)
    if trimmed == "", do: nil, else: trimmed
  end

  defp non_blank(_other), do: nil
end
