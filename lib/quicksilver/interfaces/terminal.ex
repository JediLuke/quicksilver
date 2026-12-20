defmodule Quicksilver.Interfaces.Terminal do
  @moduledoc """
  Simple terminal chat interface for Quicksilver.

  Uses a `Quicksilver.Conversation` struct to manage the conversation thread.
  """

  alias Quicksilver.{Conversation, LlmEngine, Models}

  defmodule State do
    defstruct [:context]
  end

  def start(opts \\ []) do
    backend = Keyword.get_lazy(opts, :backend, &Quicksilver.LlmEngine.default_backend/0)

    case Quicksilver.LlmEngine.health_check(backend: backend) do
      :ok ->
        ctx = Conversation.new(
          tools: Keyword.get(opts, :tools, :none),
          backend: backend,
          model: Keyword.get(opts, :model),
          backend_state: Keyword.get(opts, :backend_state, %{}),
          workspace_root: Keyword.get(opts, :workspace_root, File.cwd!()),
          system_prompt: Keyword.get(opts, :system_prompt),
          history: Keyword.get(opts, :history, []),
          max_iterations: Keyword.get(opts, :max_iterations, 50),
          per_iteration_timeout: Keyword.get(opts, :per_iteration_timeout, 300_000),
          approve: Keyword.get(opts, :approve, &Quicksilver.Interfaces.Interactive.request_approval/2)
        )

        state = %State{context: ctx}
        print_welcome(ctx)
        loop(state)

      {:error, :not_ready} ->
        IO.puts("""
        Backend not ready.

        The LLM backend hasn't finished loading yet. This usually means:
        1. The model is still loading (large models take 30-60 seconds)
        2. The server failed to start

        Start your llama.cpp server (see RUNNING_LOCALLY.md) and run this again,
        or start it from IEx:
          Quicksilver.LlmEngine.Backends.LlamaCpp.start_standalone()

        Or set auto_start: true in config/dev.secret.exs for automatic startup.
        """)
        :error

      {:error, reason} ->
        IO.puts("Backend error: #{inspect(reason)}")
        :error
    end
  end

  defp print_welcome(ctx) do
    tools_info = case ctx.tools do
      nil -> "none"
      :none -> "none"
      :all -> "#{length(Quicksilver.Tools.list_tools())} (all)"
      list when is_list(list) -> "#{length(list)} (#{Enum.join(list, ", ")})"
    end

    IO.puts("""

    Quicksilver - Terminal Chat
    ===========================

    Model: #{Models.label(ctx.backend, ctx.model)}   (switch with: model <name>)
    Tools: #{tools_info}

    Type 'help' for commands, 'exit' to quit, or just chat!

    """)
  end

  defp loop(state) do
    prompt = read_multi_line_input()

    case parse_command(prompt) do
      {:command, :help} ->
        show_help()
        loop(state)

      {:command, :exit} ->
        IO.puts("Goodbye! Shutting down gracefully...")
        Task.start(fn ->
          :timer.sleep(500)
          System.stop(0)
        end)
        :timer.sleep(1000)
        :ok

      {:command, :clear} ->
        IO.puts("\n--- History cleared ---\n")
        loop(%{state | context: Conversation.clear(state.context)})

      {:command, :history} ->
        show_history(Conversation.history(state.context))
        loop(state)

      {:command, :tools} ->
        show_tools()
        loop(state)

      {:command, :compact} ->
        IO.puts("\nCompacting conversation history...")
        case Conversation.compact(state.context) do
          {:ok, compacted_ctx} ->
            old_count = length(Conversation.history(state.context))
            new_count = length(Conversation.history(compacted_ctx))
            IO.puts("Compacted: #{old_count} messages → #{new_count} (summary)\n")
            loop(%{state | context: compacted_ctx})

          {:error, reason} ->
            IO.puts("Compaction failed: #{reason}\n")
            loop(state)
        end

      {:command, {:model, nil}} ->
        show_models(state.context)
        loop(state)

      {:command, {:model, spec}} ->
        loop(%{state | context: switch_model(state.context, spec)})

      {:command, {:models, backend}} ->
        show_available_models(backend || state.context.backend)
        loop(state)

      {:message, ""} ->
        loop(state)

      {:message, text} ->
        new_state = handle_message(text, state)
        loop(new_state)
    end
  end

  defp parse_command("help"), do: {:command, :help}
  defp parse_command("exit"), do: {:command, :exit}
  defp parse_command("quit"), do: {:command, :exit}
  defp parse_command("clear"), do: {:command, :clear}
  defp parse_command("history"), do: {:command, :history}
  defp parse_command("tools"), do: {:command, :tools}
  defp parse_command("compact"), do: {:command, :compact}
  defp parse_command("/" <> command) when command != "", do: parse_command(command)

  defp parse_command("model" <> rest) when rest == "" or binary_part(rest, 0, 1) == " ",
    do: {:command, {:model, non_empty(String.trim(rest))}}

  defp parse_command("models" <> rest) when rest == "" or binary_part(rest, 0, 1) == " ",
    do: {:command, {:models, rest |> String.trim() |> non_empty() |> to_backend()}}

  defp parse_command(text), do: {:message, text}

  defp non_empty(""), do: nil
  defp non_empty(text), do: text

  defp to_backend(nil), do: nil
  defp to_backend(name), do: Enum.find(LlmEngine.available_backends(), &(Atom.to_string(&1) == name)) || name

  defp show_models(ctx) do
    current = {ctx.backend, ctx.model || Models.default_model(ctx.backend)}
    IO.puts("\nCurrent model: #{Models.label(ctx.backend, ctx.model)}\n")

    Enum.each(Models.catalog(), fn entry ->
      marker = if {entry.backend, entry.model || Models.default_model(entry.backend)} == current, do: "*", else: " "
      IO.puts("  #{marker} #{String.pad_trailing(entry.alias, 10)} #{entry.description}")
    end)

    IO.puts("""

    model <alias>           switch, e.g. `model opus`
    model <backend:model>   any model a backend serves, e.g. `model scx:Kimi-K3`
    models [backend]        list what a backend serves
    """)
  end

  defp switch_model(ctx, spec) do
    with {:ok, {backend, model}} <- Models.resolve(spec),
         :ok <- Models.check(backend, model) do
      IO.puts("\nSwitched to #{Models.label(backend, model)}. History kept.\n")
      Conversation.set_model(ctx, backend, model)
    else
      {:error, reason} ->
        IO.puts("\n#{reason}\n")
        ctx
    end
  end

  defp show_available_models(backend) when is_atom(backend) do
    case LlmEngine.list_models(backend) do
      {:ok, ids} ->
        IO.puts("\n#{backend} serves #{length(ids)} models:")
        Enum.each(Enum.sort(ids), &IO.puts("  #{backend}:#{&1}"))
        IO.puts("")

      {:error, :not_supported} ->
        IO.puts("\n#{backend} can't list its models\n")

      {:error, reason} ->
        IO.puts("\nCouldn't list #{backend} models: #{inspect(reason)}\n")
    end
  end

  defp show_available_models(name), do: IO.puts("\nUnknown backend #{inspect(name)}\n")

  defp show_help do
    IO.puts("""

    Available commands:
    -------------------
    help                - Show this help
    exit/quit           - Exit chat
    clear               - Clear conversation history
    compact             - Summarize and compact conversation history
    history             - Show conversation history
    tools               - Show available tools
    model [name]        - Show the model catalog, or switch model (e.g. model opus)
    models [backend]    - List every model a backend serves

    Multi-line input:
    -------------------
    End a line with \\ to continue on the next line.
    Example:
      you> Please fix these warnings \\
      ...> warning: undefined function
      ...> warning: unused variable

    """)
  end

  defp show_tools do
    tools = Quicksilver.Tools.list_tools()

    IO.puts("\nAvailable Tools (#{length(tools)}):")
    IO.puts(String.duplicate("-", 60))

    Enum.each(tools, fn tool ->
      IO.puts("\n  * #{tool.name}")
      IO.puts("    #{tool.description}")
    end)

    IO.puts("")
  end

  defp show_history([]) do
    IO.puts("\n--- No history ---\n")
  end

  defp show_history(history) do
    IO.puts("\n--- History ---")
    Enum.each(history, fn
      %{role: "user", content: content} when is_binary(content) ->
        IO.puts("you> #{content}")
      %{role: "assistant", tool_calls: calls} ->
        names = Enum.map_join(calls, ", ", &get_in(&1, ["function", "name"]))
        IO.puts("assistant> [tools: #{names}]")
      %{role: "assistant", content: content} ->
        IO.puts("assistant> #{content}")
      # Tool results, system nudges, image attachments
      _ ->
        :ok
    end)
    IO.puts("--- End History ---\n")
  end

  defp handle_message(text, state) do
    IO.write("Agent> ")

    case Conversation.send(state.context, text) do
      {:ok, response, updated_ctx} ->
        response = String.trim(response)
        IO.puts(response)
        IO.puts("")
        %{state | context: updated_ctx}

      {:error, :not_ready} ->
        IO.puts("""
        Backend not ready.

        The LLM backend hasn't finished loading yet.
        Wait a moment and try again, or check:
          Quicksilver.LlmEngine.health_check()
        """)
        state

      {:error, reason} ->
        IO.puts("Error: #{inspect(reason)}\n")
        state
    end
  end

  defp read_multi_line_input() do
    first_line = IO.gets("you> ")

    if first_line == :eof do
      ""
    else
      first_line = String.trim(first_line)

      if String.ends_with?(first_line, "\\") do
        base = String.trim_trailing(first_line, "\\")
        more_lines = read_continuation_lines([])
        Enum.join([base | more_lines], "\n") |> String.trim()
      else
        first_line
      end
    end
  end

  defp read_continuation_lines(acc) do
    line = IO.gets("...> ") |> String.trim()

    if String.ends_with?(line, "\\") do
      base = String.trim_trailing(line, "\\")
      read_continuation_lines([base | acc])
    else
      Enum.reverse([line | acc])
    end
  end
end
