defmodule Quicksilver.Interfaces.TranscriptTest do
  # Changes application env
  use ExUnit.Case, async: false

  alias Quicksilver.Interfaces.Transcript

  @moduletag :tmp_dir

  setup %{tmp_dir: dir} do
    original = Application.get_env(:quicksilver, :transcripts)
    Application.put_env(:quicksilver, :transcripts, enabled: true, dir: dir)
    on_exit(fn -> Application.put_env(:quicksilver, :transcripts, original) end)
  end

  test "appends each event to one Markdown file as it happens", %{tmp_dir: dir} do
    transcript = Transcript.open(%{workspace: "/home/me/project", model: "anthropic:claude-opus-5-5"})
    assert [file] = File.ls!(dir)
    assert file =~ ~r/^\d{4}-\d\d-\d\d_\d{6}-project\.md$/

    transcript
    |> Transcript.record({:user, "fix the test"})
    |> Transcript.record({:tool_call, "read_file", %{"path" => "a.ex"}})
    |> Transcript.record({:tool_result, "read_file", true, String.duplicate("x", 2_500)})
    |> Transcript.record({:assistant, "anthropic:claude-opus-5-5", "Fixed."})

    text = File.read!(transcript.path)
    assert text =~ "- Model: `anthropic:claude-opus-5-5`"
    assert text =~ "## You · "
    assert text =~ ~s(**⏺ read_file** `{"path":"a.ex"}`)
    assert text =~ "… (500 more chars)"
    assert text =~ "## Assistant (anthropic:claude-opus-5-5)"
  end

  test "is off when disabled, and a nil transcript ignores events", %{tmp_dir: dir} do
    Application.put_env(:quicksilver, :transcripts, enabled: false, dir: dir)
    assert Transcript.open(%{model: "m"}) == nil
    assert Transcript.record(nil, {:user, "hi"}) == nil
    assert File.ls!(dir) == []
  end
end
