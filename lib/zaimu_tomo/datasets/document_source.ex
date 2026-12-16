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
    doc = Map.merge(record, record["document"] || %{})
    key = non_blank(doc["s3_key"])
    name = non_blank(doc["filename"]) || key

    with {:ok, mode} <- DecisionSpec.normalize_input_mode(Keyword.get(opts, :input_mode, :pdf)),
         :ok <- check_record(doc, key, mode),
         hint = mime_hint(non_blank(doc["mime_type"]), name),
         :ok <- precheck(hint, mode),
         {:ok, bytes} <- fetch_bytes(key, opts),
         :ok <- verify_sha256(bytes, non_blank(doc["content_sha256"])),
         mime = hint || sniff_mime(bytes),
         :ok <- check_mime(mime, mode) do
      {:ok, %{bytes: bytes, mime_type: mime, filename: Path.basename(name), s3_key: key}}
    end
  end

  def validate_source(:ocr, _opts), do: :ok

  def validate_source(_mode, opts) do
    dir = non_blank(opts[:documents_dir])

    cond do
      dir && not File.dir?(dir) -> {:error, {:documents_dir_not_found, dir}}
      dir || opts[:documents_from_s3] -> :ok
      true -> {:error, :missing_document_source}
    end
  end

  defp check_record(_, _, :ocr), do: {:error, {:unsupported_input_mode, :ocr}}

  defp check_record(%{"file_matches_posted_snapshot" => false}, _, _),
    do: {:skip, :snapshot_mismatch}

  defp check_record(_, nil, _), do: {:skip, :no_document_source}

  defp check_record(_, key, _) do
    if String.contains?(key, <<0>>) or Path.type(key) != :relative or ".." in Path.split(key),
      do: {:error, :unsafe_document_path},
      else: :ok
  end

  defp precheck(nil, _), do: :ok
  defp precheck(mime, mode), do: check_mime(mime, mode)

  defp check_mime(mime, mode) do
    cond do
      DecisionSpec.supports_mime?(mode, mime) -> :ok
      DecisionSpec.evidence(mode) == :pdf -> {:skip, :non_pdf_document}
      true -> {:skip, :unsupported_document_mime}
    end
  end

  defp mime_hint(nil, name) do
    case MIME.from_path(String.downcase(name)) do
      "application/octet-stream" -> nil
      mime -> mime
    end
  end

  defp mime_hint(mime, _) do
    base =
      mime
      |> String.split(";", parts: 2)
      |> hd()
      |> String.trim()
      |> String.downcase()

    if base == "image/jpg", do: "image/jpeg", else: base
  end

  defp sniff_mime(<<"%PDF-", _rest::binary>>), do: @pdf_mime

  defp sniff_mime(<<0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A, _rest::binary>>),
    do: "image/png"

  defp sniff_mime(<<0xFF, 0xD8, 0xFF, _rest::binary>>), do: "image/jpeg"
  defp sniff_mime(<<"RIFF", _size::binary-size(4), "WEBP", _rest::binary>>), do: "image/webp"
  defp sniff_mime(<<"GIF8", _rest::binary>>), do: "image/gif"
  defp sniff_mime(_bytes), do: nil

  defp fetch_bytes(key, opts) do
    dir = non_blank(opts[:documents_dir])

    case dir && read_local(dir, key) do
      missing when missing in [nil, {:error, :document_not_found}] ->
        cond do
          opts[:documents_from_s3] -> read_from_s3(key)
          dir -> missing
          true -> {:error, :no_document_source}
        end

      result ->
        result
    end
  end

  # A mirror may include the documents/ prefix or start immediately below it.
  defp read_local(dir, key) do
    case read_relative(dir, key) do
      {:error, :document_not_found} ->
        case key do
          "documents/" <> rest -> read_relative(dir, rest)
          _ -> {:error, :document_not_found}
        end

      result ->
        result
    end
  end

  defp read_relative(dir, key) do
    case :filelib.safe_relative_path(key, dir) do
      :unsafe ->
        {:error, :unsafe_document_path}

      path ->
        case File.read(Path.join(dir, path)) do
          {:error, :enoent} -> {:error, :document_not_found}
          {:error, reason} -> {:error, {:file_read_error, reason}}
          ok -> ok
        end
    end
  end

  defp read_from_s3(s3_key) do
    case Storage.read_object(s3_key) do
      {:ok, bytes} -> {:ok, bytes}
      {:error, :not_found} -> {:error, :document_not_found}
      {:error, reason} -> {:error, {:storage_error, reason}}
    end
  end

  defp verify_sha256(_, nil), do: :ok

  defp verify_sha256(bytes, sha) do
    if Fingerprint.sha256(bytes) == String.downcase(sha),
      do: :ok,
      else: {:error, :sha256_mismatch}
  end

  defp non_blank(value) when is_binary(value) do
    trimmed = String.trim(value)
    if trimmed == "", do: nil, else: trimmed
  end

  defp non_blank(_other), do: nil
end
