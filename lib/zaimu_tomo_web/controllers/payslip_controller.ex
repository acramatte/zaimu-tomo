defmodule ZaimuTomoWeb.PayslipController do
  use ZaimuTomoWeb, :controller

  require Logger

  alias ZaimuTomo.MediaPreview
  alias ZaimuTomo.Payslips
  alias ZaimuTomo.Storage

  @doc """
  Shows the user's own payslip file inline. Uploads accept only PDFs and
  images, which `MediaPreview` allows inline, with the same headers as the
  document preview.
  """
  def file(conn, %{"id" => id}) do
    mime = fn payslip -> MIME.from_path(payslip.filename) end

    with {:ok, payslip} <- Payslips.fetch_payslip(conn.assigns.current_scope, id),
         {:ok, _kind} <- MediaPreview.previewable?(mime.(payslip), Path.extname(payslip.filename)),
         {:ok, binary} <- Storage.read_object(payslip.object_key) do
      conn
      |> put_resp_header("x-frame-options", "SAMEORIGIN")
      |> put_resp_header("x-content-type-options", "nosniff")
      |> put_resp_header("content-security-policy", "frame-ancestors 'self'")
      |> put_resp_header("content-disposition", "inline")
      |> put_resp_content_type(mime.(payslip))
      |> send_resp(200, binary)
    else
      {:error, :not_found} ->
        send_resp(conn, 404, "Not found")

      {:error, :not_previewable} ->
        send_resp(conn, 415, "Preview not available for this file type")

      {:error, reason} ->
        Logger.error("Payslip file read failed for id=#{id}: #{inspect(reason)}")
        send_resp(conn, 503, "Service unavailable")
    end
  end
end
