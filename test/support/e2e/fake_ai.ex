defmodule ZaimuTomo.E2E.FakeAI do
  @moduledoc """
  A local stand-in for Mistral OCR and the OpenAI-compatible extractor and
  verifier, so browser end-to-end tests run the real Oban jobs, HTTP clients,
  and parsers without network access or API keys.

  `start!/1` serves it on a random port and points the app config at it;
  `answer/1` sets the invoice the extractor reads and the verifier verdict.
  """
  @behaviour Plug

  import Plug.Conn

  @extractor_model "e2e-extractor"
  @verifier_model "e2e-verifier"

  @doc "Starts the server under the test supervisor and routes all AI calls to it."
  def start!(start_supervised) do
    server = start_supervised.({Bandit, plug: __MODULE__, ip: {127, 0, 0, 1}, port: 0})
    {:ok, {_address, port}} = ThousandIsland.listener_info(server)
    base_url = "http://127.0.0.1:#{port}/v1"

    put_env(:mistral, provider: :openai, base_url: base_url, api_key: "e2e-key")
    put_env(:ollama, provider: :ollama, base_url: base_url)
    put_env(:langfuse, enabled: false, environment: "test")

    put_env(:ai_workflow,
      extractor: [backend: :ollama, model: @extractor_model],
      verifier: [backend: :ollama, model: @verifier_model]
    )

    base_url
  end

  @doc "Sets the extracted invoice fields and the verifier verdict for the next runs."
  def answer(invoice, verdict \\ "verified") do
    :persistent_term.put({__MODULE__, :answer}, {invoice, verdict})
  end

  defp put_env(key, value) do
    original = Application.get_env(:zaimu_tomo, key)
    Application.put_env(:zaimu_tomo, key, value)

    ExUnit.Callbacks.on_exit(fn ->
      if original,
        do: Application.put_env(:zaimu_tomo, key, original),
        else: Application.delete_env(:zaimu_tomo, key)
    end)
  end

  @impl true
  def init(opts), do: opts

  @impl true
  def call(%{method: "POST", path_info: ["v1", "files"]} = conn, _opts),
    do: json(conn, %{id: "e2e-file"})

  def call(%{method: "GET", path_info: ["v1", "files", _id, "url"]} = conn, _opts),
    do: json(conn, %{url: "https://files.e2e.test/e2e-file"})

  def call(%{method: "POST", path_info: ["v1", "ocr"]} = conn, _opts) do
    {invoice, _verdict} = :persistent_term.get({__MODULE__, :answer})
    markdown = Enum.map_join(invoice, "\n", fn {field, value} -> "#{field}: #{value}" end)
    json(conn, %{model: "mistral-ocr-e2e", pages: [%{index: 0, markdown: markdown}]})
  end

  def call(%{method: "POST", path_info: ["v1", "chat", "completions"]} = conn, _opts) do
    {:ok, body, conn} = read_body(conn)
    {invoice, verdict} = :persistent_term.get({__MODULE__, :answer})

    content =
      case Jason.decode!(body)["model"] do
        @extractor_model -> invoice
        @verifier_model -> %{status: verdict, reason: "Checked against the OCR text."}
      end

    json(conn, %{
      id: "e2e",
      model: "e2e",
      choices: [
        %{
          index: 0,
          message: %{role: "assistant", content: Jason.encode!(content)},
          finish_reason: "stop"
        }
      ],
      usage: %{prompt_tokens: 1, completion_tokens: 1, total_tokens: 2}
    })
  end

  def call(conn, _opts),
    do: send_resp(conn, 404, "unexpected #{conn.method} #{conn.request_path}")

  defp json(conn, body) do
    conn
    |> put_resp_content_type("application/json")
    |> send_resp(200, Jason.encode!(body))
  end
end
