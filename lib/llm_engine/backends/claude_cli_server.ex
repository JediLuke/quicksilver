defmodule Quicksilver.LlmEngine.Backends.ClaudeCliServer do
  @moduledoc """
  Claude CLI backend using a pool of persistent processes.

  Instead of spawning a new `claude -p` process per request (like `ClaudeCli`),
  this backend maintains a pool of pre-warmed processes using bidirectional
  stream-json communication. Eliminates cold start cost (~3-5s per request).

  ## Usage

      # Single-shot (auto-returns worker to pool)
      ctx = Conversation.new(
        backend: :claude_cli_server,
        backend_state: %{clear_session: true}
      )
      {:ok, resp, _} = Conversation.send(ctx, "Hello")

      # Continued session (keeps the same worker across sends)
      ctx = Conversation.new(backend: :claude_cli_server)
      {:ok, r1, ctx} = Conversation.send(ctx, "Remember: my name is Luke")
      {:ok, r2, ctx} = Conversation.send(ctx, "What's my name?")

      # Release when done
      ctx = %{ctx | backend_state: Map.put(ctx.backend_state, :clear_session, true)}
      {:ok, r3, _ctx} = Conversation.send(ctx, "final question")

  ## Configuration

      config :quicksilver, Quicksilver.LlmEngine.Backends.ClaudeCliServer,
        pool_size: 3,
        model: nil,
        permission_mode: nil,
        cwd: nil,
        request_timeout: 600_000
  """

  @behaviour Quicksilver.LlmEngine.Backend

  require Logger

  alias Quicksilver.LlmEngine.Backends.ClaudeCliServer.Pool

  @impl true
  def complete(messages, options \\ []) do
    prompt = messages_to_prompt(messages)

    case Pool.checkout() do
      {:ok, ref, pid} ->
        result = Pool.send_message(pid, prompt, options)
        Pool.checkin(ref, clear_session: true)

        case result do
          {:ok, response, _session_id} -> {:ok, response}
          {:error, reason} -> {:error, reason}
        end

      {:error, reason} ->
        {:error, reason}
    end
  end

  @impl true
  def complete_with_state(messages, state, options \\ []) do
    clear_session = Map.get(state, :clear_session, false)

    case ensure_checked_out(state) do
      {:ok, pid, ref, state} ->
        # If session is active, only send the latest message (worker has context)
        prompt =
          if Map.get(state, :session_active) do
            extract_latest_message(messages)
          else
            messages_to_prompt(messages)
          end

        case Pool.send_message(pid, prompt, options) do
          {:ok, response, session_id} ->
            if clear_session do
              Pool.checkin(ref, clear_session: true)
              {:ok, response, %{}}
            else
              new_state = state
                |> Map.put(:session_active, true)
                |> Map.put(:session_id, session_id)
              {:ok, response, new_state}
            end

          {:error, reason} ->
            Logger.error("ClaudeCliServer: request failed: #{inspect(reason)}")
            Pool.checkin(ref, clear_session: true)
            {:error, reason}
        end

      {:error, reason} ->
        {:error, reason}
    end
  end

  @impl true
  def health_check(_options \\ []) do
    Pool.health_check()
  end

  ## Internal

  # Reuse existing checkout from backend_state, or get a new one from the pool
  defp ensure_checked_out(%{worker_pid: pid, checkout_ref: ref} = state) do
    # Verify the worker is still alive
    if Process.alive?(pid) do
      {:ok, pid, ref, state}
    else
      Logger.warning("ClaudeCliServer: checked-out worker died, getting a new one")
      get_fresh_checkout(%{})
    end
  end

  defp ensure_checked_out(state) do
    get_fresh_checkout(state)
  end

  defp get_fresh_checkout(state) do
    case Pool.checkout() do
      {:ok, ref, pid} ->
        new_state = state
          |> Map.put(:worker_pid, pid)
          |> Map.put(:checkout_ref, ref)
        {:ok, pid, ref, new_state}

      {:error, reason} ->
        {:error, reason}
    end
  end

  # Prompt formatting — duplicated from ClaudeCli since both modules are small
  # and sharing via extraction is premature for an experiment.

  defp messages_to_prompt(messages) do
    messages
    |> Enum.map(fn msg ->
      content = msg[:content] || msg["content"]
      strip_prompt_formatting(content)
    end)
    |> Enum.join("\n\n")
    |> String.trim()
  end

  defp extract_latest_message(messages) do
    messages
    |> Enum.reverse()
    |> Enum.find_value(fn msg ->
      role = msg[:role] || msg["role"]
      content = msg[:content] || msg["content"]
      if role == "user", do: strip_prompt_formatting(content)
    end)
    |> Kernel.||("hello")
  end

  defp strip_prompt_formatting(text) do
    text
    |> String.replace(~r/^User:\s*/m, "")
    |> String.replace(~r/^Assistant:\s*/m, "")
    |> String.replace(~r/^System:\s*/m, "")
    |> String.trim()
  end
end
