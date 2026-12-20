defmodule Quicksilver.Conversation do
  @moduledoc """
  The accumulated state for an LLM interaction.

  A Conversation is a data structure (not a process) that tracks message history
  and configuration. The simplest conversation is a bare chat: no tools, no system
  prompt. Send a message, get a response, history grows. A tool-calling conversation
  adds an iterative tool-execution loop before producing a final answer.

  The difference between a bare chat and a tool-calling session is just struct
  state (`tools: :none` vs `tools: :all`), not separate modules.

  Quicksilver provides ephemeral conversation threads, not agents. Real agents —
  things with goals, directives, persistence — belong in a layer above Quicksilver.
  Each such agent might own one or more Quicksilver conversations.

  ## Examples

      # Bare chat
      ctx = Quicksilver.Conversation.new()
      {:ok, response, ctx} = Quicksilver.Conversation.send(ctx, "Hello!")

      # OpenAI backend
      ctx = Quicksilver.Conversation.new(backend: :openai)
      {:ok, response, ctx} = Quicksilver.Conversation.send(ctx, "Hello!")

      # Tool-calling conversation
      ctx = Quicksilver.Conversation.new(
        tools: :all,
        workspace_root: File.cwd!()
      )
      {:ok, response, ctx} = Quicksilver.Conversation.send(ctx, "Read mix.exs")

      # Selective tools
      ctx = Quicksilver.Conversation.new(
        tools: ["read_file", "search_files", "list_files"]
      )

  """

  require Logger

  alias Quicksilver.Tools.{Registry, Formatter}
  alias Quicksilver.LlmEngine

  # ~25k tokens at ~4 chars/token — leaves room for response within 32k ctx
  @default_max_context_chars 100_000
  # Individual tool results larger than this get truncated
  @max_tool_result_chars 8_000

  defstruct history: [],
            system_prompt: nil,
            project_instructions: nil,
            tools: :none,
            backend: :llama_cpp,
            model: nil,
            backend_state: %{},
            workspace_root: nil,
            max_iterations: 50,
            per_iteration_timeout: 300_000,
            approve: nil,
            stream_callback: nil,
            pending_images: [],
            max_context_chars: @default_max_context_chars

  @type approve_fn :: (atom(), map() -> :approved | :rejected | :quit_session) | nil

  @type t :: %__MODULE__{
          history: [map()],
          system_prompt: String.t() | nil,
          project_instructions: String.t() | nil,
          tools: :none | :all | [String.t()],
          backend: atom(),
          model: String.t() | nil,
          backend_state: map(),
          workspace_root: String.t() | nil,
          max_iterations: pos_integer(),
          per_iteration_timeout: pos_integer(),
          approve: approve_fn(),
          stream_callback: (map() -> any()) | nil,
          pending_images: [map()],
          max_context_chars: pos_integer()
        }

  @doc """
  Create a new conversation.

  ## Options

  - `:system_prompt` - System prompt prepended to every LLM call (default: nil)
  - `:tools` - `:none` (bare chat), `:all`, or list of tool name strings (default: `:none`)
  - `:backend` - Backend key atom or module (default: `Quicksilver.LlmEngine.default_backend/0`)
  - `:model` - Model ID for the backend (default: nil, the backend's configured model)
  - `:backend_state` - Initial backend state map (default: `%{}`)
  - `:workspace_root` - Base directory for file operations (default: nil)
  - `:max_iterations` - Max tool-calling iterations per send (default: 50)
  - `:per_iteration_timeout` - Timeout per LLM call in ms (default: 300_000)
  - `:approve` - Approval callback `fn(action_type, details) -> :approved | :rejected | :quit_session` (default: nil, auto-approves all)
  - `:history` - Initial message history (default: [])
  - `:stream_callback` - fn receiving progress events, each a map with a `:type`:
    `:text` (streamed tokens, from backends that stream), `:assistant_text`
    (text sent alongside tool calls), `:tool_call` (`:id`, `:name`, `:args`,
    before a tool runs), `:tool_result` (`:id`, `:name`, `:ok`, `:content`),
    `:context_info`, `:compacting`
  - `:project_instructions` - Text re-injected into history after compaction (default: nil)
  - `:max_context_chars` - History budget; old tool results are pruned above 60% of it
    and the history is auto-compacted above 80% (default: #{@default_max_context_chars})
  """
  @spec new(keyword()) :: t()
  def new(opts \\ []) do
    %__MODULE__{
      history: Keyword.get(opts, :history, []),
      system_prompt: Keyword.get(opts, :system_prompt),
      project_instructions: Keyword.get(opts, :project_instructions),
      tools: Keyword.get(opts, :tools, :none),
      backend: Keyword.get_lazy(opts, :backend, &Quicksilver.LlmEngine.default_backend/0),
      model: Keyword.get(opts, :model),
      backend_state: Keyword.get(opts, :backend_state, %{}),
      workspace_root: Keyword.get(opts, :workspace_root),
      max_iterations: Keyword.get(opts, :max_iterations, 50),
      per_iteration_timeout: Keyword.get(opts, :per_iteration_timeout, 300_000),
      approve: Keyword.get(opts, :approve),
      stream_callback: Keyword.get(opts, :stream_callback),
      max_context_chars: Keyword.get(opts, :max_context_chars, @default_max_context_chars)
    }
  end

  @doc """
  Send a message and get a response.

  For bare conversations (tools: :none), makes a single LLM call.
  For tool-calling conversations, runs an iterative loop until the LLM
  produces a final text response.

  Returns `{:ok, response, updated_conversation}` or `{:error, reason}`.
  """
  @spec send(t(), String.t()) :: {:ok, String.t(), t()} | {:error, String.t()}
  def send(%__MODULE__{tools: :none} = ctx, message) do
    history = ctx.history ++ [%{role: "user", content: message}]

    # Chat-API backends take the history as structured messages; the rest get
    # it flattened into a single completion-style prompt
    messages =
      if native_tools?(ctx) do
        system = if ctx.system_prompt, do: [%{role: "system", content: ctx.system_prompt}], else: []
        system ++ history
      else
        [%{role: "user", content: Formatter.simple_prompt(ctx.system_prompt, history)}]
      end

    llm_opts = llm_opts(ctx)

    task = Task.async(fn ->
      Quicksilver.LlmEngine.complete_with_state(messages, ctx.backend_state, llm_opts)
    end)

    case Task.yield(task, ctx.per_iteration_timeout) || Task.shutdown(task) do
      {:ok, {:ok, response, new_backend_state}} ->
        response = String.trim(response)
        updated_history = history ++ [%{role: "assistant", content: response}]
        {:ok, response, %{ctx | history: updated_history, backend_state: new_backend_state}}

      {:ok, {:error, reason}} ->
        Logger.error("[#{ctx.backend}] Backend error: #{inspect(reason)}")
        {:error, "Backend error: #{inspect(reason)}"}

      nil ->
        Logger.error("[#{ctx.backend}] LLM call timed out after #{ctx.per_iteration_timeout}ms")
        {:error, "LLM call timed out"}
    end
  end

  def send(%__MODULE__{} = ctx, message) do
    history = ctx.history ++ [%{role: "user", content: message}]

    tool_context = %{
      workspace_root: ctx.workspace_root || File.cwd!(),
      approve: ctx.approve
    }

    Logger.info("[#{ctx.backend}] Sending message: #{String.slice(message, 0..100)}...")

    case iterate(ctx, history, tool_context, ctx.max_iterations, 1, []) do
      {:ok, response, updated_history, new_backend_state} ->
        {:ok, response, %{ctx | history: updated_history, backend_state: new_backend_state}}

      {:error, reason} ->
        {:error, reason}
    end
  end

  @doc """
  Switch the backend and model the rest of the conversation runs on. The
  history is kept; backend state (e.g. a Claude CLI session) is dropped when
  the backend changes. `model` nil means the backend's configured model.
  """
  @spec set_model(t(), atom(), String.t() | nil) :: t()
  def set_model(%__MODULE__{backend: backend} = ctx, backend, model), do: %{ctx | model: model}

  def set_model(%__MODULE__{} = ctx, backend, model),
    do: %{ctx | backend: backend, model: model, backend_state: %{}}

  @doc """
  Return the message history.
  """
  @spec history(t()) :: [map()]
  def history(%__MODULE__{history: history}), do: history

  @doc """
  Clear the message history, preserving configuration.
  """
  @spec clear(t()) :: t()
  def clear(%__MODULE__{} = ctx), do: %{ctx | history: []}

  @doc """
  Prune old tool result contents from history to reduce context size.

  Replaces tool result message contents with a short placeholder while preserving
  the message structure (the model still sees that a tool was called, and native
  tool results keep their `tool_call_id`). The most recent `protected_count` tool
  results are kept intact.

  Returns `{pruned_history, num_pruned}`.
  """
  @spec prune_tool_results([map()], pos_integer()) :: {[map()], non_neg_integer()}
  def prune_tool_results(history, protected_count \\ 3) do
    # Find indices of tool messages (from the end, so we know which to protect)
    tool_indices =
      history
      |> Enum.with_index()
      |> Enum.filter(fn {msg, _idx} -> msg.role == "tool" end)
      |> Enum.map(fn {_msg, idx} -> idx end)

    # Protect the last N tool results
    prune_indices = Enum.drop(tool_indices, -protected_count) |> MapSet.new()

    if MapSet.size(prune_indices) == 0 do
      {history, 0}
    else
      pruned =
        history
        |> Enum.with_index()
        |> Enum.map(fn {msg, idx} ->
          if MapSet.member?(prune_indices, idx) do
            original_size = content_size(msg)
            %{msg | content: "[Result cleared — #{original_size} chars]"}
          else
            msg
          end
        end)

      {pruned, MapSet.size(prune_indices)}
    end
  end

  @compaction_prompt """
  Summarize the conversation so far in a structured format. Include:

  ## Task Overview
  What was the user trying to accomplish?

  ## Current State
  What has been done so far? What files were read/modified?

  ## Important Discoveries
  Key findings, errors encountered, decisions made.

  ## Next Steps
  What remains to be done based on the conversation?

  Be concise but preserve all important technical details (file paths, function names, error messages).
  """

  @doc """
  Compact the conversation by summarizing history via the LLM.

  Replaces the full history with a structured summary message, preserving
  the conversation's essential context while dramatically reducing size.
  Project instructions (if any) are re-injected after summarization.

  Returns `{:ok, compacted_ctx}` or `{:error, reason}`.
  """
  @spec compact(t()) :: {:ok, t()} | {:error, String.t()}
  def compact(%__MODULE__{history: history}) when length(history) < 3 do
    {:error, "Not enough history to compact (need at least 3 messages)"}
  end

  def compact(%__MODULE__{} = ctx) do
    # The history is flattened into one prompt, which every backend accepts
    # (native tool-call messages included), and no tools are offered.
    summary_request = ctx.history ++ [%{role: "user", content: @compaction_prompt}]
    prompt = Formatter.simple_prompt(nil, summary_request)
    messages = [%{role: "user", content: prompt}]

    # Not streamed: the summary is internal, not part of the visible reply
    llm_opts = [backend: ctx.backend, timeout: ctx.per_iteration_timeout] |> put_model(ctx)

    task = Task.async(fn ->
      LlmEngine.complete_with_state(messages, ctx.backend_state, llm_opts)
    end)

    case Task.yield(task, ctx.per_iteration_timeout) || Task.shutdown(task) do
      {:ok, {:ok, summary, new_backend_state}} when is_binary(summary) ->
        summary = String.trim(summary)

        compacted_history = [
          %{role: "system", content: "[Conversation compacted]\n\n#{summary}"}
        ]

        # Re-inject project instructions if present
        compacted_history =
          if ctx.project_instructions do
            compacted_history ++
              [%{role: "system", content: "[Project instructions]\n\n#{ctx.project_instructions}"}]
          else
            compacted_history
          end

        old_size = ctx.history |> Enum.map(&content_size/1) |> Enum.sum()
        new_size = compacted_history |> Enum.map(&content_size/1) |> Enum.sum()
        Logger.info("Compacted history: #{old_size} chars → #{new_size} chars (#{length(ctx.history)} messages → #{length(compacted_history)})")

        {:ok, %{ctx | history: compacted_history, backend_state: new_backend_state}}

      {:ok, {:error, reason}} ->
        Logger.error("Compaction failed: #{inspect(reason)}")
        {:error, "Compaction failed: #{inspect(reason)}"}

      nil ->
        Logger.error("Compaction timed out")
        {:error, "Compaction timed out"}
    end
  end

  ## Tool loop internals

  defp iterate(_ctx, _history, _tool_context, 0, _iteration, _recent_calls) do
    error_msg = "Maximum iterations reached without final answer"
    Logger.warning(error_msg)
    {:error, error_msg}
  end

  defp iterate(ctx, history, tool_context, iterations_left, iteration, recent_calls) do
    Logger.debug("[#{ctx.backend}] Iteration #{iteration}, remaining: #{iterations_left}")

    # Phase 1: Prune old tool results if history exceeds 60% of context budget
    history = maybe_prune_tool_results(ctx, history)

    # Phase 2: Auto-compact if still over 80% after pruning and enough messages
    {ctx, history} = maybe_auto_compact(ctx, history)

    tools = get_available_tools(ctx.tools)
    native = native_tools?(ctx)
    # Captured before build_request attaches (and clears) the pending images
    images = ctx.pending_images
    {messages, llm_opts, ctx} = build_request(ctx, tools, history, native)

    prompt_chars = messages |> Enum.map(&content_size/1) |> Enum.sum()
    estimated_tokens = div(prompt_chars, 4)
    Logger.info("[#{ctx.backend}] Iteration #{iteration} prompt: #{prompt_chars} chars (~#{estimated_tokens} tokens), #{length(images)} images, native_tools=#{native}")
    emit_context_info(ctx, iteration, prompt_chars, estimated_tokens, images)

    task = Task.async(fn ->
      LlmEngine.complete_with_state(messages, ctx.backend_state, llm_opts)
    end)

    case Task.yield(task, ctx.per_iteration_timeout) || Task.shutdown(task) do
      {:ok, {:ok, {:tool_calls, calls, assistant_message}, new_backend_state}} ->
        ctx = %{ctx | backend_state: new_backend_state}
        handle_native_tool_calls(ctx, calls, assistant_message, history, tool_context, iterations_left, iteration, recent_calls)

      {:ok, {:ok, response, new_backend_state}} ->
        ctx = %{ctx | backend_state: new_backend_state}
        Logger.debug("[#{ctx.backend}] Response: #{String.slice(response, 0..200)}...")

        # With native tool calling, tool calls arrive structured (above), so
        # any text reply is the final answer
        parsed = if native, do: {:text_response, response}, else: Formatter.parse_tool_call(response)

        case parsed do
          {:tool_call, tool_name, args} ->
            handle_tool_call(ctx, tool_name, args, history, tool_context, iterations_left, iteration, recent_calls)

          {:text_response, text} ->
            Logger.info("[#{ctx.backend}] Completed after #{iteration} iteration(s)")
            final_history = history ++ [%{role: "assistant", content: text}]
            {:ok, text, final_history, ctx.backend_state}

          {:error, reason} ->
            Logger.error("Failed to parse LLM response: #{reason}")
            {:error, "Failed to parse response: #{reason}"}
        end

      {:ok, {:error, reason}} ->
        Logger.error("[#{ctx.backend}] Backend error: #{inspect(reason)}")
        {:error, "Backend error: #{inspect(reason)}"}

      nil ->
        Logger.error("[#{ctx.backend}] LLM call timed out after #{ctx.per_iteration_timeout}ms")
        {:error, "LLM call timed out"}
    end
  end

  @max_duplicate_calls 2

  # JSON-in-text protocol: one tool call per response
  defp handle_tool_call(ctx, tool_name, args, history, tool_context, iterations_left, iteration, recent_calls) do
    Logger.info("Tool call: #{tool_name} with args: #{inspect(args)}")

    call_signature = {tool_name, args}
    duplicate_count = Enum.count(recent_calls, &(&1 == call_signature))

    if duplicate_count >= @max_duplicate_calls do
      Logger.warning("Loop detected: #{tool_name} called #{duplicate_count + 1} times with same args, nudging model")

      nudge = "SYSTEM: " <> duplicate_call_nudge(tool_name, duplicate_count)
      history = history ++ [%{role: "system", content: nudge}]
      iterate(ctx, history, tool_context, iterations_left - 1, iteration + 1, [])
    else
      tool_call_msg = "Using tool: #{tool_name}"
      history = history ++ [%{role: "assistant", content: tool_call_msg}]
      recent_calls = [call_signature | recent_calls] |> Enum.take(10)

      {content, ctx} = run_tool(ctx, tool_name, args, tool_context)
      history = history ++ [%{role: "tool", content: content}]
      iterate(ctx, history, tool_context, iterations_left - 1, iteration + 1, recent_calls)
    end
  end

  # Native tool calls: echo the assistant message, then one "tool" message per
  # call (matched by tool_call_id) - the API requires a result for every call,
  # so loop nudges and argument errors are sent as that call's result.
  defp handle_native_tool_calls(ctx, calls, assistant_message, history, tool_context, iterations_left, iteration, recent_calls) do
    case assistant_message[:content] do
      text when is_binary(text) and text != "" -> emit(ctx, %{type: :assistant_text, text: text})
      _ -> :ok
    end

    {history, ctx, recent_calls} =
      Enum.reduce(calls, {history ++ [assistant_message], ctx, recent_calls}, fn call, {acc, ctx, recent} ->
        {content, ctx, recent} = run_native_call(ctx, call, tool_context, recent)
        {acc ++ [%{role: "tool", tool_call_id: call.id, content: content}], ctx, recent}
      end)

    iterate(ctx, history, tool_context, iterations_left - 1, iteration + 1, recent_calls)
  end

  defp run_native_call(ctx, %{id: id, name: name, arguments: {:error, reason}}, _tool_context, recent_calls) do
    Logger.warning("Tool call #{name} had invalid arguments: #{reason}")
    content = Formatter.format_tool_result(name, {:error, reason})
    emit(ctx, %{type: :tool_call, id: id, name: name, args: %{}})
    emit(ctx, %{type: :tool_result, id: id, name: name, ok: false, content: content})
    {content, ctx, recent_calls}
  end

  defp run_native_call(ctx, %{id: id, name: name, arguments: {:ok, args}}, tool_context, recent_calls) do
    Logger.info("Tool call: #{name} with args: #{inspect(args)}")

    call_signature = {name, args}
    duplicate_count = Enum.count(recent_calls, &(&1 == call_signature))

    if duplicate_count >= @max_duplicate_calls do
      Logger.warning("Loop detected: #{name} called #{duplicate_count + 1} times with same args, nudging model")
      {duplicate_call_nudge(name, duplicate_count), ctx, []}
    else
      {content, ctx} = run_tool(ctx, name, args, tool_context, id)
      {content, ctx, Enum.take([call_signature | recent_calls], 10)}
    end
  end

  defp duplicate_call_nudge(tool_name, duplicate_count) do
    "You have already called #{tool_name} with these exact arguments #{duplicate_count + 1} times and gotten the same result. Try a different approach or provide your best answer with the information you have."
  end

  # Execute a tool and format its result for the history. Images go to
  # pending_images and are attached to the next request.
  defp run_tool(ctx, tool_name, args, tool_context, call_id \\ nil) do
    emit(ctx, %{type: :tool_call, id: call_id, name: tool_name, args: args})
    {content, ctx, ok} = execute_tool(ctx, tool_name, args, tool_context)
    emit(ctx, %{type: :tool_result, id: call_id, name: tool_name, ok: ok, content: content})
    {content, ctx}
  end

  defp execute_tool(ctx, tool_name, args, tool_context) do
    case Registry.execute_tool(tool_name, args, tool_context) do
      {:ok, {:image, mime, base64, path}} ->
        Logger.debug("Tool returned image: #{Path.basename(path)}")
        image_block = %{type: "image_url", image_url: %{url: "data:#{mime};base64,#{base64}"}}
        ctx = %{ctx | pending_images: ctx.pending_images ++ [image_block]}
        {"Tool '#{tool_name}' returned:\n[Image loaded: #{Path.basename(path)}]", ctx, true}

      {:ok, result} ->
        Logger.debug("Tool succeeded: #{String.slice(result, 0..200)}...")
        {tool_name |> Formatter.format_tool_result(result) |> truncate_tool_result(tool_name), ctx, true}

      {:error, reason} ->
        Logger.warning("Tool failed: #{reason}")
        {Formatter.format_tool_result(tool_name, {:error, reason}), ctx, false}
    end
  end

  # Native: system prompt + structured history, tool schemas in the request.
  # Text protocol: everything flattened into one prompt with tool instructions.
  defp build_request(ctx, tools, history, true = _native) do
    system = ctx.system_prompt || Formatter.native_system_prompt()
    messages = [%{role: "system", content: system} | history]
    {messages, ctx} = attach_pending_images(messages, ctx)
    {messages, Keyword.put(llm_opts(ctx), :tools, tools), ctx}
  end

  defp build_request(ctx, tools, history, false = _native) do
    prompt = build_tool_prompt(tools, history, ctx.system_prompt, ctx.max_context_chars)
    {messages, ctx} = build_messages_with_images(prompt, ctx)
    {messages, llm_opts(ctx), ctx}
  end

  # Chat APIs only accept images in user messages
  defp attach_pending_images(messages, %{pending_images: []} = ctx), do: {messages, ctx}

  defp attach_pending_images(messages, %{pending_images: images} = ctx) do
    content = [%{type: "text", text: "Images returned by the tools above:"} | images]
    {messages ++ [%{role: "user", content: content}], %{ctx | pending_images: []}}
  end

  defp llm_opts(ctx) do
    opts = [backend: ctx.backend, timeout: ctx.per_iteration_timeout] |> put_model(ctx)
    if ctx.stream_callback, do: Keyword.put(opts, :stream_callback, ctx.stream_callback), else: opts
  end

  defp put_model(opts, %{model: nil}), do: opts
  defp put_model(opts, %{model: model}), do: Keyword.put(opts, :model, model)

  defp native_tools?(ctx), do: LlmEngine.native_tools?(ctx.backend)

  defp emit(%{stream_callback: nil}, _event), do: :ok
  defp emit(%{stream_callback: callback}, event), do: callback.(event)

  defp emit_context_info(%{stream_callback: nil}, _iteration, _prompt_chars, _estimated_tokens, _images), do: :ok

  defp emit_context_info(ctx, iteration, prompt_chars, estimated_tokens, images) do
    image_bytes =
      images
      |> Enum.map(fn %{image_url: %{url: url}} ->
        case String.split(url, ",", parts: 2) do
          [_header, b64] -> byte_size(b64) |> div(4) |> Kernel.*(3)
          _ -> 0
        end
      end)
      |> Enum.sum()

    ctx.stream_callback.(%{
      type: :context_info,
      iteration: iteration,
      prompt_chars: prompt_chars,
      estimated_tokens: estimated_tokens,
      max_tokens: div(ctx.max_context_chars, 4),
      image_count: length(images),
      image_bytes: image_bytes
    })
  end

  defp build_messages_with_images(prompt, %{pending_images: []} = ctx),
    do: {[%{role: "user", content: prompt}], ctx}

  defp build_messages_with_images(prompt, %{pending_images: images} = ctx) do
    content = [%{type: "text", text: prompt} | images]
    {[%{role: "user", content: content}], %{ctx | pending_images: []}}
  end

  defp build_tool_prompt(tools, history, custom_system_prompt, max_context_chars) do
    tool_prompt = Formatter.system_prompt_with_tools(tools)

    system_prompt =
      if custom_system_prompt do
        custom_system_prompt <> "\n\n" <> tool_prompt
      else
        tool_prompt
      end

    system_chars = String.length(system_prompt) + 20  # overhead for "Assistant:" etc.
    history_budget = max_context_chars - system_chars

    trimmed_history = trim_history(history, history_budget)
    conversation = Formatter.format_conversation_history(trimmed_history)

    """
    #{system_prompt}

    #{conversation}

    Assistant:
    """
  end

  defp maybe_prune_tool_results(ctx, history) do
    total = history |> Enum.map(&content_size/1) |> Enum.sum()
    threshold = div(ctx.max_context_chars * 60, 100)

    if total > threshold do
      {pruned, count} = prune_tool_results(history)

      if count > 0 do
        Logger.info("Pruning #{count} old tool results (history #{total} chars > 60% threshold #{threshold})")
      end

      pruned
    else
      history
    end
  end

  @min_messages_for_compaction 6

  @continue_after_compaction "Continue the task from the summary above."

  defp maybe_auto_compact(ctx, history) do
    total = history |> Enum.map(&content_size/1) |> Enum.sum()
    threshold = div(ctx.max_context_chars * 80, 100)

    if total > threshold and length(history) > @min_messages_for_compaction do
      Logger.info("Auto-compacting: history #{total} chars > 80% threshold #{threshold}")

      if ctx.stream_callback do
        ctx.stream_callback.(%{type: :compacting})
      end

      # Compact using a temporary ctx with current history
      temp_ctx = %{ctx | history: history}

      case compact(temp_ctx) do
        {:ok, compacted_ctx} ->
          # The loop is mid-task: chat templates need a user turn to answer,
          # and the summary alone ends on system messages
          history = compacted_ctx.history ++ [%{role: "user", content: @continue_after_compaction}]
          {compacted_ctx, history}

        {:error, reason} ->
          Logger.warning("Auto-compaction failed (#{reason}), continuing with pruned history")
          {ctx, history}
      end
    else
      {ctx, history}
    end
  end

  # Truncate individual tool results that are too large
  defp truncate_tool_result(result, tool_name) when byte_size(result) > @max_tool_result_chars do
    kept = String.slice(result, 0, @max_tool_result_chars)
    original_lines = result |> String.split("\n") |> length()
    kept_lines = kept |> String.split("\n") |> length()
    truncated = original_lines - kept_lines

    "#{kept}\n\n[... truncated #{truncated} lines from #{tool_name} output — showing first #{kept_lines} lines]"
  end

  defp truncate_tool_result(result, _tool_name), do: result

  # Trim history from the front (keeping the original user message and recent entries)
  # to fit within the character budget
  defp trim_history(history, budget) when budget <= 0, do: Enum.take(history, -2)

  defp trim_history(history, budget) do
    total = history |> Enum.map(&content_size/1) |> Enum.sum()

    if total <= budget do
      history
    else
      # Always keep the first message (original user prompt) and trim from the middle
      case history do
        [first | rest] ->
          first_size = content_size(first)
          remaining_budget = budget - first_size

          # Keep as many recent messages as fit in the remaining budget
          trimmed_rest = take_from_end_within_budget(rest, remaining_budget)
          dropped = length(rest) - length(trimmed_rest)

          if dropped > 0 do
            Logger.warning("Context trimming: dropped #{dropped} middle messages to fit #{budget} char budget")
            summary = %{role: "system", content: "[#{dropped} earlier messages trimmed to fit context window]"}
            [first, summary | trimmed_rest]
          else
            history
          end

        [] ->
          []
      end
    end
  end

  defp take_from_end_within_budget(messages, budget) do
    messages
    |> Enum.reverse()
    |> Enum.reduce_while({[], 0}, fn msg, {acc, used} ->
      size = content_size(msg)
      if used + size <= budget do
        {:cont, {[msg | acc], used + size}}
      else
        {:halt, {acc, used}}
      end
    end)
    |> elem(0)
  end

  defp content_size(%{content: content}) when is_binary(content), do: String.length(content)
  defp content_size(%{content: content}) when is_list(content) do
    Enum.reduce(content, 0, fn
      %{type: "text", text: t}, acc -> acc + String.length(t)
      _, acc -> acc + 100  # rough estimate for non-text blocks
    end)
  end
  defp content_size(_), do: 0

  defp get_available_tools(tools_config) do
    all_tools = Registry.list_tools()

    case tools_config do
      :all ->
        all_tools

      tool_names when is_list(tool_names) ->
        Enum.filter(all_tools, fn tool -> tool.name in tool_names end)
    end
  end
end
