defmodule ZaimuTomoWeb.Telemetry do
  use Supervisor
  import Telemetry.Metrics

  require Logger

  alias ZaimuTomo.DocumentProcessing.Recovery
  alias ZaimuTomoWeb.Telemetry.MetricsHistory

  def start_link(arg) do
    Supervisor.start_link(__MODULE__, arg, name: __MODULE__)
  end

  @impl true
  def init(_arg) do
    # `:telemetry_poller`'s own application starts the default VM poller
    # (`memory`, `total_run_queue_lengths`, etc.). Here we only supervise
    # metric history and the optional operational poller.
    children = [{MetricsHistory, metrics: metrics()}] ++ operational_poller_children()

    Supervisor.init(children, strategy: :one_for_one)
  end

  def metrics do
    [
      # Phoenix Metrics
      summary("phoenix.endpoint.start.system_time",
        unit: {:native, :millisecond}
      ),
      summary("phoenix.endpoint.stop.duration",
        unit: {:native, :millisecond}
      ),
      summary("phoenix.router_dispatch.start.system_time",
        tags: [:route],
        unit: {:native, :millisecond}
      ),
      summary("phoenix.router_dispatch.exception.duration",
        tags: [:route],
        unit: {:native, :millisecond}
      ),
      summary("phoenix.router_dispatch.stop.duration",
        tags: [:route],
        unit: {:native, :millisecond}
      ),
      summary("phoenix.socket_connected.duration",
        unit: {:native, :millisecond}
      ),
      sum("phoenix.socket_drain.count"),
      summary("phoenix.channel_joined.duration",
        unit: {:native, :millisecond}
      ),
      summary("phoenix.channel_handled_in.duration",
        tags: [:event],
        unit: {:native, :millisecond}
      ),

      # Database Metrics
      summary("zaimu_tomo.repo.query.total_time",
        unit: {:native, :millisecond},
        reporter_options: [nav: :database],
        description: "The sum of the other measurements"
      ),
      summary("zaimu_tomo.repo.query.decode_time",
        unit: {:native, :millisecond},
        reporter_options: [nav: :database],
        description: "The time spent decoding the data received from the database"
      ),
      summary("zaimu_tomo.repo.query.query_time",
        unit: {:native, :millisecond},
        reporter_options: [nav: :database],
        description: "The time spent executing the query"
      ),
      summary("zaimu_tomo.repo.query.queue_time",
        unit: {:native, :millisecond},
        reporter_options: [nav: :database],
        description: "The time spent waiting for a database connection"
      ),
      summary("zaimu_tomo.repo.query.idle_time",
        unit: {:native, :millisecond},
        reporter_options: [nav: :database],
        description:
          "The time the connection spent waiting before being checked out for the query"
      ),

      # Oban Metrics
      summary("oban.job.stop.duration",
        tags: [:queue, :worker, :state],
        tag_values: &oban_job_tags/1,
        unit: {:native, :millisecond},
        reporter_options: [nav: :oban],
        description: "Oban job execution duration"
      ),
      counter("oban.job.stop.count",
        event_name: [:oban, :job, :stop],
        measurement: :duration,
        tags: [:queue, :worker, :state],
        tag_values: &oban_job_tags/1,
        reporter_options: [nav: :oban],
        description: "Oban jobs finished by queue, worker, and state"
      ),
      summary("oban.job.exception.duration",
        tags: [:queue, :worker, :state],
        tag_values: &oban_job_tags/1,
        unit: {:native, :millisecond},
        reporter_options: [nav: :oban],
        description: "Duration before an Oban job raised or timed out"
      ),
      counter("oban.job.exception.count",
        event_name: [:oban, :job, :exception],
        measurement: :duration,
        tags: [:queue, :worker, :state],
        tag_values: &oban_job_tags/1,
        reporter_options: [nav: :oban],
        description: "Oban job exceptions by queue, worker, and state"
      ),

      # Pipeline & Storage Metrics
      summary("zaimu_tomo.ocr.stop.duration",
        tags: [:outcome, :error_class],
        unit: {:native, :millisecond},
        reporter_options: [nav: :pipeline],
        description: "Mistral OCR end-to-end processing duration"
      ),
      counter("zaimu_tomo.ocr.stop.count",
        event_name: [:zaimu_tomo, :ocr, :stop],
        measurement: :duration,
        tags: [:outcome, :error_class],
        reporter_options: [nav: :pipeline],
        description: "Mistral OCR runs by outcome and error class"
      ),
      summary("zaimu_tomo.llm.stop.duration",
        tags: [:operation, :backend, :model, :outcome, :error_class],
        unit: {:native, :millisecond},
        reporter_options: [nav: :pipeline],
        description: "LLM request and structured parsing duration"
      ),
      counter("zaimu_tomo.llm.stop.count",
        event_name: [:zaimu_tomo, :llm, :stop],
        measurement: :duration,
        tags: [:operation, :backend, :model, :outcome, :error_class],
        reporter_options: [nav: :pipeline],
        description: "LLM calls by operation, backend, model, outcome, and error class"
      ),
      summary("zaimu_tomo.storage.stop.duration",
        tags: [:operation, :outcome],
        unit: {:native, :millisecond},
        reporter_options: [nav: :pipeline],
        description: "Object storage operation duration"
      ),
      counter("zaimu_tomo.storage.stop.count",
        event_name: [:zaimu_tomo, :storage, :stop],
        measurement: :duration,
        tags: [:operation, :outcome],
        reporter_options: [nav: :pipeline],
        description: "Object storage calls by operation and outcome"
      ),
      summary("zaimu_tomo.reconcile.stop.duration",
        unit: {:native, :millisecond},
        reporter_options: [nav: :pipeline],
        description: "Statement reconciliation duration"
      ),
      summary("zaimu_tomo.reconcile.stop.group_line_count",
        reporter_options: [nav: :pipeline],
        description: "Statement lines loaded across amount groups per reconcile call"
      ),
      summary("zaimu_tomo.reconcile.stop.amount_key_count",
        reporter_options: [nav: :pipeline],
        description: "Distinct amount keys loaded per reconcile call"
      ),
      last_value("zaimu_tomo.documents.stuck.count",
        reporter_options: [nav: :pipeline],
        description: "Documents with no extraction and no live OCR job"
      ),

      # VM Metrics
      summary("vm.memory.total", unit: {:byte, :kilobyte}),
      summary("vm.total_run_queue_lengths.total"),
      summary("vm.total_run_queue_lengths.cpu"),
      summary("vm.total_run_queue_lengths.io")
    ]
  end

  @doc """
  Emits periodic operational gauges (stuck document count via
  `DocumentProcessing.Recovery.count_stuck/0`).

  Invoked by `:telemetry_poller` in dev and prod (disabled in `:test` so
  background polling does not contend with the SQL sandbox).
  """
  @spec dispatch_operational_metrics() :: :ok
  def dispatch_operational_metrics do
    :telemetry.execute(
      [:zaimu_tomo, :documents, :stuck],
      %{count: Recovery.count_stuck()},
      %{}
    )

    :ok
  rescue
    error ->
      Logger.warning("[Telemetry] Operational metrics poll failed: #{Exception.message(error)}")
      :ok
  end

  defp oban_job_tags(metadata) do
    job = Map.get(metadata, :job)

    %{
      queue: job && job.queue,
      worker: short_worker_name(job && job.worker),
      state: Map.get(metadata, :state, :unknown)
    }
  end

  defp short_worker_name(worker) when is_binary(worker) do
    String.replace_prefix(worker, "ZaimuTomo.", "")
  end

  defp short_worker_name(other), do: other

  defp operational_poller_children do
    if Application.get_env(:zaimu_tomo, :telemetry_db_polling, true) do
      [
        Supervisor.child_spec(
          {:telemetry_poller,
           name: :zaimu_tomo_operational_poller,
           measurements: [{__MODULE__, :dispatch_operational_metrics, []}],
           init_delay: 30_000,
           period: 30_000},
          id: :zaimu_tomo_operational_poller
        )
      ]
    else
      []
    end
  end
end
