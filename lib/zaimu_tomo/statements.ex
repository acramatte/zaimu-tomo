defmodule ZaimuTomo.Statements do
  @moduledoc """
  Bank and credit card statements, uploaded against one financial account and
  read into lines by `ZaimuTomo.Statements.ExtractJob`.

  Nothing outside this context writes `statements` or `statement_lines`. The
  extraction facts have one writer, the job. A statement's status is derived,
  never stored, by `status/2`. Which journal entry backs a line is derived
  too, on every read, by `reconcile/2`.
  """

  import Ecto.Query, warn: false

  require Logger

  alias Ecto.Multi
  alias ZaimuTomo.Accounting
  alias ZaimuTomo.Accounts.Scope
  alias ZaimuTomo.DocumentProcessing.ErrorClassification
  alias ZaimuTomo.FinancialAccounts.FinancialAccount
  alias ZaimuTomo.Repo

  alias ZaimuTomo.Statements.{
    CsvStatement,
    ExtractJob,
    Matcher,
    Reconciliation,
    Statement,
    StatementLine
  }

  alias ZaimuTomo.Storage

  @extract_job_worker inspect(ExtractJob)

  @type status :: :processing | :ready | :failed | :stalled
  @type balance :: :balanced | {:off_by, integer()}
  @type entry :: %{statement: Statement.t(), status: status()}

  @doc """
  Stores an uploaded statement file and inserts the statement with its
  extraction job in one transaction.

  The account must belong to the scope's user. When the user already uploaded
  the same bytes, the new object is deleted and the earlier statement is
  returned as `{:error, {:already_uploaded, statement}}`.
  """
  @spec upload_statement(Scope.t(), integer() | String.t(), Path.t(), String.t()) ::
          {:ok, Statement.t()}
          | {:error, {:already_uploaded, Statement.t()}}
          | {:error, Ecto.Changeset.t()}
          | {:error, term()}
  def upload_statement(%Scope{} = scope, account_id, path, filename) do
    with {:ok, account} <- fetch_account(scope, account_id),
         {:ok, stored} <- Storage.store_upload(path, filename, "statements") do
      changeset =
        %Statement{user_id: scope.user.id}
        |> Statement.upload_changeset(Map.put(stored, :financial_account_id, account.id))

      Multi.new()
      |> Multi.insert(:statement, changeset)
      |> Oban.insert(:job, fn %{statement: statement} -> ExtractJob.new_for(statement) end)
      |> Repo.transaction()
      |> case do
        {:ok, %{statement: statement}} ->
          broadcast_updated(statement)
          {:ok, statement}

        {:error, :statement, changeset, _changes} ->
          _ = Storage.delete_object(stored.object_key)
          already_uploaded_or(scope, stored.content_sha256, changeset)

        {:error, _operation, reason, _changes} ->
          _ = Storage.delete_object(stored.object_key)
          {:error, reason}
      end
    end
  end

  defp fetch_account(scope, account_id) do
    with {:ok, id} when is_integer(id) <- Ecto.Type.cast(:id, account_id),
         %FinancialAccount{} = account <-
           Repo.get_by(FinancialAccount, id: id, user_id: scope.user.id) do
      {:ok, account}
    else
      _missing ->
        {:error,
         %Statement{}
         |> Ecto.Changeset.change()
         |> Ecto.Changeset.add_error(:financial_account_id, "does not exist")
         |> Map.put(:action, :insert)}
    end
  end

  defp already_uploaded_or(scope, content_sha256, changeset) do
    with true <- duplicate_file?(changeset),
         %Statement{} = existing <-
           Repo.get_by(Statement, user_id: scope.user.id, content_sha256: content_sha256) do
      {:error, {:already_uploaded, existing}}
    else
      _ -> {:error, changeset}
    end
  end

  defp duplicate_file?(changeset) do
    Enum.any?(changeset.errors, fn {_field, {_message, opts}} ->
      opts[:constraint] == :unique and
        opts[:constraint_name] == "statements_user_id_content_sha256_index"
    end)
  end

  @doc """
  Lists the scope's statements with their status, by account name, then
  newest period first. A statement not read yet sorts first in its account.
  """
  @spec list_statements(Scope.t()) :: [entry()]
  def list_statements(%Scope{} = scope) do
    statements =
      from(s in Statement,
        join: a in assoc(s, :financial_account),
        where: s.user_id == ^scope.user.id,
        order_by: [
          asc: a.name,
          asc: a.id,
          desc_nulls_first: s.period_end,
          desc: s.inserted_at,
          desc: s.id
        ],
        preload: [financial_account: a]
      )
      |> Repo.all()

    live_ids =
      statements
      |> Enum.map(& &1.id)
      |> live_statement_ids()
      |> MapSet.new()

    Enum.map(statements, fn statement ->
      %{statement: statement, status: status(statement, MapSet.member?(live_ids, statement.id))}
    end)
  end

  @doc """
  Returns every persisted statement object key in a stable order.

  This is intentionally unscoped because storage maintenance commands verify
  the complete statement collection.
  """
  @spec list_statement_object_keys() :: [String.t()]
  def list_statement_object_keys do
    from(s in Statement,
      order_by: [asc: s.id],
      select: s.object_key
    )
    |> Repo.all()
  end

  @doc """
  Checks the scope's statements with these ids against the journal and
  returns `%{id => Reconciliation.t()}`. An id that is missing or another
  user's is left out.

  The only read of matches, computed on every call and never stored. Only
  posted journal entries of the scope's user back lines. The lines of every
  statement of the user that share an amount group with the requested lines
  are matched together, so one entry never backs two lines on two statements.
  """
  @spec reconcile(Scope.t(), [integer()]) :: %{integer() => Reconciliation.t()}
  def reconcile(%Scope{}, []), do: %{}

  def reconcile(%Scope{} = scope, ids) do
    :telemetry.span([:zaimu_tomo, :reconcile], %{}, fn ->
      ids = Enum.uniq(ids)

      statements =
        from(s in Statement,
          where: s.user_id == ^scope.user.id and s.id in ^ids,
          preload: [:financial_account, :lines]
        )
        |> Repo.all()

      live_ids = statements |> Enum.map(& &1.id) |> live_statement_ids() |> MapSet.new()
      {matches, workload} = matches_with_metrics(scope, Enum.flat_map(statements, & &1.lines))

      result =
        Map.new(statements, fn statement ->
          status = status(statement, MapSet.member?(live_ids, statement.id))
          {statement.id, Reconciliation.new(statement, status, balance(statement), matches)}
        end)

      measurements = %{
        statement_count: length(statements),
        group_line_count: workload.group_line_count,
        amount_key_count: workload.amount_key_count
      }

      {result, measurements, %{}}
    end)
  end

  @doc """
  Reconciles one of the scope's statements, as `reconcile/2` does. Raises
  `Ecto.NoResultsError` for a missing or foreign id.
  """
  @spec get_reconciliation!(Scope.t(), term()) :: Reconciliation.t()
  def get_reconciliation!(%Scope{} = scope, id),
    do: get_reconciliation(scope, id) || raise(Ecto.NoResultsError, queryable: Statement)

  @doc """
  Reconciles one of the scope's statements, as `reconcile/2` does, or returns
  `nil` for a missing or foreign id, such as a statement deleted while a page
  shows it.
  """
  @spec get_reconciliation(Scope.t(), term()) :: Reconciliation.t() | nil
  def get_reconciliation(%Scope{} = scope, id) do
    with {:ok, id} when is_integer(id) <- Ecto.Type.cast(:id, id),
         %{^id => reconciliation} <- reconcile(scope, [id]) do
      reconciliation
    else
      _missing -> nil
    end
  end

  @accepted_extensions ~w(.pdf .jpg .jpeg .png .xml .csv)

  @doc "Lowercase file extensions accepted for statement uploads."
  @spec accepted_extensions() :: [String.t()]
  def accepted_extensions, do: @accepted_extensions

  @doc "All derived statement statuses returned by `status/2`."
  @spec statuses() :: [status()]
  def statuses, do: [:processing, :ready, :failed, :stalled]

  # `Matcher.match/2` answers each amount group on its own, so matching the
  # groups of `lines` whole gives every line the answer a run over all of the
  # user's lines would give.
  defp matches_with_metrics(scope, lines) do
    initial_keys = amount_keys(lines)

    if MapSet.size(initial_keys) == 0 do
      {%{}, %{group_line_count: 0, amount_key_count: 0}}
    else
      {group_lines, keys} = amount_groups(scope, initial_keys, MapSet.new(), %{})

      entries =
        Accounting.list_posted_entries_for_amount_keys(scope, MapSet.to_list(keys))

      entries_by_id = Map.new(entries, &{&1.id, &1})

      matched =
        group_lines
        |> Enum.map(&line_in/1)
        |> Matcher.match(Enum.map(entries, &entry_in/1))
        |> Map.new(fn {line_id, {entry_id, confidence}} ->
          {line_id, {Map.fetch!(entries_by_id, entry_id), confidence}}
        end)

      {matched, %{group_line_count: length(group_lines), amount_key_count: MapSet.size(keys)}}
    end
  end

  defp line_in(line) do
    %{
      id: line.id,
      date: line.booking_date,
      keys: Matcher.line_keys(line),
      description: line.description
    }
  end

  defp entry_in(entry),
    do: %{id: entry.id, date: entry.date, key: Matcher.entry_key(entry), issuer: entry.issuer}

  # A foreign-amount line has two keys and joins two amount groups, so load
  # only newly discovered frontier keys until no new key turns up.
  defp amount_groups(scope, frontier, seen_keys, lines_by_id) do
    if MapSet.size(frontier) == 0 do
      {Map.values(lines_by_id), seen_keys}
    else
      fetched = debit_lines_with_keys(scope, frontier)
      seen_keys = MapSet.union(seen_keys, frontier)
      lines_by_id = Map.merge(lines_by_id, Map.new(fetched, &{&1.id, &1}))
      next_frontier = MapSet.difference(amount_keys(fetched), seen_keys)

      amount_groups(scope, next_frontier, seen_keys, lines_by_id)
    end
  end

  defp amount_keys(lines), do: lines |> Enum.flat_map(&Matcher.line_keys/1) |> MapSet.new()

  defp debit_lines_with_keys(scope, keys) do
    scope
    |> debit_lines_with_keys_query(keys)
    |> Repo.all()
  end

  @doc false
  def debit_lines_with_keys_query(%Scope{} = scope, keys) do
    {cents, currencies} =
      keys |> Enum.map(fn {cents, currency} -> {-cents, currency} end) |> Enum.unzip()

    by_account_amount =
      from(l in StatementLine,
        where: l.user_id == ^scope.user.id and l.amount_cents < 0,
        where:
          fragment(
            "(?, ?) IN (SELECT * FROM unnest(?::bigint[], ?::text[]))",
            l.amount_cents,
            l.currency,
            ^cents,
            ^currencies
          )
      )

    by_original_amount =
      from(l in StatementLine,
        where:
          l.user_id == ^scope.user.id and l.amount_cents < 0 and not is_nil(l.original_currency),
        where:
          fragment(
            "(?, ?) IN (SELECT * FROM unnest(?::bigint[], ?::text[]))",
            l.original_amount_cents,
            l.original_currency,
            ^cents,
            ^currencies
          )
      )

    union(by_account_amount, ^by_original_amount)
  end

  @doc """
  The status of a statement, as `status/2` reads it with its live job.
  """
  @spec status(Statement.t()) :: status()
  def status(%Statement{id: id} = statement),
    do: status(statement, live_statement_ids([id]) != [])

  @doc """
  The status rule, the only one. A live extraction job means `:processing`.
  Otherwise the last run's facts decide: a failure code is `:failed` (even
  over an earlier good read, whose lines stay), a read is `:ready`, and
  nothing recorded is `:stalled`.
  """
  @spec status(Statement.t(), boolean()) :: status()
  def status(_statement, true), do: :processing
  def status(%Statement{failure_code: code}, false) when is_binary(code), do: :failed
  def status(%Statement{extracted_at: %DateTime{}}, false), do: :ready
  def status(%Statement{}, false), do: :stalled

  @doc """
  Whether a read statement's lines add up: `opening + sum(lines) - closing`.
  Zero is `:balanced`. Returns nil for a statement not read yet. Needs the
  lines loaded.
  """
  @spec balance(Statement.t()) :: balance() | nil
  def balance(%Statement{extracted_at: nil}), do: nil

  def balance(%Statement{lines: %Ecto.Association.NotLoaded{}}) do
    raise ArgumentError, "Statements.balance/1 requires :lines to be preloaded"
  end

  def balance(%Statement{lines: lines} = statement) when is_list(lines) do
    case statement.opening_balance_cents + Enum.sum_by(lines, & &1.amount_cents) -
           statement.closing_balance_cents do
      0 -> :balanced
      gap -> {:off_by, gap}
    end
  end

  @doc """
  Enqueues a new extraction for a statement that is failed, stalled, or read
  but unbalanced. It only enqueues: the job writes the result.
  """
  @spec retry_extraction(Scope.t(), Statement.t()) ::
          {:ok, Statement.t()} | {:error, :not_found | :not_retryable}
  def retry_extraction(%Scope{} = scope, %Statement{id: id}) do
    Repo.transact(fn ->
      with %Statement{} = statement <- locked_statement(scope, id),
           statement = Repo.preload(statement, :lines),
           live? = has_live_job?(statement.id),
           true <- retryable?(status(statement, live?), balance(statement)),
           {:ok, %Oban.Job{conflict?: false}} <-
             statement |> ExtractJob.new_for() |> Oban.insert() do
        {:ok, statement}
      else
        nil -> {:error, :not_found}
        false -> {:error, :not_retryable}
        {:ok, %Oban.Job{conflict?: true}} -> {:error, :not_retryable}
        {:error, %Ecto.Changeset{}} -> {:error, :not_retryable}
      end
    end)
    |> case do
      {:ok, statement} ->
        broadcast_updated(statement)
        {:ok, statement}

      error ->
        error
    end
  end

  @doc """
  Whether a statement with this status and balance may be read again: a
  failed or stalled one, or a read one whose lines do not add up.
  """
  @spec retryable?(status(), balance() | nil) :: boolean()
  def retryable?(status, _balance) when status in [:failed, :stalled], do: true
  def retryable?(:ready, {:off_by, _gap}), do: true
  def retryable?(_status, _balance), do: false

  @failures %{
    "currency_mismatch" => "its currency is not the account's currency",
    "account_mismatch" => "it names another account than this one",
    "inconsistent_header" =>
      "parts of the statement give a different period, currency, or account",
    "missing_header" => "the period, currency, or a balance could not be found",
    "no_lines" => "no lines were found although the balance moved",
    "line_outside_period" => "a line is dated months away from the statement's period",
    "duplicate_period" => "this account already has a statement for this period",
    "unreadable_file" => "the file could not be read as a CAMT.053 statement or a CSV export"
  }

  @doc """
  Describes a statement's `failure_code` as a short phrase for the user.

  The ways a read can fail to fit its account (`ParsedStatement`'s refusals
  and `duplicate_period`) and the CAMT.053 refusal are worded here, a CSV
  refusal by `CsvStatement.describe/1`; every other code is a processing
  failure and is worded by `ErrorClassification.describe/1`.
  """
  @spec describe_failure(String.t()) :: String.t()
  def describe_failure(code) do
    Map.get(@failures, code) || CsvStatement.describe(code) ||
      ErrorClassification.describe(code)
  end

  @doc """
  Deletes a statement and its lines, then its stored file.
  """
  @spec delete_statement(Scope.t(), Statement.t()) ::
          {:ok, Statement.t()} | {:error, :not_found | Ecto.Changeset.t()}
  def delete_statement(%Scope{} = scope, %Statement{id: id}) do
    Repo.transact(fn ->
      case locked_statement(scope, id) do
        nil -> {:error, :not_found}
        statement -> Repo.delete(statement)
      end
    end)
    |> case do
      {:ok, deleted} ->
        delete_stored_object(deleted)
        broadcast_deleted(deleted)
        {:ok, deleted}

      error ->
        error
    end
  end

  @doc """
  Subscribes to the scope's statement events: `{:statement_updated, id}` after
  an upload, a retry, or an extraction result, and `{:statement_deleted, id}`.
  """
  @spec subscribe(Scope.t()) :: :ok | {:error, term()}
  def subscribe(%Scope{} = scope) do
    Phoenix.PubSub.subscribe(ZaimuTomo.PubSub, topic(scope.user.id))
  end

  @doc false
  def broadcast_updated(%Statement{id: id, user_id: user_id}) do
    Phoenix.PubSub.broadcast(ZaimuTomo.PubSub, topic(user_id), {:statement_updated, id})
  end

  @doc false
  @spec has_live_job?(integer()) :: boolean()
  def has_live_job?(id) when is_integer(id), do: live_statement_ids([id]) != []

  defp delete_stored_object(%Statement{id: id, object_key: object_key}) do
    case Storage.delete_object(object_key) do
      :ok ->
        :ok

      {:error, reason} ->
        Logger.warning(
          "[Statements] Could not delete the file of statement #{id}: #{inspect(reason)}"
        )
    end
  end

  defp broadcast_deleted(%Statement{id: id, user_id: user_id}) do
    Phoenix.PubSub.broadcast(ZaimuTomo.PubSub, topic(user_id), {:statement_deleted, id})
  end

  defp topic(user_id), do: "user:#{user_id}:statements"

  defp locked_statement(scope, id) do
    Repo.one(
      from s in Statement,
        where: s.id == ^id and s.user_id == ^scope.user.id,
        lock: "FOR UPDATE"
    )
  end

  defp live_statement_ids([]), do: []

  defp live_statement_ids(ids) do
    live_states = ExtractJob.live_state_names()

    from(j in Oban.Job,
      where: j.worker == @extract_job_worker and j.state in ^live_states,
      where: fragment("?->>'statement_id'", j.args) in ^Enum.map(ids, &to_string/1),
      select: fragment("?->>'statement_id'", j.args)
    )
    |> Repo.all()
    |> Enum.map(&String.to_integer/1)
  end
end
