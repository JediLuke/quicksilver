# Quicksilver

Quicksilver does two things:

1. **LLM Engine** — a backend-agnostic Elixir interface for calling LLMs
2. **Conversation** — a struct that accumulates context across chained interactions

Together they give you something like a local Claude Code / Open Code experience: multi-turn conversations where context compounds, with optional tool-calling that lets the LLM read files, search code, and edit your project.

## The Two Ideas

### Idea 1: LLM Engine — One Interface, Any Backend

`Quicksilver.LlmEngine` provides a single function signature for LLM completions regardless of provider:

```elixir
# These all return {:ok, response} — same interface, different backends
Quicksilver.LlmEngine.complete(messages, backend: :llama_cpp)
Quicksilver.LlmEngine.complete(messages, backend: :openai)
Quicksilver.LlmEngine.complete(messages, backend: :anthropic)
Quicksilver.LlmEngine.complete(messages, backend: :claude_cli)
```

Under the hood, each backend implements the `Quicksilver.LlmEngine.Backend` behaviour:

```elixir
@callback complete(messages :: [message], options) :: {:ok, String.t()} | {:error, term}
@callback health_check(options) :: :ok | {:error, term}

# Optional — for backends that track state across calls (e.g. Claude CLI sessions)
@callback complete_with_state(messages :: [message], state :: map(), options) ::
            {:ok, String.t(), map()} | {:error, term}
```

Backends that ship with Quicksilver:

| Key | Type | Notes |
|-----|------|-------|
| `:llama_cpp` | Local inference (GenServer) | Manages a local llama.cpp server process |
| `:openai_compatible` | Any `/chat/completions` API (stateless) | OpenRouter, vLLM, Ollama, ... |
| `:openai` | OpenAI API (stateless) | GPT-4o and compatible models |
| `:scx` | SCX / Southern Cross AI (stateless) | OpenAI-compatible preset for api.scx.ai (GLM, Kimi, DeepSeek, ...) |
| `:anthropic` | Claude API (stateless) | Messages API with native tool calling; key, `ANTHROPIC_AUTH_TOKEN` or `ant auth login` |
| `:claude_cli` | Claude CLI (stateful) | Wraps `claude -p` with session tracking |

Unknown atom keys are treated as module names directly — pass a mock module for testing.

### Idea 2: Conversation — Context That Compounds

A `%Quicksilver.Conversation{}` is a struct (not a process) that tracks message history and configuration. The caller owns it; Quicksilver never persists it. Each call to `send/2` returns an updated conversation with the new exchange appended:

```elixir
ctx = Quicksilver.Conversation.new(backend: :anthropic)
{:ok, response, ctx} = Quicksilver.Conversation.send(ctx, "What is GenServer?")
{:ok, response, ctx} = Quicksilver.Conversation.send(ctx, "How does handle_call work?")
# ctx now carries both exchanges — the LLM sees the full conversation
```

This is the core pattern: **a value that grows with each interaction**. The second question benefits from the context of the first. History accumulates in the struct; the LLM receives the full thread on every call.

The same struct drives two modes, distinguished only by the `tools` field:

**Bare chat** (`tools: :none`) — each `send/2` makes a single LLM call. Simple question-and-answer with accumulating context.

**Tool-calling** (`tools: :all` or a list) — each `send/2` enters an iterative loop: the LLM can call tools (read files, search code, edit files), observe results, and continue reasoning until it produces a final text response. This is the "coding assistant" mode.

```elixir
# Bare chat — single LLM call per send
ctx = Quicksilver.Conversation.new()
{:ok, response, ctx} = Quicksilver.Conversation.send(ctx, "Hello!")

# Tool-calling — iterative reasoning loop per send
ctx = Quicksilver.Conversation.new(tools: :all, workspace_root: File.cwd!())
{:ok, response, ctx} = Quicksilver.Conversation.send(ctx, "Read mix.exs and summarize the deps")
# The LLM called read_file internally, saw the contents, then answered
```

Both are the same struct, the same `send/2` function, the same return type. The difference is configuration, not architecture.

### What Quicksilver Is Not

