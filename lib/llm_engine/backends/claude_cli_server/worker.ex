defmodule Quicksilver.LlmEngine.Backends.ClaudeCliServer.Worker do
  @moduledoc """
  GenServer managing a single persistent `claude` process.

  Communicates via bidirectional NDJSON over stdin/stdout using
  `--input-format stream-json --output-format stream-json`.

  Started with `start/1` (not `start_link`) — the Pool monitors workers
  rather than linking to them.
  """

  use GenServer
  require Logger

  @request_timeout 600_000

  @max_rate_limit_retries 5

  defstruct [
    :port,
    :os_pid,
    :worker_id,
    buffer: "",
    status: :starting,
    pending: nil,
    last_message: nil,        # {encoded_message, prompt} — for re-send after rate limit
    rate_limit_retries: 0,    # count of consecutive rate limit retries
    options: []
  ]

  ## Client API

  def start(opts \\ []) do
    GenServer.start(__MODULE__, opts)
  end

  @doc """
  Send a message to the persistent claude process.

  Returns `{:ok, result_text, session_id}` or `{:error, reason}`.

  Options:
  - `:stream_callback` — function receiving normalized stream events
  - `:timeout` — request timeout in ms (default: #{@request_timeout})
  """
  def send_message(pid, prompt, opts \\ []) do
    timeout = Keyword.get(opts, :timeout, @request_timeout)
    call_timeout = timeout + 10_000
    GenServer.call(pid, {:send_message, prompt, opts}, call_timeout)
  end

  def status(pid) do
    GenServer.call(pid, :status)
  end

  def stop(pid) do
    GenServer.stop(pid, :normal, 5_000)
  catch
    :exit, _ -> :ok
  end

  ## Server Callbacks

  @impl true
  def init(opts) do
    Process.flag(:trap_exit, true)

    worker_id = make_ref()

    state = %__MODULE__{
      worker_id: worker_id,
      options: opts
    }

    send(self(), :start_process)
    {:ok, state}
  end

  @impl true
  def handle_call(:status, _from, state) do
    {:reply, state.status, state}
  end

  def handle_call({:send_message, _prompt, _opts}, _from, %{status: status} = state)
      when status != :ready do
    {:reply, {:error, {:not_ready, status}}, state}
  end

  def handle_call({:send_message, prompt, opts}, from, state) do
    stream_callback = Keyword.get(opts, :stream_callback)
    timeout = Keyword.get(opts, :timeout, @request_timeout)

    message = encode_message(prompt)
    Logger.debug("Worker #{inspect(state.worker_id)}: sending message (#{byte_size(prompt)} bytes)")

    try do
      Port.command(state.port, [message, "\n"])
    rescue
      ArgumentError ->
        {:reply, {:error, :port_closed}, %{state | status: :dead}}
    else
      true ->
        timer = Process.send_after(self(), :request_timeout, timeout)

        state = %{state |
          status: :busy,
          pending: {from, timer, stream_callback, ""},
          last_message: {message, prompt}
        }

        {:noreply, state}
    end
  end

  @impl true
  def handle_info(:start_process, state) do
    case start_claude_process(state.options) do
      {:ok, port, os_pid} ->
        Quicksilver.SessionReaper.register(os_pid, :server)

        state = %{state |
          port: port,
          os_pid: os_pid,
          status: :ready
        }

        Logger.info("Worker #{inspect(state.worker_id)}: claude process started (os_pid=#{os_pid})")
        {:noreply, state}

      {:error, reason} ->
        Logger.error("Worker #{inspect(state.worker_id)}: failed to start claude process: #{inspect(reason)}")
        {:stop, {:shutdown, reason}, %{state | status: :dead}}
    end
  end

  # Re-send after rate limit — the previous result was truncated, so we
  # send the same message again on the same worker/session.
  def handle_info(:retry_after_rate_limit, state) do
    case state.last_message do
      {encoded_message, _prompt} ->
        Logger.info("Worker #{inspect(state.worker_id)}: retrying after rate limit")
        forward_to_callback(state, %{type: :system, text: "Retrying after rate limit..."})

        try do
          Port.command(state.port, [encoded_message, "\n"])
          state = state
          |> Map.delete(:rate_limited)
          {:noreply, state}
        rescue
          ArgumentError ->
            Logger.error("Worker #{inspect(state.worker_id)}: port closed during rate limit retry")
            reply_pending(state, {:error, :port_closed_during_retry})
            {:noreply, %{state | status: :dead}}
        end

      nil ->
        Logger.warning("Worker #{inspect(state.worker_id)}: retry_after_rate_limit but no last_message")
        {:noreply, Map.delete(state, :rate_limited)}
    end
  end

  # Port data arrives as raw binary chunks (no {:line, _} framing)
  def handle_info({port, {:data, data}}, %{port: port} = state) do
    new_buf = state.buffer <> data
    {lines, remainder} = split_lines(new_buf)

    state = %{state | buffer: remainder}
    state = Enum.reduce(lines, state, &process_line/2)
    {:noreply, state}
  end

  def handle_info({port, {:exit_status, code}}, %{port: port} = state) do
    Logger.warning("Worker #{inspect(state.worker_id)}: claude process exited (code=#{code})")

    if state.os_pid, do: Quicksilver.SessionReaper.deregister(state.os_pid)

    # Reply error to pending request if any
    state = reply_pending(state, {:error, {:process_exited, code}})

    {:stop, {:shutdown, {:process_exited, code}}, %{state | status: :dead, port: nil}}
  end

  def handle_info(:request_timeout, state) do
    case state.pending do
      nil ->
        {:noreply, state}

      {_from, _timer, _cb, _acc} ->
        Logger.error("Worker #{inspect(state.worker_id)}: request timed out")
        state = reply_pending(state, {:error, :request_timeout})
        {:noreply, %{state | status: :ready}}
    end
  end

  def handle_info({:EXIT, port, reason}, %{port: port} = state) do
    Logger.error("Worker #{inspect(state.worker_id)}: port EXIT: #{inspect(reason)}")
    state = reply_pending(state, {:error, {:port_exit, reason}})
    {:stop, reason, %{state | status: :dead}}
  end

  def handle_info(msg, state) do
    Logger.debug("Worker #{inspect(state.worker_id)}: unexpected message: #{inspect(msg)}")
    {:noreply, state}
  end

  @impl true
  def terminate(_reason, state) do
    if state.port && Port.info(state.port) != nil do
      try do
        Port.close(state.port)
      catch
        :error, :badarg -> :ok
      end

      if state.os_pid do
        Quicksilver.SessionReaper.deregister(state.os_pid)
        pid_str = to_string(state.os_pid)
        # SIGTERM, then SIGKILL only if still alive after a brief wait
        System.cmd("kill", ["-15", pid_str], stderr_to_stdout: true)

        spawn(fn ->
          Process.sleep(2_000)
          case System.cmd("kill", ["-0", pid_str], stderr_to_stdout: true) do
            {_, 0} -> System.cmd("kill", ["-9", pid_str], stderr_to_stdout: true)
            _ -> :ok
          end
        end)
      end
    end

    :ok
  end

  ## Internal

  defp start_claude_process(opts) do
    case System.find_executable("claude") do
      nil ->
        {:error, :claude_cli_not_found}

      claude_path ->
        args = build_cli_args(opts)
        shell_cmd = "#{claude_path} #{Enum.map_join(args, " ", &shell_escape/1)}"

        # Suppress CLAUDECODE/CLAUDE_CODE_ENTRYPOINT to avoid nesting issues.
        # Also suppress ANTHROPIC_API_KEY — if set in the parent BEAM env
        # (which it IS when the Anthropic direct-API backend is configured),
        # Claude CLI silently switches from subscription billing to API-key
        # billing. Every Plan/Act/phase-summary call would then bill per-token
        # at Sonnet rates through the API, bypassing the Max-plan subscription.
        # Scrubbing here forces Claude CLI back to subscription auth.
        #
        # All other env vars (MCP port vars etc.) are still inherited.
        # Erlang's :env option only overrides specified vars, doesn't replace the env.
        port_opts = [
          :binary, :exit_status, :stderr_to_stdout,
          env: [
            {~c"CLAUDECODE", false},
            {~c"CLAUDE_CODE_ENTRYPOINT", false},
            {~c"ANTHROPIC_API_KEY", false}
          ]
        ]

        cwd = Keyword.get(opts, :cwd)
        port_opts = if cwd, do: [{:cd, to_charlist(cwd)} | port_opts], else: port_opts

        port = Port.open({:spawn, shell_cmd}, port_opts)
        {:os_pid, os_pid} = Port.info(port, :os_pid)
        {:ok, port, os_pid}
    end
  end

  defp build_cli_args(opts) do
    base = [
      "-p", "--input-format", "stream-json",
      "--output-format", "stream-json", "--verbose"
    ]

    base
    |> maybe_add("--model", Keyword.get(opts, :model))
    |> maybe_add("--permission-mode", Keyword.get(opts, :permission_mode))
    |> maybe_add_list("--add-dir", Keyword.get(opts, :add_dirs))
    |> maybe_add_list("--allowedTools", Keyword.get(opts, :allowed_tools))
    |> maybe_add_list("--disallowedTools", Keyword.get(opts, :disallowed_tools))
  end

  defp maybe_add(args, _flag, nil), do: args
  defp maybe_add(args, flag, value), do: args ++ [flag, to_string(value)]

  defp maybe_add_list(args, _flag, nil), do: args
  defp maybe_add_list(args, _flag, []), do: args
  defp maybe_add_list(args, flag, values) do
    Enum.reduce(values, args, fn v, acc -> acc ++ [flag, to_string(v)] end)
  end

  # Stream-json input mirrors the output format:
  # {"type":"user","message":{"role":"user","content":"..."}}
  defp encode_message(prompt) do
    Jason.encode!(%{
      "type" => "user",
      "message" => %{
        "role" => "user",
        "content" => prompt
      }
    })
  end

  defp split_lines(buf) do
    parts = String.split(buf, "\n")
    {Enum.slice(parts, 0..-2//1), List.last(parts)}
  end

  defp process_line(line, state) do
    line = String.trim(line)

    if line == "" do
      state
    else
      case Jason.decode(line) do
        {:ok, event} ->
          handle_event(event, state)

        {:error, _} ->
          Logger.debug("Worker non-JSON line: #{String.slice(line, 0, 200)}")
          forward_to_callback(state, %{type: :raw, text: line <> "\n"})
          state
      end
    end
  end

  defp handle_event(%{"type" => "result"} = event, state) do
    result_text = event["result"] || ""
    session_id = event["session_id"]

    if Map.get(state, :rate_limited) do
      # Ignore truncated result after rate limit — we'll re-send the message
      Logger.info("Worker #{inspect(state.worker_id)}: ignoring truncated result after rate limit")
      state
    else
      Logger.info("Worker #{inspect(state.worker_id)}: got result (session=#{session_id || "nil"})")
      forward_to_callback(state, %{type: :complete, result: result_text, session_id: session_id})
      reply_pending(state, {:ok, result_text, session_id})
      |> Map.put(:status, :ready)
      |> Map.put(:rate_limit_retries, 0)
    end
  end

  defp handle_event(%{"type" => "assistant", "message" => %{"content" => content}} = _event, state)
       when is_list(content) do
    text = Enum.map_join(content, "", fn
      %{"type" => "text", "text" => t} -> t
      %{"type" => "tool_use", "name" => name, "input" => input} when is_map(input) ->
        preview = input |> Enum.take(3) |> Enum.map_join(", ", fn {k, v} ->
          v_str = if is_binary(v), do: v, else: inspect(v, limit: 3, printable_limit: 80)
          "#{k}: #{String.slice(v_str, 0..60)}"
        end)
        "\n> Tool: #{name}(#{preview})\n"
      %{"type" => "tool_use", "name" => name} ->
        "\n> Tool: #{name}\n"
      other ->
        "\n> [#{other["type"] || "?"}]\n"
    end)

    forward_to_callback(state, %{type: :assistant, text: text})
    state
  end

  defp handle_event(%{"type" => "assistant", "message" => %{"content" => text}}, state)
       when is_binary(text) do
    forward_to_callback(state, %{type: :assistant, text: text})
    state
  end

  defp handle_event(%{"type" => "init"} = event, state) do
    session_id = event["session_id"]
    Logger.info("Worker #{inspect(state.worker_id)}: init event (session=#{session_id || "nil"})")
    state
  end

  defp handle_event(%{"type" => "rate_limit_event"} = event, state) do
    resets_at = get_in(event, ["rate_limit_info", "resets_at"])
    retries = state.rate_limit_retries + 1

    if retries > @max_rate_limit_retries do
      Logger.error("Worker #{inspect(state.worker_id)}: rate limited #{retries} times — giving up")
      forward_to_callback(state, %{type: :error, message: "Rate limited #{retries} times — giving up"})
      reply_pending(state, {:error, {:rate_limited, resets_at}})
      |> Map.put(:status, :ready)
      |> Map.put(:rate_limit_retries, 0)
      |> Map.delete(:rate_limited)
    else
      # Backoff: first 3 retries use the reset time (or 5s min), then exponential
      delay_ms = if retries <= 3 do
        case resets_at do
          ts when is_binary(ts) ->
            case DateTime.from_iso8601(ts) do
              {:ok, reset_dt, _} ->
                diff = DateTime.diff(reset_dt, DateTime.utc_now(), :millisecond)
                max(diff + 1000, 5000)
              _ -> 5000
            end
          _ -> 5000
        end
      else
        # Exponential: 10s, 30s for retries 4-5
        round(5000 * :math.pow(2, retries - 3))
      end

      Logger.warning("Worker #{inspect(state.worker_id)}: rate limited (attempt #{retries}/#{@max_rate_limit_retries}), retrying in #{div(delay_ms, 1000)}s")
      forward_to_callback(state, %{type: :error, message: "Rate limited — retrying in #{div(delay_ms, 1000)}s (#{retries}/#{@max_rate_limit_retries})"})

      Process.send_after(self(), :retry_after_rate_limit, delay_ms)

      state
      |> Map.put(:rate_limited, true)
      |> Map.put(:rate_limit_retries, retries)
    end
  end

  defp handle_event(%{"type" => "system"} = event, state) do
    Logger.debug("Worker system event: #{inspect(event, limit: 3)}")
    state
  end

  defp handle_event(%{"type" => type} = event, state) do
    forward_to_callback(state, %{type: :raw, text: "[#{type}] #{String.slice(inspect(event, limit: 3), 0..150)}\n"})
    state
  end

  defp handle_event(event, state) do
    Logger.debug("Worker unknown event: #{inspect(event, limit: 3)}")
    state
  end

  defp forward_to_callback(%{pending: {_from, _timer, nil, _acc}}, _event), do: :ok
  defp forward_to_callback(%{pending: {_from, _timer, callback, _acc}}, event) do
    try do
      callback.(event)
    rescue
      e -> Logger.warning("Worker stream callback error: #{inspect(e)}")
    end
  end
  defp forward_to_callback(_state, _event), do: :ok

  defp reply_pending(%{pending: nil} = state, _reply), do: state
  defp reply_pending(%{pending: {from, timer, _cb, _acc}} = state, reply) do
    Process.cancel_timer(timer)
    GenServer.reply(from, reply)
    %{state | pending: nil}
  end

  defp shell_escape(arg), do: "'#{String.replace(arg, "'", "'\\''")}'"
end
