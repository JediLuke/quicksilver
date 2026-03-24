defmodule Quicksilver.LlmEngine.Backends.ClaudeCliServer.Pool do
  @moduledoc """
  Pool of persistent Claude CLI worker processes.

  Manages N pre-warmed Workers with checkout/checkin semantics.
  Workers that die are automatically replaced. Workers returned
  with `clear_session: true` are killed and replaced with fresh ones.

  ## Configuration

      config :quicksilver, Quicksilver.LlmEngine.Backends.ClaudeCliServer,
        pool_size: 3,
        model: nil,
        permission_mode: nil,
        cwd: nil,
        request_timeout: 600_000
  """

  use GenServer
  require Logger

  alias Quicksilver.LlmEngine.Backends.ClaudeCliServer.Worker

  @default_pool_size 3

  defstruct [
    pool_size: @default_pool_size,
    idle: [],
    checked_out: %{},
    monitors: %{},
    config: []
  ]

  ## Client API

  def start_link(opts \\ []) do
    GenServer.start_link(__MODULE__, opts, name: __MODULE__)
  end

  def child_spec(_opts) do
    %{
      id: __MODULE__,
      start: {__MODULE__, :start_link, []},
      restart: :permanent,
      type: :worker
    }
  end

  @doc """
  Checkout an idle worker for exclusive use.

  Returns `{:ok, checkout_ref, worker_pid}` or `{:error, :pool_exhausted}`.
  """
  def checkout(opts \\ []) do
    GenServer.call(__MODULE__, {:checkout, opts})
  end

  @doc """
  Return a worker to the pool.

  Options:
  - `clear_session: true` — kill and replace with a fresh worker
  - `clear_session: false` (default) — return to idle pool with session intact
  """
  def checkin(checkout_ref, opts \\ []) do
    GenServer.cast(__MODULE__, {:checkin, checkout_ref, opts})
  end

  @doc """
  Send a message through a worker. Delegates to Worker.send_message/3.
  """
  def send_message(worker_pid, prompt, opts \\ []) do
    Worker.send_message(worker_pid, prompt, opts)
  end

  @doc """
  Health check — returns `:ok` if any workers are idle.
  """
  def health_check do
    GenServer.call(__MODULE__, :health_check)
  end

  @doc """
  Returns pool status for diagnostics.
  """
  def pool_status do
    GenServer.call(__MODULE__, :pool_status)
  end

  ## Server Callbacks

  @impl true
  def init(_opts) do
    config = Application.get_env(:quicksilver, Quicksilver.LlmEngine.Backends.ClaudeCliServer, [])
    pool_size = Keyword.get(config, :pool_size, @default_pool_size)

    state = %__MODULE__{
      pool_size: pool_size,
      config: config
    }

    Logger.info("ClaudeCliServer.Pool starting with pool_size=#{pool_size}")
    send(self(), :warm_pool)

    {:ok, state}
  end

  @impl true
  def handle_call({:checkout, _opts}, _from, %{idle: []} = state) do
    {:reply, {:error, :pool_exhausted}, state}
  end

  def handle_call({:checkout, _opts}, _from, %{idle: [pid | rest]} = state) do
    ref = make_ref()
    state = %{state |
      idle: rest,
      checked_out: Map.put(state.checked_out, ref, pid)
    }
    Logger.debug("Pool: checked out worker #{inspect(pid)}, ref=#{inspect(ref)}")
    {:reply, {:ok, ref, pid}, state}
  end

  def handle_call(:health_check, _from, state) do
    if length(state.idle) > 0 do
      {:reply, :ok, state}
    else
      total = map_size(state.monitors)
      if total > 0 do
        {:reply, {:error, :all_checked_out}, state}
      else
        {:reply, {:error, :no_workers}, state}
      end
    end
  end

  def handle_call(:pool_status, _from, state) do
    status = %{
      pool_size: state.pool_size,
      idle: length(state.idle),
      checked_out: map_size(state.checked_out),
      total_workers: map_size(state.monitors)
    }
    {:reply, status, state}
  end

  @impl true
  def handle_cast({:checkin, checkout_ref, opts}, state) do
    case Map.pop(state.checked_out, checkout_ref) do
      {nil, _} ->
        Logger.warning("Pool: checkin for unknown ref #{inspect(checkout_ref)}")
        {:noreply, state}

      {pid, checked_out} ->
        state = %{state | checked_out: checked_out}
        clear = Keyword.get(opts, :clear_session, false)

        if clear do
          Logger.debug("Pool: clearing session for worker #{inspect(pid)}")
          replace_worker(state, pid)
        else
          Logger.debug("Pool: returning worker #{inspect(pid)} to idle")
          {:noreply, %{state | idle: state.idle ++ [pid]}}
        end
    end
  end

  @impl true
  def handle_info(:warm_pool, state) do
    current = map_size(state.monitors)
    needed = state.pool_size - current

    if needed > 0 do
      Logger.info("Pool: warming #{needed} workers")
      state = Enum.reduce(1..needed, state, fn _i, acc -> spawn_worker(acc) end)
      {:noreply, state}
    else
      {:noreply, state}
    end
  end

  def handle_info({:worker_ready, pid}, state) do
    if Map.has_key?(state.monitors, pid) and not is_checked_out?(state, pid) do
      Logger.info("Pool: worker #{inspect(pid)} is ready, adding to idle pool")
      {:noreply, %{state | idle: state.idle ++ [pid]}}
    else
      {:noreply, state}
    end
  end

  def handle_info({:DOWN, _ref, :process, pid, reason}, state) do
    Logger.warning("Pool: worker #{inspect(pid)} died: #{inspect(reason)}")
    state = remove_worker(state, pid)

    # Start a replacement
    state = spawn_worker(state)
    {:noreply, state}
  end

  def handle_info(msg, state) do
    Logger.debug("Pool: unexpected message: #{inspect(msg)}")
    {:noreply, state}
  end

  ## Internal

  defp spawn_worker(state) do
    pool_self = self()

    case Worker.start(state.config) do
      {:ok, pid} ->
        mon_ref = Process.monitor(pid)
        Logger.debug("Pool: spawned worker #{inspect(pid)}")

        # Check readiness asynchronously
        spawn(fn ->
          # Give the worker a moment to start the claude process
          Process.sleep(500)

          case Worker.status(pid) do
            :ready -> send(pool_self, {:worker_ready, pid})
            _other ->
              # Wait a bit more and retry
              Process.sleep(2_000)
              try do
                case Worker.status(pid) do
                  :ready -> send(pool_self, {:worker_ready, pid})
                  _ -> Logger.warning("Pool: worker #{inspect(pid)} not ready after warm-up")
                end
              catch
                :exit, _ -> :ok
              end
          end
        end)

        %{state | monitors: Map.put(state.monitors, pid, mon_ref)}

      {:error, reason} ->
        Logger.error("Pool: failed to spawn worker: #{inspect(reason)}")
        # Schedule retry
        Process.send_after(self(), :warm_pool, 5_000)
        state
    end
  end

  defp replace_worker(state, pid) do
    # Stop the old worker
    spawn(fn -> Worker.stop(pid) end)

    # Remove and replace
    state = remove_worker(state, pid)
    state = spawn_worker(state)
    {:noreply, state}
  end

  defp remove_worker(state, pid) do
    # Remove monitor
    case Map.pop(state.monitors, pid) do
      {nil, _} -> :ok
      {mon_ref, _} -> Process.demonitor(mon_ref, [:flush])
    end

    # Remove from all tracking
    %{state |
      idle: List.delete(state.idle, pid),
      checked_out: state.checked_out
        |> Enum.reject(fn {_ref, p} -> p == pid end)
        |> Map.new(),
      monitors: Map.delete(state.monitors, pid)
    }
  end

  defp is_checked_out?(state, pid) do
    Enum.any?(state.checked_out, fn {_ref, p} -> p == pid end)
  end
end
