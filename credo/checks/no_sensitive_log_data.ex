defmodule ZaimuTomo.Credo.Check.NoSensitiveLogData do
  @moduledoc """
  Flags `Logger` calls in `lib/` interpolating or attaching sensitive financial
  fields, digests, or credentials (`ZT007`).
  """

  use Credo.Check,
    id: "ZT007",
    base_priority: :high,
    category: :warning,
    explanations: [
      check:
        "Do not interpolate or attach sensitive financial text, document digests, or secrets in `Logger` calls."
    ]

  @logger_levels ~w(debug info notice warning warn error critical alert emergency)a
  @sensitive_keys MapSet.new(
                    ~w(content_sha256 source_document_sha256 ocr_markdown raw_body api_key secret_access_key secret_key_base)a
                  )
  @sensitive_names MapSet.new(@sensitive_keys, &Atom.to_string/1)

  @impl true
  def run(%SourceFile{filename: filename} = source_file, params) do
    if String.starts_with?(filename, "lib/") do
      ctx = IssueMeta.for(source_file, params)
      Credo.Code.prewalk(source_file, &traverse(&1, &2, ctx))
    else
      []
    end
  end

  defp traverse({{:., meta, [{:__aliases__, _, [:Logger]}, level]}, _, args} = ast, issues, ctx)
       when level in @logger_levels and is_list(args) do
    case Enum.find_value(args, &sensitive_reference/1) do
      nil ->
        {ast, issues}

      field ->
        issue =
          format_issue(ctx,
            message: "Avoid logging sensitive field or secret `#{field}` in `Logger.#{level}/2`.",
            trigger: "Logger.#{level}",
            line_no: meta[:line]
          )

        {ast, [issue | issues]}
    end
  end

  defp traverse(ast, issues, _ctx), do: {ast, issues}

  defp sensitive_reference({:<<>>, _, parts}) when is_list(parts) do
    Enum.find_value(parts, fn
      {:"::", _, [expr, _]} -> sensitive_reference(expr)
      _ -> nil
    end)
  end

  defp sensitive_reference({{:., _, [Kernel, :to_string]}, _, [inner]}),
    do: sensitive_reference(inner)

  defp sensitive_reference({key, value}), do: key_if_sensitive(key) || sensitive_reference(value)

  defp sensitive_reference({{:., _, [_, field]}, _, []}) when is_atom(field),
    do: key_if_sensitive(field)

  defp sensitive_reference({name, _, ctx}) when is_atom(name) and is_atom(ctx),
    do: key_if_sensitive(Atom.to_string(name))

  defp sensitive_reference({{:., _, [{:__aliases__, _, [:Access]}, :get]}, _, [_, k]}),
    do: key_if_sensitive(k)

  defp sensitive_reference({{:., _, [{:__aliases__, _, [:Map]}, fun]}, _, [_, k | _]})
       when fun in [:get, :fetch, :fetch!], do: key_if_sensitive(k)

  defp sensitive_reference({_node, _meta, args}) when is_list(args),
    do: Enum.find_value(args, &sensitive_reference/1)

  defp sensitive_reference(list) when is_list(list),
    do: Enum.find_value(list, &sensitive_reference/1)

  defp sensitive_reference(_), do: nil

  defp key_if_sensitive(k) when is_atom(k),
    do: if(MapSet.member?(@sensitive_keys, k), do: Atom.to_string(k))

  defp key_if_sensitive(k) when is_binary(k), do: if(MapSet.member?(@sensitive_names, k), do: k)
  defp key_if_sensitive(_), do: nil
end