Quicksilver provides **ephemeral conversation threads**, not agents. Real agents — things with goals, directives, persistence, long-term memory — belong in a layer above. Each such agent would own one or more Quicksilver conversations.

| Concern | Quicksilver | Layer Above |
|---------|-------------|-------------|
| LLM calls | Yes | No (uses Quicksilver) |
| Message history | In-memory, ephemeral | Persists to disk/DB |
| Tool execution | Yes | Registers custom tools |
| Conversation threads | Creates and manages | Owns one or more |
| Goals / directives | No | Yes |
| Long-term memory | No | Yes |

## Quick Start

### Programmatic Usage

```elixir
# One-shot question (no state management)
{:ok, answer} = Quicksilver.ask("What is 2 + 2?")
{:ok, answer} = Quicksilver.ask("Explain GenServer", backend: :anthropic)

# Multi-turn conversation
ctx = Quicksilver.Conversation.new(backend: :openai)
{:ok, response, ctx} = Quicksilver.Conversation.send(ctx, "What is GenServer?")
{:ok, response, ctx} = Quicksilver.Conversation.send(ctx, "Show me an example")

# With system prompt
ctx = Quicksilver.Conversation.new(
  backend: :anthropic,
  system_prompt: "You are a concise Elixir expert."
)

# Tool-calling conversation
ctx = Quicksilver.Conversation.new(
  tools: :all,
  workspace_root: File.cwd!(),
  approve: fn _action, _details -> :approved end
)
{:ok, response, ctx} = Quicksilver.Conversation.send(ctx, "Read mix.exs and list the deps")

# Selective tools
ctx = Quicksilver.Conversation.new(tools: ["read_file", "search_files"])

# History management
Quicksilver.Conversation.history(ctx)    # => [%{role: "user", ...}, ...]
ctx = Quicksilver.Conversation.clear(ctx)  # clear history, keep config
```

### Terminal Chat

```bash
mix run start_chat.exs
```

Or from IEx:

```elixir
iex -S mix
iex> Quicksilver.chat()
iex> Quicksilver.chat(backend: :openai, tools: :all)
```

Commands: `tools`, `help`, `history`, `clear`, `model`, `models`, `exit`

### Full-Screen Coding Harness

