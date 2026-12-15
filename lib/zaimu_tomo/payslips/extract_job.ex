defmodule ZaimuTomo.Payslips.ExtractJob do
  @moduledoc """
  Reads one uploaded payslip into its figures.

  The only arg is `payslip_id`. One attempt downloads the file, OCRs it, and
  asks the extractor for the employer, month, currency, gross pay, social
  contributions, tax withheld at source, and net pay, with the user's base
  currency as a hint. It runs on the `documents` queue, which already bounds
  concurrent OCR and LLM work.

  `persist/2` and `record_discarded/2` are the only writers of `extracted_at`,
  the figures, and `failure_code`, as in `ZaimuTomo.Statements.ExtractJob`.
  Both lock the payslip row. A success replaces the figures and clears
  `failure_code`; a failure sets `failure_code` and keeps the last good read.
  A transient error on a non-final attempt persists nothing, so Oban retries.
  A deleted payslip cancels the job.
  """
  @live_states [:available, :scheduled, :executing, :retryable]

  use Oban.Worker,
    queue: :documents,
    max_attempts: 5,
    unique: [keys: [:payslip_id], states: @live_states, period: :infinity]

  import Ecto.Query, only: [from: 2]

  require Logger

  alias ZaimuTomo.Accounts.User
  alias ZaimuTomo.DocumentProcessing.{DocumentOCR, ErrorClassification, TemporaryFile}
  alias ZaimuTomo.LLMClient
  alias ZaimuTomo.Payslips
  alias ZaimuTomo.Payslips.Payslip
  alias ZaimuTomo.Repo
  alias ZaimuTomo.Storage

  @doc "String names of the live Oban job states, for Ecto queries on `oban_jobs.state`."
  @spec live_state_names() :: [String.t()]
  def live_state_names, do: Enum.map(@live_states, &Atom.to_string/1)

  @impl Oban.Worker
  def timeout(_job), do: :timer.minutes(10)

  @doc """
  Builds the job for a payslip, with the partial unique index that allows one
  live job per payslip declared as a constraint.
  """
  @spec new_for(Payslip.t()) :: Ecto.Changeset.t()
  def new_for(%Payslip{id: id}) do
    %{payslip_id: id}
    |> new()
    |> Ecto.Changeset.unique_constraint(:args, name: :oban_jobs_one_live_extract_job_per_payslip)
  end

  @impl Oban.Worker
  def perform(%Oban.Job{args: %{"payslip_id" => id}} = job) do
    case Repo.get(Payslip, id) do
      %Payslip{} = payslip -> extract(payslip, job)
      nil -> {:cancel, :payslip_deleted}
    end
  end

  @doc false
  @spec record_discarded(pos_integer(), String.t()) :: :ok
  def record_discarded(id, code) do
    Repo.transact(fn ->
      case lock_payslip(id) do
        nil -> {:error, :payslip_deleted}
        payslip -> write_discarded(payslip, code)
      end
    end)
    |> case do
      {:ok, payslip} ->
        Logger.warning("[Payslips] Extraction failed for payslip #{id} (discarded): #{code}")
        Payslips.broadcast_updated(payslip)
        :ok

      {:error, _reason} ->
        :ok
    end
  end

  defp extract(%Payslip{id: id} = payslip, job) do
    currency = Repo.one!(from u in User, where: u.id == ^payslip.user_id, select: u.base_currency)

    with {:ok, markdown} <- ocr(payslip),
         {:ok, object} <- LLMClient.extract_payslip(markdown, currency) do
      persist(id, {:ok, object})
    else
      {:error, reason} -> settle_error(id, reason, job)
    end
  end

  defp ocr(%Payslip{object_key: object_key}) do
    case TemporaryFile.create(object_key) do
      {:ok, path} ->
        try do
          with {:ok, ^path} <- Storage.get_object(object_key, path),
               {:ok, markdown, _body} <- DocumentOCR.process(path) do
            {:ok, markdown}
          end
        after
          File.rm(path)
        end

      {:error, posix} ->
        {:error, {:scratch_unavailable, posix}}
    end
  end

  defp settle_error(id, reason, %Oban.Job{attempt: attempt, max_attempts: max}) do
    case {ErrorClassification.classify(reason), attempt >= max} do
      {:transient, false} ->
        {:error, ErrorClassification.summarize(reason)}

      {class, _final?} ->
        code = ErrorClassification.summarize(reason)
        Logger.warning("[Payslips] Extraction failed for payslip #{id} (#{class}): #{code}")
        persist(id, {:error, code})
    end
  end

  defp persist(id, result) do
    Repo.transact(fn ->
      case lock_payslip(id) do
        nil -> {:error, :payslip_deleted}
        payslip -> write(payslip, result)
      end
    end)
    |> case do
      {:ok, payslip} ->
        Payslips.broadcast_updated(payslip)
        :ok

      {:error, :payslip_deleted} ->
        {:cancel, :payslip_deleted}
    end
  end

  defp lock_payslip(id) do
    Repo.one(from p in Payslip, where: p.id == ^id, lock: "FOR UPDATE")
  end

  # A Retry started between Oban's discard and this write owns the payslip now.
  defp write_discarded(payslip, code) do
    if Payslips.has_live_job?(payslip.id),
      do: {:error, :already_retrying},
      else: write_failure(payslip, code)
  end

  defp write(payslip, {:error, code}), do: write_failure(payslip, code)

  # A read the changeset refuses (a missing figure, a negative amount, an
  # unknown currency) is a failure the user can retry, not a crash.
  defp write(payslip, {:ok, object}) do
    case Payslip.read_changeset(payslip, object) do
      %Ecto.Changeset{valid?: true} = changeset ->
        Repo.update(changeset)

      %Ecto.Changeset{errors: errors} ->
        Logger.warning(
          "[Payslips] Unusable read for payslip #{payslip.id}: #{inspect(Keyword.keys(errors))}"
        )

        write_failure(payslip, "unusable_read")
    end
  end

  defp write_failure(payslip, code) do
    payslip |> Ecto.Changeset.change(failure_code: code) |> Repo.update()
  end
end
