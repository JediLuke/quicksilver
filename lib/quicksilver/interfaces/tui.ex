defmodule Quicksilver.Interfaces.Tui do
  @moduledoc """
  Full-screen terminal coding harness, built on Breeze.

      Quicksilver.Interfaces.Tui.start(backend: :anthropic, model: "claude-opus-5-5")
      mix run start_tui.exs

  Options are those of `Quicksilver.Conversation.new/1` (`:approve` and
  `:stream_callback` are ignored: the UI provides its own), plus:

    * `:theme` - a Breeze theme atom, e.g. `:nord`, `:dracula`
    * `:mouse` - `true` turns on mouse-wheel scrolling. Off by default, so the
      terminal's own text selection keeps working

  Blocks until the user quits (Ctrl+C or `/exit`). Transcripts are saved as
  configured by `config :quicksilver, :transcripts` (see
  `Quicksilver.Interfaces.Transcript`).
  """

  @spec start(keyword()) :: :ok | {:error, term()}
  def start(opts \\ []) do
    {server_opts, conversation_opts} = Keyword.split(opts, [:theme, :mouse])

    Breeze.Server.run(
      [
        view: Quicksilver.Interfaces.Tui.View,
        start_opts: conversation_opts,
        # Logger's console handler would draw over the screen
        logger: :replace,
        mouse: Keyword.get(server_opts, :mouse, false)
      ] ++ Keyword.take(server_opts, [:theme])
    )
  end
end