A full-screen terminal UI (built on [Breeze](https://defbreeze.com/)) with the coding tools:

```bash
mix run start_tui.exs                 # default backend
mix run start_tui.exs opus            # or any model spec: sonnet, glm, scx:Kimi-K2.7-Code, ...
```

- `/model` opens a model picker (`/model haiku` switches directly); the history carries over
- File edits and creations open an approval dialog showing the diff (`a` approve, `r` reject, `q` stop the turn)
- `Esc` cancels a running turn; `Ctrl+O` shows tool output; `PageUp` moves to the transcript for scrolling
- `/copy` puts the last reply on the clipboard (OSC 52; the terminal must allow it), `/compact`, `/clear`, `/help`, `/exit` (or `Ctrl+C`)
- Mouse capture is off, so your terminal's own text selection still works

Each session is saved as Markdown while it runs, in `~/.local/share/quicksilver/transcripts/`. To change or turn that off:

```elixir
config :quicksilver, :transcripts, enabled: true, dir: "~/.local/share/quicksilver/transcripts"
```

## Architecture

```
Layer Above (your code)
  - Goals, directives, persistence
  - Owns one or more Conversations
          |
          v
Quicksilver.Conversation (struct, not process)
  - Ephemeral message thread
  - Optional tool-calling loop
  - Approval callback for destructive ops
          |
          v
Quicksilver.LlmEngine
  - Backend-agnostic completions
  - Stateless and stateful backends
  - Health checks
```

### Supervision Tree

```elixir
Quicksilver.Application
├── Quicksilver.LlmEngine.Backends.LlamaCpp (GenServer — manages local server)
├── Quicksilver.Tools.Registry (GenServer — tool registration)
└── Quicksilver.Tools.RepositoryMap.Cache.Server (GenServer — PageRank cache)
```

Conversations are structs — no processes, no supervision needed. The caller owns the struct and its lifecycle.

### Conversation Struct

```elixir
%Quicksilver.Conversation{
  history: [],                  # accumulated message list
  system_prompt: nil,           # prepended to every LLM call
  tools: :none,                 # :none | :all | ["read_file", "search_files", ...]
  backend: :llama_cpp,          # :llama_cpp | :openai | :anthropic | :claude_cli | module
  backend_state: %{},           # for stateful backends (e.g. claude_cli session_id)
  workspace_root: nil,          # base directory for file operations
  max_iterations: 50,           # max tool-calling iterations per send
  per_iteration_timeout: 300_000,  # 5min timeout per LLM call
  approve: nil,                 # fn(action_type, details) -> :approved | :rejected | :quit_session
  stream_callback: nil,         # fn(event) -> any() for streaming
  pending_images: []            # multi-modal image accumulator
}
```

## Tools

Tools let the LLM interact with the filesystem. They're defined via `Quicksilver.Tools.Behaviour` and managed by a central Registry.

**Read-only:**
- `read_file` — Read file contents (max 100KB)
- `search_files` — Search codebase with ripgrep/grep
- `list_files` — List files with glob patterns
- `get_repository_context` — PageRank-based code analysis
- `run_tests` — Run `mix test`

**Write (require approval):**
- `create_file` — Create new files
- `edit_file` — Edit via exact string replacement (uniqueness-validated)

Write tools call `context.approve.(action_type, details)` before making changes. When `approve` is `nil`, the Terminal interface injects an IO-based approval prompt; programmatic callers provide their own callback.

### Adding a Tool

```elixir
defmodule MyTool do
  @behaviour Quicksilver.Tools.Behaviour

  def name, do: "my_tool"
  def description, do: "Does something useful"
  def parameters_schema, do: %{"type" => "object", "properties" => %{...}}
  def execute(args, context), do: {:ok, "result"}
end
```

Register in `lib/quicksilver/tools/tools.ex` `register_default_tools/0`.

## Configuration

```elixir
# config/config.exs

# Local LlamaCpp
config :quicksilver, Quicksilver.LlmEngine.Backends.LlamaCpp,
  server_path: "/path/to/llama-server",
  model_path: "/path/to/models/",
  model_file: "model.gguf",
  port: 8080,
  threads: 16,
  ctx_size: 8192,
  gpu_layers: 99,
  auto_start: true

# OpenAI
config :quicksilver, Quicksilver.LlmEngine.Backends.OpenAI,
  api_key: System.get_env("OPENAI_API_KEY"),
  model: "gpt-4o"

# Anthropic
config :quicksilver, Quicksilver.LlmEngine.Backends.Anthropic,
  api_key: System.get_env("ANTHROPIC_API_KEY"),
  model: "claude-sonnet-4-6"
```

## API Reference

```elixir
# One-shot
Quicksilver.ask(message, opts)

# Conversations
ctx = Quicksilver.Conversation.new(opts)
{:ok, response, ctx} = Quicksilver.Conversation.send(ctx, message)
Quicksilver.Conversation.history(ctx)
Quicksilver.Conversation.clear(ctx)

# LLM Engine (direct access, bypassing Conversation)
Quicksilver.LlmEngine.complete(messages, backend: :openai)
Quicksilver.LlmEngine.complete_with_state(messages, state, backend: :claude_cli)
Quicksilver.LlmEngine.health_check(backend: :llama_cpp)

# Tools
Quicksilver.list_tools()
Quicksilver.register_tool(module)
Quicksilver.execute_tool(name, args, context)
```

## Testing

```bash
mix test
```

Mock backends: pass any module as `backend:` — unknown atoms are treated as module names.

```elixir
defmodule MockBackend do
  @behaviour Quicksilver.LlmEngine.Backend
  def complete(_messages, _opts), do: {:ok, "mock response"}
  def health_check(_opts), do: :ok
end

ctx = Quicksilver.Conversation.new(backend: MockBackend)
{:ok, "mock response", _ctx} = Quicksilver.Conversation.send(ctx, "hello")
```
