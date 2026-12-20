defmodule Quicksilver.Tools.Registry do
  @moduledoc """
  GenServer that maintains a registry of available tools and handles tool execution.

  The registry allows dynamic registration of tools and provides a centralized
  point for tool discovery and execution.
  """

  use GenServer
  require Logger

  @type tool_info :: %{
          name: String.t(),
          description: String.t(),
          parameters_schema: map()
        }

  ## Client API

  def start_link(opts \\ []) do
    GenServer.start_link(__MODULE__, :ok, opts ++ [name: __MODULE__])
  end

  @doc """
  Register a tool module that implements the Tools.Behaviour.

  Returns {:ok, tool_name} on success or {:error, reason} if the module
  doesn't implement the required behaviour.
  """
  @spec register(module()) :: {:ok, String.t()} | {:error, String.t()}
  def register(tool_module) do
    GenServer.call(__MODULE__, {:register, tool_module})
  end

  @doc """
  Register an external tool (e.g. from MCP) with a function-based executor.

  Accepts a map with :name, :description, :parameters_schema, and :executor (fn/2).
  """
  @spec register_external(map()) :: {:ok, String.t()} | {:error, String.t()}
  def register_external(%{name: _, description: _, parameters_schema: _, executor: _} = tool) do
    GenServer.call(__MODULE__, {:register_external, tool})
  end

  @doc """
  Remove a tool by name.
  """
  @spec deregister(String.t()) :: :ok
  def deregister(tool_name) do
    GenServer.call(__MODULE__, {:deregister, tool_name})
  end

  @doc """
  List all registered tools with their metadata.

  Returns a list of maps containing name, description, and parameters_schema.
  """
  @spec list_tools() :: [tool_info()]
  def list_tools do
    GenServer.call(__MODULE__, :list_tools)
  end

  @doc """
  Execute a tool by name with the given arguments and context.

  The tool runs in the caller's process, not the registry's: tools can block
  for a long time (approval prompts wait on the user, `run_tests` runs the
  whole suite), which must neither hit a GenServer.call timeout nor stall the
  registry for other agents.

  Returns {:ok, result} on success or {:error, reason} on failure.
  """
  @spec execute_tool(String.t(), map(), map()) :: {:ok, String.t()} | {:error, String.t()}
  def execute_tool(tool_name, args, context \\ %{}) do
    case get_tool(tool_name) do
      {:ok, tool_info} -> run_tool(tool_info, args, context)
      {:error, :not_found} -> {:error, "Tool '#{tool_name}' not found"}
    end
  end

  @doc """
  Get a specific tool's information by name.
  """
  @spec get_tool(String.t()) :: {:ok, tool_info()} | {:error, :not_found}
  def get_tool(tool_name) do
    GenServer.call(__MODULE__, {:get_tool, tool_name})
  end

  ## Server Callbacks

  @impl true
  def init(:ok) do
    {:ok, %{tools: %{}}}
  end

  @impl true
  def handle_call({:register, tool_module}, _from, state) do
    if implements_behaviour?(tool_module) do
      tool_name = tool_module.name()

      tool_info = %{
        module: tool_module,
        name: tool_name,
        description: tool_module.description(),
        parameters_schema: tool_module.parameters_schema()
      }

      new_state = put_in(state, [:tools, tool_name], tool_info)
      Logger.debug("Registered tool: #{tool_name}")
      {:reply, {:ok, tool_name}, new_state}
    else
      {:reply, {:error, "Module does not implement Quicksilver.Tools.Behaviour"}, state}
    end
  end

  @impl true
  def handle_call({:register_external, tool}, _from, state) do
    tool_info = %{
      name: tool.name,
      description: tool.description,
      parameters_schema: tool.parameters_schema,
      executor: tool.executor
    }

    new_state = put_in(state, [:tools, tool.name], tool_info)
    Logger.debug("Registered external tool: #{tool.name}")
    {:reply, {:ok, tool.name}, new_state}
  end

  @impl true
  def handle_call({:deregister, tool_name}, _from, state) do
    new_state = update_in(state, [:tools], &Map.delete(&1, tool_name))
    Logger.debug("Deregistered tool: #{tool_name}")
    {:reply, :ok, new_state}
  end

  @impl true
  def handle_call(:list_tools, _from, state) do
    tools =
      state.tools
      |> Enum.map(fn {_name, info} ->
        %{
          name: info.name,
          description: info.description,
          parameters_schema: info.parameters_schema
        }
      end)

    {:reply, tools, state}
  end

  @impl true
  def handle_call({:get_tool, tool_name}, _from, state) do
    case Map.get(state.tools, tool_name) do
      nil ->
        {:reply, {:error, :not_found}, state}

      tool_info ->
        {:reply, {:ok, tool_info}, state}
    end
  end

  @impl true
  def handle_info(_msg, state), do: {:noreply, state}

  ## Private Functions

  defp run_tool(tool_info, args, context) do
    Logger.debug("Executing tool: #{tool_info.name} with args: #{inspect(args)}")

    result =
      try do
        execute_tool_info(tool_info, args, context)
      rescue
        e ->
          Logger.error("Tool execution error: #{inspect(e)}")
          {:error, "Tool execution failed: #{Exception.message(e)}"}
      end

    Logger.debug("Tool result: #{inspect(result)}")
    result
  end

  # Module tools implement Quicksilver.Tools.Behaviour; external tools
  # (e.g. from MCP via register_external/1) carry an executor fn.
  defp execute_tool_info(%{module: mod}, args, context), do: mod.execute(args, context)
  defp execute_tool_info(%{executor: fun}, args, context), do: fun.(args, context)

  defp implements_behaviour?(module) do
    behaviours = module.module_info(:attributes)[:behaviour] || []
    Quicksilver.Tools.Behaviour in behaviours
  rescue
    _e -> false
  end
end
