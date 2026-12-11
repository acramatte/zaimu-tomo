defmodule ZaimuTomo.Credo.Check.NoSensitiveLogData do
  @moduledoc """
  Flags `Logger` calls in `lib/` whose message interpolation or metadata
  references sensitive fields or secrets (`content_sha256`, `ocr_markdown`,
  `raw_body`, `api_key`, `secret_access_key`, `secret_key_base`,
  `source_document_sha256`).

  ZaimuTomo keeps private financial text, document digests, and credentials out
  of application logs and error summaries.
  """

  use Credo.Check,
    id: "ZT007",
    base_priority: :high,
    category: :warning,
    explanations: [
      check: """
      Do not interpolate or attach sensitive financial text, document digests,
      or secrets in `Logger` calls.
      """
    ]

  @logger_levels [
    :debug,
    :info,
    :notice,
    :warning,
    :warn,
    :error,
    :critical,
    :alert,
    :emergency
  ]

  @sensitive_keys MapSet.new([
                    :content_sha256,
                    :source_document_sha256,
                    :ocr_markdown,
                    :raw_body,
                    :api_key,
                    :secret_access_key,
                    :secret_key_base
                  ])

  @sensitive_names MapSet.new(@sensitive_keys, &Atom.to_string/1)

  @impl true
  def run(%SourceFile{filename: filename} = source_file, params) do
    if String.starts_with?(filename, "lib/") do
      issue_meta = IssueMeta.for(source_file, params)
      Credo.Code.prewalk(source_file, &traverse(&1, &2, issue_meta))
    else
      []
    end
  end

  defp traverse(
         {{:., meta, [{:__aliases__, _, [:Logger]}, level]}, _, args} = ast,
         issues,
         ctx
       )
       when level in @logger_levels and is_list(args) do
    case Enum.find_value(args, &sensitive_reference/1) do
      nil ->
        {ast, issues}

      field ->
        issue =
          format_issue(
            ctx,
            message: "Avoid logging sensitive field or secret `#{field}` in `Logger.#{level}/2`.",
            trigger: "Logger.#{level}",
            line_no: meta[:line]
          )

        {ast, [issue | issues]}
    end
  end

  defp traverse(ast, issues, _ctx), do: {ast, issues}

  # String interpolation: only inspect dynamic interpolation expressions, not literal prose.
  defp sensitive_reference({:<<>>, _, parts}) when is_list(parts) do
    Enum.find_value(parts, fn
      {:"::", _, [expr, _type]} -> sensitive_reference(expr)
      _literal -> nil
    end)
  end

  # Kernel.to_string wrapper emitted inside #{...}
  defp sensitive_reference({{:., _, [Kernel, :to_string]}, _, [inner]}),
    do: sensitive_reference(inner)

  # Keyword metadata list or literal key-value pair
  defp sensitive_reference({key, _val}) when is_atom(key) do
    if MapSet.member?(@sensitive_keys, key), do: Atom.to_string(key), else: nil
  end

  # Struct/map dot access: doc.content_sha256
  defp sensitive_reference({{:., _, [_target, field]}, _, []}) when is_atom(field) do
    if MapSet.member?(@sensitive_keys, field), do: Atom.to_string(field), else: nil
  end

  # Variable identifier: ocr_markdown, content_sha256, api_key
  defp sensitive_reference({name, _, ctx}) when is_atom(name) and is_atom(ctx) do
    str = Atom.to_string(name)
    if MapSet.member?(@sensitive_names, str), do: str, else: nil
  end

  # Map/Access lookup: map["content_sha256"] or Map.get(map, :ocr_markdown)
  defp sensitive_reference({{:., _, [{:__aliases__, _, [:Access]}, :get]}, _, [_map, key]}) do
    sensitive_key_literal(key)
  end

  defp sensitive_reference({{:., _, [{:__aliases__, _, [:Map]}, fun]}, _, [_map, key | _]})
       when fun in [:get, :fetch, :fetch!] do
    sensitive_key_literal(key)
  end

  defp sensitive_reference({_node, _meta, args}) when is_list(args) do
    Enum.find_value(args, &sensitive_reference/1)
  end

  defp sensitive_reference(list) when is_list(list) do
    Enum.find_value(list, &sensitive_reference/1)
  end

  defp sensitive_reference(_other), do: nil

  defp sensitive_key_literal(key) when is_atom(key) do
    if MapSet.member?(@sensitive_keys, key), do: Atom.to_string(key), else: nil
  end

  defp sensitive_key_literal(key) when is_binary(key) do
    if MapSet.member?(@sensitive_names, key), do: key, else: nil
  end

  defp sensitive_key_literal(_other), do: nil
end
