defmodule ZaimuTomoWeb.Telemetry.MetricsHistory do
  @moduledoc """
  Bounded in-memory history for Phoenix LiveDashboard metrics charts.

  Attaches to every event referenced by `ZaimuTomoWeb.Telemetry.metrics/0`,
  extracts datapoints using `Phoenix.LiveDashboard.extract_datapoint_for_metric/4`,
  and keeps the most recent `@default_buffer_size` datapoints per metric series
  (`{metric, label}`) in GenServer state so writes stay O(1) and charts are
  populated immediately when the dashboard is opened.
  """

  use GenServer

  @default_buffer_size 150
  @default_max_labels 100

  @type datapoint :: %{label: String.t() | nil, measurement: number(), time: integer()}

  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts \\ []) do
    name = Keyword.get(opts, :name, __MODULE__)
    GenServer.start_link(__MODULE__, opts, name: name)
  end

  @doc """
  Callback for LiveDashboard's `:metrics_history` option.

  Returns stored datapoints oldest-first across all label series for the given
  `Telemetry.Metrics` struct.
  """
  @spec metrics_history(Telemetry.Metrics.t(), GenServer.server()) :: [datapoint()]
  def metrics_history(metric, server \\ __MODULE__) do
    GenServer.call(server, {:history, metric_key(metric)})
  catch
    :exit, _reason -> []
  end

  @doc false
  def handle_event(_event_name, measurements, metadata, {server, metrics}) do
    time = System.system_time(:microsecond)

    entries =
      for metric <- metrics,
          datapoint =
            Phoenix.LiveDashboard.extract_datapoint_for_metric(
              metric,
              measurements,
              metadata,
              time
            ) do
        {metric_key(metric), datapoint}
      end

    if entries != [] do
      GenServer.cast(server, {:record, entries})
    end
  end

  @impl true
  def init(opts) do
    Process.flag(:trap_exit, true)

    name = Keyword.get(opts, :name, __MODULE__)
    metrics = Keyword.fetch!(opts, :metrics)
    buffer_size = Keyword.get(opts, :buffer_size, @default_buffer_size)
    max_labels = Keyword.get(opts, :max_labels, @default_max_labels)

    handler_prefix = {__MODULE__, name}
    metrics_by_event = Enum.group_by(metrics, & &1.event_name)

    handler_ids =
      for {event_name, event_metrics} <- metrics_by_event do
        handler_id = {handler_prefix, event_name}
        # Clean up stale handlers left behind after an ungraceful :kill restart.
        _ = :telemetry.detach(handler_id)

        :ok =
          :telemetry.attach(
            handler_id,
            event_name,
            &__MODULE__.handle_event/4,
            {self(), event_metrics}
          )

        handler_id
      end

    {:ok,
     %{
       buffer_size: buffer_size,
       max_labels: max_labels,
       queues: %{},
       handler_ids: handler_ids
     }}
  end

  @impl true
  def handle_cast({:record, entries}, state) do
    queues =
      Enum.reduce(entries, state.queues, fn {key, datapoint}, acc ->
        series = Map.get(acc, key, %{})
        label = datapoint.label

        case record_series(series, label, datapoint, state.buffer_size, state.max_labels) do
          {:ok, updated_series} -> Map.put(acc, key, updated_series)
          :capped -> acc
        end
      end)

    {:noreply, %{state | queues: queues}}
  end

  @impl true
  def handle_call({:history, key}, _from, state) do
    datapoints =
      state.queues
      |> Map.get(key, %{})
      |> Enum.flat_map(fn {_label, {queue, _count}} -> :queue.to_list(queue) end)
      |> Enum.sort_by(& &1.time)

    {:reply, datapoints, state}
  end

  @impl true
  def terminate(_reason, %{handler_ids: handler_ids}) do
    Enum.each(handler_ids, &:telemetry.detach/1)
    :ok
  end

  defp record_series(series, label, datapoint, buffer_size, max_labels) do
    case Map.fetch(series, label) do
      {:ok, {queue, count}} ->
        {:ok, Map.put(series, label, push_bounded(queue, count, datapoint, buffer_size))}

      :error when map_size(series) < max_labels ->
        {:ok, Map.put(series, label, push_bounded(:queue.new(), 0, datapoint, buffer_size))}

      :error ->
        :capped
    end
  end

  defp push_bounded(queue, count, item, max_size) when count >= max_size do
    {{:value, _dropped}, trimmed} = :queue.out(queue)
    {:queue.in(item, trimmed), count}
  end

  defp push_bounded(queue, count, item, _max_size) do
    {:queue.in(item, queue), count + 1}
  end

  defp metric_key(metric) do
    {metric.__struct__, metric.name, metric.tags}
  end
end
