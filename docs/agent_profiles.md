# Agent Profiles — Architecture Proposal

**Status:** agreed, ready to implement
**Date:** 2026-04-17
**Author:** Luke + Claude (design session)
**Related:** `~/memex/Telaranrhiod/agents/WORKER_TYPES_EXPLORATION.md`

## Executive summary

Quicksilver gains a first-class **Agent Profile** concept — a struct bundling `{system_prompt, model, backend, mcp_servers, allowed_tools, skills, params}`. Profiles are passed in when an agent boots (not looked up by name from a global registry) and become the single unit of agent configuration across all backends.

The primary motivation: **run an agent's act phase on a fully local LLM** (Qwen3 via llama.cpp) with tool use, streaming, and MCP access — no Claude CLI in the hot path. The existing infrastructure (`Quicksilver.Mcp.Manager`, `Quicksilver.Conversation`, `Quicksilver.Tools.Registry`, `LlamaCpp.supports_native_tools?`) already provides the machinery. What's missing is a profile abstraction that unifies backend configuration and a lifecycle model for profile-scoped MCP servers.

The secondary motivation: **position Quicksilver as a standalone agent harness**, not a shim around Claude Code. Claude CLI `-p` mode becomes one backend among several, with a reduced capability surface (no interactive tool approval) — that's a backend limitation, not a design compromise.

## Strategic frame

- **Quicksilver is the harness.** Long term, Quicksilver handles tool use directly. Claude Code `-p` is a transitional backend.
- **Profiles are backend-agnostic.** Same `%Profile{}` works whether `backend = :llama_cpp | :claude_cli_server | :anthropic_api`. Only the capability surface differs.
- **Capability matrix is explicit.** Some backends support interactive tool approval; others don't. UIs and agents query the backend's capabilities rather than branching on backend name.
- **Memex is storage; Quicksilver is plumbing.** User-edited profiles and skill bodies live in memex (as tidbits). Quicksilver owns the data contract and the retrieval patterns.

## Current state (what's already in place)

Gathered during the design session:

- **`Quicksilver.Conversation`** — full tool-use loop: model → `tool_calls` → `Registry.execute_tool` → tool result → next turn. Already works for native-tool backends.
- **`Quicksilver.LlmEngine.Backends.LlamaCpp`** — exports `supports_native_tools?() => true`, POSTs tool definitions to llama-server's OpenAI-compatible API, parses `tool_calls`, emits `:tool_use` stream events.
- **`Quicksilver.Tools.Registry`** — supports module-based (`register/1` with behaviour) and function-based (`register_external/1` with executor lambda) tools.
- **`Quicksilver.Mcp.Manager` + `Quicksilver.Mcp.Client`** — JSON-RPC over stdio to MCP subprocesses, enumerates tools via `list_tools`, registers each in `Tools.Registry` with an executor that round-trips calls via `Client.call_tool/3`. **The "MCP adapter" does not need to be built — it exists.**
- **Agent behaviour (`memelex/lib/agents/agent_behaviour.ex`)** — `llm_complete` already branches on `backend_supports_native_tools?` and routes through `Conversation` when tools are present.

What doesn't yet exist:

- A `%Profile{}` struct unifying all the above into one caller-supplied config.
- Profile-scoped MCP lifecycle (current `Mcp.Manager` is global-singleton, started from Elixir config).
- A capability matrix on backends.
- A skills primitive.
- Canonical example profiles in Quicksilver (currently the 6 presets live as a JS constant in `merlinex/priv/static/app.js`).

## Design

### `Quicksilver.Profile` struct

```elixir
defmodule Quicksilver.Profile do
  defstruct [
    :name,                       # string, human-readable identifier
    :description,                # string, one-liner for UI
    :backend,                    # REQUIRED. :llama_cpp | :claude_cli_server | :anthropic_api
    :model,                      # string, backend-specific model identifier
    :system_prompt,              # string, full prompt text
    :mcp_servers,                # [%McpServerSpec{}], profile-scoped
    :default_tool_policy,        # :allow | :ask | :deny — baseline for tools
    :tool_permission_overrides,  # %{tool_name => :allow | :ask | :deny}
    :skills,                     # [%SkillSet{}]
    :params                      # free-form map: temperature, max_tokens, etc.
  ]
end
```

**Design notes:**
- No name-based global registry. Profile is passed as data.
- `backend` is **required**. Construction fails loudly if omitted — no silent defaults.
- `backend` and `model` are separate so a profile can target different models within the same backend family.
- **No `phase_models` or per-phase fields.** Per-agent vs per-phase profile choice is a merlinex concern — Quicksilver takes one Profile per `Conversation.new` and doesn't care whether the caller hands the same profile across all phases or swaps between calls.
- `skills` list supports composition — an agent can have multiple skill sources (e.g. librarian_skills from memex + elixir_skills from filesystem).
- `params` is a free-form map; each backend validates its own keys at `Conversation.new` time.

