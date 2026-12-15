defmodule ZaimuTomo.Payslips.AttemptOutcomes do
  @moduledoc """
  Records a discarded payslip extraction attempt once Oban has settled it, as
  `ZaimuTomo.Statements.AttemptOutcomes` does for statements: a final attempt
  that raised, crashed, or timed out, and a job `Oban.Lifeline` discarded
  after its node died. Both delegate to `ExtractJob.record_discarded/2`, so
  every write to the extraction facts stays in `ExtractJob`.
  """

  import Ecto.Query, only: [from: 2]

  require Logger

  alias ZaimuTomo.DocumentProcessing.AttemptOutcomes, as: OCRAttemptOutcomes
  alias ZaimuTomo.Payslips.ExtractJob
  alias ZaimuTomo.Repo

  @handler_id "zaimu-tomo-payslip-attempt-outcomes"
  @events [[:oban, :job, :exception], [:oban, :plugin, :stop]]
  @worker inspect(ExtractJob)

  @doc "Attaches the handler to Oban's job and plugin events. Safe to call repeatedly."
  @spec attach() :: :ok
  def attach do
    case :telemetry.attach_many(@handler_id, @events, &__MODULE__.handle_event/4, nil) do
      :ok -> :ok
      {:error, :already_exists} -> :ok
    end
  end

  @doc false
  def handle_event(event, _measurements, meta, _config) do
    handle(event, meta)
  rescue
    error ->
      Logger.warning("[Payslips] Attempt outcome not handled: #{inspect(error.__struct__)}")
  end

  defp handle(
         [:oban, :job, :exception],
         %{
           state: :discard,
           job: %Oban.Job{worker: @worker, args: %{"payslip_id" => id}},
           reason: reason
         }
       ) do
    ExtractJob.record_discarded(id, OCRAttemptOutcomes.failure_code(reason))
  end

  defp handle([:oban, :plugin, :stop], %{plugin: Oban.Lifeline, discarded_jobs: [_ | _] = jobs}) do
    ids = Enum.map(jobs, & &1.id)

    from(j in Oban.Job, where: j.id in ^ids and j.worker == @worker)
    |> Repo.all()
    |> Enum.each(fn %Oban.Job{args: %{"payslip_id" => id}} ->
      ExtractJob.record_discarded(id, "job_interrupted")
    end)
  end

  defp handle(_event, _meta), do: :ok
end
