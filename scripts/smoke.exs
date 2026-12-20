#!/usr/bin/env elixir

# Live smoke test for an API backend. Spends a few cents at most.
#
#   mix run scripts/smoke.exs scx
#   mix run scripts/smoke.exs anthropic
#   SCX_MODEL=Kimi-K2.7-Code mix run scripts/smoke.exs scx
#   ANTHROPIC_MODEL=claude-opus-5-5 mix run scripts/smoke.exs anthropic
#
# Checks, in order:
#   1. the credentials work and the configured model is available
#   2. a plain chat completion
#   3. a native tool call round trip: the call comes back structured, and the
#      follow-up carrying the tool result (matched by id) is accepted
#   4. (scx) whether echoing `reasoning_content` back is accepted (=> send_reasoning)
#   5. a full Conversation with a real read-only tool (list_files)
#   6. a follow-up after editing that history the way Conversation's pruning
#      does (Claude rejects its replayed reasoning then; the backend recovers)

defmodule Smoke do
  alias Quicksilver.Conversation
  alias Quicksilver.LlmEngine
  alias Quicksilver.LlmEngine.Backends.OpenAICompatible

  @tool %{
    name: "add",
    description: "Add two integers and return the sum.",
    parameters_schema: %{
      type: "object",
      properties: %{a: %{type: "integer"}, b: %{type: "integer"}},
      required: ["a", "b"]
    }
  }

  def run(backend) do
    module = LlmEngine.resolve_backend(backend)
    model = module.config()[:model]
    IO.puts("\n=== Smoke test: #{backend}, model #{model} ===\n")

    if step("1. credentials and model", fn -> models(module, model) end) == :error do
      IO.puts("Stopping: fix the credentials or the model first.\n")
      System.halt(1)
    end

    step("2. plain chat", fn -> plain_chat(backend) end)

    if step("3. native tool call round trip", fn -> tool_round_trip(backend, %{}) end) == :ok and backend == :scx do
      step("4. echo reasoning_content (send_reasoning: true)", fn ->
        tool_round_trip(backend, %{send_reasoning: true})
      end)
    end

    with {:ok, ctx} <- step_value("5. Conversation with list_files", fn -> conversation(backend) end) do
      step("6. follow-up after pruning the history", fn -> edited_follow_up(ctx) end)
    end

    IO.puts("")
  end

  defp step(label, fun) do
    case step_value(label, fn -> with({:ok, _} <- wrap(fun.()), do: {:ok, nil}) end) do
      {:ok, _} -> :ok
      _ -> :error
    end
  end

  defp step_value(label, fun) do
    IO.puts("--- #{label}")
    started = System.monotonic_time(:millisecond)

    result =
      try do
        fun.()
      rescue
        e -> {:error, Exception.message(e)}
      end

    ms = System.monotonic_time(:millisecond) - started

    case result do
      {:ok, _} -> IO.puts("    PASS (#{ms}ms)\n")
      {:error, reason} -> IO.puts("    FAIL (#{ms}ms): #{inspect(reason, pretty: true, limit: 30)}\n")
    end

    result
  end

  defp wrap(:ok), do: {:ok, nil}
  defp wrap(other), do: other

  defp models(module, model) do
    case module.list_models() do
      {:ok, ids} ->
        IO.puts("    #{length(ids)} models available")

        # A short alias such as claude-haiku-4-5 stands for a dated ID in the list
        if Enum.any?(ids, &(&1 == model or String.starts_with?(&1, model <> "-"))),
          do: :ok,
          else: {:error, "#{model} is not available - pick one of: #{Enum.join(ids, ", ")}"}

      {:error, :missing_api_key} ->
        {:error, "no credentials found - see the backend's moduledoc"}

      error ->
        error
    end
  end

  defp plain_chat(backend) do
    with {:ok, text} <- LlmEngine.complete([%{role: "user", content: "Reply with just the word: pong"}], backend: backend) do
      IO.puts("    reply: #{inspect(String.slice(text, 0, 200))}")
      :ok
    end
  end

  defp tool_round_trip(backend, overrides) do
    user = %{role: "user", content: "Use the add tool to add 1234 and 4321, then tell me the result."}

    with {:ok, {:tool_calls, [call | _], assistant}} <- LlmEngine.complete([user], backend: backend, tools: [@tool]),
         IO.puts("    call: #{call.name} #{inspect(call.arguments)}"),
         IO.puts("    reasoning echoed back: #{Map.has_key?(assistant, :reasoning_content) or has_thinking?(assistant)}"),
         {:ok, %{"a" => a, "b" => b}} <- call.arguments,
         result = %{role: "tool", tool_call_id: call.id, content: Integer.to_string(a + b)},
         {:ok, text} <- follow_up(backend, overrides, [user, assistant, result]) do
      IO.puts("    final: #{inspect(String.slice(text, 0, 200))}")
      if text =~ ~r/5,?555/, do: :ok, else: {:error, "answer doesn't contain 5555"}
    else
      {:ok, text} when is_binary(text) -> {:error, "answered in text, no tool call: #{String.slice(text, 0, 200)}"}
      {:ok, other} -> {:error, {:unexpected, other}}
      error -> error
    end
  end

  defp follow_up(backend, overrides, messages) when map_size(overrides) == 0,
    do: LlmEngine.complete(messages, backend: backend, tools: [@tool])

  defp follow_up(backend, overrides, messages) do
    config = Map.merge(LlmEngine.resolve_backend(backend).config(), overrides)
    OpenAICompatible.chat(config, messages, tools: [@tool])
  end

  defp has_thinking?(%{anthropic_content: blocks}), do: Enum.any?(blocks, &(&1["type"] == "thinking"))
  defp has_thinking?(_), do: false

  defp conversation(backend) do
    ctx = Conversation.new(backend: backend, tools: ["list_files"], workspace_root: File.cwd!(), max_iterations: 5)

    case Conversation.send(ctx, "Which .ex files are in lib/llm_engine/backends? Use list_files.") do
      {:ok, text, ctx} ->
        tool_msgs = Enum.count(ctx.history, &(&1[:role] == "tool"))
        IO.puts("    #{tool_msgs} tool result(s); reply: #{inspect(String.slice(text, 0, 300))}")
        if tool_msgs > 0, do: {:ok, ctx}, else: {:error, "model answered without calling list_files"}

      error ->
        error
    end
  end

  # Same edit as Conversation.prune_tool_results/2: tool output replaced in place
  defp edited_follow_up(ctx) do
    history =
      Enum.map(ctx.history, fn
        %{role: "tool"} = msg -> %{msg | content: "[Result cleared — #{String.length(msg.content)} chars]"}
        msg -> msg
      end)

    case Conversation.send(%{ctx | history: history}, "Thanks. In one sentence: what did you just do?") do
      {:ok, text, _ctx} ->
        IO.puts("    reply: #{inspect(String.slice(text, 0, 200))}")
        :ok

      error ->
        error
    end
  end
end

backend =
  case System.argv() do
    [name | _] -> String.to_atom(name)
    [] -> Quicksilver.LlmEngine.default_backend()
  end

Smoke.run(backend)
