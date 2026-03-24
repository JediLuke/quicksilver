defmodule Quicksilver.SessionReaper do
  @moduledoc """
  Tracks intentionally-spawned headless `claude` processes and periodically
  reaps orphans — headless claude PIDs that aren't in our active set.

  Each registered PID is tagged with a kind:
  - `:print` — one-shot `claude -p` process (ClaudeCli backend)
  - `:server` — persistent pooled process (ClaudeCliServer backend)
  - `:unknown` — legacy callers that don't specify a kind
  """

  use GenServer
  require Logger

  @reap_interval_ms 60_000

  # --- Public API ---

  def start_link(_opts \\ []) do
    GenServer.start_link(__MODULE__, :ok, name: __MODULE__)
  end

  @doc """
  Enable or disable auto-killing of orphan claude processes.
  When disabled (default), orphans are logged but not killed.
  """
  def set_auto_reap(enabled?) when is_boolean(enabled?) do
    GenServer.call(__MODULE__, {:set_auto_reap, enabled?})
  end

  @doc """
  Register an OS PID with an optional kind tag.

  ## Kinds
  - `:print` — one-shot `claude -p` process
  - `:server` — persistent pooled server process
  - `:unknown` — default for callers that don't specify
  """
  def register(os_pid, kind \\ :unknown) when is_integer(os_pid) and kind in [:print, :server, :unknown] do
    GenServer.cast(__MODULE__, {:register, os_pid, kind})
  end

  def deregister(os_pid) when is_integer(os_pid) do
    GenServer.cast(__MODULE__, {:deregister, os_pid})
  end

  @doc """
  Returns the active PID map: `%{os_pid => kind}`.
  """
  def list_active do
    GenServer.call(__MODULE__, :list_active)
  end

  @doc """
  Returns a summary of tracked sessions by kind.
  """
  def summary do
    GenServer.call(__MODULE__, :summary)
  end

  # --- Callbacks ---

  @impl true
  def init(:ok) do
    schedule_reap()
    {:ok, %{active: %{}, auto_reap: false}}
  end

  @impl true
  def handle_cast({:register, os_pid, kind}, state) do
    Logger.info("SessionReaper: registered #{kind} PID #{os_pid}")
    {:noreply, %{state | active: Map.put(state.active, os_pid, kind)}}
  end

  def handle_cast({:deregister, os_pid}, state) do
    kind = Map.get(state.active, os_pid, :unknown)
    Logger.info("SessionReaper: deregistered #{kind} PID #{os_pid}")
    {:noreply, %{state | active: Map.delete(state.active, os_pid)}}
  end

  @impl true
  def handle_call(:list_active, _from, state) do
    {:reply, state.active, state}
  end

  def handle_call(:summary, _from, state) do
    summary = state.active
      |> Enum.group_by(fn {_pid, kind} -> kind end, fn {pid, _kind} -> pid end)
      |> Map.new(fn {kind, pids} -> {kind, length(pids)} end)
    {:reply, summary, state}
  end

  def handle_call({:set_auto_reap, enabled?}, _from, state) do
    Logger.info("SessionReaper: auto_reap set to #{enabled?}")
    {:reply, :ok, %{state | auto_reap: enabled?}}
  end

  @impl true
  def handle_info(:reap, state) do
    new_state = do_reap(state)
    schedule_reap()
    {:noreply, new_state}
  end

  # --- Internals ---

  defp schedule_reap do
    Process.send_after(self(), :reap, @reap_interval_ms)
  end

  defp do_reap(state) do
    headless_pids = find_headless_claude_pids()
    active_pids = state.active |> Map.keys() |> MapSet.new()
    orphans = MapSet.difference(headless_pids, active_pids)

    # Log session breakdown
    counts = state.active
      |> Enum.group_by(fn {_pid, kind} -> kind end)
      |> Map.new(fn {kind, entries} -> {kind, length(entries)} end)

    print_count = Map.get(counts, :print, 0)
    server_count = Map.get(counts, :server, 0)
    unknown_count = Map.get(counts, :unknown, 0)
    orphan_count = MapSet.size(orphans)

    parts = []
    parts = if print_count > 0, do: parts ++ ["#{print_count} print"], else: parts
    parts = if server_count > 0, do: parts ++ ["#{server_count} server"], else: parts
    parts = if unknown_count > 0, do: parts ++ ["#{unknown_count} unknown"], else: parts
    parts = parts ++ ["#{orphan_count} orphan"]

    Logger.info("SessionReaper: #{MapSet.size(headless_pids)} headless claude process(es) — #{Enum.join(parts, ", ")}")

    if orphan_count > 0 do
      orphan_list = orphans |> Enum.map(&Integer.to_string/1) |> Enum.join(", ")

      if state.auto_reap do
        for pid <- orphans do
          pid_str = Integer.to_string(pid)
          Logger.warning("SessionReaper: reaping orphan PID #{pid_str}")

          case System.cmd("kill", [pid_str], stderr_to_stdout: true) do
            {_, 0} -> :ok
            {err, _} -> Logger.warning("SessionReaper: kill #{pid_str} failed: #{String.trim(err)}")
          end
        end
      else
        Logger.warning("SessionReaper: #{orphan_count} unreaped orphan(s): [#{orphan_list}] (auto_reap disabled)")
      end
    end

    # Prune active set — remove any PIDs that are no longer alive
    still_alive =
      state.active
      |> Enum.filter(fn {pid, _kind} ->
        case System.cmd("kill", ["-0", Integer.to_string(pid)], stderr_to_stdout: true) do
          {_, 0} -> true
          _ -> false
        end
      end)
      |> Map.new()

    %{state | active: still_alive}
  end

  defp find_headless_claude_pids do
    case System.cmd("ps", ["-eo", "pid,tty,comm"], stderr_to_stdout: true) do
      {output, 0} ->
        output
        |> String.split("\n")
        |> Enum.reduce(MapSet.new(), fn line, acc ->
          case parse_ps_line(line) do
            {:ok, pid} -> MapSet.put(acc, pid)
            :skip -> acc
          end
        end)

      {err, _} ->
        Logger.warning("SessionReaper: ps command failed: #{String.trim(err)}")
        MapSet.new()
    end
  end

  defp parse_ps_line(line) do
    trimmed = String.trim(line)

    case String.split(trimmed, ~r/\s+/, parts: 3) do
      [pid_str, tty, comm] ->
        if tty == "?" and String.contains?(comm, "claude") do
          case Integer.parse(pid_str) do
            {pid, ""} -> {:ok, pid}
            _ -> :skip
          end
        else
          :skip
        end

      _ ->
        :skip
    end
  end
end
