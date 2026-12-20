defmodule Quicksilver.Interfaces.Tui.View do
  @moduledoc """
  Root Breeze view of the coding harness (`Quicksilver.Interfaces.Tui`).

  The view never blocks: each turn runs `Conversation.send/2` in a separate
  process that reports progress (`stream_callback` events), approval
  requests and its result back as messages. Esc kills that process.
  """

  use Breeze.View
  import Breeze.Blocks

  alias Quicksilver.{Conversation, Models}
  alias Quicksilver.Interfaces.Transcript

  @max_input_lines 6
  # Tool output lines shown per call when tool output is expanded (Ctrl+O)
  @tool_preview_lines 12

  @help """
  Commands
    /model [name]   pick a model, or switch directly (/model opus, /model scx:Kimi-K3)
    /compact        summarise the history to free up context
    /clear          start the conversation over
    /copy           copy the last reply to the clipboard
    /transcript     show where this session is being saved
    /tools          list the tools the model can use
    /exit           quit (or Ctrl+C)

  Keys
    Enter send · Shift+Enter or Ctrl+J new line · Esc cancel the running turn
    Tab or PageUp move to the transcript (arrows/PageUp/PageDown/Home/End scroll, Esc back)
    Ctrl+O show or hide tool output\
  """

  ## ── Lifecycle ─────────────────────────────────────────────────────

  @impl true
  def mount(opts, term) do
    ctx =
      opts
      |> Keyword.drop([:approve, :stream_callback])
      |> Conversation.new()
      |> Map.update!(:workspace_root, &(&1 || File.cwd!()))

    transcript = Transcript.open(%{workspace: ctx.workspace_root, model: Models.label(ctx.backend, ctx.model)})
    check_backend(ctx.backend, ctx.model)

    term =
      assign(term,
        ctx: ctx,
        entries: [],
        next_id: 1,
        draft: "",
        job: nil,
        streaming: "",
        modal: nil,
        approval: nil,
        model_choice: nil,
        show_tool_output: false,
        transcript: transcript,
        tokens: nil
      )

    # A local binding sees Ctrl+O before the focused textarea, which would type an "o"
    term = put_local_keybindings(term, [{"^o", &__MODULE__.toggle_tool_output/2}])

    {:ok, note(term, "Model #{Models.label(ctx.backend, ctx.model)} · /model to switch · /help for commands")}
  end

  @doc false
  def toggle_tool_output(_event, term), do: {:noreply, update(term, :show_tool_output, &(!&1))}

  @impl true
  def render(assigns) do
    width = assigns.breeze.terminal.width
    height = assigns.breeze.terminal.height
    assigns =
      assign(assigns,
        rows: transcript_rows(assigns, width - 2),
        width: width,
        height: height,
        catalog: Models.catalog()
      )

    ~H"""
    <box class="w-screen h-screen">
      <box class="grid grid-cols-1 grid-rows-4 w-screen h-screen">
        <box class="h-1 bg-panel overflow-hidden">
          <box class="text-primary bold">{header(@ctx)}</box>
        </box>
        <.scroll id="transcript" scroll-autoscroll="bottom" class="px-1 focus:border-0">
          <box :for={row <- @rows} class={row.class}>{row.content}</box>
        </.scroll>
        <box class={"h-#{input_height(@draft)}"}>
          <.textarea
            id="input"
            textarea-value={@draft}
            textarea-placeholder={placeholder(@job)}
            br-change="draft"
            br-submit="submit"
            default-focus
            class="w-full h-full border-rounded"
          />
        </box>
        <box class="grid grid-cols-2 h-1 w-full bg-panel overflow-hidden">
          <.spinner id="busy" active={@job != nil} class="w-2 text-accent"/>
          <box class="text-muted">{status_line(@job, @tokens, @show_tool_output)}</box>
        </box>
      </box>

      <.modal :if={@modal == :models} id="model-picker" width={min(@width - 4, 90)} height={length(@catalog) + 6} br-change="modal">
        <:title>Switch model · Enter select · Esc cancel</:title>
        <.list id="model-list" br-change="model_hover" list-selected={@model_choice} default-focus>
          <:item :for={entry <- @catalog} value={entry.alias}>{model_row(entry, @ctx)}</:item>
        </.list>
      </.modal>

      <.modal :if={@modal == :approval} id="approval" width={@width - 4} height={@height - 2} br-change="modal">
        <:title>{approval_title(@approval)} · a approve · r reject · q stop the turn</:title>
        <.scroll id="approval-body" default-focus class="h-full">
          <box :for={row <- approval_rows(@approval, @width - 8)} class={row.class}>{row.content}</box>
        </.scroll>
      </.modal>
    </box>
    """
  end

  ## ── Input ─────────────────────────────────────────────────────────

  @impl true
  def handle_event("draft", %{value: value}, term), do: {:noreply, assign(term, draft: value)}

  def handle_event("submit", %{value: value}, term) do
    text = String.trim(value)
    term = assign(term, draft: "")

    cond do
      text == "" -> {:noreply, term}
      String.starts_with?(text, "/") -> command(text, term)
      term.assigns.job -> {:noreply, note(assign(term, draft: value), "Still working - wait, or press Esc to cancel")}
      true -> {:noreply, start_turn(term, text)}
    end
  end

  def handle_event("model_hover", %{value: value}, term), do: {:noreply, assign(term, model_choice: value)}

  def handle_event("modal", %{action: :close}, term), do: {:noreply, close_modal(term)}

  def handle_event(:input, %{"key" => "Escape"}, term) do
    cond do
      term.assigns.modal -> {:noreply, close_modal(term)}
      term.assigns.job -> {:noreply, cancel_job(term)}
      term.focused != "input" -> {:noreply, focus(term, "input")}
      true -> {:noreply, term}
    end
  end

  def handle_event(:input, %{"key" => "Enter"}, %{assigns: %{modal: :models}} = term) do
    case Enum.find(Models.catalog(), &(&1.alias == term.assigns.model_choice)) do
      nil -> {:noreply, close_modal(term)}
      entry -> {:noreply, term |> close_modal() |> switch_model(entry.backend, entry.model)}
    end
  end

  def handle_event(:input, %{"key" => key}, %{assigns: %{modal: :approval}} = term)
      when key in ["a", "y", "r", "n", "q"] do
    answer =
      case key do
        k when k in ["a", "y"] -> :approved
        k when k in ["r", "n"] -> :rejected
        "q" -> :quit_session
      end

    {:noreply, answer_approval(term, answer)}
  end

  def handle_event(:input, %{"key" => key}, %{assigns: %{modal: nil}} = term) when key in ["PageUp", "PageDown"] do
    {:noreply, focus(term, "transcript")}
  end

  def handle_event(_event, _payload, term), do: {:noreply, term}

  ## ── Messages from turns and checks ────────────────────────────────

  @impl true
  def handle_info({:turn_event, ref, event}, %{assigns: %{job: %{ref: ref}}} = term),
    do: {:noreply, apply_turn_event(term, event)}

  def handle_info({:job_done, ref, kind, result}, %{assigns: %{job: %{ref: ref, monitor: monitor}}} = term) do
    Process.demonitor(monitor, [:flush])
    term = assign(term, job: nil)
    {:noreply, finish_job(term, kind, result)}
  end

  def handle_info({:DOWN, monitor, :process, _pid, reason}, %{assigns: %{job: %{monitor: monitor}}} = term) do
    term = assign(term, job: nil, streaming: "", modal: nil, approval: nil)
    {:noreply, error(term, "The turn crashed: #{inspect(reason)}")}
  end

  def handle_info({:approval_request, from, ref, action, details}, term) do
    term = assign(term, modal: :approval, approval: %{from: from, ref: ref, action: action, details: details})
    {:noreply, focus(term, "approval-body")}
  end

  def handle_info({:model_checked, backend, model, :ok}, term) do
    ctx = Conversation.set_model(term.assigns.ctx, backend, model)
    {:noreply, term |> assign(ctx: ctx) |> note("Switched to #{Models.label(backend, model)} · history kept")}
  end

  def handle_info({:model_checked, _backend, _model, {:error, reason}}, term),
    do: {:noreply, error(term, reason)}

  def handle_info({:backend_checked, {:error, reason}}, term), do: {:noreply, error(term, reason)}

  def handle_info(_message, term), do: {:noreply, term}

  ## ── Commands ──────────────────────────────────────────────────────

  defp command(text, term) do
    [name | rest] = String.split(text, ~r/\s+/, parts: 2)
    arg = List.first(rest)

    case name do
      "/exit" -> {:stop, term}
      "/quit" -> {:stop, term}
      "/help" -> {:noreply, note(term, @help)}
      "/model" -> {:noreply, model_command(term, arg)}
      "/clear" -> {:noreply, clear(term)}
      "/compact" -> {:noreply, compact(term)}
      "/copy" -> {:noreply, copy_last_reply(term)}
      "/transcript" -> {:noreply, note(term, transcript_location(term.assigns.transcript))}
      "/tools" -> {:noreply, note(term, tools_text(term.assigns.ctx))}
      other -> {:noreply, note(term, "Unknown command #{other} - /help lists them")}
    end
  end

  defp model_command(term, _arg) when term.assigns.job != nil,
    do: note(term, "Finish or cancel (Esc) the running turn before switching models")

  defp model_command(term, nil) do
    current = current_alias(term.assigns.ctx)
    term |> assign(modal: :models, model_choice: current || first_alias()) |> focus("model-list")
  end

  defp model_command(term, spec) do
    case Models.resolve(spec) do
      {:ok, {backend, model}} -> switch_model(term, backend, model)
      {:error, reason} -> error(term, reason)
    end
  end

  defp switch_model(term, backend, model) do
    view = self()
    Task.start(fn -> send(view, {:model_checked, backend, model, Models.check(backend, model)}) end)
    note(term, "Checking #{Models.label(backend, model)}…")
  end

  defp check_backend(backend, model) do
    view = self()

    Task.start(fn ->
      case Models.check(backend, model) do
        :ok -> :ok
        error -> send(view, {:backend_checked, error})
      end
    end)
  end

  defp clear(term) do
    term = if term.assigns.job, do: cancel_job(term), else: term

    term
    |> assign(ctx: Conversation.clear(term.assigns.ctx), entries: [], tokens: nil)
    |> note("Conversation cleared")
  end

  defp compact(%{assigns: %{job: job}} = term) when job != nil, do: note(term, "Wait for the running turn first")

  defp compact(term) do
    ctx = term.assigns.ctx
    term |> note("Compacting the conversation…") |> start_job(:compact, fn _ref -> Conversation.compact(ctx) end)
  end

  defp copy_last_reply(term) do
    case Enum.find(Enum.reverse(term.assigns.entries), &(&1.kind == :assistant)) do
      nil ->
        note(term, "No reply to copy yet")

      %{text: text} ->
        # OSC 52: the terminal puts the text on the system clipboard
        Termite.Terminal.write(term.terminal, "\e]52;c;" <> Base.encode64(text) <> "\e\\")
        note(term, "Copied the last reply (#{String.length(text)} chars) - if nothing was copied, your terminal blocks OSC 52 clipboard writes")
    end
  end

  ## ── Turns ─────────────────────────────────────────────────────────

  defp start_turn(term, text) do
    view = self()

    term
    |> add_entry(%{kind: :user, text: text})
    |> record({:user, text})
    |> assign(streaming: "")
    |> start_job(:turn, fn ref ->
      ctx = %{
        term.assigns.ctx
        | stream_callback: fn event -> send(view, {:turn_event, ref, event}) end,
          approve: approval_fun(view)
      }

      Conversation.send(ctx, text)
    end)
  end

  # Runs `fun` in its own process, so the view stays responsive and Esc can kill it
  defp start_job(term, kind, fun) do
    view = self()
    ref = make_ref()
    {pid, monitor} = spawn_monitor(fn -> send(view, {:job_done, ref, kind, fun.(ref)}) end)
    assign(term, job: %{kind: kind, ref: ref, pid: pid, monitor: monitor, started: System.monotonic_time(:second)})
  end

  # Tools call this from the turn's process and wait for the user's answer
  defp approval_fun(view) do
    fn action, details ->
      ref = make_ref()
      send(view, {:approval_request, self(), ref, action, details})

      receive do
        {^ref, answer} -> answer
      end
    end
  end

  defp cancel_job(%{assigns: %{job: job}} = term) do
    Process.demonitor(job.monitor, [:flush])
    Process.exit(job.pid, :kill)

    message =
      if job.kind == :turn,
        do: "Cancelled - that request and anything it did since are not in the conversation history",
        else: "Cancelled"

    term |> assign(job: nil, streaming: "", modal: nil, approval: nil) |> note(message) |> focus("input")
  end

  defp finish_job(term, :turn, {:ok, response, ctx}) do
    model = Models.label(ctx.backend, ctx.model)

    term
    |> assign(ctx: %{ctx | stream_callback: nil, approve: nil}, streaming: "")
    |> add_entry(%{kind: :assistant, text: response, model: model})
    |> record({:assistant, model, response})
  end

  defp finish_job(term, :turn, {:error, reason}) do
    term |> assign(streaming: "") |> error(format_error(reason))
  end

  defp finish_job(term, :compact, {:ok, ctx}),
    do: term |> assign(ctx: ctx, tokens: nil) |> note("Compacted: the history is now a summary")

  defp finish_job(term, :compact, {:error, reason}), do: error(term, "Compaction failed: #{format_error(reason)}")

  defp apply_turn_event(term, %{type: :text, text: text}), do: update(term, :streaming, &(&1 <> text))

  defp apply_turn_event(term, %{type: :assistant_text, text: text}) do
    term |> assign(streaming: "") |> add_entry(%{kind: :narration, text: text}) |> record({:assistant_text, text})
  end

  defp apply_turn_event(term, %{type: :tool_call, id: id, name: name, args: args}) do
    term
    |> assign(streaming: "")
    |> add_entry(%{kind: :tool, call_id: id, name: name, args: args, status: :running, content: nil})
    |> record({:tool_call, name, args})
  end

  defp apply_turn_event(term, %{type: :tool_result, name: name, ok: ok, content: content} = event) do
    entries =
      term.assigns.entries
      |> Enum.reverse()
      |> update_first(
        &(&1.kind == :tool and &1.status == :running and &1.name == name and &1.call_id == event.id),
        &%{&1 | status: if(ok, do: :ok, else: :failed), content: content}
      )
      |> Enum.reverse()

    term |> assign(entries: entries) |> record({:tool_result, name, ok, content})
  end

  defp apply_turn_event(term, %{type: :context_info} = event),
    do: assign(term, tokens: event[:estimated_tokens])

  defp apply_turn_event(term, %{type: :compacting}), do: note(term, "Context is full - compacting the history…")
  defp apply_turn_event(term, _event), do: term

  defp answer_approval(%{assigns: %{approval: %{from: from, ref: ref}}} = term, answer) do
    send(from, {ref, answer})

    label =
      case answer do
        :approved -> "approved"
        :rejected -> "rejected"
        :quit_session -> "rejected; stopping the turn"
      end

    term |> assign(modal: nil, approval: nil) |> note("#{approval_title(term.assigns.approval)}: #{label}") |> focus("input")
  end

  defp answer_approval(term, _answer), do: term

  defp close_modal(%{assigns: %{modal: :approval}} = term), do: answer_approval(term, :rejected)
  defp close_modal(term), do: term |> assign(modal: nil) |> focus("input")

  ## ── Transcript entries ────────────────────────────────────────────

  defp add_entry(term, entry) do
    id = term.assigns.next_id
    assign(term, entries: term.assigns.entries ++ [Map.put(entry, :id, id)], next_id: id + 1)
  end

  defp note(term, text), do: term |> add_entry(%{kind: :note, text: text}) |> record({:note, text})
  defp error(term, text), do: term |> add_entry(%{kind: :error, text: text}) |> record({:note, "Error: " <> text})

  defp record(term, event), do: assign(term, transcript: Transcript.record(term.assigns.transcript, event))

  defp update(term, key, fun), do: assign(term, [{key, fun.(term.assigns[key])}])

  defp update_first([], _match, _fun), do: []
  defp update_first([head | tail], match, fun) do
    if match.(head), do: [fun.(head) | tail], else: [head | update_first(tail, match, fun)]
  end

  ## ── Rendering helpers ─────────────────────────────────────────────

  @doc false
  def transcript_rows(assigns, width) do
    rows = Enum.flat_map(assigns.entries, &entry_rows(&1, width, assigns.show_tool_output))

    streaming =
      case assigns.streaming do
        "" -> []
        text -> [spacer() | text_rows(text, width, "")]
      end

    rows ++ streaming
  end

  defp entry_rows(%{kind: :user, text: text}, width, _),
    do: [spacer() | text_rows(text, width - 2, "text-accent bold", "› ", "  ")]

  defp entry_rows(%{kind: :assistant, text: text}, width, _),
    do: [spacer(), %{class: "", content: Breeze.Markdown.render(text, width)}]

  defp entry_rows(%{kind: :narration, text: text}, width, _), do: [spacer() | text_rows(text, width, "")]

  defp entry_rows(%{kind: :note, text: text}, width, _), do: [spacer() | text_rows(text, width - 2, "text-muted", "· ", "  ")]

  defp entry_rows(%{kind: :error, text: text}, width, _), do: [spacer() | text_rows(text, width - 2, "text-error", "✗ ", "  ")]

  defp entry_rows(%{kind: :tool} = tool, width, show_output) do
    marker_class =
      case tool.status do
        :running -> "text-warning"
        :ok -> "text-success"
        :failed -> "text-error"
      end

    call = %{class: marker_class, content: truncate("⏺ #{tool.name}(#{args_summary(tool.args)})", width)}

    result =
      case tool.status do
        :running -> [%{class: "text-muted", content: "  ⎿ running…"}]
        _ -> [%{class: "text-muted", content: "  ⎿ " <> result_summary(tool)}]
      end

    output =
      if show_output and is_binary(tool.content) do
        tool.content
        |> String.split("\n")
        |> Enum.take(@tool_preview_lines)
        |> Enum.map(&%{class: "text-muted", content: "     " <> truncate(&1, width - 5)})
      else
        []
      end

    [spacer(), call | result] ++ output
  end

  defp spacer, do: %{class: "h-1", content: ""}

  defp text_rows(text, width, class, first_prefix \\ "", prefix \\ "") do
    text
    |> wrap(max(width - String.length(prefix), 10))
    |> Enum.with_index()
    |> Enum.map(fn {line, i} -> %{class: class, content: if(i == 0, do: first_prefix, else: prefix) <> line} end)
  end

  @doc false
  def wrap(text, width) do
    text
    |> String.split("\n")
    |> Enum.flat_map(fn line -> wrap_line(line, width) end)
  end

  defp wrap_line("", _width), do: [""]

  defp wrap_line(line, width) do
    line
    |> String.split(" ")
    |> Enum.flat_map(&chunk_word(&1, width))
    |> Enum.reduce([], fn
      word, [] -> [word]
      word, [current | rest] ->
        if String.length(current) + 1 + String.length(word) <= width,
          do: [current <> " " <> word | rest],
          else: [word, current | rest]
    end)
    |> Enum.reverse()
  end

  defp chunk_word(word, width) do
    if String.length(word) <= width,
      do: [word],
      else: word |> String.graphemes() |> Enum.chunk_every(width) |> Enum.map(&Enum.join/1)
  end

  defp truncate(text, width) do
    if String.length(text) > width, do: String.slice(text, 0, max(width - 1, 1)) <> "…", else: text
  end

  defp args_summary(args) when map_size(args) == 0, do: ""

  defp args_summary(args) do
    Enum.map_join(args, ", ", fn {key, value} ->
      value = if is_binary(value), do: value, else: Jason.encode!(value)
      "#{key}: #{value |> String.replace("\n", "⏎") |> truncate(60)}"
    end)
  end

  defp result_summary(%{status: :failed, content: content}),
    do: "failed: " <> (content |> String.split("\n") |> Enum.reject(&(&1 == "")) |> Enum.at(1, "") |> truncate(100))

  defp result_summary(%{content: content}) do
    case content |> String.trim() |> String.split("\n") |> length() |> Kernel.-(1) |> max(0) do
      1 -> "1 line"
      lines -> "#{lines} lines"
    end
  end

  defp header(ctx), do: " Quicksilver · #{Path.basename(ctx.workspace_root)} · #{Models.label(ctx.backend, ctx.model)}"

  defp status_line(job, tokens, show_tool_output) do
    activity =
      case job do
        nil -> "ready"
        %{kind: :compact} -> "compacting"
        %{started: started} -> "working #{System.monotonic_time(:second) - started}s · Esc cancel"
      end

    tokens = if tokens, do: " · ~#{div(tokens, 1000)}k tokens", else: ""
    output = if show_tool_output, do: "hide", else: "show"
    " #{activity}#{tokens} · Ctrl+O #{output} tool output · /help"
  end

  defp placeholder(nil), do: "Ask anything, or /help"
  defp placeholder(_job), do: "Working… (Esc to cancel)"

  defp input_height(draft) do
    lines = draft |> String.split("\n") |> length()
    min(max(lines, 1), @max_input_lines) + 2
  end

  defp model_row(entry, ctx) do
    current = if {entry.backend, entry.model || Models.default_model(entry.backend)} == {ctx.backend, ctx.model || Models.default_model(ctx.backend)}, do: "●", else: " "
    "#{current} #{String.pad_trailing(entry.alias, 9)} #{entry.description}"
  end

  defp current_alias(ctx) do
    current = {ctx.backend, ctx.model || Models.default_model(ctx.backend)}

    Enum.find_value(Models.catalog(), fn entry ->
      if {entry.backend, entry.model || Models.default_model(entry.backend)} == current, do: entry.alias
    end)
  end

  defp first_alias, do: Models.catalog() |> List.first() |> Map.get(:alias)

  defp approval_title(%{action: action, details: details}) do
    verb =
      case action do
        :file_edit -> "Edit"
        :file_create -> "Create"
        :file_delete -> "Delete"
        :shell_command -> "Run"
        other -> to_string(other)
      end

    "#{verb} #{details[:path] || details[:command]}?"
  end

  defp approval_title(_), do: ""

  @doc false
  def approval_rows(nil, _width), do: []

  def approval_rows(%{action: :file_edit, details: %{diff: diff}}, width), do: diff_rows(diff, width)

  def approval_rows(%{action: :file_create, details: %{content: content}}, width) do
    lines = String.split(content, "\n")
    header = %{class: "text-muted", content: "#{length(lines)} lines, #{byte_size(content)} bytes"}
    [header | Enum.map(lines, &%{class: "text-success", content: "+ " <> truncate(&1, width - 2)})]
  end

  def approval_rows(%{action: :shell_command, details: details}, width),
    do: [%{class: "text-muted", content: "in #{details[:working_dir]}"}, %{class: "text-accent", content: truncate(details[:command] || "", width)}]

  def approval_rows(%{details: details}, width), do: [%{class: "", content: truncate(inspect(details), width)}]

  defp diff_rows(diff, width) do
    diff
    |> String.split("\n")
    |> Enum.map(fn line ->
      class =
        cond do
          String.starts_with?(line, "+") -> "text-success"
          String.starts_with?(line, "-") -> "text-error"
          String.starts_with?(line, "@") -> "text-accent"
          true -> ""
        end

      %{class: class, content: truncate(line, width)}
    end)
  end

  defp transcript_location(nil), do: "Transcripts are off (config :quicksilver, :transcripts)"
  defp transcript_location(%{path: path}), do: "Saving this session to #{path}"

  defp tools_text(%{tools: :none}), do: "No tools: this is a plain chat"

  defp tools_text(%{tools: tools}) do
    names = if tools == :all, do: Enum.map(Quicksilver.Tools.list_tools(), & &1.name), else: tools
    "Tools: " <> Enum.join(names, ", ")
  end

  defp format_error(reason) when is_binary(reason), do: reason
  defp format_error(reason), do: inspect(reason)
end
