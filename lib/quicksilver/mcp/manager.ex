defmodule Quicksilver.Mcp.Manager do
  @moduledoc """
  Reads MCP server configuration, starts Client processes, and bridges
  discovered tools into the Registry.

  When no MCP config exists, starts but does nothing — zero overhead.
  """

  use GenServer
  require Logger

  @ready_timeout 15_000

  defstruct servers: %{}

  ## Client API

  def start_link(opts \\ []) do
    GenServer.start_link(__MODULE__, :ok, opts ++ [name: __MODULE__])
  end

  ## Server Callbacks

  @impl true
  def init(:ok) do
    send(self(), :start_servers)
    {:ok, %__MODULE__{}}
  end

  @impl true
  def handle_info(:start_servers, state) do
    config = Application.get_env(:quicksilver, Quicksilver.Mcp, [])
    servers_config = Keyword.get(config, :servers, %{})

    state =
      Enum.reduce(servers_config, state, fn {server_name, server_config}, acc ->
        try do
          case start_server(server_name, server_config) do
            {:ok, tools, pid} ->
              ref = Process.monitor(pid)
              registered = register_tools(server_name, tools)

              Logger.info(
                "MCP #{server_name}: registered #{length(registered)} tools"
              )

              put_in(acc.servers[server_name], %{
                pid: pid,
                ref: ref,
                tool_names: registered
              })

            {:error, reason} ->
              Logger.error("MCP #{server_name}: failed to start — #{inspect(reason)}")
              acc
          end
        rescue
          e ->
            Logger.error("MCP #{server_name}: crashed during startup — #{Exception.message(e)}")
            acc
        end
      end)

    {:noreply, state}
  end

  def handle_info({:DOWN, ref, :process, _pid, reason}, state) do
    case find_server_by_ref(state, ref) do
      {server_name, info} ->
        Logger.warning("MCP #{server_name} went down: #{inspect(reason)}")
        deregister_tools(info.tool_names)
        state = update_in(state.servers, &Map.delete(&1, server_name))
        {:noreply, state}

      nil ->
        {:noreply, state}
    end
  end

  def handle_info(_msg, state), do: {:noreply, state}

  @impl true
  def terminate(_reason, state) do
    for {_name, info} <- state.servers do
      deregister_tools(info.tool_names)

      # Clients are not linked, so we must stop them explicitly
      try do
        GenServer.stop(info.pid, :shutdown, 5_000)
      catch
        :exit, _ -> :ok
      end
    end

    :ok
  end

  ## Internal

  defp start_server(server_name, config) do
    opts = [
      server_name: server_name,
      command: Map.fetch!(config, :command),
      args: Map.get(config, :args, []),
      env: Map.get(config, :env, %{})
    ]

    # Use start (not start_link) — Manager relies on monitors, not links.
    # Links would propagate Client crashes to the Manager, potentially
    # taking down the entire supervision tree.
    case Quicksilver.Mcp.Client.start(opts) do
      {:ok, pid} ->
        try do
          case Quicksilver.Mcp.Client.await_ready(server_name, @ready_timeout) do
            :ok ->
              tools = Quicksilver.Mcp.Client.list_tools(server_name)
              {:ok, tools, pid}

            {:error, reason} ->
              GenServer.stop(pid, :shutdown)
              {:error, reason}
          end
        catch
          :exit, reason ->
            # Client died during await_ready (e.g. MCP server exited immediately)
            {:error, {:client_exit, reason}}
        end

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp register_tools(server_name, mcp_tools) do
    Enum.map(mcp_tools, fn tool ->
      namespaced = "#{server_name}__#{tool["name"]}"

      Quicksilver.Tools.Registry.register_external(%{
        name: namespaced,
        description: "[MCP:#{server_name}] #{tool["description"] || ""}",
        parameters_schema: tool["inputSchema"] || %{},
        executor: fn args, _context ->
          case Quicksilver.Mcp.Client.call_tool(server_name, tool["name"], args) do
            {:ok, result} -> {:ok, format_mcp_result(result)}
            {:error, error} -> {:error, inspect(error)}
          end
        end
      })

      namespaced
    end)
  end

  defp deregister_tools(tool_names) do
    Enum.each(tool_names, &Quicksilver.Tools.Registry.deregister/1)
  end

  defp find_server_by_ref(state, ref) do
    Enum.find_value(state.servers, fn {name, info} ->
      if info.ref == ref, do: {name, info}
    end)
  end

  defp format_mcp_result(%{"content" => content}) when is_list(content) do
    content
    |> Enum.map(fn
      %{"type" => "text", "text" => text} -> text
      other -> inspect(other)
    end)
    |> Enum.join("\n")
  end

  defp format_mcp_result(result), do: inspect(result)
end
