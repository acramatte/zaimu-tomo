defmodule ZaimuTomo.DecisionEvaluation do
  @moduledoc false
  # ReqLLM normalizes each provider's response to named boolean answers.
  alias ReqLLM.Error.API
  alias ReqLLM.Response
  alias ZaimuTomo.DecisionSpec

  def run(model, payload, threshold, options) do
    with {:ok, response} <- request(model, payload.state, payload.questions, options),
         {:ok, probs} <- parse_probabilities(response, payload.questions) do
      {:ok,
       DecisionSpec.compose_shadow_result(response.model, probs, threshold, response.usage,
         prompt_version: payload.prompt_version
       )}
    end
  end

  def request(model, state, questions, options) do
    {evaluate, opts} = Keyword.pop(options, :evaluator, &ReqLLM.evaluate/4)

    case evaluate.(model, state, questions, opts) do
      {:ok, %Response{error: nil} = response} -> {:ok, response}
      {:ok, %Response{error: error}} -> {:error, classify(error)}
      {:error, error} -> {:error, classify(error)}
      _ -> {:error, :invalid_response}
    end
  end

  defp parse_probabilities(%Response{object: answers}, questions) when is_map(answers) do
    field_by_question = DecisionSpec.field_by_question()

    questions
    |> Map.keys()
    |> Enum.reduce_while({:ok, %{}}, fn id, {:ok, probabilities} ->
      case answers[id] do
        %{"type" => "boolean", "probability" => probability}
        when is_number(probability) and probability >= 0 and probability <= 1 ->
          field = Map.fetch!(field_by_question, id)

          {:cont,
           {:ok, Map.put(probabilities, field, DecisionSpec.error_probability(probability))}}

        _other ->
          {:halt, {:error, :invalid_response}}
      end
    end)
  end

  defp parse_probabilities(_response, _questions), do: {:error, :invalid_response}

  defp classify(%API.Timeout{}), do: :timeout
  defp classify(%API.JSONDecode{}), do: :invalid_response

  defp classify(%API.Request{status: status}) when is_integer(status) and status not in 200..299,
    do: {:http, status}

  defp classify(%API.Response{status: status}) when is_integer(status) and status not in 200..299,
    do: {:http, status}

  defp classify(%API.Response{}), do: :invalid_response
  defp classify(%API.Request{kind: :timeout}), do: :timeout

  defp classify(%API.Request{reason: reason}) when reason in [:timeout, :connect_timeout],
    do: :timeout

  defp classify(%API.Request{cause: cause}), do: classify(cause)
  defp classify(%ReqLLM.Error.Validation.Error{tag: :invalid_response}), do: :invalid_response

  defp classify(%kind{})
       when kind in [
              ReqLLM.Error.Invalid.Capability,
              ReqLLM.Error.Invalid.Parameter,
              ReqLLM.Error.Invalid.Provider,
              ReqLLM.Error.Validation.Error
            ],
       do: :invalid_parameter

  defp classify(%{reason: :timeout}), do: :timeout

  defp classify(%transport{})
       when transport in [Req.TransportError, Finch.TransportError, Mint.TransportError],
       do: :transport

  defp classify(:timeout), do: :timeout
  defp classify(_), do: :request_failed
end
