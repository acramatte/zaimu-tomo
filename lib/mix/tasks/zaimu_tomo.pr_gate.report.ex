defmodule Mix.Tasks.ZaimuTomo.PrGate.Report do
  @moduledoc """
  Reports PR Gate funnel metrics and pre-merge human outcomes across closed and
  merged pull requests.

      mix zaimu_tomo.pr_gate.report --limit 40
      mix zaimu_tomo.pr_gate.report --since 2026-12-01 --output-json /tmp/report.json
      mix zaimu_tomo.pr_gate.report --input-json /tmp/prs.json --output-md /tmp/report.md

  ## Options

    * `--repo` — GitHub repository in `owner/name` format (default: inferred from `origin`).
    * `--repo-root` — git repository root for remote inference and revert detection (default `.`).
    * `--limit` — maximum closed/merged PRs to fetch from GitHub (default `50`, or `500` when `--since` is set without `--limit`).
    * `--since` — include only PRs merged/closed on or after `YYYY-MM-DD`.
    * `--min-sample` — fresh policy PR count before reporting calibration readiness (default `30`).
    * `--input-json` — read a GraphQL-shaped JSON array of PRs instead of calling `gh`.
    * `--output-json` — write the structured report JSON to a file.
    * `--output-md` — write the rendered Markdown report to a file (suppresses stdout output).
  """
  @shortdoc "Reports PR Gate funnel metrics and pre-merge human outcomes"

  use Mix.Task

  alias ZaimuTomo.PrGate.OutcomeReport

  @switches [
    repo: :string,
    repo_root: :string,
    limit: :integer,
    since: :string,
    min_sample: :integer,
    input_json: :string,
    output_json: :string,
    output_md: :string
  ]

  @impl Mix.Task
  def run(args) do
    case OptionParser.parse(args, strict: @switches) do
      {opts, [], []} ->
        execute(opts)

      {_opts, _rest, invalid} ->
        Mix.raise("Invalid arguments for zaimu_tomo.pr_gate.report: #{inspect(invalid)}")
    end
  end

  defp execute(opts) do
    repo_root = Keyword.get(opts, :repo_root, ".")

    case load_data(opts, repo_root) do
      {:ok, data} ->
        report =
          OutcomeReport.analyze(data.prs,
            reverts: data.reverts,
            since: opts[:since],
            min_sample_size: Keyword.get(opts, :min_sample, 30),
            window_truncated?: data.truncated?,
            fetch_limit: data.limit,
            patch_id: data.patch_id
          )

        markdown = OutcomeReport.render_markdown(report)
        maybe_write_json(opts[:output_json], report)
        maybe_write_file(opts[:output_md], markdown)

        unless present?(opts[:output_md]) do
          Mix.shell().info(markdown)
        end

      {:error, reason} ->
        Mix.raise("PR Gate report failed: #{inspect(reason)}")
    end
  end

  defp load_data(opts, repo_root) do
    if present?(opts[:input_json]) do
      with {:ok, raw} <- File.read(opts[:input_json]),
           {:ok, prs} when is_list(prs) <- Jason.decode(raw) do
        reverts = OutcomeReport.detect_reverts_for_repo(repo_root, opts[:repo])
        {:ok, %{prs: prs, reverts: reverts, truncated?: false, limit: nil, patch_id: nil}}
      else
        {:ok, _other} -> {:error, :input_json_must_be_array}
        {:error, reason} -> {:error, reason}
      end
    else
      load_live_data(opts, repo_root)
    end
  end

  defp load_live_data(opts, repo_root) do
    with {:ok, repo} <- resolve_repo(opts[:repo], repo_root),
         {:ok, page} <-
           OutcomeReport.fetch_github_prs_with_meta(repo,
             limit: opts[:limit],
             since: opts[:since]
           ) do
      local_reverts = OutcomeReport.detect_reverts_for_repo(repo_root, repo)

      reverts =
        case OutcomeReport.fetch_github_reverts(repo) do
          {:ok, gh_reverts} -> OutcomeReport.merge_reverts(local_reverts, gh_reverts)
          {:error, _} -> local_reverts
        end

      {:ok,
       %{
         prs: page.prs,
         reverts: reverts,
         truncated?: page.truncated?,
         limit: page.limit,
         patch_id: OutcomeReport.github_patch_id_resolver(repo)
       }}
    end
  end

  defp resolve_repo(repo, _repo_root) when is_binary(repo) and repo != "", do: {:ok, repo}
  defp resolve_repo(_, repo_root), do: OutcomeReport.infer_repo(repo_root)

  defp maybe_write_json(path, report) do
    if present?(path) do
      File.write!(path, Jason.encode!(serialize_report(report), pretty: true) <> "\n")
    end
  end

  defp serialize_report(report) do
    report
    |> Map.update!(:by_category, fn rows ->
      Enum.map(rows, &Map.update!(&1, :category, fn c -> Atom.to_string(c) end))
    end)
    |> Map.update!(:entries, &Enum.map(&1, fn e -> serialize_entry(e) end))
  end

  defp serialize_entry(entry) do
    entry
    |> Map.update!(:gate_category, &Atom.to_string/1)
    |> Map.update!(:outcome, &Atom.to_string/1)
  end

  defp maybe_write_file(path, content), do: if(present?(path), do: File.write!(path, content))
  defp present?(v), do: is_binary(v) and v != ""
end
