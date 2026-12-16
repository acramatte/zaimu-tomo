defmodule ZaimuTomo.Payslips do
  @moduledoc """
  Uploaded payslips, read into figures by `ZaimuTomo.Payslips.ExtractJob`.

  Payslips follow the statements pattern: the file and its extraction job are
  stored in one transaction, only the job writes the read figures, and the
  status is derived on read by `status/2`. Unlike statement lines, the figures
  feed a total, so they count only after the user confirms them as an income
  record (`ZaimuTomo.Income.create_income_record/3`).
  """

  import Ecto.Query, warn: false

  require Logger

  alias Ecto.Multi
  alias ZaimuTomo.Accounts.Scope
  alias ZaimuTomo.DocumentProcessing.ErrorClassification
  alias ZaimuTomo.Payslips.{ExtractJob, Payslip}
  alias ZaimuTomo.Repo
  alias ZaimuTomo.Storage

  @extract_job_worker inspect(ExtractJob)
  @accepted_extensions ~w(.pdf .jpg .jpeg .png)

  @type status :: :processing | :ready | :failed | :stalled
  @type check :: :balanced | {:off_by, integer()}
  @type entry :: %{payslip: Payslip.t(), status: status()}

  @doc "Lowercase file extensions accepted for payslip uploads."
  @spec accepted_extensions() :: [String.t()]
  def accepted_extensions, do: @accepted_extensions

  @doc """
  Stores an uploaded payslip and inserts it with its extraction job in one
  transaction. When the user already uploaded the same bytes, the new object
  is deleted and the earlier payslip is returned as
  `{:error, {:already_uploaded, payslip}}`.
  """
  @spec upload_payslip(Scope.t(), Path.t(), String.t()) ::
          {:ok, Payslip.t()}
          | {:error, {:already_uploaded, Payslip.t()}}
          | {:error, Ecto.Changeset.t()}
          | {:error, term()}
  def upload_payslip(%Scope{} = scope, path, filename) do
    with {:ok, stored} <- Storage.store_upload(path, filename, "payslips") do
      Multi.new()
      |> Multi.insert(
        :payslip,
        Payslip.upload_changeset(%Payslip{user_id: scope.user.id}, stored)
      )
      |> Oban.insert(:job, fn %{payslip: payslip} -> ExtractJob.new_for(payslip) end)
      |> Repo.transaction()
      |> case do
        {:ok, %{payslip: payslip}} ->
          broadcast_updated(payslip)
          {:ok, payslip}

        {:error, :payslip, changeset, _changes} ->
          _ = Storage.delete_object(stored.object_key)
          already_uploaded_or(scope, stored.content_sha256, changeset)

        {:error, _operation, reason, _changes} ->
          _ = Storage.delete_object(stored.object_key)
          {:error, reason}
      end
    end
  end

  defp already_uploaded_or(scope, content_sha256, changeset) do
    duplicate? =
      Enum.any?(changeset.errors, fn {_field, {_message, opts}} ->
        opts[:constraint_name] == "payslips_user_id_content_sha256_index"
      end)

    case duplicate? &&
           Repo.get_by(Payslip, user_id: scope.user.id, content_sha256: content_sha256) do
      %Payslip{} = existing -> {:error, {:already_uploaded, existing}}
      _ -> {:error, changeset}
    end
  end

  @doc """
  The scope's payslips with their status, newest upload first, each with its
  confirmed income record preloaded (nil until confirmed).
  """
  @spec list_payslips(Scope.t()) :: [entry()]
  def list_payslips(%Scope{} = scope) do
    payslips =
      from(p in Payslip,
        where: p.user_id == ^scope.user.id,
        order_by: [desc: p.inserted_at, desc: p.id],
        preload: :income_record
      )
      |> Repo.all()

    live_ids = payslips |> Enum.map(& &1.id) |> live_payslip_ids() |> MapSet.new()

    Enum.map(payslips, fn payslip ->
      %{payslip: payslip, status: status(payslip, MapSet.member?(live_ids, payslip.id))}
    end)
  end

  @spec fetch_payslip(Scope.t(), term()) :: {:ok, Payslip.t()} | {:error, :not_found}
  def fetch_payslip(%Scope{} = scope, id) do
    with {:ok, id} <- Ecto.Type.cast(:id, id),
         %Payslip{} = payslip <- Repo.get_by(Payslip, id: id, user_id: scope.user.id) do
      {:ok, payslip}
    else
      _ -> {:error, :not_found}
    end
  end

  @doc """
  Returns every persisted payslip object key in a stable order. Unscoped
  because storage maintenance verifies the whole collection.
  """
  @spec list_payslip_object_keys() :: [String.t()]
  def list_payslip_object_keys do
    Repo.all(from p in Payslip, order_by: [asc: p.id], select: p.object_key)
  end

  @doc """
  The status rule, the only one. A live extraction job means `:processing`.
  Otherwise a failure code is `:failed`, a read is `:ready`, and nothing
  recorded is `:stalled`.
  """
  @spec status(Payslip.t(), boolean()) :: status()
  def status(_payslip, true), do: :processing
  def status(%Payslip{failure_code: code}, false) when is_binary(code), do: :failed
  def status(%Payslip{extracted_at: %DateTime{}}, false), do: :ready
  def status(%Payslip{}, false), do: :stalled

  @doc """
  Whether a read payslip adds up: gross − contributions − tax at source −
  net paid. Zero is `:balanced`; nil for a payslip not read yet. Other
  payroll items (expenses refunded, allowances) can make an honest payslip
  miss by their amount, so a gap is a warning, never a refusal.
  """
  @spec check(Payslip.t()) :: check() | nil
  def check(%Payslip{extracted_at: nil}), do: nil

  def check(%Payslip{} = p) do
    case p.gross_cents - p.social_contributions_cents - p.withholding_tax_cents - p.net_paid_cents do
      0 -> :balanced
      gap -> {:off_by, gap}
    end
  end

  @doc """
  Enqueues a new extraction for a payslip that is failed, stalled, or read
  but not adding up, and not yet confirmed. It only enqueues: the job writes
  the result.
  """
  @spec retry_extraction(Scope.t(), Payslip.t()) ::
          {:ok, Payslip.t()} | {:error, :not_found | :not_retryable}
  def retry_extraction(%Scope{} = scope, %Payslip{id: id}) do
    Repo.transact(fn ->
      with %Payslip{} = payslip <- lock_payslip(scope, id),
           true <- retryable?(payslip),
           {:ok, %Oban.Job{conflict?: false}} <- payslip |> ExtractJob.new_for() |> Oban.insert() do
        {:ok, payslip}
      else
        nil -> {:error, :not_found}
        _ -> {:error, :not_retryable}
      end
    end)
    |> case do
      {:ok, payslip} ->
        broadcast_updated(payslip)
        {:ok, payslip}

      error ->
        error
    end
  end

  defp retryable?(payslip) do
    confirmed? =
      Repo.exists?(from r in ZaimuTomo.Income.IncomeRecord, where: r.payslip_id == ^payslip.id)

    retryable?(status(payslip, has_live_job?(payslip.id)), check(payslip), confirmed?)
  end

  @doc """
  Whether a payslip may be read again: one not yet confirmed as income that
  failed, stalled, or was read with figures that do not add up.
  """
  @spec retryable?(status(), check() | nil, boolean()) :: boolean()
  def retryable?(_status, _check, true = _confirmed?), do: false
  def retryable?(status, _check, false) when status in [:failed, :stalled], do: true
  def retryable?(:ready, {:off_by, _gap}, false), do: true
  def retryable?(_status, _check, _confirmed?), do: false

  @failures %{"unusable_read" => "a gross pay, month, employer, or currency could not be read"}

  @doc "Describes a payslip's `failure_code` as a short phrase for the user."
  @spec describe_failure(String.t()) :: String.t()
  def describe_failure(code),
    do: Map.get(@failures, code) || ErrorClassification.describe(code)

  @doc """
  Deletes a payslip, then its stored file. An income month confirmed from it
  keeps its figures and loses only the link.
  """
  @spec delete_payslip(Scope.t(), Payslip.t()) :: {:ok, Payslip.t()} | {:error, :not_found}
  def delete_payslip(%Scope{} = scope, %Payslip{id: id}) do
    Repo.transact(fn ->
      case lock_payslip(scope, id) do
        nil -> {:error, :not_found}
        payslip -> Repo.delete(payslip)
      end
    end)
    |> case do
      {:ok, deleted} ->
        with {:error, reason} <- Storage.delete_object(deleted.object_key) do
          Logger.warning(
            "[Payslips] Could not delete the file of payslip #{id}: #{inspect(reason)}"
          )
        end

        broadcast_updated(deleted)
        {:ok, deleted}

      error ->
        error
    end
  end

  @doc """
  Subscribes to `{:payslip_updated, id}`, sent after an upload, a retry, an
  extraction result, or a delete.
  """
  @spec subscribe(Scope.t()) :: :ok | {:error, term()}
  def subscribe(%Scope{} = scope),
    do: Phoenix.PubSub.subscribe(ZaimuTomo.PubSub, topic(scope.user.id))

  @doc false
  def broadcast_updated(%Payslip{id: id, user_id: user_id}) do
    Phoenix.PubSub.broadcast(ZaimuTomo.PubSub, topic(user_id), {:payslip_updated, id})
  end

  @doc false
  @spec has_live_job?(integer()) :: boolean()
  def has_live_job?(id) when is_integer(id), do: live_payslip_ids([id]) != []

  defp topic(user_id), do: "user:#{user_id}:payslips"

  @doc """
  The scope's payslip, locked until the current transaction ends. Confirming,
  retrying, and deleting a payslip each take this lock first, so they never
  interleave.
  """
  @spec lock_payslip(Scope.t(), integer()) :: Payslip.t() | nil
  def lock_payslip(%Scope{} = scope, id) do
    Repo.one(
      from p in Payslip, where: p.id == ^id and p.user_id == ^scope.user.id, lock: "FOR UPDATE"
    )
  end

  defp live_payslip_ids([]), do: []

  defp live_payslip_ids(ids) do
    live_states = ExtractJob.live_state_names()

    from(j in Oban.Job,
      where: j.worker == @extract_job_worker and j.state in ^live_states,
      where: fragment("?->>'payslip_id'", j.args) in ^Enum.map(ids, &to_string/1),
      select: fragment("?->>'payslip_id'", j.args)
    )
    |> Repo.all()
    |> Enum.map(&String.to_integer/1)
  end
end
