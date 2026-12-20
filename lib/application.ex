defmodule Quicksilver.Application do
  use Application

  @impl true
  def start(_type, _args) do
    require Logger

    :erlang.process_flag(:trap_exit, true)

    cli_server_config = Application.get_env(:quicksilver, Quicksilver.LlmEngine.Backends.ClaudeCliServer, [])
    auto_start_pool = Keyword.get(cli_server_config, :auto_start, true)

    children = [
      # Session reaper — tracks and cleans up headless claude processes
      Quicksilver.SessionReaper,

      # LLM Engine — always starts, zero agentic dependencies
      Quicksilver.LlmEngine.Backends.LlamaCpp,

      # Agentic — tools registry and cache (agents are stateless, no process needed)
      Quicksilver.Tools.Registry,
      Quicksilver.Tools.RepositoryMap.Cache.Server,

      # MCP — external tool servers (reads config, starts nothing if unconfigured)
      Quicksilver.Mcp.Manager
    ]

    # Claude CLI Server Pool — only start at boot if auto_start is true.
    # When auto_start: false, the pool is started dynamically when a memex loads
    # (so it can be configured with the right add_dirs for the memex directory).
    children = if auto_start_pool do
      children ++ [Quicksilver.LlmEngine.Backends.ClaudeCliServer.Pool]
    else
      Logger.info("ClaudeCliServer.Pool: auto_start=false, will start on memex load")
      children
    end

    opts = [strategy: :one_for_one, name: Quicksilver.Supervisor]

    result = Supervisor.start_link(children, opts)

    # Always register tools on startup — they're backend-independent
    if match?({:ok, _}, result) do
      Quicksilver.Tools.register_default_tools()
      Logger.info("#{length(Quicksilver.Tools.list_tools())} tools registered")
    end

    result
  end

  @impl true
  def stop(_state) do
    :ok
  end
end
