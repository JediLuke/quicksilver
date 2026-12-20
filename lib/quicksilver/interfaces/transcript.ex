defmodule Quicksilver.Interfaces.Transcript do
  @moduledoc """
  Saves a chat session as a Markdown file, appended as the session goes, so
  the file is current even if the app is killed mid-session.

  This is the interface's record of what was shown, like terminal
  scrollback; the `Conversation` itself is never persisted.

  ## Configuration

      config :quicksilver, :transcripts,
        enabled: true,
        dir: "~/.local/share/quicksilver/transcripts"

  One file per session, named `<date>_<time>-<workspace>.md`.
  """

  require Logger

  defstruct [:path]

  @type t :: %__MODULE__{path: String.t()} | nil

  @default_dir "~/.local/share/quicksilver/transcripts"
  # Tool output beyond this is cut in the transcript (the model saw all of it)
  @max_tool_chars 2_000

  @doc """
  Start a transcript, or return nil when transcripts are disabled or the
  directory can't be created. `meta` keys: `:workspace`, `:model`.
  """
  @spec open(map()) :: t()
  def open(meta) do
    config = Application.get_env(:quicksilver, :transcripts, [])

    if Keyword.get(config, :enabled, true) do
      dir = config |> Keyword.get(:dir, @default_dir) |> Path.expand()
      workspace = meta[:workspace] || File.cwd!()
      stamp = Calendar.strftime(NaiveDateTime.local_now(), "%Y-%m-%d_%H%M%S")
      path = Path.join(dir, "#{stamp}-#{Path.basename(workspace)}.md")

      header = """
      # Quicksilver session #{Calendar.strftime(NaiveDateTime.local_now(), "%Y-%m-%d %H:%M:%S")}

      - Workspace: `#{workspace}`
      - Model: `#{meta[:model]}`
      """

      with :ok <- File.mkdir_p(dir),
           :ok <- File.write(path, header) do
        %__MODULE__{path: path}
      else
        {:error, reason} ->
          Logger.warning("Transcript disabled: can't write to #{dir} (#{inspect(reason)})")
          nil
      end
    end
  end

  @doc "Append one event. A nil transcript ignores it."
  @spec record(t(), tuple()) :: t()
  def record(nil, _event), do: nil

  def record(%__MODULE__{path: path} = transcript, event) do
    case File.write(path, format(event), [:append]) do
      :ok ->
        transcript

      {:error, reason} ->
        Logger.warning("Transcript stopped: can't append to #{path} (#{inspect(reason)})")
        nil
    end
  end

  @doc false
  def format({:user, text}), do: "\n## You · #{time()}\n\n#{text}\n"
  def format({:assistant, model, text}), do: "\n## Assistant (#{model}) · #{time()}\n\n#{text}\n"
  def format({:assistant_text, text}), do: "\n#{text}\n"

  def format({:tool_call, name, args}),
    do: "\n**⏺ #{name}** `#{Jason.encode!(args)}`\n"

  def format({:tool_result, _name, ok, content}) do
    {content, cut} =
      if String.length(content) > @max_tool_chars,
        do: {String.slice(content, 0, @max_tool_chars), "\n… (#{String.length(content) - @max_tool_chars} more chars)"},
        else: {content, ""}

    status = if ok, do: "result", else: "failed"
    "\n<details><summary>#{status}</summary>\n\n````text\n#{String.trim_trailing(content)}#{cut}\n````\n</details>\n"
  end

  def format({:note, text}), do: "\n> #{text} · #{time()}\n"

  defp time, do: Calendar.strftime(NaiveDateTime.local_now(), "%H:%M:%S")
end
