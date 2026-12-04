exclude = if System.get_env("RUN_INTEGRATION") == "true", do: [], else: [:integration]
run_e2e? = System.get_env("RUN_E2E") == "true"
exclude = if run_e2e?, do: exclude, else: [:e2e | exclude]

ExUnit.start(exclude: exclude)
Ecto.Adapters.SQL.Sandbox.mode(ZaimuTomo.Repo, :manual)

if run_e2e? do
  {:ok, _} = PhoenixTest.Playwright.Supervisor.start_link()
  Application.put_env(:phoenix_test, :base_url, ZaimuTomoWeb.Endpoint.url())
end
