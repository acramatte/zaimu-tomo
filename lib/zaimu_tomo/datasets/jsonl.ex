defmodule ZaimuTomo.Datasets.JSONL do
  @moduledoc """
  Pure JSON Lines decoder shared across dataset exporters, publishers, and
  offline evaluation runners.
  """

  @doc """
  Decodes newline-delimited JSON objects, ignoring blank lines.

  Returns `{:error, {error_tag, line_number}}` on the first invalid or non-map
  line.
  """
  @spec decode(String.t(), atom()) :: {:ok, [map()]} | {:error, {atom(), pos_integer()}}
  def decode(content, error_tag \\ :invalid_jsonl)
      when is_binary(content) and is_atom(error_tag) do
    content
    |> String.split("\n")
    |> Enum.with_index(1)
    |> Enum.reduce_while({:ok, []}, &decode_line(&1, &2, error_tag))
    |> case do
      {:ok, rev_rows} -> {:ok, Enum.reverse(rev_rows)}
      {:error, _reason} = error -> error
    end
  end

  defp decode_line({line, line_no}, {:ok, acc}, error_tag) do
    case String.trim(line) do
      "" -> {:cont, {:ok, acc}}
      trimmed -> decode_object(trimmed, line_no, acc, error_tag)
    end
  end

  defp decode_object(line, line_no, acc, error_tag) do
    case Jason.decode(line) do
      {:ok, %{} = row} -> {:cont, {:ok, [row | acc]}}
      _other -> {:halt, {:error, {error_tag, line_no}}}
    end
  end
end
