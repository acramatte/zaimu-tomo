defmodule ZaimuTomo.TypeSafeVerification do
  @moduledoc """
  Enqueues and dispatches System One shadow-verification jobs on the durable
  Oban `:typesafe` queue.

  Dispatches to Cloudflare Workers AI Clef or TypeSafe Jev according to
  `:ai_workflow, :decision, :backend` (`AI_DECISION_BACKEND`, which defaults to
  `cloudflare` outside `:test`). Both use the shared `v2` verification
  questions and shadow result schema.

  Job args are a self-contained command: `extracted_content_id`, the
  `currency_hint` snapshot and an optional W3C `traceparent` string linking the
  job to the caller's trace. OCR markdown and extracted data are never carried
  in `oban_jobs` (private financial text): the job re-derives them from the
  persisted row.
  """

  alias ZaimuTomo.ClefClient
  alias ZaimuTomo.Langfuse
  alias ZaimuTomo.TypeSafeClient
  alias ZaimuTomo.TypeSafeVerification.Worker

  @type backend :: :typesafe | :cloudflare

  @doc "Returns the active decision backend (`:cloudflare` or `:typesafe`) from `:ai_workflow`."
  @spec backend() :: backend()
  def backend do
    decision = Application.get_env(:zaimu_tomo, :ai_workflow, []) |> Keyword.get(:decision, [])

    case Keyword.get(decision, :backend, :typesafe) do
      :cloudflare -> :cloudflare
      "cloudflare" -> :cloudflare
      _default -> :typesafe
    end
  end

  @doc "Returns true when the configured decision backend is enabled."
  @spec enabled?() :: boolean()
  def enabled? do
    case backend() do
      :cloudflare -> ClefClient.enabled?()
      :typesafe -> TypeSafeClient.enabled?()
    end
  end

  @doc "Returns the configured model identifier for the active decision backend."
  @spec configured_model() :: String.t()
  def configured_model do
    case backend() do
      :cloudflare ->
        ClefClient.configured_model()

      :typesafe ->
        Application.get_env(:zaimu_tomo, :typesafe, [])
        |> Keyword.get(:model, TypeSafeClient.default_model())
    end
  end

  @doc "Returns the configured overall request timeout in ms for the active decision backend."
  @spec total_timeout() :: pos_integer()
  def total_timeout do
    case backend() do
      :cloudflare ->
        ClefClient.total_timeout()

      :typesafe ->
        Application.get_env(:zaimu_tomo, :typesafe, [])
        |> Keyword.get(:total_timeout, 10_000)
    end
  end

  @doc "Verifies an extraction using the active decision backend."
  @spec verify_extraction(String.t(), TypeSafeClient.extraction_payload(), String.t()) ::
          {:ok, TypeSafeClient.shadow_result()} | {:error, term()} | :disabled
  def verify_extraction(markdown, extracted_data, currency_hint) do
    case backend() do
      :cloudflare ->
        if ClefClient.enabled?() do
          ClefClient.verify_extraction(markdown, extracted_data, currency_hint)
        else
          :disabled
        end

      :typesafe ->
        TypeSafeClient.verify_extraction(markdown, extracted_data, currency_hint)
    end
  end

  @spec enqueue(%{extracted_content_id: pos_integer(), currency_hint: String.t()}) ::
          {:ok, Oban.Job.t()} | {:error, Ecto.Changeset.t()}
  def enqueue(%{extracted_content_id: extracted_content_id, currency_hint: currency_hint}) do
    %{extracted_content_id: extracted_content_id, currency_hint: currency_hint}
    |> Map.put(:traceparent, Langfuse.traceparent())
    |> Worker.new()
    |> Oban.insert()
  end
end
