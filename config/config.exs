import Config

config :quicksilver, Quicksilver.LlmEngine.Backends.LlamaCpp,
  server_path: "/home/luke/workbench/tools/llama.cpp/build/bin/llama-server",
  model_path: "/home/luke/workbench/models/",
  # Gemma 4 E4B — workhorse for sanity-check verdicts + cycle retros + cheap summaries.
  # Apache 2.0, released 2026-04-02. 5.4 GB on disk, ~6-7 GB VRAM at ctx 4096.
  # Coexists comfortably with speech-to-text on a 24 GB GPU.
  model_file: "google_gemma-4-E4B-it-Q4_K_M.gguf",
  # Available alternatives on disk (switch model_file to use):
  # model_file: "google_gemma-4-26B-A4B-it-Q4_K_M.gguf",  # 17 GB, 4B active MoE — bigger reasoning, still GPU-friendly
  # model_file: "Qwen3.5-27B-Q4_K_M.gguf",                # 16 GB, previous choice — historic crashes under STT memory pressure
  # model_file: "Qwen2.5-Coder-7B-Instruct-Q4_K_M.gguf",  # 4.5 GB, coding-specialized
  # model_file: "qwen2.5-coder-32b-instruct-q4_k_m.gguf", # 19 GB, bigger coder
  # model_file: "Llama-3.3-70B-Instruct-Q4_K_M.gguf",     # 42 GB, CPU+GPU split only
  # mmproj_file removed — Gemma 4's mmproj files weren't downloaded (vision
  # not needed for current verdict / summarizer workload). To re-enable vision,
  # grab the mmproj file from the same bartowski repo + uncomment below.
  # mmproj_file: "mmproj-google_gemma-4-E4B-it-f16.gguf",
  port: 8080,
  threads: 16,
  # ctx_size right-sized for sanity-check / summarizer prompts (≤ 1K tokens typical).
  # Bigger context eats VRAM; STT needs the headroom. Bump to 8192 or 16384 only
  # if phase-planning calls actually use larger context.
  ctx_size: 4096,
  gpu_layers: 99,
  parallel: 1,
  flash_attn: true,
  cache_type_k: "q8_0",
  cache_type_v: "q8_0",
  # auto_start: true = LlamaCpp GenServer spawns llama-server subprocess at app boot.
  # The server takes ~15-45s to load the model the first time. Subsequent app
  # restarts reuse if the process is still running (GenServer detects existing
  # server on port 8080).
  auto_start: true

config :quicksilver, Quicksilver.LlmEngine.Backends.OpenAI,
  api_key: System.get_env("OPENAI_API_KEY"),
  model: "gpt-4o"

config :quicksilver, Quicksilver.LlmEngine.Backends.Anthropic,
  api_key: System.get_env("ANTHROPIC_API_KEY"),
  # Default to Haiku 4.5 for cost safety. Callers that actually need Sonnet/Opus
  # pass `model:` explicitly. Override via ANTHROPIC_MODEL env var if needed.
  # Haiku 4.5: $1/MTok input, $5/MTok output — ~$0.00014 per sanity check.
  # Sonnet 4.6: $3 / $15 — ~3x more. Opus 4.7: $15 / $75 — ~15x more.
  model: System.get_env("ANTHROPIC_MODEL", "claude-haiku-4-5-20251001")

config :quicksilver, Quicksilver.LlmEngine.Backends.Mistral,
  api_key: System.get_env("MISTRAL_API_KEY"),
  # Default to mistral-medium-latest — chief-of-staff sweet spot.
  # Medium: ~$0.40/MTok input, ~$2/MTok output.
  # Large: ~$2 / $6 (3-5x more, use when judgment quality matters).
  # Small: ~$0.20 / $0.60 (cheapest, fine for scans/triage).
  # Magistral-medium: reasoning model, higher cost, use for hard planning.
  # Override via MISTRAL_MODEL env var.
  model: System.get_env("MISTRAL_MODEL", "mistral-medium-latest")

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
      args: ["/home/luke/workbench/flx/scenic_mcp_experimental/dist/index.js"]
    },
    "memelex-mcp" => %{
      command: "node",
      args: ["/home/luke/workbench/flx/memelex_mcp/dist/index.js"]
    }
  }

# Import environment specific config
import_config "#{config_env()}.exs"
