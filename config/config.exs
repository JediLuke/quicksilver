import Config

# Backend used by Quicksilver.ask/2, new conversations and the terminal:
# llama_cpp | openai_compatible | openai | anthropic | mistral | scx |
# claude_cli | claude_cli_server.
# Override per run: QUICKSILVER_BACKEND=claude_cli mix run start_chat.exs
config :quicksilver, backend: System.get_env("QUICKSILVER_BACKEND", "llama_cpp")

# llama.cpp server. Machine-specific settings (launch_script, server_path,
# model_path, model_file, auto_start) go in config/dev.secret.exs, which is
# gitignored - copy config/dev.secret.example.exs to get started.
config :quicksilver, Quicksilver.LlmEngine.Backends.LlamaCpp,
  # Model notes carried over from the previous machine (set model_file in
  # config/dev.secret.exs):
  #   google_gemma-4-E4B-it-Q4_K_M.gguf     5.4 GB - workhorse for sanity-check verdicts,
  #                                          cycle retros, cheap summaries; ~6-7 GB VRAM at ctx 4096
  #   google_gemma-4-26B-A4B-it-Q4_K_M.gguf 17 GB, 4B active MoE - bigger reasoning, GPU-friendly
  #   Qwen3.5-27B-Q4_K_M.gguf               16 GB - crashed under speech-to-text memory pressure
  #   Qwen2.5-Coder-7B-Instruct-Q4_K_M.gguf 4.5 GB, coding-specialized
  #   Llama-3.3-70B-Instruct-Q4_K_M.gguf    42 GB, CPU+GPU split only
  # Vision needs the matching mmproj_file (e.g. mmproj-google_gemma-4-E4B-it-f16.gguf).
  port: 8080,
  # Native tool calling via /v1/chat/completions (gpt-oss, Qwen3, ...); the
  # server must apply the model's chat template (--jinja). false = the
  # JSON-in-text tool protocol, for models without tool-calling templates.
  native_tools: true,
  # Per-response token budget (includes reasoning tokens)
  max_tokens: 4096,
  # Sampling is left to the server (e.g. --temp in a launch script) unless set:
  # temperature: 0.7,
  # top_p: 0.8,
  threads: 16,
  # ctx_size right-sized for sanity-check / summarizer prompts (≤ 1K tokens typical).
  # Bigger context eats VRAM; STT needs the headroom. Bump to 8192 or 16384 only
  # if phase-planning calls actually use larger context.
  ctx_size: 4096,
  gpu_layers: 99,
  # Throughput/memory flags for servers Quicksilver starts itself
  parallel: 1,
  flash_attn: true,
  cache_type_k: "q8_0",
  cache_type_v: "q8_0",
  # false = connect to a server you start yourself (on the first request);
  # true = start one on boot from server_path/model_path/model_file
  # (the server takes ~15-45s to load the model the first time)
  auto_start: false

# Any server speaking the OpenAI chat completions API with tool calling.
# Examples (base_url / api_key_env):
#   OpenRouter  https://openrouter.ai/api/v1   OPENROUTER_API_KEY
#   Mistral     https://api.mistral.ai/v1      MISTRAL_API_KEY
#   Ollama      http://127.0.0.1:11434/v1      nil
#   vLLM        http://127.0.0.1:8000/v1       nil
# api_key_env names the env var holding the key; or set api_key in
# config/dev.secret.exs. Never put a key in this file - the repo is public.
config :quicksilver, Quicksilver.LlmEngine.Backends.OpenAICompatible,
  base_url: "https://openrouter.ai/api/v1",
  api_key_env: "OPENROUTER_API_KEY",
  model: "openai/gpt-oss-120b",
  max_tokens: 4096

config :quicksilver, Quicksilver.LlmEngine.Backends.OpenAI,
  api_key: System.get_env("OPENAI_API_KEY"),
  model: "gpt-4o"

# Claude API (Messages API). Credentials, first match wins: api_key in
# config/dev.secret.exs, $ANTHROPIC_API_KEY, $ANTHROPIC_AUTH_TOKEN, then an
# `ant auth login` profile. Check with: mix run scripts/smoke.exs anthropic
config :quicksilver, Quicksilver.LlmEngine.Backends.Anthropic,
  # Default to Haiku 4.5 for cost safety. Callers that actually need Sonnet/Opus
  # pass `model:` explicitly. Override via ANTHROPIC_MODEL env var if needed.
  # Per MTok, input / output: Haiku 4.5 $1 / $5, Haiku 5.5 $0.10 / $0.50,
  # Sonnet 5.5 $2 / $10, Opus 5.5 $4 / $20.
  model: System.get_env("ANTHROPIC_MODEL", "claude-haiku-4-5"),
  # low | medium | high | xhigh | max - unset uses the model's default.
  # Haiku 4.5 doesn't take it; Opus 5.5 defaults to medium.
  effort: System.get_env("ANTHROPIC_EFFORT"),
  max_tokens: 16_000

config :quicksilver, Quicksilver.LlmEngine.Backends.Mistral,
  api_key: System.get_env("MISTRAL_API_KEY"),
  # Default to mistral-medium-latest — chief-of-staff sweet spot.
  # Medium: ~$0.40/MTok input, ~$2/MTok output.
  # Large: ~$2 / $6 (3-5x more, use when judgment quality matters).
  # Small: ~$0.20 / $0.60 (cheapest, fine for scans/triage).
  # Magistral-medium: reasoning model, higher cost, use for hard planning.
  # Override via MISTRAL_MODEL env var.
  model: System.get_env("MISTRAL_MODEL", "mistral-medium-latest")

# Chat transcripts, saved as Markdown while the session runs (one file per
# session). Set enabled: false to turn them off.
config :quicksilver, :transcripts,
  enabled: true,
  dir: "~/.local/share/quicksilver/transcripts"

# SCX (Southern Cross AI) - OpenAI-compatible, hosted in Australia.
# Key from platform.scx.ai: export SCX_API_KEY or set api_key in
# config/dev.secret.exs. List model IDs with: mix run scripts/smoke.exs scx
config :quicksilver, Quicksilver.LlmEngine.Backends.Scx,
  api_key_env: "SCX_API_KEY",
  model: System.get_env("SCX_MODEL", "GLM-5.3-Flash")

# Claude CLI Server Pool — persistent pre-warmed claude processes
config :quicksilver, Quicksilver.LlmEngine.Backends.ClaudeCliServer,
  pool_size: 3,
  model: nil,
  permission_mode: nil,
  cwd: nil,
  request_timeout: 600_000

# MCP Servers — external tool providers available to all backends
config :quicksilver, Quicksilver.Mcp,
  servers: %{
    "scenic-mcp" => %{
      command: "node",
      args: [Path.expand("~/workbench/flx/scenic_mcp_experimental/dist/index.js")]
    },
    "memelex-mcp" => %{
      command: "node",
      args: [Path.expand("~/workbench/flx/memelex_mcp/dist/index.js")]
    }
  }

# Import environment specific config
import_config "#{config_env()}.exs"
