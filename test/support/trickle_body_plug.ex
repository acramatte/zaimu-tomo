defmodule ZaimuTomo.TrickleBodyPlug do
  @moduledoc """
  A loopback HTTP stub that sends `200` and its headers at once, then trickles
  a JSON body in `chunks` pieces `interval_ms` apart.

  Each chunk arrives well inside any per-read receive timeout, so only a
  wall-clock bound on the whole call can stop the client early. The handler
  stops as soon as the client hangs up.
  """
  @behaviour Plug

  import Plug.Conn

  @doc "Serves the plug on a random loopback port and returns its base URL."
  def start!(start_supervised, body, opts) do
    plug_opts =
      {Jason.encode!(body), Keyword.fetch!(opts, :chunks), Keyword.fetch!(opts, :interval_ms)}

    server =
      start_supervised.({Bandit, plug: {__MODULE__, plug_opts}, ip: {127, 0, 0, 1}, port: 0})

    {:ok, {_address, port}} = ThousandIsland.listener_info(server)
    "http://127.0.0.1:#{port}"
  end

  @impl Plug
  def init(opts), do: opts

  @impl Plug
  def call(conn, {body, chunks, interval_ms}) do
    {:ok, _request_body, conn} = read_body(conn)

    conn =
      conn
      |> put_resp_content_type("application/json")
      |> send_chunked(200)

    body
    |> split(chunks)
    |> Enum.reduce_while(conn, fn piece, conn ->
      Process.sleep(interval_ms)

      case chunk(conn, piece) do
        {:ok, conn} -> {:cont, conn}
        {:error, _closed} -> {:halt, conn}
      end
    end)
  end

  defp split(body, chunks) do
    size = max(div(byte_size(body), chunks), 1)

    Stream.unfold(body, fn
      "" -> nil
      rest when byte_size(rest) <= size -> {rest, ""}
      <<piece::binary-size(^size), rest::binary>> -> {piece, rest}
    end)
  end
end
