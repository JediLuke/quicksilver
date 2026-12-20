defmodule Quicksilver.Mcp.Client do
  @moduledoc """
  GenServer managing a single MCP server subprocess.

  Speaks JSON-RPC 2.0 over newline-delimited stdio to an MCP-compliant server.
  Handles initialization handshake, tool discovery, and tool invocation.
  """

  use GenServer
  require Logger

  @request_timeout 30_000
  @init_timeout 15_000

  defstruct [
    :port,
    :os_pid,
    :server_name,
    :command,
    :args,
    :env,
    request_id: 1,
    pending: %{},
    buffer: "",
    tools: [],
    status: :starting
  ]

  ## Client API

  def start_link(opts) do
    server_name = Keyword.fetch!(opts, :server_name)
    name = via(server_name)
    GenServer.start_link(__MODULE__, opts, name: name)
  end

  @doc """
  Start a Client without linking to the caller.
  Used by Manager which relies on monitors instead of links.
  """
  def start(opts) do
    server_name = Keyword.fetch!(opts, :server_name)
    name = via(server_name)
    GenServer.start(__MODULE__, opts, name: name)
  end

  def call_tool(server_name, tool_name, arguments) do
    GenServer.call(via(server_name), {:call_tool, tool_name, arguments}, @request_timeout + 5_000)
  end

  def list_tools(server_name) do
    GenServer.call(via(server_name), :list_tools)
  end

  def await_ready(server_name, timeout \\ @init_timeout) do
    deadline = System.monotonic_time(:millisecond) + timeout
    do_await_ready(server_name, deadline)
  end

  defp do_await_ready(server_name, deadline) do
    remaining = deadline - System.monotonic_time(:millisecond)

    if remaining <= 0 do
      {:error, :timeout}
    else
      case GenServer.call(via(server_name), :status, min(remaining, 5_000)) do
        :ready -> :ok
        :starting -> Process.sleep(50) && do_await_ready(server_name, deadline)
        {:error, _} = err -> err
      end
    end
  end

  defp via(server_name), do: {:global, {__MODULE__, server_name}}

  ## Server Callbacks

  @impl true
  def init(opts) do
    server_name = Keyword.fetch!(opts, :server_name)
    command = Keyword.fetch!(opts, :command)
    args = Keyword.get(opts, :args, [])
    env = Keyword.get(opts, :env, %{})

    Process.flag(:trap_exit, true)

    env_charlist = Enum.map(env, fn {k, v} -> {String.to_charlist(k), String.to_charlist(v)} end)

    # stderr joins stdout: its non-JSON lines are logged, not written over
    # the user's terminal (which would corrupt a full-screen UI)
    port_opts = [
      :binary,
      :exit_status,
      :stderr_to_stdout,
      {:line, 1_048_576},
      {:args, args},
      {:env, env_charlist}
    ]

    port = Port.open({:spawn_executable, resolve_command(command)}, port_opts)
    {:os_pid, os_pid} = Port.info(port, :os_pid)

    state = %__MODULE__{
      port: port,
      os_pid: os_pid,
      server_name: server_name,
      command: command,
      args: args,
      env: env
    }

    send(self(), :send_initialize)

    {:ok, state}
  end

  @impl true
  def handle_call(:status, _from, state) do
    {:reply, state.status, state}
  end

  def handle_call(:list_tools, _from, state) do
    {:reply, state.tools, state}
  end

  def handle_call({:call_tool, tool_name, arguments}, from, state) do
    {id, state} = next_id(state)

    request = %{
      "jsonrpc" => "2.0",
      "id" => id,
      "method" => "tools/call",
      "params" => %{
        "name" => tool_name,
        "arguments" => arguments
      }
    }

    send_json(state.port, request)
    state = register_pending(state, id, from)
    {:noreply, state}
  end

  @impl true
  def handle_info(:send_initialize, state) do
    {id, state} = next_id(state)

    request = %{
      "jsonrpc" => "2.0",
      "id" => id,
      "method" => "initialize",
      "params" => %{
        "protocolVersion" => "2024-11-05",
        "capabilities" => %{},
        "clientInfo" => %{
          "name" => "quicksilver",
          "version" => "0.1.0"
        }
      }
    }

    send_json(state.port, request)
    state = register_pending(state, id, {:internal, :initialize})
    {:noreply, state}
  end

  def handle_info({port, {:data, {:eol, line}}}, %{port: port} = state) do
    full_line = state.buffer <> line
    state = %{state | buffer: ""}
    state = handle_line(state, full_line)
    {:noreply, state}
  end

  def handle_info({port, {:data, {:noeol, partial}}}, %{port: port} = state) do
    {:noreply, %{state | buffer: state.buffer <> partial}}
  end

  def handle_info({port, {:exit_status, code}}, %{port: port} = state) do
    Logger.error("MCP server #{state.server_name} exited with status #{code}")

    # Reply to all pending requests
    for {_id, {from, timer}} <- state.pending do
      Process.cancel_timer(timer)
      reply_to(from, {:error, :server_exited})
    end

    {:stop, {:server_exited, code}, %{state | status: {:error, :server_exited}, pending: %{}}}
  end

  def handle_info({:request_timeout, id}, state) do
    case Map.pop(state.pending, id) do
      {nil, _} ->
        {:noreply, state}

      {{from, _timer}, pending} ->
        reply_to(from, {:error, :timeout})
        {:noreply, %{state | pending: pending}}
    end
  end

  def handle_info({:EXIT, port, reason}, %{port: port} = state) do
    Logger.error("MCP server #{state.server_name} port exited: #{inspect(reason)}")
    {:stop, reason, state}
  end

  def handle_info(msg, state) do
    Logger.debug("MCP Client #{state.server_name} unexpected message: #{inspect(msg)}")
    {:noreply, state}
  end

  @impl true
  def terminate(_reason, state) do
    if state.port && Port.info(state.port) != nil do
      # Try graceful shutdown
      Port.close(state.port)

      # Give it a moment, then force kill if still alive
      Process.sleep(500)

      try do
        System.cmd("kill", ["-9", to_string(state.os_pid)])
      rescue
        _ -> :ok
      end
    end

    :ok
  end

  ## Internal

  defp handle_line(state, line) do
    case Jason.decode(line) do
      {:ok, %{"id" => id} = response} ->
        handle_response(state, id, response)

      {:ok, %{"method" => _method}} ->
        # Server-initiated notification — ignore for now
        state

      {:error, _} ->
        Logger.debug("MCP #{state.server_name} non-JSON line: #{String.slice(line, 0, 200)}")
        state
    end
  end

  defp handle_response(state, id, response) do
    case Map.pop(state.pending, id) do
      {nil, _} ->
        Logger.warning("MCP #{state.server_name} response for unknown request #{id}")
        state

      {{from, timer}, pending} ->
        Process.cancel_timer(timer)
        state = %{state | pending: pending}

        result =
          case response do
            %{"result" => result} -> {:ok, result}
            %{"error" => error} -> {:error, error}
          end

        handle_internal_or_reply(state, from, result)
    end
  end

  defp handle_internal_or_reply(state, {:internal, :initialize}, result) do
    case result do
      {:ok, _} ->
        # Send initialized notification
        notification = %{
          "jsonrpc" => "2.0",
          "method" => "notifications/initialized"
        }

        send_json(state.port, notification)

        # Now request tool list
        {id, state} = next_id(state)

        request = %{
          "jsonrpc" => "2.0",
          "id" => id,
          "method" => "tools/list"
        }

        send_json(state.port, request)
        register_pending(state, id, {:internal, :tools_list})

      {:error, error} ->
        Logger.error("MCP #{state.server_name} initialize failed: #{inspect(error)}")
        %{state | status: {:error, :init_failed}}
    end
  end

  defp handle_internal_or_reply(state, {:internal, :tools_list}, result) do
    case result do
      {:ok, %{"tools" => tools}} ->
        Logger.info("MCP #{state.server_name}: discovered #{length(tools)} tools")
        %{state | tools: tools, status: :ready}

      {:error, error} ->
        Logger.error("MCP #{state.server_name} tools/list failed: #{inspect(error)}")
        %{state | status: {:error, :tools_list_failed}}
    end
  end

  defp handle_internal_or_reply(state, from, result) do
    reply_to(from, result)
    state
  end

  defp reply_to({:internal, _}, _result), do: :ok
  defp reply_to(from, result), do: GenServer.reply(from, result)

  defp send_json(port, data) do
    json = Jason.encode!(data)
    Port.command(port, [json, "\n"])
  end

  defp next_id(state) do
    {state.request_id, %{state | request_id: state.request_id + 1}}
  end

  defp register_pending(state, id, from) do
    timer = Process.send_after(self(), {:request_timeout, id}, @request_timeout)
    %{state | pending: Map.put(state.pending, id, {from, timer})}
  end

  defp resolve_command(command) do
    case System.find_executable(command) do
      nil -> raise "MCP server command not found: #{command}"
      path -> path
    end
  end
end