### Tool permissions model

Replaces the old `allowed_tools` / `disallowed_tools` pair. Each profile declares a **default policy** plus a map of **per-tool overrides**:

```elixir
%Profile{
  default_tool_policy: :allow,
  tool_permission_overrides: %{
    "Edit" => :ask,
    "Write" => :ask,
    "Bash" => :ask
  }
}
```

Policy values:
- `:allow` — tool is exposed to the model and auto-approved on call
- `:ask` — tool is exposed; each call pauses for user approval via the backend's approval mechanism
- `:deny` — tool is not exposed to the model at all (filtered out of the tool list)

**Example profiles:**
- Reviewer: `default_tool_policy: :allow`, overrides `%{"Edit" => :deny, "Write" => :deny, "Bash" => :deny}`
- Code monkey: `default_tool_policy: :allow`, no overrides
- Careful coder: `default_tool_policy: :allow`, overrides `%{"Edit" => :ask, "Write" => :ask, "Bash" => :ask}`

**Backend compatibility:** `:ask` entries require the backend to support per-tool interactive approval (`:per_tool_approval` capability). If a profile contains any `:ask` override and is handed to a backend that doesn't support it (currently claude_cli_server), construction fails at `Conversation.new` with a clear error. No silent degradation.

### `%McpServerSpec{}`

```elixir
defmodule Quicksilver.McpServerSpec do
  defstruct [
    :name,              # string, used as tool namespace prefix (e.g. "memelex")
    :transport,         # :stdio | :tcp
    :command,           # string, for :stdio
    :args,              # [string], for :stdio
    :env,               # map, for :stdio
    :host,              # string, for :tcp
    :port,              # integer, for :tcp
  ]
end
```

Current `Mcp.Client` handles stdio. A `:tcp` variant or transport-parameterized client will be needed if any profile targets a TCP MCP. For the initial local-act-phase work, all our MCPs (memelex-agent-tools-mcp, scenic-mcp, etc.) run as node stdio subprocesses — stdio is sufficient for phase 1.

### `%SkillSet{}`

```elixir
defmodule Quicksilver.SkillSet do
  defstruct [
    :source,            # :memex_tag | :filesystem | :inline
    :tag,               # string, for :memex_tag
    :path,              # string, for :filesystem
    :skills,            # [%Skill{}], for :inline
    :max_index_size     # integer, cap on index entries in prompt
  ]
end

defmodule Quicksilver.Skill do
  defstruct [:name, :description, :body]
end
```

At `Conversation.new`, Quicksilver:
1. Resolves each `SkillSet` (queries memex, reads filesystem, or uses inline).
2. Builds an index block appended to `system_prompt`: one line per skill `- {name}: {description}`.
3. Registers a `load_skill` tool in the Registry whose executor returns the full `body` for a named skill.

The model sees only names+descriptions in its context. Full bodies load on demand via the tool. This mirrors Anthropic's Skills design but with memex as the backing store.

**Distinction from memex search:** `agent_search` is for factual recall ("what did we decide about X"). Skills are procedural ("here's how to do X"). Different retrieval ergonomics, same underlying tidbit store.

### Backend capability matrix

```elixir
defmodule Quicksilver.Backend do
  @callback capabilities() :: [capability]
  @type capability ::
          :native_tools              # model emits structured tool_calls
          | :per_tool_approval       # per-tool :ask policies are honored
          | :streaming               # text streams incrementally
          | :tool_result_inspection  # tool results visible to us before next turn
          | :model_swap_mid_convo
end
```

- `LlamaCpp`: `[:native_tools, :per_tool_approval, :streaming, :tool_result_inspection, :model_swap_mid_convo]`
- `ClaudeCliServer`: `[:native_tools, :streaming]` — no per-tool approval (bypassPermissions hides tool calls), no result inspection (Claude runs autonomously).
- `AnthropicApi` (future): same as LlamaCpp.

UIs check `capabilities/0` when rendering approval panels, model-switcher widgets, etc. Profiles that contain `:ask` policies fail loudly if the configured backend lacks `:per_tool_approval`.

### Profile-scoped MCP lifecycle

Current `Mcp.Manager` is a global singleton populated from Elixir config. This doesn't fit a profile-per-agent world where different profiles need different MCP sets.

