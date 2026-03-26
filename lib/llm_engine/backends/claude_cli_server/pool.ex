defmodule Quicksilver.LlmEngine.Backends.ClaudeCliServer.Pool do
  @moduledoc """
  Config-matched pool of persistent Claude CLI worker processes.

  Workers are spawned with specific configs (model, tools, dirs). On checkout,
  the pool finds an idle worker matching the requested config hash. If no match,
  it recycles the least-recently-used idle worker with the new config.

  ## Named Profiles

  Profiles are named worker configurations (e.g., "software_engineer", "reviewer").
  Each profile spawns N workers at boot. Profiles can be loaded from memex tidbits
  or defined in application config.

      config :quicksilver, Quicksilver.LlmEngine.Backends.ClaudeCliServer,
        workers_per_profile: 3,
        permission_mode: "acceptEdits",
        cwd: "/path/to/project",
        profiles: %{
          "software_engineer" => %{
            model: "claude-sonnet-4-6",
            allowed_tools: ["Read", "Write", "Edit", "Bash", "Glob", "Grep"]
          },
          "reviewer" => %{
            model: "claude-sonnet-4-6",
            allowed_tools: ["Read", "Glob", "Grep"]
          }
        }

  ## Checkout

      Pool.checkout(profile: "software_engineer")
      Pool.checkout(config: [model: "claude-opus-4-6", allowed_tools: [...]])

  Profile-based checkout is preferred (instant match). Raw config checkout
  computes a hash and matches or recycles.
  """

  use GenServer
  require Logger

  alias Quicksilver.LlmEngine.Backends.ClaudeCliServer.Worker

  @default_workers_per_profile 3

  defstruct [
    workers: %{},             # %{worker_pid => worker_info}
    idle: [],                 # [{pid, config_hash, last_used_at}] — MRU first
    checked_out: %{},         # %{ref => worker_pid}
    caller_monitors: %{},     # %{monitor_ref => checkout_ref}
    worker_monitors: %{},     # %{monitor_ref => worker_pid}
    profiles: %{},            # %{name => %{config_hash, worker_config}}
    base_config: [],          # shared base config (cwd, permission_mode, add_dirs)
    workers_per_profile: @default_workers_per_profile,
    queue: :queue.new()       # pending checkouts when no matching idle worker
  ]

  # Worker info tracked per worker
  defmodule WorkerInfo do
    defstruct [:pid, :config_hash, :profile_name, :worker_config, :spawned_at]
  end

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
  Start the pool dynamically with extra config (e.g. add_dirs for a loaded memex).
  If the pool is already running, stops it first and restarts with new config.
  """
  def start_with_config(extra_opts) do
    case GenServer.whereis(__MODULE__) do
      nil -> :ok
      _pid ->
        Logger.info("Pool: restarting with new config")
        GenServer.stop(__MODULE__, :normal, 5000)
    end

    base_config = Application.get_env(:quicksilver, Quicksilver.LlmEngine.Backends.ClaudeCliServer, [])
    merged = Keyword.merge(base_config, extra_opts)
    Application.put_env(:quicksilver, Quicksilver.LlmEngine.Backends.ClaudeCliServer, merged)
    start_link(merged)
  end

  @doc """
  Checkout an idle worker matching the requested config.

  Options:
  - `profile: "name"` — checkout by named profile (preferred, instant match)
  - `config: [model: ..., allowed_tools: [...]]` — checkout by raw config (hash match or recycle)

  Returns `{:ok, checkout_ref, worker_pid}` or `{:error, reason}`.
  """
  def checkout(opts \\ []) do
    GenServer.call(__MODULE__, {:checkout, opts}, 10_000)
  end

  @doc "Return a worker to the pool. `clear_session: true` kills and replaces it."
  def checkin(checkout_ref, opts \\ []) do
    GenServer.cast(__MODULE__, {:checkin, checkout_ref, opts})
  end

  @doc "Send a message through a worker."
  def send_message(worker_pid, prompt, opts \\ []) do
    Worker.send_message(worker_pid, prompt, opts)
  end

  def health_check, do: GenServer.call(__MODULE__, :health_check)
  def pool_status, do: GenServer.call(__MODULE__, :pool_status)

  @doc "Register a named profile at runtime (e.g., from memex tidbits)."
  def register_profile(name, config) do
    GenServer.call(__MODULE__, {:register_profile, name, config}, 30_000)
  end

  ## Server Callbacks

  @impl true
  def init(_opts) do
    config = Application.get_env(:quicksilver, Quicksilver.LlmEngine.Backends.ClaudeCliServer, [])
    wpp = Keyword.get(config, :workers_per_profile, @default_workers_per_profile)
    profiles_map = Keyword.get(config, :profiles, %{})

    # Base config shared by all workers (cwd, permission_mode, add_dirs)
    base_config = Keyword.take(config, [:cwd, :permission_mode, :add_dirs, :request_timeout])

    state = %__MODULE__{
      base_config: base_config,
      workers_per_profile: wpp
    }

    # Register profiles from config (if any provided at start time).
    # Don't eagerly spawn workers — wait for profiles to be registered
    # (typically from memex tidbits after wiki loads).
    state = Enum.reduce(profiles_map, state, fn {name, profile_config}, acc ->
      do_register_profile(acc, to_string(name), profile_config)
    end)

    if map_size(state.profiles) > 0 do
      Logger.info("Pool: starting with #{map_size(state.profiles)} profiles, #{wpp} workers each")
      send(self(), :warm_pool)
    else
      Logger.info("Pool: starting empty — waiting for profiles to be registered")
    end

    {:ok, state}
  end

  @impl true
  def handle_call({:checkout, opts}, {caller_pid, _} = _from, state) do
    target_hash = resolve_config_hash(opts, state)

    case find_idle_worker(state, target_hash) do
      {:ok, pid} ->
        # Exact match — instant checkout
        {ref, state} = do_checkout(state, pid, caller_pid)
        {:reply, {:ok, ref, pid}, state}

      :no_match ->
        # No matching idle worker — try recycling LRU idle worker
        case recycle_idle_worker(state, opts, target_hash) do
          {:recycling, state} ->
            # Worker is being recycled — queue this request
            ref = make_ref()
            caller_mon = Process.monitor(caller_pid)
            entry = {ref, caller_pid, caller_mon, target_hash, opts}
            state = %{state | queue: :queue.in(entry, state.queue)}
            {:reply, {:ok, ref, :warming}, state}

          :no_idle_workers ->
            {:reply, {:error, :pool_exhausted}, state}
        end
    end
  end

  def handle_call(:health_check, _from, state) do
    idle_count = length(state.idle)
    reply = if idle_count > 0, do: :ok, else: {:error, :all_checked_out}
    {:reply, reply, state}
  end

  def handle_call(:pool_status, _from, state) do
    status = %{
      profiles: Map.keys(state.profiles),
      idle: length(state.idle),
      checked_out: map_size(state.checked_out),
      total_workers: map_size(state.workers),
      queued: :queue.len(state.queue),
      workers_per_profile: state.workers_per_profile
    }
    {:reply, status, state}
  end

  def handle_call({:register_profile, name, config}, _from, state) do
    state = do_register_profile(state, name, config)
    # Warm workers for the new profile
    send(self(), :warm_pool)
    {:reply, :ok, state}
  end

  @impl true
  def handle_cast({:checkin, checkout_ref, opts}, state) do
    {:noreply, do_checkin(state, checkout_ref, opts)}
  end

  @impl true
  def handle_info(:warm_pool, state) do
    # Ensure each profile has enough workers
    state = Enum.reduce(state.profiles, state, fn {_name, profile}, acc ->
      current = count_workers_with_hash(acc, profile.config_hash)
      needed = state.workers_per_profile - current

      if needed > 0 do
        Logger.info("Pool: warming #{needed} workers for profile '#{profile.name}'")
        Enum.reduce(1..needed, acc, fn _i, s ->
          spawn_worker(s, profile.worker_config, profile.config_hash, profile.name)
        end)
      else
        acc
      end
    end)

    {:noreply, state}
  end

  def handle_info({:worker_ready, pid}, state) do
    if Map.has_key?(state.workers, pid) and not is_checked_out?(state, pid) do
      info = Map.get(state.workers, pid)
      Logger.info("Pool: worker #{inspect(pid)} ready (profile: #{info.profile_name})")

      now = System.monotonic_time(:millisecond)
      state = %{state | idle: [{pid, info.config_hash, now} | state.idle]}

      # Check if any queued request matches this worker's config
      state = serve_queued_request(state, pid, info.config_hash)
      {:noreply, state}
    else
      {:noreply, state}
    end
  end

  def handle_info({:DOWN, mon_ref, :process, pid, reason}, state) do
    # Check if this is a caller monitor (auto-checkin on caller death)
    case Map.pop(state.caller_monitors, mon_ref) do
      {nil, _} ->
        # Worker death — find its profile and replace
        case Map.get(state.workers, pid) do
          nil ->
            {:noreply, state}
          info ->
            Logger.warning("Pool: worker #{inspect(pid)} died (#{info.profile_name}): #{inspect(reason)}")
            state = remove_worker(state, pid)
            state = spawn_worker(state, info.worker_config, info.config_hash, info.profile_name)
            {:noreply, state}
        end

      {checkout_ref, caller_monitors} ->
        Logger.warning("Pool: caller died, auto-returning worker (ref=#{inspect(checkout_ref)})")
        state = %{state | caller_monitors: caller_monitors}
        state = do_checkin(state, checkout_ref, clear_session: true)
        {:noreply, state}
    end
  end

  def handle_info(msg, state) do
    Logger.debug("Pool: unexpected message: #{inspect(msg, limit: 3)}")
    {:noreply, state}
  end

  ## Internal — Profile Management

  defp do_register_profile(state, name, profile_config) do
    worker_config = build_worker_config(state.base_config, profile_config)
    config_hash = compute_config_hash(worker_config)

    profile = %{
      name: name,
      config_hash: config_hash,
      worker_config: worker_config
    }

    Logger.info("Pool: registered profile '#{name}' (hash: #{config_hash})")
    %{state | profiles: Map.put(state.profiles, name, profile)}
  end

  defp build_worker_config(base_config, profile_config) do
    # Profile overrides base for all fields. Base provides defaults.
    base = Enum.into(base_config, %{})

    Keyword.new()
    |> Keyword.put(:cwd, Map.get(profile_config, :cwd, base[:cwd]))
    |> Keyword.put(:permission_mode, Map.get(profile_config, :permission_mode, base[:permission_mode]))
    |> Keyword.put(:add_dirs, Map.get(profile_config, :add_dirs, base[:add_dirs]))
    |> Keyword.put(:model, Map.get(profile_config, :model))
    |> Keyword.put(:allowed_tools, Map.get(profile_config, :allowed_tools))
    |> Keyword.put(:disallowed_tools, Map.get(profile_config, :disallowed_tools))
    |> Enum.reject(fn {_k, v} -> is_nil(v) end)
  end

  defp compute_config_hash(worker_config) do
    # Hash on the fields that matter for worker identity
    key = {
      Keyword.get(worker_config, :model),
      Keyword.get(worker_config, :permission_mode),
      Keyword.get(worker_config, :allowed_tools, []) |> Enum.sort(),
      Keyword.get(worker_config, :disallowed_tools, []) |> Enum.sort(),
      Keyword.get(worker_config, :add_dirs, []) |> Enum.sort(),
      Keyword.get(worker_config, :cwd)
    }
    :erlang.phash2(key)
  end

  ## Internal — Checkout / Checkin

  defp resolve_config_hash(opts, state) do
    cond do
      # Profile-based checkout
      profile_name = Keyword.get(opts, :profile) ->
        case Map.get(state.profiles, to_string(profile_name)) do
          nil -> nil
          profile -> profile.config_hash
        end

      # Raw config checkout
      config = Keyword.get(opts, :config) ->
        worker_config = build_worker_config(state.base_config, Enum.into(config, %{}))
        compute_config_hash(worker_config)

      # Default profile
      true ->
        case Map.get(state.profiles, "default") do
          nil -> nil
          profile -> profile.config_hash
        end
    end
  end

  defp find_idle_worker(state, target_hash) do
    case Enum.find(state.idle, fn {_pid, hash, _ts} -> hash == target_hash end) do
      {pid, _hash, _ts} -> {:ok, pid}
      nil -> :no_match
    end
  end

  defp do_checkout(state, pid, caller_pid) do
    ref = make_ref()
    caller_mon = Process.monitor(caller_pid)

    state = %{state |
      idle: Enum.reject(state.idle, fn {p, _, _} -> p == pid end),
      checked_out: Map.put(state.checked_out, ref, pid),
      caller_monitors: Map.put(state.caller_monitors, caller_mon, ref)
    }

    Logger.debug("Pool: checked out #{inspect(pid)}, ref=#{inspect(ref)}")
    {ref, state}
  end

  defp do_checkin(state, checkout_ref, opts) do
    # Clean up caller monitor
    state = case Enum.find(state.caller_monitors, fn {_mon, ref} -> ref == checkout_ref end) do
      {mon_ref, _} ->
        Process.demonitor(mon_ref, [:flush])
        %{state | caller_monitors: Map.delete(state.caller_monitors, mon_ref)}
      nil -> state
    end

    case Map.pop(state.checked_out, checkout_ref) do
      {nil, _} ->
        Logger.warning("Pool: checkin for unknown ref #{inspect(checkout_ref)}")
        state

      {pid, checked_out} ->
        state = %{state | checked_out: checked_out}
        clear = Keyword.get(opts, :clear_session, false)

        if clear do
          replace_worker(state, pid)
        else
          info = Map.get(state.workers, pid)
          now = System.monotonic_time(:millisecond)
          state = %{state | idle: [{pid, info.config_hash, now} | state.idle]}

          # Check if any queued request can be served now
          serve_queued_request(state, pid, info.config_hash)
        end
    end
  end

  defp recycle_idle_worker(state, opts, target_hash) do
    case state.idle do
      [] ->
        :no_idle_workers

      idle_list ->
        # Pick the least recently used idle worker (last in list)
        {lru_pid, _hash, _ts} = List.last(idle_list)

        # Build the config for the new worker
        worker_config = case Keyword.get(opts, :profile) do
          nil ->
            raw = Keyword.get(opts, :config, [])
            build_worker_config(state.base_config, Enum.into(raw, %{}))
          profile_name ->
            case Map.get(state.profiles, to_string(profile_name)) do
              nil -> build_worker_config(state.base_config, %{})
              profile -> profile.worker_config
            end
        end

        profile_name = Keyword.get(opts, :profile, "ad_hoc") |> to_string()

        # Remove old worker and spawn new one with target config
        state = remove_worker(state, pid: lru_pid)
        spawn(fn -> Worker.stop(lru_pid) end)
        state = spawn_worker(state, worker_config, target_hash, profile_name)
        {:recycling, state}
    end
  end

  defp serve_queued_request(state, pid, config_hash) do
    case find_matching_queue_entry(state.queue, config_hash) do
      {:ok, {ref, caller_pid, caller_mon, _hash, _opts}, remaining_queue} ->
        # Serve the queued request
        state = %{state |
          idle: Enum.reject(state.idle, fn {p, _, _} -> p == pid end),
          checked_out: Map.put(state.checked_out, ref, pid),
          caller_monitors: Map.put(state.caller_monitors, caller_mon, ref),
          queue: remaining_queue
        }
        # Notify the caller that their worker is ready
        send(caller_pid, {:pool_worker_ready, ref, pid})
        state

      :none ->
        state
    end
  end

  defp find_matching_queue_entry(queue, config_hash) do
    find_matching_queue_entry(queue, config_hash, :queue.new())
  end

  defp find_matching_queue_entry(queue, config_hash, skipped) do
    case :queue.out(queue) do
      {:empty, _} ->
        :none

      {{:value, {_ref, _pid, _mon, hash, _opts} = entry}, rest} ->
        if hash == config_hash do
          # Found a match — put skipped entries back
          remaining = :queue.join(skipped, rest)
          {:ok, entry, remaining}
        else
          find_matching_queue_entry(rest, config_hash, :queue.in(entry, skipped))
        end
    end
  end

  ## Internal — Worker Lifecycle

  defp spawn_worker(state, worker_config, config_hash, profile_name) do
    pool_self = self()

    case Worker.start(worker_config) do
      {:ok, pid} ->
        mon_ref = Process.monitor(pid)

        info = %WorkerInfo{
          pid: pid,
          config_hash: config_hash,
          profile_name: profile_name,
          worker_config: worker_config,
          spawned_at: System.monotonic_time(:millisecond)
        }

        Logger.debug("Pool: spawned worker #{inspect(pid)} (profile: #{profile_name})")

        # Async readiness check
        spawn(fn ->
          Process.sleep(500)
          case Worker.status(pid) do
            :ready -> send(pool_self, {:worker_ready, pid})
            _other ->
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

        %{state |
          workers: Map.put(state.workers, pid, info),
          worker_monitors: Map.put(state.worker_monitors, mon_ref, pid)
        }

      {:error, reason} ->
        Logger.error("Pool: failed to spawn worker (#{profile_name}): #{inspect(reason)}")
        Process.send_after(self(), :warm_pool, 5_000)
        state
    end
  end

  defp replace_worker(state, pid) do
    case Map.get(state.workers, pid) do
      nil -> state
      info ->
        spawn(fn -> Worker.stop(pid) end)
        state = remove_worker(state, pid: pid)
        spawn_worker(state, info.worker_config, info.config_hash, info.profile_name)
    end
  end

  defp remove_worker(state, pid: pid) do
    # Clean up monitor
    case Enum.find(state.worker_monitors, fn {_ref, p} -> p == pid end) do
      {mon_ref, _} -> Process.demonitor(mon_ref, [:flush])
      nil -> :ok
    end

    %{state |
      idle: Enum.reject(state.idle, fn {p, _, _} -> p == pid end),
      checked_out: state.checked_out
        |> Enum.reject(fn {_ref, p} -> p == pid end)
        |> Map.new(),
      workers: Map.delete(state.workers, pid),
      worker_monitors: state.worker_monitors
        |> Enum.reject(fn {_ref, p} -> p == pid end)
        |> Map.new()
    }
  end

  defp count_workers_with_hash(state, config_hash) do
    state.workers
    |> Enum.count(fn {_pid, info} -> info.config_hash == config_hash end)
  end

  defp is_checked_out?(state, pid) do
    Enum.any?(state.checked_out, fn {_ref, p} -> p == pid end)
  end
end
