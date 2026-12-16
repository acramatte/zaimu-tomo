for {mod, rel_path} <- [
      {ZaimuTomo.Credo.Check.NoDateTimeTermSort, "credo/checks/no_datetime_term_sort.ex"},
      {ZaimuTomo.Credo.Check.NoSensitiveLogData, "credo/checks/no_sensitive_log_data.ex"}
    ],
    not Code.ensure_loaded?(mod) do
  Code.require_file(Path.expand("../../../" <> rel_path, __DIR__))
end

defmodule ZaimuTomo.PrGate.InvariantsTest do
  use ExUnit.Case, async: false

  alias ZaimuTomo.Credo.Check.NoDateTimeTermSort
  alias ZaimuTomo.Credo.Check.NoSensitiveLogData
  alias ZaimuTomo.PrGate.BlastRadius

  @repo_root Path.expand("../../..", __DIR__)

  setup_all do
    if is_nil(Process.whereis(Credo.Service.SourceFileAST)) do
      {:ok, _} = Application.ensure_all_started(:credo)
    end

    :ok
  end

  describe "PR Gate Credo, migration, and workflow invariants" do
    test "NoDateTimeTermSort Credo check flags 2-arity Enum.sort_by on temporal fields and allows explicit comparators" do
      bad =
        ~s"""
        defmodule ZaimuTomo.BadDateSort do
          def d(r), do: Enum.sort_by(r, & &1.inserted_at)
          def p(r), do: r |> Enum.sort_by(& &1.date)
        end
        """
        |> Credo.SourceFile.parse("lib/zaimu_tomo/bad_date_sort.ex")

      good =
        ~s"""
        defmodule ZaimuTomo.GoodDateSort do
          def o(r), do: r |> Enum.sort_by(& &1.inserted_at, {:desc, DateTime})
          def n(r), do: Enum.sort_by(r, & &1.currency)
          def f(r), do: Enum.sort_by(r, &Date.to_iso8601(&1.date))
        end
        """
        |> Credo.SourceFile.parse("lib/zaimu_tomo/good_date_sort.ex")

      assert length(NoDateTimeTermSort.run(bad, [])) == 2
      assert NoDateTimeTermSort.run(good, []) == []
    end

    test "NoSensitiveLogData Credo check flags Logger interpolation or metadata of sensitive fields" do
      bad =
        ~s"""
        defmodule ZaimuTomo.BadLogs do
          require Logger
          def leak(doc, ocr_markdown) do
            Logger.info("doc \#{doc.content_sha256}")
            Logger.warning("fail", ocr_markdown: ocr_markdown)
          end
        end
        """
        |> Credo.SourceFile.parse("lib/zaimu_tomo/bad_logs.ex")

      good =
        ~s"""
        defmodule ZaimuTomo.GoodLogs do
          require Logger
          def safe(doc) do
            Logger.info("ok", document_id: doc.id)
            Logger.error("missing_api_key")
          end
        end
        """
        |> Credo.SourceFile.parse("lib/zaimu_tomo/good_logs.ex")

      assert length(NoSensitiveLogData.run(bad, [])) == 2
      assert NoSensitiveLogData.run(good, []) == []
    end

    test "new migrations keep zero-downtime forward-only safety unless marked # migration-safe:" do
      for s <- [
            "rename table(:documents), :filepath, to: :object_key",
            "rename(table(:t), to: table(:t2))",
            "remove :status",
            "remove(:description, :string)",
            "drop table(:legacy_rows)",
            "drop_if_exists table(:legacy_rows)",
            "def up do\n  drop table(:t)\nend"
          ] do
        assert destructive_migration_ops(s) != [], "Expected AST check to flag: #{s}"
      end

      for safe <- [
            "create table(:items) do\n  add :name, :string\nend",
            "drop index(:items, [:name])",
            "drop constraint(:items, :items_check)",
            "def down do\n  drop table(:t)\nend"
          ] do
        assert destructive_migration_ops(safe) == [], "Unexpected flag on: #{safe}"
      end

      for migration <- Path.wildcard(Path.join(@repo_root, "priv/repo/migrations/*.exs")),
          base = Path.basename(migration),
          [_, ts] = Regex.run(~r/^(\d+)_/, base),
          String.to_integer(ts) >= 20_261_210_000_000,
          content = File.read!(migration),
          not String.contains?(content, "# migration-safe:") do
        assert destructive_migration_ops(content) == [],
               "#{base} contains destructive migration ops without `# migration-safe:`"
      end
    end

    test "PR Gate self-protects every safety-net and test-infra file and enforces trusted workflow_run security" do
      safety_net = ~w(
        .github/workflows/ci.yml .github/workflows/pr-gate.yml .credo.exs
        credo/checks/single_status_writer.ex credo/checks/no_datetime_term_sort.ex credo/checks/no_sensitive_log_data.ex
        test/zaimu_tomo/repo_invariants_test.exs test/zaimu_tomo/statements/invariants_test.exs test/zaimu_tomo/pr_gate/invariants_test.exs
        lib/zaimu_tomo/pr_gate/policy.ex lib/zaimu_tomo/pr_gate/blast_radius.ex lib/zaimu_tomo/pr_gate/dependency_diff.ex
        lib/zaimu_tomo/pr_gate/dependency_graph.ex lib/zaimu_tomo/pr_gate/diff_assembler.ex lib/zaimu_tomo/pr_gate/jev_client.ex
        lib/zaimu_tomo/pr_gate.ex lib/mix/tasks/zaimu_tomo.pr_gate.ex
      )

      for p <- safety_net,
          do:
            assert(
              BlastRadius.classify_zone(p) == :safety_net and
                :safety_net in BlastRadius.hard_hitl_zones()
            )

      for p <- ~w(config/test.exs test/test_helper.exs test/support/data_case.ex),
          do:
            assert(
              BlastRadius.classify_zone(p) == :test_infra and
                :test_infra in BlastRadius.hard_hitl_zones()
            )

      pr_gate_yml = File.read!(Path.join(@repo_root, ".github/workflows/pr-gate.yml"))
      stripped = strip_comments(pr_gate_yml)
      refute String.contains?(stripped, ["pull_request_target", "pull_request.head"])
      refute stripped =~ ~r/^\s*pull_request:/m
      assert stripped =~ ~r/^\s*workflow_run:/m and stripped =~ ~r/^\s*concurrency:/m

      assert stripped =~ "ref: ${{ github.event.repository.default_branch }}" and
               pr_gate_yml =~ "environment: pr-hitl-approval"

      assert Enum.all?(
               [
                 "fork_pr",
                 "draft_pr",
                 "ci_${CI_CONCL}",
                 "should_evaluate != 'true'",
                 "--rubric-error"
               ],
               &String.contains?(stripped, &1)
             )

      refute stripped =~ ~r/zaimu_tomo\.rubric_review[\s\S]*?--pr-body-file/

      stripped_ci =
        @repo_root
        |> Path.join(".github/workflows/ci.yml")
        |> File.read!()
        |> strip_comments()

      assert stripped_ci =~ ~r/^\s*concurrency:/m and stripped_ci =~ "ready_for_review"

      br_src = File.read!(Path.join(@repo_root, "lib/zaimu_tomo/pr_gate/blast_radius.ex"))

      assert String.contains?(br_src, "--no-ext-diff") and
               String.contains?(br_src, "--no-textconv") and
               String.contains?(br_src, "core.hooksPath=/dev/null")
    end
  end

  defp destructive_migration_ops(source) do
    source
    |> Code.string_to_quoted!(warn_on_unnecessary_quotes: false)
    |> Macro.prewalk([], fn
      {:def, _, [{:down, _, _}, _]}, acc ->
        {nil, acc}

      {op, meta, [{:table, _, _} | _]} = n, acc when op in [:drop, :drop_if_exists] ->
        {n, [{op, meta[:line]} | acc]}

      {op, meta, args} = n, acc
      when op in [:remove, :remove_if_exists] and is_list(args) and args != [] ->
        {n, [{op, meta[:line]} | acc]}

      {:rename, meta, args} = n, acc when is_list(args) and length(args) >= 2 ->
        {n, [{:rename, meta[:line]} | acc]}

      n, acc ->
        {n, acc}
    end)
    |> elem(1)
    |> Enum.reverse()
  end

  defp strip_comments(src),
    do: src |> String.split("\n") |> Enum.reject(&Regex.match?(~r/^\s*#/, &1)) |> Enum.join("\n")
end