**Proposed:**
- `Mcp.Manager` becomes a per-profile supervisor (or keyed ETS registry) — `Manager.ensure_started(profile_name, mcp_specs)`.
- Reference counting: each `Conversation` that uses a profile increments; on conversation end, decrement; MCPs shut down when count hits zero + **120s idle timeout**.
- Tool namespacing: **no profile prefix on tool names**. Model sees clean names like `memelex__agent_search`. Internal routing disambiguates by profile — if two profiles need different configs for the same MCP (e.g. different ports, different env), they get distinct subprocesses keyed on `{profile_name, server_spec}`. Within any single `Conversation`, only one profile is active, so there's no in-context ambiguity.

### MCP config flow

Quicksilver has no knowledge of memex, merlinex, or any downstream application. It only sees `%McpServerSpec{}`s inside a `%Profile{}`.

The assembly flow:

```
merlinex Elixir config           (holds command/args/env/port for each MCP — effectively the current .mcp.json data, but in config form)
    ↓
merlinex profile assembler       (reads MCP config + example profiles + user overrides from memex tidbit; produces a %Profile{})
    ↓
Memelex.Agents.Supervisor.start_agent(module, profile: %Profile{...})
    ↓
Agent hands Profile to Conversation.new                     ← Quicksilver's world starts here
    ↓
Quicksilver.Mcp.Manager.ensure_started(profile.name, profile.mcp_servers)
```

This keeps the layer boundary clean: Quicksilver is reusable by any Elixir application that wants an agent harness; merlinex is the one that knows about memex, project structure, and user settings.

### Agent boot flow

```
merlinex UI: user starts agent "hypatia"
  ↓
merlinex: assembles profile
  - loads "researcher" example from Quicksilver.Profiles.examples/0
  - overlays user customisations from memex tidbit (if any)
  - injects agent-specific system_prompt
  - fills in MCP server specs from merlinex Elixir config
  ↓
Memelex.Agents.Supervisor.start_agent(Hypatia, profile: %Profile{...})
  ↓
Agent GenServer stores profile in state
  ↓
At phase execution:
  Conversation.new(profile: state.profile, messages: ..., stream_callback: ...)
    ↓
    Quicksilver.Mcp.Manager.ensure_started(profile.name, profile.mcp_servers)
    Quicksilver.Skills.resolve(profile.skills) → build index, register load_skill tool
    → Conversation runs the tool loop using profile.backend
```

Agent modules lose `worker_profile_for_phase/1`. If an agent wants different profiles per phase, merlinex supplies a map (e.g. `%{perceive: profile_a, act: profile_b}`) at boot, and the agent selects by phase at call time. Per-phase variation is a merlinex-side policy, not a Quicksilver concept.

### Example profiles in Quicksilver

Port the 6 presets from `merlinex/priv/static/app.js` plus a new `researcher`:

```elixir
defmodule Quicksilver.Profiles do
  def examples do
    %{
      "reviewer" => %Profile{...},
      "planner" => %Profile{...},
      "code_monkey" => %Profile{...},
      "knowledge_worker" => %Profile{...},
      "analyst" => %Profile{...},
      "moneypenny" => %Profile{...},
      "researcher" => %Profile{...}   # new — for Hypatia / librarian agents
    }
  end
end
```

The web frontend and Scenic editor both fetch these via a single accessor (on the merlinex side — quicksilver just exposes the map). User-edited profiles stored in the memex `worker_profiles` tidbit **fully override** the matching example (not field-merge). Examples are the seed; memex is the authoritative user customization.

### Default local model

Initial default for `:llama_cpp` profiles: **`Qwen3.5-27B-Q4_K_M.gguf`** — already wired in `merlinex/config/dev.exs`, fast enough for iteration, strong tool calling.

Upgrade target for quality-bound workloads: **Qwen3-Coder 480B** (MoE, ~35B active params) — available locally at `~/workbench/models/Qwen3-Coder-GGUF/UD-Q2_K_XL/`. Swap in once the 27B baseline validates the architecture.

## Migration

Claude CLI backend stays indefinitely — no deprecation plan. It becomes one backend among several, not the privileged default.

1. **Add `Profile` + `McpServerSpec` + `SkillSet` + `Skill` structs in Quicksilver** (no behaviour change yet).
2. **Add `Backend.capabilities/0` callback** and implement for existing backends (`:llama_cpp`, `:claude_cli_server`).
3. **Port `PROFILE_TEMPLATES` from `merlinex/priv/static/app.js` → `Quicksilver.Profiles.examples/0`**. Add `researcher`.
4. **Add `Profile` acceptance to `Conversation.new/1`** as an alternative to today's ad-hoc opts. Both paths coexist during transition.
5. **Implement tool permission enforcement** — `default_tool_policy` + `tool_permission_overrides` drive Registry filtering and per-call approval routing.
6. **Refactor `Mcp.Manager` for profile-scoped lifecycle** — `ensure_started/2`, reference counting, 120s idle timeout.
7. **Add `Skills` module** — index builder + `load_skill` tool registration.
8. **Update `Memelex.Agents.Supervisor.start_agent/2`** to accept a profile (in merlinex/memelex).
9. **Migrate agents one at a time** — no shim for `worker_profile_for_phase/1`. Each migrated agent is rewritten to receive a profile at boot. The old callback stays supported on un-migrated agents until they're all done, then removed.

