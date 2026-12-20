defmodule Quicksilver.Interfaces.TuiTest do
  use ExUnit.Case, async: true

  alias Quicksilver.Interfaces.Tui.View

  @moduletag :tmp_dir

  # Replies "echo: <last user message>"
  defmodule EchoBackend do
    def health_check(_opts), do: :ok
    def complete(messages, _opts), do: {:ok, "echo: " <> List.last(messages).content}
  end

  # Takes far longer than any test waits
  defmodule SlowBackend do
    def health_check(_opts), do: :ok
    def complete(_messages, _opts), do: Process.sleep(:infinity)
  end

  # Asks to create notes.md, then confirms what the tool reported
  defmodule CreateFileBackend do
    def native_tools?, do: true
    def health_check(_opts), do: :ok

    def complete(messages, _opts) do
      case List.last(messages) do
        %{role: "tool", content: content} ->
          {:ok, "done: " <> content}

        _ ->
          args = %{"path" => "notes.md", "content" => "hello\nworld\n"}
          raw = %{"id" => "c1", "type" => "function", "function" => %{"name" => "create_file", "arguments" => Jason.encode!(args)}}
          {:ok, {:tool_calls, [%{id: "c1", name: "create_file", arguments: {:ok, args}}], %{role: "assistant", content: "Writing it.", tool_calls: [raw]}}}
      end
    end
  end

  defp start(backend, dir, opts \\ []) do
    start_opts = [backend: backend, workspace_root: dir, tools: :none] |> Keyword.merge(opts)
    session = Breeze.Test.start!(View, size: {100, 30}, start_opts: start_opts)
    on_exit(fn -> Breeze.Test.stop(session) end)
    session
  end

  defp screen(session), do: Breeze.Test.render_text!(session)

  # Turns finish in another process, so poll the screen
  defp eventually(session, pattern, tries \\ 100) do
    text = screen(session)

    cond do
      text =~ pattern -> text
      tries == 0 -> flunk("#{inspect(pattern)} never appeared on screen:\n#{text}")
      true -> Process.sleep(20) && eventually(session, pattern, tries - 1)
    end
  end

  test "shows the workspace and model, then a reply to a message", %{tmp_dir: dir} do
    session = start(EchoBackend, dir)
    text = screen(session)
    assert text =~ "Quicksilver · #{Path.basename(dir)}"
    assert text =~ "/help"

    Breeze.Test.event(session, "submit", %{value: "hello there", cursor: 11})
    text = eventually(session, "echo:")
    assert text =~ "› hello there"
    assert text =~ "ready"
  end

  test "Esc cancels a running turn", %{tmp_dir: dir} do
    session = start(SlowBackend, dir)

    Breeze.Test.event(session, "submit", %{value: "take your time", cursor: 0})
    eventually(session, "Esc cancel")

    Breeze.Test.input(session, "Escape")
    text = eventually(session, "Cancelled")
    assert text =~ "ready"
  end

  test "a file write waits for approval in a modal showing the content", %{tmp_dir: dir} do
    session = start(CreateFileBackend, dir, tools: ["create_file"])

    Breeze.Test.event(session, "submit", %{value: "make notes", cursor: 0})
    text = eventually(session, "a approve")
    assert text =~ "Create notes.md?"
    assert text =~ "+ hello"
    refute File.exists?(Path.join(dir, "notes.md"))

    Breeze.Test.input(session, "a")
    text = eventually(session, "done: ")
    assert text =~ "Writing it."
    assert text =~ ~r/⏺ create_file\(.*path: notes\.md/
    assert File.read!(Path.join(dir, "notes.md")) == "hello\nworld\n"
  end

  test "rejecting the approval leaves the file unwritten", %{tmp_dir: dir} do
    session = start(CreateFileBackend, dir, tools: ["create_file"])

    Breeze.Test.event(session, "submit", %{value: "make notes", cursor: 0})
    eventually(session, "a approve")

    Breeze.Test.input(session, "Escape")
    eventually(session, "done: ")
    refute File.exists?(Path.join(dir, "notes.md"))
  end

  test "Ctrl+O shows tool output without typing into the input", %{tmp_dir: dir} do
    session = start(CreateFileBackend, dir, tools: ["create_file"])

    Breeze.Test.event(session, "submit", %{value: "make notes", cursor: 0})
    eventually(session, "a approve")
    Breeze.Test.input(session, "a")
    eventually(session, "done: ")
    refute screen(session) =~ "     Tool 'create_file'"

    Breeze.Test.input(session, %{"key" => "o", "ctrlKey" => true})
    text = screen(session)
    assert text =~ "Ctrl+O hide tool output"
    assert text =~ "     Tool 'create_file'"
    refute text =~ ~r/│ o\s/
  end

  test "/model opens the picker and Esc closes it", %{tmp_dir: dir} do
    session = start(EchoBackend, dir)

    Breeze.Test.event(session, "submit", %{value: "/model", cursor: 0})
    text = screen(session)
    assert text =~ "Switch model"
    assert text =~ "opus"

    Breeze.Test.input(session, "Escape")
    refute screen(session) =~ "Switch model"
  end

  test "unknown models are reported, not switched to", %{tmp_dir: dir} do
    session = start(EchoBackend, dir)
    Breeze.Test.event(session, "submit", %{value: "/model no-such-model", cursor: 0})
    assert eventually(session, "unknown model") =~ "no-such-model"
  end

  test "wraps long lines to the terminal width" do
    assert View.wrap("aaa bbb ccc", 7) == ["aaa bbb", "ccc"]
    assert View.wrap("abcdefghij", 4) == ["abcd", "efgh", "ij"]
    assert View.wrap("one\n\ntwo", 10) == ["one", "", "two"]
  end
end
