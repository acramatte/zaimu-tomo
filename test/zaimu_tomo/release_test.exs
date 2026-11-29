defmodule ZaimuTomo.ReleaseTest do
  use ExUnit.Case, async: true

  alias ZaimuTomo.Release

  @deploy_yml_path Path.expand("../../config/deploy.yml", __DIR__)

  test "rollback/3 passes to: version to Ecto.Migrator.run/3" do
    test_pid = self()

    migrator = fn repo, direction, opts ->
      send(test_pid, {:migrator, repo, direction, opts})
      []
    end

    assert {:ok, [], _} = Release.rollback(ZaimuTomo.Repo, 20_260_101_000_000, migrator)
    assert_received {:migrator, ZaimuTomo.Repo, :down, [to: 20_260_101_000_000]}
  end

  test "rollback_steps/3 passes step: count to Ecto.Migrator.run/3" do
    test_pid = self()

    migrator = fn repo, direction, opts ->
      send(test_pid, {:migrator, repo, direction, opts})
      []
    end

    assert {:ok, [], _} = Release.rollback_steps(ZaimuTomo.Repo, 1, migrator)
    assert_received {:migrator, ZaimuTomo.Repo, :down, [step: 1]}
  end

  test "rollback_steps/2 rejects non-positive step counts" do
    assert_raise FunctionClauseError, fn ->
      Release.rollback_steps(ZaimuTomo.Repo, 0)
    end

    assert_raise FunctionClauseError, fn ->
      Release.rollback_steps(ZaimuTomo.Repo, -1)
    end
  end

  test "kamal db_rollback alias rolls back one step rather than to version 1" do
    deploy_yml = File.read!(@deploy_yml_path)
    assert deploy_yml =~ "ZaimuTomo.Release.rollback_steps(ZaimuTomo.Repo, 1)"
    refute deploy_yml =~ "ZaimuTomo.Release.rollback(ZaimuTomo.Repo, 1)"
  end
end
