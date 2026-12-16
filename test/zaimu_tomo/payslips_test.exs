defmodule ZaimuTomo.PayslipsTest do
  use ZaimuTomo.DataCase, async: false
  use Oban.Testing, repo: ZaimuTomo.Repo

  import Ecto.Query, only: [from: 2]
  import ExUnit.CaptureLog
  import ZaimuTomo.AccountsFixtures

  alias ZaimuTomo.Income
  alias ZaimuTomo.Income.IncomeRecord
  alias ZaimuTomo.Payslips
  alias ZaimuTomo.Payslips.{ExtractJob, Payslip}
  alias ZaimuTomo.Storage.Memory

  @stub __MODULE__

  @read %{
    "employer" => " Acme AG ",
    "month" => "2026-11",
    "currency" => "chf",
    "gross_cents" => 845_000,
    "social_contributions_cents" => 109_385,
    "withholding_tax_cents" => 0,
    "net_paid_cents" => 735_615
  }

  setup do
    Memory.reset()
    on_exit(&Memory.reset/0)

    for key <- [:langfuse, :mistral, :ollama, :ai_workflow] do
      original = Application.get_env(:zaimu_tomo, key)
      on_exit(fn -> Application.put_env(:zaimu_tomo, key, original) end)
    end

    Application.put_env(:zaimu_tomo, :langfuse, enabled: false, environment: "test")

    Application.put_env(
      :zaimu_tomo,
      :mistral,
      Keyword.merge(Application.fetch_env!(:zaimu_tomo, :mistral),
        api_key: "test-key",
        req_options: [plug: {Req.Test, @stub}, retry: false]
      )
    )

    Application.put_env(:zaimu_tomo, :ollama,
      provider: :ollama,
      base_url: "http://llm.test/v1",
      req_options: [plug: {Req.Test, @stub}, retry: false]
    )

    Application.put_env(:zaimu_tomo, :ai_workflow,
      extractor: [backend: :ollama, model: "extractor"],
      verifier: [backend: :ollama, model: "verifier"]
    )

    %{scope: user_scope_fixture()}
  end

  setup {Req.Test, :set_req_test_to_shared}
  setup {Req.Test, :verify_on_exit!}

  defp stub_read(object) do
    test_pid = self()

    Req.Test.stub(@stub, fn conn ->
      path = conn.request_path

      cond do
        String.ends_with?(path, "/files") ->
          Req.Test.json(conn, %{"id" => "file-1"})

        String.ends_with?(path, "/url") ->
          Req.Test.json(conn, %{"url" => "https://files.test/file-1"})

        String.ends_with?(path, "/ocr") ->
          Req.Test.json(conn, %{"pages" => [%{"markdown" => "Bruttolohn 8'450.00"}]})

        String.ends_with?(path, "/chat/completions") ->
          {:ok, body, conn} = Plug.Conn.read_body(conn)
          send(test_pid, {:llm_prompt, body})

          Req.Test.json(conn, %{
            id: "test",
            model: "extractor",
            choices: [
              %{
                index: 0,
                message: %{role: "assistant", content: Jason.encode!(object)},
                finish_reason: "stop"
              }
            ],
            usage: %{prompt_tokens: 1, completion_tokens: 1, total_tokens: 2}
          })
      end
    end)
  end

  defp upload(scope, bytes \\ nil) do
    path = Path.join(System.tmp_dir!(), "payslip-#{System.unique_integer([:positive])}.pdf")
    File.write!(path, bytes || "payslip #{System.unique_integer([:positive])}")
    result = Payslips.upload_payslip(scope, path, "payslip.pdf")
    File.rm(path)
    result
  end

  # Runs the job the upload enqueued, then completes it as Oban would; in
  # manual testing mode the enqueued row otherwise stays live.
  defp run(payslip) do
    result = perform_job(ExtractJob, %{payslip_id: payslip.id})

    Repo.update_all(
      from(j in Oban.Job, where: j.worker == "ZaimuTomo.Payslips.ExtractJob"),
      set: [state: "completed"]
    )

    result
  end

  defp read_payslip(scope) do
    {:ok, payslip} = upload(scope)
    stub_read(@read)
    assert :ok = run(payslip)
    Repo.get!(Payslip, payslip.id)
  end

  defp status(payslip), do: Payslips.status(payslip, Payslips.has_live_job?(payslip.id))

  test "an upload stores the file with its extraction job, once per file", %{scope: scope} do
    {:ok, payslip} = upload(scope, "same bytes")

    assert payslip.object_key =~ ~r{^payslips/}
    assert_enqueued(worker: ExtractJob, args: %{payslip_id: payslip.id}, queue: :documents)
    assert status(payslip) == :processing

    assert {:error, {:already_uploaded, %Payslip{id: id}}} = upload(scope, "same bytes")
    assert id == payslip.id
    assert {:ok, %Payslip{}} = upload(user_scope_fixture(), "same bytes")
  end

  test "the job reads the figures with the base currency as a hint", %{scope: scope} do
    payslip = read_payslip(scope)

    assert_received {:llm_prompt, prompt}
    assert prompt =~ "Prefer CHF"

    assert %Payslip{
             employer: "Acme AG",
             month: ~D[2026-11-01],
             currency: "CHF",
             gross_cents: 845_000,
             failure_code: nil
           } = payslip

    assert status(payslip) == :ready
    assert Payslips.check(payslip) == :balanced
  end

  test "a read missing a figure fails without retrying and can be retried", %{scope: scope} do
    {:ok, payslip} = upload(scope)
    stub_read(Map.put(@read, "currency", "francs"))

    capture_log(fn -> assert :ok = run(payslip) end)

    payslip = Repo.get!(Payslip, payslip.id)
    assert {payslip.failure_code, payslip.extracted_at} == {"unusable_read", nil}
    assert status(payslip) == :failed
    assert Payslips.describe_failure("unusable_read") =~ "could not be read"
    assert {:ok, _} = Payslips.retry_extraction(scope, payslip)
    assert status(payslip) == :processing
  end

  test "a payslip that does not add up shows the gap and may be read again", %{scope: scope} do
    {:ok, payslip} = upload(scope)
    stub_read(Map.put(@read, "net_paid_cents", 735_000))
    assert :ok = run(payslip)

    payslip = Repo.get!(Payslip, payslip.id)
    assert Payslips.check(payslip) == {:off_by, 615}
    assert {:ok, _} = Payslips.retry_extraction(scope, payslip)
  end

  test "a reread replaces every figure, or fails and keeps the earlier read", %{scope: scope} do
    {:ok, payslip} = upload(scope)
    stub_read(Map.put(@read, "net_paid_cents", 735_000))
    assert :ok = run(payslip)

    # A figure the new read lacks must not carry over from the earlier one.
    for object <- [
          @read |> Map.delete("gross_cents") |> Map.put("employer", "Fresh AG"),
          Map.put(@read, "gross_cents", 3_000_000_000)
        ] do
      assert {:ok, _} = Payslips.retry_extraction(scope, Repo.get!(Payslip, payslip.id))
      stub_read(object)
      capture_log(fn -> assert :ok = run(payslip) end)

      payslip = Repo.get!(Payslip, payslip.id)

      assert {status(payslip), payslip.failure_code, payslip.employer, payslip.gross_cents} ==
               {:failed, "unusable_read", "Acme AG", 845_000}
    end
  end

  describe "confirming a payslip as income" do
    test "creates the month from the reviewed figures, linked once", %{scope: scope} do
      payslip = read_payslip(scope)
      attrs = Income.attrs_from_payslip(payslip)

      assert attrs["month"] == "2026-11"
      assert attrs["gross"] == "8450.00"

      assert {:ok, %IncomeRecord{payslip_id: id, gross_cents: 850_000}} =
               Income.create_income_record(scope, %{attrs | "gross" => "8500"}, payslip)

      assert id == payslip.id

      assert Income.create_income_record(scope, %{attrs | "month" => "2026-12"}, payslip) ==
               {:error, :payslip_not_ready}

      assert Payslips.retry_extraction(scope, payslip) == {:error, :not_retryable}
    end

    test "refuses a payslip read again since the user reviewed it", %{scope: scope} do
      {:ok, payslip} = upload(scope)
      stub_read(Map.put(@read, "net_paid_cents", 735_000))
      assert :ok = run(payslip)
      reviewed = Repo.get!(Payslip, payslip.id)
      attrs = Income.attrs_from_payslip(reviewed)

      assert {:ok, _} = Payslips.retry_extraction(scope, reviewed)
      assert Income.create_income_record(scope, attrs, reviewed) == {:error, :payslip_not_ready}

      stub_read(Map.put(@read, "gross_cents", 500_000))
      assert :ok = run(payslip)

      assert Income.create_income_record(scope, attrs, reviewed) == {:error, :payslip_not_ready}
      assert Income.list_income_records(scope) == []

      fresh = Repo.get!(Payslip, payslip.id)

      assert {:ok, %IncomeRecord{gross_cents: 500_000}} =
               Income.create_income_record(scope, Income.attrs_from_payslip(fresh), fresh)
    end

    test "refuses a payslip that is not read or not the user's", %{scope: scope} do
      {:ok, unread} = upload(scope)
      attrs = scope |> read_payslip() |> Income.attrs_from_payslip()

      assert Income.create_income_record(scope, attrs, unread) == {:error, :payslip_not_ready}

      theirs = read_payslip(user_scope_fixture())
      assert Income.create_income_record(scope, attrs, theirs) == {:error, :payslip_not_ready}
    end

    test "deleting the payslip keeps the confirmed month and its file goes", %{scope: scope} do
      payslip = read_payslip(scope)

      {:ok, record} =
        Income.create_income_record(scope, Income.attrs_from_payslip(payslip), payslip)

      assert {:ok, _} = Payslips.delete_payslip(scope, payslip)
      assert Repo.reload!(record).payslip_id == nil
      assert ZaimuTomo.Storage.head_object(payslip.object_key) == {:error, :not_found}
    end
  end
end
