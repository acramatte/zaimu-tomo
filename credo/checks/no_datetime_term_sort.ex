defmodule ZaimuTomo.Credo.Check.NoDateTimeTermSort do
  @moduledoc """
  Flags 2-arity `Enum.sort_by/2` calls in `lib/` whose mapper returns a known
  `Date`, `DateTime`, or `NaiveDateTime` struct field directly.

  Elixir's default `<=` term comparison compares struct maps by alphabetical
  field names (`:day` before `:month` before `:year`), producing silent
  non-chronological ordering bugs. Pass an explicit comparator as the 3rd
  argument (`Date`, `DateTime`, `NaiveDateTime`, or `{:desc, DateTime}`), or
  convert to an ISO-8601 string or Unix integer first.
  """

  use Credo.Check,
    id: "ZT006",
    base_priority: :high,
    category: :warning,
    explanations: [
      check: """
      Avoid 2-arity `Enum.sort_by/2` on `Date`, `DateTime`, or `NaiveDateTime`
      fields; pass a module comparator such as `DateTime` or `{:desc, Date}`.
      """
    ]

  @temporal_fields MapSet.new([
                     :inserted_at,
                     :updated_at,
                     :occurred_at,
                     :extracted_at,
                     :reviewed_at,
                     :posted_at,
                     :review_completed_at,
                     :invoice_date,
                     :statement_date,
                     :recorded_on,
                     :period_start,
                     :period_end,
                     :date,
                     :month
                   ])

  @impl true
  def run(%SourceFile{filename: filename} = source_file, params) do
    if String.starts_with?(filename, "lib/") do
      issue_meta = IssueMeta.for(source_file, params)
      source_file |> Credo.SourceFile.ast() |> walk([], issue_meta)
    else
      []
    end
  end

  # Piped Enum.sort_by(mapper) or Enum.sort_by(mapper, comparator)
  defp walk(
         {:|>, _, [left, {{:., meta, [{:__aliases__, _, [:Enum]}, :sort_by]}, _, rhs_args}]},
         issues,
         ctx
       )
       when is_list(rhs_args) do
    issues =
      case rhs_args do
        [mapper] -> maybe_add_issue(mapper, meta[:line], issues, ctx)
        _with_comparator -> issues
      end

    issues = walk(left, issues, ctx)
    Enum.reduce(rhs_args, issues, &walk(&1, &2, ctx))
  end

  # Direct Enum.sort_by(enum, mapper) or Enum.sort_by(enum, mapper, comparator)
  defp walk(
         {{:., meta, [{:__aliases__, _, [:Enum]}, :sort_by]}, _, args},
         issues,
         ctx
       )
       when is_list(args) do
    issues =
      case args do
        [_enum, mapper] -> maybe_add_issue(mapper, meta[:line], issues, ctx)
        _with_comparator -> issues
      end

    Enum.reduce(args, issues, &walk(&1, &2, ctx))
  end

  defp walk({_node, _meta, args}, issues, ctx) when is_list(args) do
    Enum.reduce(args, issues, &walk(&1, &2, ctx))
  end

  defp walk({left, right}, issues, ctx) do
    issues = walk(left, issues, ctx)
    walk(right, issues, ctx)
  end

  defp walk(list, issues, ctx) when is_list(list) do
    Enum.reduce(list, issues, &walk(&1, &2, ctx))
  end

  defp walk(_other, issues, _ctx), do: issues

  defp maybe_add_issue(mapper_ast, line_no, issues, ctx) do
    case temporal_field_in_mapper(mapper_ast) do
      nil ->
        issues

      field ->
        [
          format_issue(
            ctx,
            message:
              "2-arity `Enum.sort_by/2` on temporal field `:#{field}` uses Elixir term order; pass `Date`, `DateTime`, or `NaiveDateTime` as the 3rd comparator.",
            trigger: "Enum.sort_by",
            line_no: line_no
          )
          | issues
        ]
    end
  end

  defp temporal_field_in_mapper({:&, _, [body]}), do: temporal_field_in_expr(body)

  defp temporal_field_in_mapper({:fn, _, [{:->, _, [_args, body]}]}) do
    temporal_field_in_expr(last_expr(body))
  end

  defp temporal_field_in_mapper(_other), do: nil

  defp last_expr({:__block__, _, exprs}) when is_list(exprs) and exprs != [],
    do: List.last(exprs)

  defp last_expr(expr), do: expr

  defp temporal_field_in_expr({{:., _, [_target, field]}, _, []}) when is_atom(field) do
    if MapSet.member?(@temporal_fields, field), do: field, else: nil
  end

  defp temporal_field_in_expr(
         {{:., _, [{:__aliases__, _, [:Map]}, fun]}, _, [_target, field | _]}
       )
       when fun in [:get, :fetch, :fetch!] and is_atom(field) do
    if MapSet.member?(@temporal_fields, field), do: field, else: nil
  end

  defp temporal_field_in_expr({:{}, _, elems}) when is_list(elems) do
    Enum.find_value(elems, &temporal_field_in_expr/1)
  end

  defp temporal_field_in_expr({left, right}) do
    temporal_field_in_expr(left) || temporal_field_in_expr(right)
  end

  defp temporal_field_in_expr(_other), do: nil
end