## Phased delivery

**Phase 0 — verification (hours):**
- Confirm `Quicksilver.Mcp.Manager` is started in merlinex's supervision tree. If not, wire it up.
- Configure `memelex-agent-tools-mcp` via existing stdio config, verify its tools land in `Tools.Registry` at boot.
- Run a one-shot `Conversation.send/2` against `LlamaCpp` with a single MCP tool allowed — confirm the round trip works end-to-end.

**Phase 1 — Profile struct, minimum viable (days):**
- Ship items 1–4 from Migration.
- Create one test agent (throwaway) that boots with a handcrafted `%Profile{backend: :llama_cpp, mcp_servers: [memelex], allowed_tools: ["memelex__agent_list_tasks"]}`. Confirm cycle completes.

**Phase 2 — MCP lifecycle + Skills (days):**
- Ship items 5–6. Validate with two agents running concurrently against different profiles, confirm MCP isolation.
- Port one Hypatia skill to a memex tidbit, add `researcher` example profile, confirm skill index appears in prompt and `load_skill` tool works.

**Phase 3 — Real agents + deprecation (week+):**
- Ship items 7–8. Migrate Hypatia first (lightest agent), then Ephemelex, then Moneypenny.
- Run Qwen3 on Hypatia's act phase for a full cycle. Measure latency, cost, quality.
- Only after real-agent validation: remove the old pool/tidbit fallback path (item 9).

**Phase 4 — UI surface (open-ended):**
- Scenic + web profile editors consume `Quicksilver.Profiles.examples/0` via a common WS endpoint.
- UI surfaces backend capabilities (approval panel visible only when backend supports it).
- Skills editor (later) — add/remove tidbits in a skill tag, see them appear in agent prompts.

## Decisions locked in (was "open questions")

1. **Per-agent vs per-phase profile:** not a Quicksilver concern. Merlinex supplies a single Profile or a per-phase map at boot; Quicksilver takes one Profile per `Conversation.new`.
2. **Profile precedence (example vs memex override):** full struct override. No field-merge.
3. **MCP shutdown idle timeout:** 120 seconds.
4. **Skill index size cap:** 50 entries per SkillSet, no filter/search. Revisit when a real skill library exists.
5. **Param passthrough:** free-form `params` map; each backend validates its own keys.
6. **Backend required:** `Profile.backend` must be set. Construction raises on missing backend — no silent defaults.
7. **Tool approval default:** `default_tool_policy: :allow`, per-tool `:ask` overrides for destructive tools. Matches current "assume tool usage is always allowed" behaviour while opening the door to selective approval.
8. **Claude CLI lifetime:** stays indefinitely. No deprecation plan.
9. **MCP namespacing:** no profile prefix on tool names. Per-profile subprocess isolation keyed on `{profile_name, server_spec}`.
10. **User-edited profile storage:** memex tidbit (merlinex's concern — Quicksilver is agnostic).
11. **Skill body size:** no hard cap. Log a warning past ~10K tokens. No chunking.
12. **Approval UI:** reuse the existing orange approval panel from Moneypenny.
13. **Testing strategy:** ExUnit for Profile/SkillSet/capability structs; manual cycle verification for end-to-end; no live-LLM tests in CI.
14. **Hypatia's `researcher` profile contents:** determined experimentally during Phase 3, not specified here.
15. **Default local model:** Qwen3.5-27B (Phase 1). Qwen3-Coder 480B as the quality upgrade path once the architecture is proven.

## References

- Worker types exploration: `~/memex/Telaranrhiod/agents/WORKER_TYPES_EXPLORATION.md`
- Current worker profiles: memex tidbit tagged `worker_profiles`, schema in `memelex/lib/api/my_settings.ex:42-62`
- Current profile templates (to be ported): `merlinex/priv/static/app.js:967+` (`PROFILE_TEMPLATES` constant)
- MCP Manager: `quicksilver/lib/quicksilver/mcp/{client,manager}.ex`
- Conversation: `quicksilver/lib/quicksilver/conversation.ex`
- LlamaCpp backend: `quicksilver/lib/llm_engine/backends/llama_cpp.ex`
- Agent behaviour LLM routing: `memelex/lib/agents/agent_behaviour.ex` (around `llm_complete`, `backend_supports_native_tools?`)
