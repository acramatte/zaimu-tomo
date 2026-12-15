defmodule ZaimuTomo.Application do
  # See https://hexdocs.pm/elixir/Application.html
  # for more information on OTP Applications
  @moduledoc false

  use Application

  alias ZaimuTomo.DocumentProcessing.AttemptOutcomes
  alias ZaimuTomo.Payslips.AttemptOutcomes, as: PayslipAttemptOutcomes
  alias ZaimuTomo.Statements.AttemptOutcomes, as: StatementAttemptOutcomes

  @impl true
  def start(_type, _args) do
    ZaimuTomo.Langfuse.setup()
    ZaimuTomo.ObanFailureLogger.attach()
    AttemptOutcomes.attach()
    StatementAttemptOutcomes.attach()
    PayslipAttemptOutcomes.attach()

    children =
      [
        ZaimuTomoWeb.Telemetry,
        ZaimuTomo.Repo,
        {DNSCluster, query: Application.get_env(:zaimu_tomo, :dns_cluster_query) || :ignore},
        {Phoenix.PubSub, name: ZaimuTomo.PubSub},
        # Durable job queue. Placed after PubSub so job broadcasts can reach
        # connected LiveViews, and before the Endpoint that enqueues on upload.
        {Oban, Application.fetch_env!(:zaimu_tomo, Oban)},
        # Start a worker by calling: ZaimuTomo.Worker.start_link(arg)
        # {ZaimuTomo.Worker, arg},
        # Start to serve requests, typically the last entry
        ZaimuTomoWeb.Endpoint
      ] ++ storage_children()

    # See https://hexdocs.pm/elixir/Supervisor.html
    # for other strategies and supported options
    opts = [strategy: :one_for_one, name: ZaimuTomo.Supervisor]
    Supervisor.start_link(children, opts)
  end

  # Tell Phoenix to update the endpoint configuration
  # whenever the application is updated.
  @impl true
  def config_change(changed, _new, removed) do
    ZaimuTomoWeb.Endpoint.config_change(changed, removed)
    :ok
  end

  defp storage_children do
    case Application.fetch_env!(:zaimu_tomo, :storage) |> Keyword.fetch!(:adapter) do
      ZaimuTomo.Storage.Memory -> [ZaimuTomo.Storage.Memory]
      _adapter -> []
    end
  end
end
