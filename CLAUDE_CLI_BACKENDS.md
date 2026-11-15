# Claude CLI Backend Modes

Quicksilver offers two Claude CLI backends. Both use the same `claude` CLI under the hood but differ in process lifecycle.

## `:claude_cli` — One-shot mode (stable)

Spawns a fresh `claude -p` process for every LLM call. Reliable but pays cold start each time.

```elixir
ctx = Quicksilver.Conversation.new(backend: :claude_cli)
{:ok, resp, ctx} = Quicksilver.Conversation.send(ctx, "Hello")
```

Session continuity is handled via `--resume session_id` (a new process each time, but Claude remembers context server-side).

## `:claude_cli_server` — Pooled persistent mode (experimental)

Maintains a pool of pre-warmed `claude` processes using bidirectional `--input-format stream-json --output-format stream-json`. Eliminates cold start after initial warm-up.

```elixir
ctx = Quicksilver.Conversation.new(backend: :claude_cli_server)
{:ok, resp, ctx} = Quicksilver.Conversation.send(ctx, "Hello")
```

### Pool configuration (`config/config.exs`)

```elixir
config :quicksilver, Quicksilver.LlmEngine.Backends.ClaudeCliServer,
  pool_size: 3,              # number of pre-warmed persistent processes
  model: nil,                # override model (e.g. "claude-sonnet-4-6")
  permission_mode: nil,      # e.g. "acceptEdits"
  cwd: nil,                  # working directory for CLI processes
  request_timeout: 600_000   # per-request timeout in ms
```

The pool starts automatically with the application supervision tree.

### Session lifecycle

By default, a checked-out worker keeps its session across multiple `send/2` calls (the persistent process retains conversation context in-memory):

```elixir
ctx = Quicksilver.Conversation.new(backend: :claude_cli_server)
{:ok, r1, ctx} = Quicksilver.Conversation.send(ctx, "My name is Luke")
{:ok, r2, ctx} = Quicksilver.Conversation.send(ctx, "What's my name?")
# r2 knows "Luke" — same process, same context
```

To release the worker back to the pool after a call, set `clear_session: true` in `backend_state`:

```elixir
# Auto-release after every send (ephemeral usage):
ctx = Quicksilver.Conversation.new(
  backend: :claude_cli_server,
  backend_state: %{clear_session: true}
)

# Or release at the end of a multi-turn session:
ctx = %{ctx | backend_state: Map.put(ctx.backend_state, :clear_session, true)}
{:ok, final, _ctx} = Quicksilver.Conversation.send(ctx, "goodbye")
```

When `clear_session: true` fires, the worker process is killed and a fresh one is warmed in the background.

## Switching between modes

The backend is just an atom passed at conversation creation. To switch your app from one-shot to pooled:

```elixir
# Before:
Quicksilver.Conversation.new(backend: :claude_cli, ...)

# After:
Quicksilver.Conversation.new(backend: :claude_cli_server, ...)
```

All other options (`:system_prompt`, `:tools`, `:workspace_root`, `:per_iteration_timeout`, etc.) work identically with both backends. The `Conversation` struct and `send/2` API are unchanged.

`Quicksilver.chat/1` and `Quicksilver.ask/2` also accept the backend option:

```elixir
Quicksilver.ask("What is 2+2?", backend: :claude_cli_server)
Quicksilver.chat(backend: :claude_cli_server)
```

## Benchmark results

Tested with 3 trivial queries ("Reply with just: hello/world/done"):

```
:claude_cli:                    total=11577ms  avg=3859ms  first=4741ms  rest=3418ms
:claude_cli_server (ephemeral): total=6945ms   avg=2315ms  first=2398ms  rest=2273ms
:claude_cli_server (session):   total=6476ms   avg=2158ms  first=2189ms  rest=2143ms
```

Key findings:
- **~40% faster** on average with pooled mode
- **No cold start spike** — first call is the same speed as subsequent calls
- The ~2s floor is the irreducible API round-trip time
- Continued session mode is slightly faster (skips per-request init)
- Pool replacement works — killed workers are replaced with fresh ones in the background

Run `mix run bench_backends.exs` to reproduce.

## Stream-JSON protocol

The input format mirrors the output format. Messages sent to stdin:

```json
{"type":"user","message":{"role":"user","content":"your prompt here"}}
```

Output events (NDJSON on stdout): `system` (init), `assistant`, `rate_limit_event`, `result`.

This protocol is undocumented by Anthropic (GitHub issue #24594) and was discovered experimentally.

## Diagnostics

```elixir
# Pool status
Quicksilver.LlmEngine.Backends.ClaudeCliServer.Pool.pool_status()
# => %{pool_size: 3, idle: 2, checked_out: 1, total_workers: 3}

# Session reaper breakdown (now tracks kind)
Quicksilver.SessionReaper.summary()
# => %{server: 3, print: 1}
```

## When to use which

| | `:claude_cli` | `:claude_cli_server` |
|---|---|---|
| Stability | Proven, reliable | Experimental |
| Startup latency | ~3-5s per call | Near-zero (pre-warmed) |
| Memory | Low (process-per-call) | Higher (~100-200MB per pooled process) |
| Session continuity | Via `--resume` (server-side) | In-process (same stdin/stdout pipe) |
| Best for | Infrequent calls, production | Frequent calls, interactive use |
