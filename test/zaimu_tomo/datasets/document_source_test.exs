defmodule ZaimuTomo.Datasets.DocumentSourceTest do
  use ExUnit.Case, async: true

  alias ZaimuTomo.Datasets.DocumentSource
  alias ZaimuTomo.Fingerprint
  alias ZaimuTomo.Storage

  @tag :tmp_dir
  test "loads canonical and eval PDFs from documents_dir including rclone flat layout", %{
    tmp_dir: tmp_dir
  } do
    pdf_a = "%PDF-1.4\ninvoice A\n%%EOF"
    pdf_b = "%PDF-1.4\ninvoice B\n%%EOF"

    nested_dir = Path.join(tmp_dir, "documents")
    File.mkdir_p!(nested_dir)
    File.write!(Path.join(nested_dir, "doc-a.pdf"), pdf_a)
    File.write!(Path.join(tmp_dir, "doc-b.pdf"), pdf_b)

    canonical_rec = %{
      "document" => %{
        "s3_key" => "documents/doc-a.pdf",
        "mime_type" => "application/pdf",
        "filename" => "receipt_a.pdf",
        "content_sha256" => Fingerprint.sha256(pdf_a),
        "file_matches_posted_snapshot" => true
      }
    }

    eval_rec = %{
      "s3_key" => "documents/doc-b.pdf",
      "mime_type" => "application/pdf",
      "content_sha256" => Fingerprint.sha256(pdf_b)
    }

    assert {:ok, loaded_a} =
             DocumentSource.load(canonical_rec, input_mode: :pdf, documents_dir: tmp_dir)

    assert loaded_a.bytes == pdf_a
    assert loaded_a.mime_type == "application/pdf"
    assert loaded_a.filename == "receipt_a.pdf"
    assert loaded_a.s3_key == "documents/doc-a.pdf"

    assert {:ok, loaded_b} =
             DocumentSource.load(eval_rec, input_mode: :pdf_ocr, documents_dir: tmp_dir)

    assert loaded_b.bytes == pdf_b
    assert loaded_b.filename == "doc-b.pdf"
  end

  test "loads PDF from S3 storage when documents_from_s3 is true" do
    pdf_bytes = "%PDF-1.4\ns3-object\n%%EOF"
    s3_key = "documents/test-doc-source-#{System.unique_integer([:positive])}.pdf"

    assert {:ok, ^s3_key} = Storage.put_object(s3_key, pdf_bytes)

    rec = %{
      "s3_key" => s3_key,
      "mime_type" => "application/pdf",
      "content_sha256" => Fingerprint.sha256(pdf_bytes)
    }

    assert {:ok, loaded} =
             DocumentSource.load(rec, input_mode: :pdf, documents_from_s3: true)

    assert loaded.bytes == pdf_bytes
    assert loaded.s3_key == s3_key
  end

  @tag :tmp_dir
  test "verifies sha256 digest and skips non-PDF, snapshot mismatch, and missing s3_key rows", %{
    tmp_dir: tmp_dir
  } do
    File.mkdir_p!(Path.join(tmp_dir, "documents"))
    File.write!(Path.join(tmp_dir, "documents/tampered.pdf"), "%PDF-1.4\ntampered")

    tampered = %{
      "s3_key" => "documents/tampered.pdf",
      "mime_type" => "application/pdf",
      "content_sha256" => String.duplicate("0", 64)
    }

    assert {:error, :sha256_mismatch} =
             DocumentSource.load(tampered, input_mode: :pdf, documents_dir: tmp_dir)

    assert {:skip, :snapshot_mismatch} =
             DocumentSource.load(
               %{
                 "s3_key" => "documents/tampered.pdf",
                 "mime_type" => "application/pdf",
                 "file_matches_posted_snapshot" => false
               },
               input_mode: :pdf,
               documents_dir: tmp_dir
             )

    assert {:skip, :no_document_source} =
             DocumentSource.load(%{"s3_key" => "  ", "mime_type" => "application/pdf"},
               input_mode: :pdf,
               documents_dir: tmp_dir
             )

    assert {:skip, :non_pdf_document} =
             DocumentSource.load(
               %{"s3_key" => "documents/scan.png", "mime_type" => "image/png"},
               input_mode: :pdf,
               documents_dir: tmp_dir
             )
  end

  @tag :tmp_dir
  test "accepts both PDF and PNG in :document mode and blocks path traversal", %{tmp_dir: tmp_dir} do
    png_bytes = <<0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A, "png">>
    File.write!(Path.join(tmp_dir, "scan.png"), png_bytes)

    assert {:ok, loaded_img} =
             DocumentSource.load(
               %{"s3_key" => "documents/scan.png", "mime_type" => "image/png"},
               input_mode: :document,
               documents_dir: tmp_dir
             )

    assert loaded_img.mime_type == "image/png"
    File.ln_s!("../outside.pdf", Path.join(tmp_dir, "link.pdf"))

    assert {:error, :unsafe_document_path} =
             DocumentSource.load(%{"s3_key" => "link.pdf"}, documents_dir: tmp_dir)

    assert {:error, :unsafe_document_path} =
             DocumentSource.load(
               %{"s3_key" => "../../etc/passwd", "mime_type" => "application/pdf"},
               input_mode: :pdf,
               documents_dir: tmp_dir
             )
  end
end
