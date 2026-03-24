import Config

config :quicksilver, Quicksilver.LlmEngine.Backends.LlamaCpp,
  server_path: "/home/luke/workbench/tools/llama.cpp/build/bin/llama-server",
  model_path: "/home/luke/workbench/models/",
  model_file: "Qwen3.5-27B-Q4_K_M.gguf",
  # model_file: "qwen2.5-coder-32b-instruct-q4_k_m.gguf",
  # model_file: "Qwen2.5-Coder-7B-Instruct-Q4_K_M.gguf",
  # model_file: "Llama-3.3-70B-Instruct-Q4_K_M.gguf",
  mmproj_file: "mmproj-F16.gguf",
  port: 8080,
  threads: 16,
  ctx_size: 32768,
  gpu_layers: 99,
  parallel: 1,
  flash_attn: true,
  cache_type_k: "q8_0",
  cache_type_v: "q8_0",
  # Set to false to prevent auto-starting the model on application boot
  # Useful when switching models or managing the server manually
  auto_start: true

config :quicksilver, Quicksilver.LlmEngine.Backends.OpenAI,
  api_key: System.get_env("OPENAI_API_KEY"),
  model: "gpt-4o"

config :quicksilver, Quicksilver.LlmEngine.Backends.Anthropic,
  api_key: System.get_env("ANTHROPIC_API_KEY"),
  model: "claude-sonnet-4-6"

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
