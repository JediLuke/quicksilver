defmodule Quicksilver.LlmEngine.Backends.Mistral do
  @moduledoc """
  Mistral API backend.

  Stateless module — no GenServer needed. Each call is an independent HTTP request.

  Mistral's chat-completions API is OpenAI-compatible: same endpoint shape,
  same `Authorization: Bearer` header, same OpenAI-format tool definitions and
  `tool_calls` response payload.

  ## Native tool calling

  Implements `supports_native_tools?/0 -> true`. When `Quicksilver.Conversation`
  invokes `complete/2` with a `:tools` option (OpenAI-format tool definitions),
  this backend forwards them to Mistral. Returns:

  - `{:ok, text}` for plain text responses
  - `{:ok, {:tool_calls, [%{id, name, arguments}]}}` for tool invocations

  Assistant messages from history that include `:tool_calls` and tool-result
  messages with `:tool_call_id` are preserved across the wire.

  ## Configuration

      config :quicksilver, Quicksilver.LlmEngine.Backends.Mistral,
        api_key: System.get_env("MISTRAL_API_KEY"),
        model: "mistral-medium-latest"
  """

  @behaviour Quicksilver.LlmEngine.Backend

  require Logger

  @default_model "mistral-medium-latest"
  @api_url "https://api.mistral.ai/v1/chat/completions"

  @impl true
  def complete(messages, options \\ []) do
    config = get_config()
    api_key = Keyword.get(options, :api_key, config[:api_key])
    model = Keyword.get(options, :model, config[:model] || @default_model)

    unless api_key do
      {:error, :missing_api_key}
    else
      payload =
        %{
          "model" => model,
          "messages" => Enum.map(messages, &encode_message/1),
          "temperature" => Keyword.get(options, :temperature, 0.7),
          "max_tokens" => Keyword.get(options, :max_tokens, 4096)
        }
        |> maybe_put("tools", Keyword.get(options, :tools))
        |> maybe_put("tool_choice", Keyword.get(options, :tool_choice))
        |> maybe_put("response_format", Keyword.get(options, :response_format))

      headers = [
        {"authorization", "Bearer #{api_key}"},
        {"content-type", "application/json"}
      ]

      start_time = System.monotonic_time(:millisecond)

      case Req.post(@api_url, json: payload, headers: headers, receive_timeout: 120_000) do
        {:ok, %{status: 200, body: body}} ->
          duration_ms = System.monotonic_time(:millisecond) - start_time
          emit_telemetry(body, duration_ms, options)
          extract_response(body)

        {:ok, %{status: status, body: body}} ->
          error_msg = extract_error(body)
          Logger.error("Mistral API error (#{status}): #{error_msg}")
          {:error, "Mistral API error (#{status}): #{error_msg}"}

        {:error, reason} ->
          Logger.error("Mistral request failed: #{inspect(reason)}")
          {:error, "Request failed: #{inspect(reason)}"}
      end
    end
  end

  # Per-million-token rates in USD. Update as Mistral changes pricing.
  # Source: console.mistral.ai/pricing.
  @pricing %{
    "mistral-tiny" =>          %{in: 0.14,  out: 0.42},
    "mistral-small-latest" =>  %{in: 0.20,  out: 0.60},
    "mistral-medium-latest" => %{in: 0.40,  out: 2.00},
    "mistral-large-latest" =>  %{in: 2.00,  out: 6.00}
  }

  # Emit a telemetry event with token usage + computed cost so subscribers
  # (e.g. Quicksilver.Cost ledger) can track spend without coupling to the backend.
  defp emit_telemetry(body, duration_ms, options) do
    usage = body["usage"] || %{}
    model = body["model"] || ""
    rates = Map.get(@pricing, model, %{in: 0.0, out: 0.0})

    prompt_tokens = usage["prompt_tokens"] || 0
    completion_tokens = usage["completion_tokens"] || 0
    in_cost = prompt_tokens * rates.in / 1_000_000
    out_cost = completion_tokens * rates.out / 1_000_000
    cost_usd = Float.round(in_cost + out_cost, 7)

    measurements = %{
      duration_ms: duration_ms,
      prompt_tokens: prompt_tokens,
      completion_tokens: completion_tokens,
      total_tokens: usage["total_tokens"] || prompt_tokens + completion_tokens,
      cost_usd: cost_usd
    }

    metadata = %{
      backend: :mistral,
      model: model,
      caller_tag: Keyword.get(options, :caller_tag)
    }

    :telemetry.execute([:quicksilver, :llm, :complete], measurements, metadata)
  end

  @impl true
  def health_check(_options \\ []) do
    config = get_config()

    if config[:api_key] do
      :ok
    else
      {:error, :missing_api_key}
    end
  end

  @impl true
  def supports_native_tools?, do: true

  ## ── Message encoding ──────────────────────────────────────────────

  # Pre-encoded message (string keys) — pass through.
  defp encode_message(%{"role" => _} = msg), do: msg

  # Assistant messages with only tool_calls (no text content) carry nil content.
  defp encode_message(%{role: role, content: nil} = msg) do
    %{"role" => role, "content" => nil}
    |> add_tool_fields(msg)
  end

  defp encode_message(%{role: role, content: content} = msg) when is_binary(content) do
    %{"role" => role, "content" => content}
    |> add_tool_fields(msg)
  end

  defp encode_message(%{role: role, content: content} = msg) when is_list(content) do
    %{"role" => role, "content" => Enum.map(content, &encode_content_block/1)}
    |> add_tool_fields(msg)
  end

  # Preserve tool-call shape across the wire: assistant messages may carry
  # tool_calls; tool-role messages carry tool_call_id (and optionally name).
  defp add_tool_fields(base, msg) do
    base
    |> maybe_put("tool_calls", Map.get(msg, :tool_calls))
    |> maybe_put("tool_call_id", Map.get(msg, :tool_call_id))
    |> maybe_put("name", Map.get(msg, :name))
  end

  defp encode_content_block(%{type: "text", text: text}),
    do: %{"type" => "text", "text" => text}

  defp encode_content_block(%{type: "image_url", image_url: %{url: url}}),
    do: %{"type" => "image_url", "image_url" => %{"url" => url}}

  defp maybe_put(map, _key, nil), do: map
  defp maybe_put(map, _key, []), do: map
  defp maybe_put(map, key, value), do: Map.put(map, key, value)

  ## ── Response decoding ─────────────────────────────────────────────

  defp extract_response(%{"choices" => [%{"message" => message} | _]}) do
    case message do
      %{"tool_calls" => tool_calls} when is_list(tool_calls) and tool_calls != [] ->
        decoded = Enum.map(tool_calls, &decode_tool_call/1)
        {:ok, {:tool_calls, decoded}}

      %{"content" => content} when is_binary(content) ->
        {:ok, content}

      %{"content" => content} when is_list(content) ->
        # Magistral reasoning models return content as a list of typed blocks:
        #   %{"type" => "thinking", "thinking" => "...", "closed" => true}
        #   %{"type" => "text", "text" => "..."}
        # Extract text from non-thinking blocks; skip the reasoning chain
        # (it's still in the raw response if telemetry wants it later).
        text =
          content
          |> Enum.map(&extract_text_from_block/1)
          |> Enum.reject(&is_nil/1)
          |> Enum.join("\n")

        if text == "" do
          {:error,
           "No text content in response (got only thinking blocks?): #{inspect(content) |> String.slice(0, 300)}"}
        else
          {:ok, text}
        end

      _ ->
        {:error, "Unexpected message shape: #{inspect(message)}"}
    end
  end

  # Magistral content-block extractors. Skip thinking; pull text where present.
  # Defensive across both `"type"`-tagged and bare-shape variants.
  defp extract_text_from_block(%{"type" => "thinking"}), do: nil
  defp extract_text_from_block(%{"thinking" => _}), do: nil
  defp extract_text_from_block(%{"type" => "text", "text" => text}) when is_binary(text), do: text
  defp extract_text_from_block(%{"text" => text}) when is_binary(text), do: text
  defp extract_text_from_block(_), do: nil

  defp extract_response(body) do
    {:error, "Unexpected response format: #{inspect(body)}"}
  end

  defp decode_tool_call(%{"id" => id, "function" => %{"name" => name, "arguments" => args_json}}) do
    arguments =
      case Jason.decode(args_json) do
        {:ok, decoded} when is_map(decoded) -> decoded
        _ -> %{}
      end

    %{id: id, name: name, arguments: arguments}
  end

  defp decode_tool_call(other) do
    Logger.warning("Mistral returned unrecognized tool_call shape: #{inspect(other)}")
    %{id: "unknown", name: "unknown", arguments: %{}}
  end

  defp extract_error(%{"error" => %{"message" => msg}}), do: msg
  defp extract_error(%{"message" => msg}) when is_binary(msg), do: msg
  defp extract_error(body), do: inspect(body)

  defp get_config do
    Application.get_env(:quicksilver, __MODULE__) || []
  end
end
