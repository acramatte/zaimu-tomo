defmodule ZaimuTomo.Credo.Check.NoDateTimeTermSort do
  @moduledoc """
  Flags 2-arity `Enum.sort_by/2` calls in `lib/` whose mapper returns a known
  `Date`, `DateTime`, or `NaiveDateTime` field (`ZT006`).
  """

  use Credo.Check,
    id: "ZT006",
    base_priority: :high,
    category: :warning,
    explanations: [
      check:
        "Avoid 2-arity `Enum.sort_by/2` on temporal fields; pass `Date`, `DateTime`, or `{:desc, Date}`."
    ]

  @temporal_fields MapSet.new(~w(
    inserted_at updated_at occurred_at extracted_at reviewed_at posted_at review_completed_at
    invoice_date statement_date recorded_on period_start period_end date month
  )a)

  @impl true
  def run(%SourceFile{filename: filename} = source_file, params) do
    if String.starts_with?(filename, "lib/") do
      ctx = IssueMeta.for(source_file, params)
      source_file |> Credo.SourceFile.ast() |> walk([], ctx)
    else
      []
    end
  end

  defp walk(
         {:|>, _, [left, {{:., meta, [{:__aliases__, _, [:Enum]}, :sort_by]}, _, rhs_args}]},
         issues,
         ctx
       )
       when is_list(rhs_args) do
    issues =
      case rhs_args do
        [mapper] -> maybe_add_issue(mapper, meta[:line], issues, ctx)
        _ -> issues
      end

    Enum.reduce([left | rhs_args], issues, &walk(&1, &2, ctx))
  end

  defp walk({{:., meta, [{:__aliases__, _, [:Enum]}, :sort_by]}, _, args}, issues, ctx)
       when is_list(args) do
    issues =
      case args do
        [_enum, mapper] -> maybe_add_issue(mapper, meta[:line], issues, ctx)
        _ -> issues
      end

    Enum.reduce(args, issues, &walk(&1, &2, ctx))
  end

  defp walk({_node, _meta, args}, issues, ctx) when is_list(args),
    do: Enum.reduce(args, issues, &walk(&1, &2, ctx))

  defp walk({l, r}, issues, ctx), do: walk(r, walk(l, issues, ctx), ctx)

  defp walk(list, issues, ctx) when is_list(list),
    do: Enum.reduce(list, issues, &walk(&1, &2, ctx))

  defp walk(_other, issues, _ctx), do: issues

  defp maybe_add_issue(mapper_ast, line_no, issues, ctx) do
    case temporal_field_in_mapper(mapper_ast) do
      nil ->
        issues

      field ->
        [
          format_issue(ctx,
            message:
              "2-arity `Enum.sort_by/2` on temporal field `:#{field}` uses term order; pass an explicit comparator.",
            trigger: "Enum.sort_by",
            line_no: line_no
          )
          | issues
        ]
    end
  end

  defp temporal_field_in_mapper({:&, _, [body]}), do: temporal_field_in_expr(body)

  defp temporal_field_in_mapper({:fn, _, [{:->, _, [_args, {:__block__, _, exprs}]}]})
       when exprs != [], do: temporal_field_in_expr(List.last(exprs))

  defp temporal_field_in_mapper({:fn, _, [{:->, _, [_args, body]}]}),
    do: temporal_field_in_expr(body)

  defp temporal_field_in_mapper(_), do: nil

  defp temporal_field_in_expr({{:., _, [_, field]}, _, []}) when is_atom(field),
    do: if(MapSet.member?(@temporal_fields, field), do: field)

  defp temporal_field_in_expr({{:., _, [{:__aliases__, _, [:Map]}, fun]}, _, [_, field | _]})
       when fun in [:get, :fetch, :fetch!] and is_atom(field),
       do: if(MapSet.member?(@temporal_fields, field), do: field)

  defp temporal_field_in_expr({:{}, _, elems}) when is_list(elems),
    do: Enum.find_value(elems, &temporal_field_in_expr/1)

  defp temporal_field_in_expr({l, r}), do: temporal_field_in_expr(l) || temporal_field_in_expr(r)
  defp temporal_field_in_expr(_), do: nil
end
