defmodule ZaimuTomo.MixProject do
  use Mix.Project

  def project do
    [
      app: :zaimu_tomo,
      version: "0.4.0",
      elixir: "~> 1.15",
      elixirc_paths: elixirc_paths(Mix.env()),
      start_permanent: Mix.env() == :prod,
      aliases: aliases(),
      deps: deps(),
      compilers: [:phoenix_live_view] ++ Mix.compilers(),
      listeners: [Phoenix.CodeReloader],
      usage_rules: usage_rules(),
      dialyzer: dialyzer()
    ]
  end

  # PLTs live under priv/plts (not _build) so the CI cache key can target
  # them directly without caching the rest of _build.
  defp dialyzer do
    [
      plt_core_path: "priv/plts/core",
      plt_local_path: "priv/plts/local",
      # Without :mix, Dialyzer can't see the Mix.Task behaviour or Mix.raise/1,
      # so every mix task under lib/mix/tasks/ reports spurious
      # callback_info_missing/unknown_function findings.
      plt_add_apps: [:mix],
      # OTP 28 flags every Ecto.Multi call (call_without_opaque): Ecto.Multi's
      # MapSet ends in Erlang's opaque :sets type, and Elixir and Ecto
      # consider that unfixable (elixir-lang/elixir#15673,
      # elixir-ecto/ecto#4807). Elixir no longer uses opaque types, so this
      # check mostly produced that false positive. See D31.
      flags: [:no_opaque],
      ignore_warnings: ".dialyzer_ignore.exs"
    ]
  end

  # Configuration for the OTP application.
  #
  # Type `mix help compile.app` for more information.
  def application do
    [
      mod: {ZaimuTomo.Application, []},
      extra_applications: [:logger, :runtime_tools, :os_mon]
    ]
  end

  def cli do
    [
      preferred_envs: [precommit: :test]
    ]
  end

  # Specifies which paths to compile per environment.
  defp elixirc_paths(:test), do: ["lib", "test/support"]
  defp elixirc_paths(_), do: ["lib"]

  # Specifies your project dependencies.
  #
  # Type `mix help deps` for examples and options.
  defp deps do
    [
      {:bcrypt_elixir, "~> 4.0"},
      {:opentelemetry_exporter, "~> 1.10"},
      {:opentelemetry, "~> 1.7"},
      {:phoenix, "~> 1.8.3"},
      {:phoenix_ecto, "~> 4.5"},
      {:ecto_sql, "~> 3.13"},
      # Pin postgrex below 1.0 so dependency automation never pulls the
      # 1.0.0-rc line into a production app; bump deliberately when 1.0 is stable.
      {:postgrex, "~> 0.22"},
      {:phoenix_html, "~> 4.4"},
      {:phoenix_live_reload, "~> 1.2", only: :dev},
      {:phoenix_live_view, "~> 1.2.12"},
      {:lazy_html, ">= 0.1.0", only: :test},
      {:testcontainers, "~> 2.4", only: :test},
      # Keep Testcontainers on patched Hackney until it releases upstream
      # Hackney 4 support; Tesla 1.21.2 already supports this line.
      {:hackney, "~> 4.9", only: :test, override: true},
      {:stream_data, "~> 1.2", only: :test},
      {:phoenix_live_dashboard, "~> 0.9.1"},
      {:ecto_psql_extras, "~> 0.7"},
      {:esbuild, "~> 0.10", runtime: Mix.env() == :dev},
      {:tailwind, "~> 0.3", runtime: Mix.env() == :dev},
      {:heroicons,
       github: "tailwindlabs/heroicons",
       tag: "v2.2.0",
       sparse: "optimized",
       app: false,
       compile: false,
       depth: 1},
      {:swoosh, "~> 1.16"},
      {:req, "~> 0.5"},
      {:aws_signature, "~> 0.4"},
      {:req_llm, "~> 1.29"},
      # Durable job queue for document processing (OSS edition). Enqueue is
      # atomic with the triggering row so an upload can never lose its job.
      {:oban, "~> 2.24"},
      {:oban_web, "~> 2.13"},
      # Testcontainers 2.4 pins 0.6.2; keep the test-only override on 0.7.0
      # until Testcontainers loosens its UniQ constraint.
      {:uniq, "== 0.7.0", only: :test, override: true},
      {:telemetry_metrics, "~> 1.0"},
      {:telemetry_poller, "~> 1.0"},
      {:usage_rules, "~> 1.3.0", only: [:dev]},
      {:credo, "~> 1.7", only: [:dev, :test], runtime: false},
      {:dialyxir, "~> 1.4", only: [:dev, :test], runtime: false},
      {:gettext, "~> 1.0"},
      {:jason, "~> 1.2"},
      {:dns_cluster, "~> 0.3.0"},
      {:bandit, "~> 1.14"}
    ]
  end

  # Aliases are shortcuts or tasks specific to the current project.
  # For example, to install project dependencies and perform other setup tasks, run:
  #
  #     $ mix setup
  #
  # See the documentation for `Mix` for more info on aliases.
  defp aliases do
    [
      setup: ["deps.get", "ecto.setup", "assets.setup", "assets.build"],
      "ecto.setup": ["ecto.create", "ecto.migrate", "run priv/repo/seeds.exs"],
      "ecto.reset": ["ecto.drop", "ecto.setup"],
      test: ["ecto.create --quiet", "ecto.migrate --quiet", "test"],
      "assets.setup": ["tailwind.install --if-missing", "esbuild.install --if-missing"],
      "assets.build": ["compile", "tailwind zaimu_tomo", "esbuild zaimu_tomo"],
      "assets.deploy": [
        "tailwind zaimu_tomo --minify",
        "esbuild zaimu_tomo --minify",
        "phx.digest"
      ],
      precommit: ["compile --warnings-as-errors", "deps.unlock --unused", "format", "test"]
    ]
  end

  defp usage_rules do
    # Example for those using claude.
    [
      file: "AGENTS.md",
      # rules to include directly in CLAUDE.md
      # use a regex to match multiple deps, or atoms/strings for specific ones
      usage_rules: [{~r/.*/, link: :markdown}],
      # If your CLAUDE.md is getting too big, link instead of inlining:
      usage_rules: [:ash, {~r/^ash_/, link: :markdown}],
      # or use skills
      skills: [
        location: ".vibe/skills",
        # Auto-build a "use-<pkg>" skill per dependency
        deps: [:req],
        # build skills that combine multiple usage rules
        build: [
          "phoenix-framework": [
            description:
              "Use this skill working with Phoenix Framework. Consult this when working with the web layer, controllers, views, liveviews etc.",
            # Include all Phoenix dependencies
            usage_rules: [:phoenix, ~r/^phoenix_/]
          ]
        ]
      ]
    ]
  end
end
