for {mod, rel_path} <- [
      {ZaimuTomo.Credo.Check.NoLegacyHttpClient, "credo/checks/no_legacy_http_client.ex"},
      {ZaimuTomo.Credo.Check.NoHeroiconsModule, "credo/checks/no_heroicons_module.ex"},
      {ZaimuTomo.Credo.Check.SingleStatusWriter, "credo/checks/single_status_writer.ex"},
      {ZaimuTomo.Credo.Check.NoRedundantSqlCoalesce, "credo/checks/no_redundant_sql_coalesce.ex"},
      {ZaimuTomo.Credo.Check.NoDateTimeTermSort, "credo/checks/no_datetime_term_sort.ex"},
      {ZaimuTomo.Credo.Check.NoSensitiveLogData, "credo/checks/no_sensitive_log_data.ex"}
    ],
    not Code.ensure_loaded?(mod) do
  Code.require_file(Path.expand("../../" <> rel_path, __DIR__))
end

defmodule ZaimuTomo.RepoInvariantsTest do
  @moduledoc """
  Executable architecture, security, configuration, deployment, and toolchain
  invariants run in `mix test`, `mix precommit`, and CI.
  """

  use ExUnit.Case, async: false

  alias ZaimuTomo.Credo.Check.NoDateTimeTermSort
  alias ZaimuTomo.Credo.Check.NoHeroiconsModule
  alias ZaimuTomo.Credo.Check.NoLegacyHttpClient
  alias ZaimuTomo.Credo.Check.NoRedundantSqlCoalesce
  alias ZaimuTomo.Credo.Check.NoSensitiveLogData
  alias ZaimuTomo.Credo.Check.SingleStatusWriter
  alias ZaimuTomo.PrGate.BlastRadius

  @repo_root Path.expand("../..", __DIR__)

  setup_all do
    if is_nil(Process.whereis(Credo.Service.SourceFileAST)) do
      {:ok, _} = Application.ensure_all_started(:credo)
    end

    :ok
  end

  @public_routes MapSet.new([
                   {"GET", "/health"},
                   {"GET", "/up"},
                   {"GET", "/users/register"},
                   {"GET", "/users/log-in"},
                   {"GET", "/users/log-in/:token"},
                   {"POST", "/users/log-in"},
                   {"DELETE", "/users/log-out"}
                 ])

  @optional_non_deploy_env_vars MapSet.new([
                                  "CI",
                                  "ECTO_IPV6",
                                  "DNS_CLUSTER_QUERY",
                                  "FLM_API_KEY",
                                  "FLM_URL",
                                  "FORCE_SSL",
                                  "MIX_TEST_PARTITION",
                                  "OLLAMA_URL",
                                  "POSTGRES_PORT",
                                  "RUBRIC_LLM_API_KEY",
                                  "RUBRIC_LLM_BASE_URL",
                                  "RUBRIC_LLM_MAX_DIFF_CHARS",
                                  "RUBRIC_LLM_MAX_OUTPUT_TOKENS",
                                  "RUBRIC_LLM_MODEL",
                                  "SOURCE_DIR"
                                ])

  @placeholder_ipv4 MapSet.new(["127.0.0.1", "0.0.0.0", "10.0.0.1"])

  describe "HTTP client policy" do
    test "mix.exs does not declare HTTPoison or Tesla as direct dependencies" do
      deps = ZaimuTomo.MixProject.project()[:deps] |> Enum.map(&elem(&1, 0))
      refute :httpoison in deps
      refute :tesla in deps
    end

    test "NoLegacyHttpClient Credo check flags HTTPoison, Tesla, and :httpc in lib/" do
      bad_source =
        Credo.SourceFile.parse(
          """
          defmodule ZaimuTomo.BadHttp do
            alias HTTPoison.Response
            def a, do: Tesla.get("https://example.com")
            def b, do: :httpc.request(:get, {~c"https://example.com", []}, [], [])
          end
          """,
          "lib/zaimu_tomo/bad_http.ex"
        )

      issues = NoLegacyHttpClient.run(bad_source, [])
      assert length(issues) == 3
    end
  end

  describe "Phoenix, LiveView, CSS, and Auth invariants" do
    test "every non-public route requires authentication and /admin routes require admin" do
      for route <- ZaimuTomoWeb.Router.__routes__(),
          not String.starts_with?(route.path, "/dev") do
        verb = route.verb |> Atom.to_string() |> String.upcase()
        public? = MapSet.member?(@public_routes, {verb, route.path})

        unless public? do
          sample_path = String.replace(route.path, ~r/:[a-zA-Z0-9_]+/, "1")
          info = Phoenix.Router.route_info(ZaimuTomoWeb.Router, verb, sample_path, "localhost")

          assert :require_authenticated_user in info.pipe_through,
                 "Route #{verb} #{route.path} must run through :require_authenticated_user"

          if String.starts_with?(route.path, "/admin") do
            assert :require_admin_user in info.pipe_through,
                   "Admin route #{verb} #{route.path} must run through :require_admin_user"
          end

          case get_in(route, [:metadata, :phoenix_live_view]) do
            {_mod, _action, _opts, %{extra: %{on_mount: hooks}}} ->
              hook_ids = Enum.map(hooks, & &1.id)

              expected =
                if String.starts_with?(route.path, "/admin"),
                  do: {ZaimuTomoWeb.UserAuth, :require_admin},
                  else: {ZaimuTomoWeb.UserAuth, :require_authenticated}

              assert expected in hook_ids,
                     "LiveView route #{route.path} must mount #{inspect(expected)}, got #{inspect(hook_ids)}"

            _ ->
              :ok
          end
        end
      end
    end

    test "no template or web module uses @current_user or <.flash_group outside layouts.ex" do
      web_files = Path.wildcard(Path.join(@repo_root, "lib/zaimu_tomo_web/**/*.{ex,heex}"))

      for file <- web_files do
        content = File.read!(file)
        rel = Path.relative_to(file, @repo_root)

        refute Regex.match?(
                 ~r/(@current_user\b|assigns\.current_user\b|\[:current_user\])/,
                 content
               ),
               "#{rel} references current_user; use @current_scope.user instead"

        unless rel == "lib/zaimu_tomo_web/components/layouts.ex" do
          refute String.contains?(content, "<.flash_group"),
                 "#{rel} calls <.flash_group directly; render flashes via Layouts.app"
        end
      end
    end

    test "templates do not embed arbitrary inline <script> tags or external script CDNs" do
      web_files = Path.wildcard(Path.join(@repo_root, "lib/zaimu_tomo_web/**/*.{ex,heex}"))

      for file <- web_files do
        rel = Path.relative_to(file, @repo_root)
        content = File.read!(file)

        for [tag] <- Regex.scan(~r/<script\b[^>]*>/i, content) do
          allowed? =
            String.contains?(tag, "Phoenix.LiveView.ColocatedHook") or
              String.contains?(tag, ~s(src={~p"/assets/js/app.js"})) or
              rel == "lib/zaimu_tomo_web/components/layouts/root.html.heex"

          assert allowed?,
                 "Disallowed <script> tag in #{rel}: #{tag}. Import JS in assets/js/app.js or use ColocatedHook."

          refute Regex.match?(~r/src=["']https?:\/\//i, tag),
                 "External CDN script in #{rel}: #{tag}"
        end
      end
    end

    test "CSS keeps Tailwind v4 source(none) import and avoids @apply" do
      app_css = File.read!(Path.join(@repo_root, "assets/css/app.css"))
      assert app_css =~ ~s[@import "tailwindcss" source(none);]
      assert app_css =~ ~s(@source "../../lib/zaimu_tomo_web";)

      for css_file <- Path.wildcard(Path.join(@repo_root, "assets/css/**/*.css")) do
        rel = Path.relative_to(css_file, @repo_root)
        refute File.read!(css_file) =~ ~r/@apply\b/, "#{rel} must not use @apply"
      end
    end

    test "NoHeroiconsModule Credo check catches direct Heroicons calls" do
      bad_icon =
        Credo.SourceFile.parse(
          """
          defmodule ZaimuTomoWeb.BadIcon do
            def render, do: Heroicons.check(class: "w-4 h-4")
          end
          """,
          "lib/zaimu_tomo_web/bad_icon.ex"
        )

      assert length(NoHeroiconsModule.run(bad_icon, [])) == 1
    end
  end

  describe "State-machine single-writer & Oban invariants" do
    test "SingleStatusWriter Credo check flags writes outside owning modules and avoids generic false positives" do
      bad_writer =
        Credo.SourceFile.parse(
          """
          defmodule ZaimuTomo.RogueWriter do
            import Ecto.Changeset
            import Ecto.Query
            alias ZaimuTomo.Accounting.JournalEntry
            alias ZaimuTomo.Statements.Statement

            def hijack(cs, attrs, q) do
              _ =
                cs
                |> cast(attrs, [:review_status], empty_values: [])
                |> put_change(:verification_status, "verified")
                |> put_change(:status, "posted")

              _ = update(q, set: [extracted_at: nil])
              from(s in Statement, update: [set: [failure_code: "bad"]])
            end
          end
          """,
          "lib/zaimu_tomo/rogue_writer.ex"
        )

      issues = SingleStatusWriter.run(bad_writer, [])
      assert length(issues) == 5

      unrelated_schema =
        Credo.SourceFile.parse(
          """
          defmodule ZaimuTomo.SomeOtherJob do
            import Ecto.Changeset

            def changeset(cs, attrs) do
              cast(cs, attrs, [:extracted_at, :failure_code, :status])
            end
          end
          """,
          "lib/zaimu_tomo/some_other_job.ex"
        )

      assert SingleStatusWriter.run(unrelated_schema, []) == []

      schemaless_writer =
        Credo.SourceFile.parse(
          """
          defmodule ZaimuTomo.SchemalessWriter do
            import Ecto.Query
            alias ZaimuTomo.Repo

            def bypass do
              _ = Repo.update_all("journal_entries", set: [status: "posted"])
              from(s in "statements", update: [set: [failure_code: "bad"]])
            end
          end
          """,
          "lib/zaimu_tomo/schemaless_writer.ex"
        )

      assert length(SingleStatusWriter.run(schemaless_writer, [])) == 2
    end

    test "guarded transition changesets are invoked only by their single owning context" do
      owners = [
        {"decide_changeset(",
         [
           "lib/zaimu_tomo/review.ex",
           "lib/zaimu_tomo/review/review_decision.ex"
         ]},
        {"verification_changeset(",
         [
           "lib/zaimu_tomo/document_processing/extracted_content_context.ex",
           "lib/zaimu_tomo/document_processing/extracted_content/extracted_content.ex"
         ]},
        {"changeset_for_categorize(",
         [
           "lib/zaimu_tomo/accounting.ex",
           "lib/zaimu_tomo/accounting/journal_entry.ex"
         ]},
        {"changeset_for_revision(",
         [
           "lib/zaimu_tomo/accounting.ex",
           "lib/zaimu_tomo/accounting/tax_deduction_claim.ex"
         ]}
      ]

      lib_files = Path.wildcard(Path.join(@repo_root, "lib/**/*.ex"))

      for {call_needle, allowed} <- owners,
          file <- lib_files,
          rel = Path.relative_to(file, @repo_root),
          rel not in allowed do
        refute String.contains?(File.read!(file), call_needle),
               "#{rel} calls #{call_needle}, which is restricted to #{inspect(allowed)}"
      end
    end

    test "Oban.Lifeline rescue_after strictly exceeds every Oban worker timeout" do
      config_src = File.read!(Path.join(@repo_root, "config/config.exs"))

      [_, minutes_str] =
        Regex.run(~r/Oban\.Lifeline,\s*rescue_after:\s*:timer\.minutes\((\d+)\)/, config_src)

      rescue_after_ms = :timer.minutes(String.to_integer(minutes_str))

      workers = [
        ZaimuTomo.DocumentProcessing.OCRJob,
        ZaimuTomo.DocumentProcessing.VerificationJob,
        ZaimuTomo.Statements.ExtractJob
      ]

      for worker <- workers do
        timeout_ms = worker.timeout(%Oban.Job{})

        assert rescue_after_ms > timeout_ms,
               "#{inspect(worker)} timeout (#{timeout_ms}ms) must be strictly less than Oban.Lifeline rescue_after (#{rescue_after_ms}ms)"
      end
    end
  end

  describe "Configuration, secrets, and toolchain parity" do
    test "every runtime env var is accounted for in config/deploy.yml and secrets appear in .kamal/secrets.example" do
      runtime_files =
        [
          Path.join(@repo_root, "config/runtime.exs"),
          Path.join(@repo_root, "config/prod.exs")
        ] ++ Path.wildcard(Path.join(@repo_root, "lib/**/*.ex"))

      env_vars =
        runtime_files
        |> Enum.flat_map(fn file ->
          file
          |> File.read!()
          |> strip_elixir_comments()
          |> then(fn src ->
            Regex.scan(~r/System\.(?:get_env|fetch_env!)\(\s*"([A-Z0-9_]+)"/, src)
            |> Enum.map(fn [_, var] -> var end)
          end)
        end)
        |> Enum.uniq()
        |> Enum.sort()

      deploy_yml = File.read!(Path.join(@repo_root, "config/deploy.yml"))
      secrets_example = File.read!(Path.join(@repo_root, ".kamal/secrets.example"))

      for var <- env_vars, not MapSet.member?(@optional_non_deploy_env_vars, var) do
        assert String.contains?(deploy_yml, var),
               "Runtime env var #{var} is missing from config/deploy.yml"
      end

      # Every secret declared under `secret:` or `password:` in deploy.yml must exist in .kamal/secrets.example
      deploy_secrets =
        Regex.scan(~r/^\s+-\s+([A-Z][A-Z0-9_]+)\s*$/m, deploy_yml)
        |> Enum.map(fn [_, var] -> var end)
        |> Enum.uniq()

      for secret <- deploy_secrets do
        assert Regex.match?(~r/^#{Regex.escape(secret)}=/m, secrets_example),
               "Secret #{secret} in config/deploy.yml is missing from .kamal/secrets.example"
      end
    end

    test "Elixir and OTP versions match across Dockerfile, .agents/setup, and CI workflows, and workflows pin ubuntu-26.04" do
      dockerfile = File.read!(Path.join(@repo_root, "Dockerfile"))
      [_, docker_elixir] = Regex.run(~r/ARG ELIXIR_VERSION=(\d+\.\d+)/, dockerfile)
      [_, docker_otp] = Regex.run(~r/ARG OTP_VERSION=(\d+)/, dockerfile)

      setup_sh = File.read!(Path.join(@repo_root, ".agents/setup"))
      [_, setup_elixir] = Regex.run(~r/ELIXIR_VERSION="(\d+\.\d+)/, setup_sh)
      [_, setup_otp] = Regex.run(~r/OTP_VERSION="(\d+)/, setup_sh)

      assert setup_elixir == docker_elixir
      assert setup_otp == docker_otp

      for wf <- Path.wildcard(Path.join(@repo_root, ".github/workflows/*.yml")) do
        rel = Path.relative_to(wf, @repo_root)
        content = File.read!(wf)

        refute String.contains?(content, "ubuntu-latest"),
               "#{rel} must pin ubuntu-26.04 instead of ubuntu-latest"

        for [_, runner] <- Regex.scan(~r/runs-on:\s*(\S+)/, content) do
          assert runner == "ubuntu-26.04", "#{rel} runner #{runner} must be ubuntu-26.04"
        end

        for [_, wf_elixir] <- Regex.scan(~r/elixir-version:\s*"(\d+\.\d+)/, content) do
          assert wf_elixir == docker_elixir,
                 "#{rel} elixir-version #{wf_elixir} != Dockerfile #{docker_elixir}"
        end

        for [_, wf_otp] <- Regex.scan(~r/otp-version:\s*"(\d+)/, content) do
          assert wf_otp == docker_otp,
                 "#{rel} otp-version #{wf_otp} != Dockerfile #{docker_otp}"
        end
      end
    end

    test "markdown files contain no secret tokens, private keys, or real IPv4 addresses" do
      md_files =
        Path.wildcard(Path.join(@repo_root, "**/*.md"))
        |> Enum.reject(fn path ->
          rel = Path.relative_to(path, @repo_root)

          String.starts_with?(rel, "deps/") or
            String.starts_with?(rel, "_build/") or
            String.starts_with?(rel, "assets/node_modules/")
        end)

      secret_patterns = [
        ~r/\bsk-[A-Za-z0-9_-]{20,}\b/,
        ~r/\b(?:sk|pk)-lf-[A-Za-z0-9_-]{12,}\b/,
        ~r/\bgh[po]_[A-Za-z0-9]{20,}\b/,
        ~r/-----BEGIN [A-Z ]*PRIVATE KEY-----/
      ]

      for file <- md_files do
        rel = Path.relative_to(file, @repo_root)
        content = File.read!(file)

        for pattern <- secret_patterns do
          refute Regex.match?(pattern, content),
                 "Potential secret matching #{inspect(pattern)} found in #{rel}"
        end

        for [ip] <- Regex.scan(~r/\b(?:\d{1,3}\.){3}\d{1,3}\b/, content) do
          octets = ip |> String.split(".") |> Enum.map(&String.to_integer/1)

          valid_ipv4? = Enum.all?(octets, &(&1 <= 255))

          rfc5737? =
            match?([192, 0, 2, _], octets) or
              match?([198, 51, 100, _], octets) or
              match?([203, 0, 113, _], octets)

          if valid_ipv4? and not MapSet.member?(@placeholder_ipv4, ip) and not rfc5737? do
            flunk("Potential real IPv4 address #{ip} found in #{rel}; name the env var instead")
          end
        end
      end
    end

    test "NoRedundantSqlCoalesce Credo check flags fragment(\"coalesce(...)\") in lib/" do
      bad_query =
        Credo.SourceFile.parse(
          """
          defmodule ZaimuTomo.BadQuery do
            import Ecto.Query
            def q, do: from(x in "items", select: fragment("COALESCE(?, 0)", x.cents))
          end
          """,
          "lib/zaimu_tomo/bad_query.ex"
        )

      assert length(NoRedundantSqlCoalesce.run(bad_query, [])) == 1
    end

    test "relative markdown links resolve to existing files in the repository" do
      md_files =
        Path.wildcard(Path.join(@repo_root, "**/*.md"))
        |> Enum.reject(fn path ->
          rel = Path.relative_to(path, @repo_root)

          String.starts_with?(rel, "deps/") or
            String.starts_with?(rel, "_build/") or
            String.starts_with?(rel, "assets/node_modules/")
        end)

      for file <- md_files do
        rel = Path.relative_to(file, @repo_root)
        dir = Path.dirname(file)
        content = File.read!(file)

        for [_, target] <- Regex.scan(~r/\[[^\]]+\]\(([^)#\s]+)(?:#[^)\s]*)?\)/, content),
            not Regex.match?(~r/^(?:https?:|mailto:)/i, target) do
          resolved = Path.expand(target, dir)

          assert File.exists?(resolved),
                 "Broken relative markdown link #{target} in #{rel}"
        end
      end
    end

    test "config/deploy.yml enforces Watchtower opt-out, VPN/loopback-only network exposure, healthcheck route, and overlay aliases" do
      deploy_yml = File.read!(Path.join(@repo_root, "config/deploy.yml"))

      # All 3 Kamal-managed containers (app, rustfs, db) must opt out of host Watchtower
      watchtower_labels =
        Regex.scan(~r/com\.centurylinklabs\.watchtower\.enable:\s*"false"/, deploy_yml)

      assert length(watchtower_labels) == 3,
             "Expected 3 Watchtower opt-out labels (app, rustfs, db) in config/deploy.yml"

      uncommented_deploy = strip_elixir_comments(deploy_yml)

      # Proxy binds to VPN IP only (never 0.0.0.0) and ssl stays off behind WireGuard
      assert uncommented_deploy =~ ~r/ssl:\s*false/
      assert uncommented_deploy =~ ~r/bind_ips:\s*\n\s*-\s*<%= ENV\.fetch\("KAMAL_PROXY_BIND_IP"/
      refute uncommented_deploy =~ ~r/bind_ips:\s*\n(?:\s*-\s*[^\n]*\n)*\s*-\s*["']?0\.0\.0\.0/

      # Healthcheck path matches an actual public GET route in the router
      [_, health_path] = Regex.run(~r/healthcheck:\s*\n\s*path:\s*(\S+)/, deploy_yml)
      assert MapSet.member?(@public_routes, {"GET", health_path})

      # Postgres accessory binds loopback only; RustFS accessory publishes no host port
      [_, rustfs_section, db_section] =
        Regex.run(~r/^\s{2}rustfs:\n([\s\S]*?)^\s{2}db:\n([\s\S]*?)^aliases:/m, deploy_yml)

      refute Regex.match?(~r/^\s+port:/m, rustfs_section),
             "RustFS accessory must not publish a host port"

      assert Regex.match?(~r/^\s+port:\s*"127\.0\.0\.1:\d+:5432"/m, db_section),
             "Postgres accessory port must bind to 127.0.0.1 loopback only"

      # Every Unix release overlay script has a matching Kamal alias
      for overlay <- Path.wildcard(Path.join(@repo_root, "rel/overlays/bin/*")),
          not String.ends_with?(overlay, ".bat") do
        name = Path.basename(overlay)

        assert Regex.match?(~r/^\s{2}#{Regex.escape(name)}:/m, deploy_yml),
               "Release overlay bin/#{name} is missing a Kamal alias in config/deploy.yml"
      end
    end

    test "executable ops scripts under scripts/ are executable and pass bash -n syntax check" do
      scripts = Path.wildcard(Path.join(@repo_root, "scripts/*"))
      assert scripts != []

      for script <- scripts do
        rel = Path.relative_to(script, @repo_root)
        stat = File.stat!(script)

        assert Bitwise.band(stat.mode, 0o111) != 0,
               "#{rel} must have executable permissions (+x)"

        {output, status} = System.cmd("bash", ["-n", script], stderr_to_stdout: true)
        assert status == 0, "bash -n failed for #{rel}: #{output}"
      end
    end

    test "NoDateTimeTermSort Credo check flags 2-arity Enum.sort_by on temporal fields and allows explicit comparators" do
      bad_sort =
        Credo.SourceFile.parse(
          """
          defmodule ZaimuTomo.BadDateSort do
            def direct(rows), do: Enum.sort_by(rows, & &1.inserted_at)
            def piped(rows), do: rows |> Enum.sort_by(& &1.date)
          end
          """,
          "lib/zaimu_tomo/bad_date_sort.ex"
        )

      assert length(NoDateTimeTermSort.run(bad_sort, [])) == 2

      good_sort =
        Credo.SourceFile.parse(
          """
          defmodule ZaimuTomo.GoodDateSort do
            def ordered(rows), do: rows |> Enum.sort_by(& &1.inserted_at, {:desc, DateTime})
            def non_temporal(rows), do: Enum.sort_by(rows, & &1.currency)
            def formatted(rows), do: Enum.sort_by(rows, &Date.to_iso8601(&1.date))
          end
          """,
          "lib/zaimu_tomo/good_date_sort.ex"
        )

      assert NoDateTimeTermSort.run(good_sort, []) == []
    end

    test "NoSensitiveLogData Credo check flags Logger interpolation or metadata of sensitive fields" do
      bad_logs =
        Credo.SourceFile.parse(
          """
          defmodule ZaimuTomo.BadLogs do
            require Logger

            def leak(doc, ocr_markdown) do
              Logger.info("doc \#{doc.content_sha256}")
              Logger.warning("fail", ocr_markdown: ocr_markdown)
            end
          end
          """,
          "lib/zaimu_tomo/bad_logs.ex"
        )

      assert length(NoSensitiveLogData.run(bad_logs, [])) == 2

      good_logs =
        Credo.SourceFile.parse(
          """
          defmodule ZaimuTomo.GoodLogs do
            require Logger

            def safe(doc) do
              Logger.info("doc processed", document_id: doc.id)
              Logger.error("missing_api_key")
            end
          end
          """,
          "lib/zaimu_tomo/good_logs.ex"
        )

      assert NoSensitiveLogData.run(good_logs, []) == []
    end

    test "new migrations keep zero-downtime forward-only safety unless marked # migration-safe:" do
      for sample <- [
            "rename table(:documents), :filepath, to: :object_key",
            "rename(table(:t), to: table(:t2))",
            "remove :status",
            "remove(:description, :string)",
            "drop table(:legacy_rows)",
            "drop_if_exists table(:legacy_rows)"
          ] do
        assert destructive_migration_ops(sample) != [],
               "Expected AST check to flag destructive migration op in: #{sample}"
      end

      for safe <- [
            "create table(:items) do\n  add :name, :string\nend",
            "drop index(:items, [:name])",
            "drop constraint(:items, :items_check)"
          ] do
        assert destructive_migration_ops(safe) == [],
               "Did not expect AST check to flag safe migration op in: #{safe}"
      end

      migrations = Path.wildcard(Path.join(@repo_root, "priv/repo/migrations/*.exs"))

      for migration <- migrations,
          base = Path.basename(migration),
          [_, ts] = Regex.run(~r/^(\d+)_/, base),
          String.to_integer(ts) >= 20_261_210_000_000 do
        content = File.read!(migration)

        unless String.contains?(content, "# migration-safe:") do
          hits = destructive_migration_ops(content)

          assert hits == [],
                 "#{base} contains destructive migration ops #{inspect(hits)} without `# migration-safe:` rationale"
        end
      end
    end

    test "PR Gate self-protects every safety-net file and runs trusted workflow_run from default branch" do
      safety_net_files = [
        ".github/workflows/ci.yml",
        ".github/workflows/pr-gate.yml",
        ".credo.exs",
        "credo/checks/single_status_writer.ex",
        "credo/checks/no_datetime_term_sort.ex",
        "credo/checks/no_sensitive_log_data.ex",
        "test/zaimu_tomo/repo_invariants_test.exs",
        "lib/zaimu_tomo/pr_gate/policy.ex",
        "lib/zaimu_tomo/pr_gate/blast_radius.ex",
        "lib/zaimu_tomo/pr_gate/dependency_diff.ex",
        "lib/zaimu_tomo/pr_gate/dependency_graph.ex",
        "lib/zaimu_tomo/pr_gate/diff_assembler.ex",
        "lib/zaimu_tomo/pr_gate/jev_client.ex",
        "lib/zaimu_tomo/pr_gate.ex",
        "lib/mix/tasks/zaimu_tomo.pr_gate.ex",
        ".rubrics/global.yaml",
        "lib/zaimu_tomo/rubrics.ex",
        "lib/mix/tasks/zaimu_tomo.rubric_review.ex"
      ]

      for path <- safety_net_files do
        zone = BlastRadius.classify_zone(path)

        assert zone == :safety_net,
               "Expected #{path} to classify as :safety_net, got #{inspect(zone)}"

        assert zone in BlastRadius.hard_hitl_zones()
      end

      for path <- ["config/test.exs", "test/test_helper.exs", "test/support/data_case.ex"] do
        zone = BlastRadius.classify_zone(path)

        assert zone == :test_infra,
               "Expected #{path} to classify as :test_infra, got #{inspect(zone)}"

        assert zone in BlastRadius.hard_hitl_zones()
      end

      pr_gate_yml = File.read!(Path.join(@repo_root, ".github/workflows/pr-gate.yml"))
      stripped_yml = strip_elixir_comments(pr_gate_yml)

      refute String.contains?(stripped_yml, "pull_request_target")
      refute stripped_yml =~ ~r/^\s*pull_request:/m
      assert stripped_yml =~ ~r/^\s*workflow_run:/m
      assert stripped_yml =~ ~r/^\s*concurrency:/m
      assert stripped_yml =~ "ref: ${{ github.event.repository.default_branch }}"
      refute String.contains?(stripped_yml, "pull_request.head")
      assert pr_gate_yml =~ "environment: pr-hitl-approval"
      assert stripped_yml =~ "Short-circuit draft PR without paid AI inference"
      assert stripped_yml =~ "Short-circuit failed CI without paid AI inference"
      assert stripped_yml =~ "--rubric-error"
      refute stripped_yml =~ ~r/zaimu_tomo\.rubric_review[\s\S]*?--pr-body-file/

      ci_yml = File.read!(Path.join(@repo_root, ".github/workflows/ci.yml"))
      stripped_ci = strip_elixir_comments(ci_yml)
      assert stripped_ci =~ ~r/^\s*concurrency:/m
      assert stripped_ci =~ "ready_for_review"

      blast_radius_src =
        File.read!(Path.join(@repo_root, "lib/zaimu_tomo/pr_gate/blast_radius.ex"))

      assert String.contains?(blast_radius_src, "--no-ext-diff")
      assert String.contains?(blast_radius_src, "--no-textconv")
      assert String.contains?(blast_radius_src, "core.hooksPath=/dev/null")

      rubrics_src = File.read!(Path.join(@repo_root, "lib/zaimu_tomo/rubrics.ex"))
      assert String.contains?(rubrics_src, "--no-ext-diff")
      assert String.contains?(rubrics_src, "--no-textconv")
      assert String.contains?(rubrics_src, "core.hooksPath=/dev/null")
      assert String.contains?(rubrics_src, "\"max_tokens\"")
    end
  end

  defp destructive_migration_ops(source) do
    ast = Code.string_to_quoted!(source, warn_on_unnecessary_quotes: false)

    ast
    |> Macro.prewalk([], fn
      {op, meta, [{:table, _, _} | _]} = node, acc when op in [:drop, :drop_if_exists] ->
        {node, [{op, meta[:line]} | acc]}

      {op, meta, args} = node, acc
      when op in [:remove, :remove_if_exists] and is_list(args) and args != [] ->
        {node, [{op, meta[:line]} | acc]}

      {:rename, meta, args} = node, acc when is_list(args) and length(args) >= 2 ->
        {node, [{:rename, meta[:line]} | acc]}

      node, acc ->
        {node, acc}
    end)
    |> elem(1)
    |> Enum.reverse()
  end

  defp strip_elixir_comments(source) do
    source
    |> String.split("\n")
    |> Enum.reject(&Regex.match?(~r/^\s*#/, &1))
    |> Enum.join("\n")
  end
end
