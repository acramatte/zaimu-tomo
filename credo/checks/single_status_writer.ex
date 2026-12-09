defmodule ZaimuTomo.Credo.Check.SingleStatusWriter do
  @moduledoc """
  Static guardrail for guarded state-machine columns in `lib/`:

    * `:review_status` may only be written in `ZaimuTomo.Review.ReviewDecision`
    * `:verification_status` may only be written in
      `ZaimuTomo.DocumentProcessing.ExtractedContent.ExtractedContent`
    * Statement `:extracted_at` / `:failure_code` writes (in modules referencing
      `Statement` or `"statements"`) are restricted to
      `ZaimuTomo.Statements.Statement` and `ZaimuTomo.Statements.ExtractJob`
    * `:status` writes in modules referencing `JournalEntry` / `"journal_entries"`,
      `TaxDeductionClaim` / `"tax_deduction_claims"`,
      `DocumentInterpretation` / `"document_interpretations"`,
      `FinancialMatter` / `"financial_matters"`,
      `DocumentRelationship` / `"document_relationships"`, or
      `DocumentBrief` / `"document_briefs"` are restricted to their
      respective schema modules

  Complements the PostgreSQL triggers (which enforce transitions across all SQL
  writers) by catching accidental second Ecto writers during linting.
  """

  use Credo.Check,
    id: "ZT004",
    base_priority: :high,
    category: :design,
    explanations: [
      check: """
      Each guarded state-machine column has a single owning writer module.
      Extend the owning changeset/transition function instead of writing the
      column from another module.
      """
    ]

  @always_guarded %{
    review_status: ["lib/zaimu_tomo/review/review_decision.ex"],
    verification_status: [
      "lib/zaimu_tomo/document_processing/extracted_content/extracted_content.ex"
    ]
  }

  @scoped_guards [
    %{
      fields: [:extracted_at, :failure_code],
      allowed_files: [
        "lib/zaimu_tomo/statements/statement.ex",
        "lib/zaimu_tomo/statements/extract_job.ex"
      ],
      ref_pattern: ~r/\bStatement\b|"statements"/
    },
    %{
      fields: [:status],
      allowed_files: [
        "lib/zaimu_tomo/accounting/journal_entry.ex",
        "lib/zaimu_tomo/accounting/tax_deduction_claim.ex"
      ],
      ref_pattern:
        ~r/\bJournalEntry\b|\bTaxDeductionClaim\b|"journal_entries"|"tax_deduction_claims"/
    },
    %{
      fields: [:status],
      allowed_files: [
        "lib/zaimu_tomo/document_intelligence/document_interpretation.ex"
      ],
      ref_pattern: ~r/\bDocumentInterpretation\b|"document_interpretations"/
    },
    %{
      fields: [:status],
      allowed_files: [
        "lib/zaimu_tomo/matters/financial_matter.ex"
      ],
      ref_pattern: ~r/\bFinancialMatter\b|"financial_matters"/
    },
    %{
      fields: [:status],
      allowed_files: [
        "lib/zaimu_tomo/matters/document_relationship.ex"
      ],
      ref_pattern: ~r/\bDocumentRelationship\b|"document_relationships"/
    },
    %{
      fields: [:status],
      allowed_files: [
        "lib/zaimu_tomo/document_intelligence/document_brief.ex"
      ],
      ref_pattern: ~r/\bDocumentBrief\b|"document_briefs"/
    }
  ]

  @impl true
  def run(%SourceFile{filename: filename} = source_file, params) do
    if String.starts_with?(filename, "lib/") do
      issue_meta = IssueMeta.for(source_file, params)
      source = SourceFile.source(source_file)
      active_guards = active_guards_for(filename, source)
      Credo.Code.prewalk(source_file, &traverse(&1, &2, active_guards, issue_meta))
    else
      []
    end
  end

  defp active_guards_for(filename, source) do
    base =
      for {field, allowed} <- @always_guarded,
          filename not in allowed,
          into: %{},
          do: {field, allowed}

    Enum.reduce(@scoped_guards, base, &maybe_add_guard(&1, &2, filename, source))
  end

  defp maybe_add_guard(guard, acc, filename, source) do
    if filename not in guard.allowed_files and Regex.match?(guard.ref_pattern, source) do
      Enum.reduce(guard.fields, acc, fn field, inner ->
        Map.update(inner, field, guard.allowed_files, &Enum.uniq(&1 ++ guard.allowed_files))
      end)
    else
      acc
    end
  end

  # cast(cs, attrs, fields[, opts]) and piped |> cast(attrs, fields[, opts])
  defp traverse({:cast, meta, args} = ast, issues, guards, ctx) when is_list(args) do
    {ast, check_fields(extract_cast_fields(args), meta[:line], guards, ctx) ++ issues}
  end

  defp traverse({{:., meta, [_, :cast]}, _, args} = ast, issues, guards, ctx)
       when is_list(args) do
    {ast, check_fields(extract_cast_fields(args), meta[:line], guards, ctx) ++ issues}
  end

  # put_change/force_change: direct (cs, field, val) and piped (field, val)
  defp traverse({fun, meta, args} = ast, issues, guards, ctx)
       when fun in [:put_change, :force_change] and is_list(args) do
    {ast, check_fields(extract_put_change_field(args), meta[:line], guards, ctx) ++ issues}
  end

  defp traverse({{:., meta, [_, fun]}, _, args} = ast, issues, guards, ctx)
       when fun in [:put_change, :force_change] and is_list(args) do
    {ast, check_fields(extract_put_change_field(args), meta[:line], guards, ctx) ++ issues}
  end

  # change: direct (cs, changes) and piped (changes)
  defp traverse({:change, meta, args} = ast, issues, guards, ctx) when is_list(args) do
    {ast, check_fields(extract_change_fields(args), meta[:line], guards, ctx) ++ issues}
  end

  defp traverse({{:., meta, [_, :change]}, _, args} = ast, issues, guards, ctx)
       when is_list(args) do
    {ast, check_fields(extract_change_fields(args), meta[:line], guards, ctx) ++ issues}
  end

  # Repo.update_all(q, set: ...), Ecto.Query.update(q, set: ...), imported update(q, set: ...)
  defp traverse({fun, meta, args} = ast, issues, guards, ctx)
       when fun in [:update_all, :update] and is_list(args) do
    {ast, check_fields(extract_set_fields(args), meta[:line], guards, ctx) ++ issues}
  end

  defp traverse({{:., meta, [_, fun]}, _, args} = ast, issues, guards, ctx)
       when fun in [:update_all, :update] and is_list(args) do
    {ast, check_fields(extract_set_fields(args), meta[:line], guards, ctx) ++ issues}
  end

  # Ecto.Query.from(..., update: [set: [...]])
  defp traverse({:from, meta, args} = ast, issues, guards, ctx) when is_list(args) do
    fields =
      Enum.flat_map(args, fn
        kw when is_list(kw) ->
          case Keyword.get(kw, :update) do
            update_kw when is_list(update_kw) -> extract_set_fields([update_kw])
            _ -> []
          end

        _ ->
          []
      end)

    {ast, check_fields(fields, meta[:line], guards, ctx) ++ issues}
  end

  defp traverse(ast, issues, _guards, _ctx), do: {ast, issues}

  # Distinguish atom-list field lists from keyword opts (handles piped cast(attrs, fields, opts))
  defp extract_cast_fields(args) do
    args
    |> Enum.drop(1)
    |> Enum.find(&atom_list?/1)
    |> case do
      nil -> []
      fields -> fields
    end
  end

  defp atom_list?([_ | _] = list), do: Enum.all?(list, &is_atom/1)
  defp atom_list?(_), do: false

  defp extract_put_change_field([_cs, field, _val]) when is_atom(field), do: [field]
  defp extract_put_change_field([field, _val]) when is_atom(field), do: [field]
  defp extract_put_change_field(_), do: []

  defp extract_change_fields([_cs, changes]), do: extract_keys(changes)
  defp extract_change_fields([changes]), do: extract_keys(changes)
  defp extract_change_fields(_), do: []

  defp extract_set_fields(args) do
    Enum.flat_map(args, fn
      kw when is_list(kw) ->
        case Keyword.get(kw, :set) do
          set_list when is_list(set_list) -> extract_keys(set_list)
          _ -> []
        end

      _ ->
        []
    end)
  end

  defp extract_keys(list) when is_list(list) do
    Enum.flat_map(list, fn
      {key, _val} when is_atom(key) -> [key]
      _ -> []
    end)
  end

  defp extract_keys({:%{}, _, pairs}) when is_list(pairs) do
    Enum.flat_map(pairs, fn
      {key, _val} when is_atom(key) -> [key]
      _ -> []
    end)
  end

  defp extract_keys(_), do: []

  defp check_fields(fields, line_no, guards, ctx) do
    Enum.flat_map(fields, &check_field(&1, line_no, guards, ctx))
  end

  defp check_field(field, line_no, guards, ctx) do
    case Map.get(guards, field) do
      nil ->
        []

      allowed_files ->
        [
          format_issue(
            ctx,
            message:
              "Guarded state-machine field `:#{field}` may only be written in #{Enum.join(allowed_files, " or ")}.",
            trigger: ":#{field}",
            line_no: line_no
          )
        ]
    end
  end
end
