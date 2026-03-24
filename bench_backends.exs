#!/usr/bin/env elixir

# Benchmark: claude_cli (one-shot) vs claude_cli_server (pooled)
#
# Run with: mix run bench_backends.exs
#
# Sends the same queries to both backends and prints timing for each call,
# so you can see where the time goes (cold start vs actual inference).

defmodule Bench do
  def run do
    queries = [
      "Reply with just: hello",
      "Reply with just: world",
      "Reply with just: done",
    ]

    IO.puts("\n=== Claude CLI Backend Benchmark ===\n")

    # Check pool status before we start
    status = Quicksilver.LlmEngine.Backends.ClaudeCliServer.Pool.pool_status()
    IO.puts("Pool status: #{inspect(status)}")

    # Give pool workers a moment to warm up if they haven't yet
    if status.idle == 0 and status.total_workers > 0 do
      IO.puts("Waiting for pool workers to warm up...")
      Process.sleep(3_000)
      status = Quicksilver.LlmEngine.Backends.ClaudeCliServer.Pool.pool_status()
      IO.puts("Pool status after warm-up: #{inspect(status)}")
    end

    IO.puts("")

    # --- One-shot mode ---
    IO.puts("--- :claude_cli (one-shot -p per call) ---\n")
    cli_times = run_queries(:claude_cli, queries)

    IO.puts("")

    # --- Pooled mode (single-shot, clear_session each time) ---
    IO.puts("--- :claude_cli_server (pooled, clear_session: true) ---\n")
    server_ephemeral_times = run_queries_ephemeral(:claude_cli_server, queries)

    IO.puts("")

    # --- Pooled mode (continued session, same worker) ---
    IO.puts("--- :claude_cli_server (pooled, continued session) ---\n")
    server_session_times = run_queries_session(:claude_cli_server, queries)

    IO.puts("")

    # --- Summary ---
    IO.puts("=== Summary ===\n")
    print_summary(":claude_cli", cli_times)
    print_summary(":claude_cli_server (ephemeral)", server_ephemeral_times)
    print_summary(":claude_cli_server (session)", server_session_times)

    # Reaper summary
    IO.puts("\nSession reaper: #{inspect(Quicksilver.SessionReaper.summary())}")
  end

  defp run_queries(backend, queries) do
    Enum.map(queries, fn query ->
      IO.write("  #{inspect(query)} ... ")

      {us, result} = :timer.tc(fn ->
        ctx = Quicksilver.Conversation.new(backend: backend)
        Quicksilver.Conversation.send(ctx, query)
      end)

      ms = div(us, 1_000)

      case result do
        {:ok, resp, _ctx} ->
          IO.puts("#{ms}ms — #{String.slice(String.trim(resp), 0..60)}")
          {:ok, ms}

        {:error, reason} ->
          IO.puts("#{ms}ms — ERROR: #{inspect(reason, limit: 3)}")
          {:error, ms}
      end
    end)
  end

  defp run_queries_ephemeral(backend, queries) do
    Enum.map(queries, fn query ->
      IO.write("  #{inspect(query)} ... ")

      {us, result} = :timer.tc(fn ->
        ctx = Quicksilver.Conversation.new(
          backend: backend,
          backend_state: %{clear_session: true}
        )
        Quicksilver.Conversation.send(ctx, query)
      end)

      ms = div(us, 1_000)

      case result do
        {:ok, resp, _ctx} ->
          IO.puts("#{ms}ms — #{String.slice(String.trim(resp), 0..60)}")
          {:ok, ms}

        {:error, reason} ->
          IO.puts("#{ms}ms — ERROR: #{inspect(reason, limit: 3)}")
          {:error, ms}
      end
    end)
  end

  defp run_queries_session(backend, queries) do
    ctx = Quicksilver.Conversation.new(backend: backend)

    {times, _ctx} = Enum.map_reduce(queries, ctx, fn query, ctx ->
      IO.write("  #{inspect(query)} ... ")

      {us, result} = :timer.tc(fn ->
        Quicksilver.Conversation.send(ctx, query)
      end)

      ms = div(us, 1_000)

      case result do
        {:ok, resp, ctx} ->
          IO.puts("#{ms}ms — #{String.slice(String.trim(resp), 0..60)}")
          {{:ok, ms}, ctx}

        {:error, reason} ->
          IO.puts("#{ms}ms — ERROR: #{inspect(reason, limit: 3)}")
          {{:error, ms}, ctx}
      end
    end)

    times
  end

  defp print_summary(label, times) do
    ok_times = for {:ok, ms} <- times, do: ms

    if ok_times != [] do
      total = Enum.sum(ok_times)
      avg = div(total, length(ok_times))
      first = hd(ok_times)
      rest_avg = if length(ok_times) > 1,
        do: div(Enum.sum(tl(ok_times)), length(tl(ok_times))),
        else: 0

      IO.puts("  #{label}: total=#{total}ms, avg=#{avg}ms, first=#{first}ms, rest_avg=#{rest_avg}ms")
    else
      errors = length(for {:error, _} <- times, do: 1)
      IO.puts("  #{label}: all #{errors} calls failed")
    end
  end
end

Bench.run()
