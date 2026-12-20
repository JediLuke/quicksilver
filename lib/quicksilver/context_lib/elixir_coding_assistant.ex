defmodule Quicksilver.ContextLib.ElixirCodingAssistant do
  @moduledoc """
  Pre-configured conversation context for Elixir coding assistance.

  Starts a terminal chat with a coding-focused system prompt and
  relevant tools pre-selected. The system prompt is built at runtime
  to include environment context, tool usage guidelines, and any
  project instructions found in the workspace root.

  ## Usage

      Quicksilver.ContextLib.ElixirCodingAssistant.start()
      Quicksilver.ContextLib.ElixirCodingAssistant.start(backend: :anthropic)
  """

  @tools [
    "read_file",
    "search_files",
    "list_files",
    "get_repository_context",
    "edit_file",
    "create_file",
    "run_tests"
  ]

  @instruction_files ~w(CLAUDE.md AGENTS.md CONTEXT.md)

  @doc """
  Start a terminal chat session configured for Elixir coding.

  Accepts the same options as `Quicksilver.Interfaces.Terminal.start/1`,
  but defaults to Elixir-appropriate tools and system prompt.
  """
  def start(opts \\ []) do
    opts |> options() |> Quicksilver.Interfaces.Terminal.start()
  end

  @doc """
  Start the full-screen Breeze coding harness with the same preset.
  See `Quicksilver.Interfaces.Tui.start/1` for its options.
  """
  def start_tui(opts \\ []) do
    opts |> options() |> Quicksilver.Interfaces.Tui.start()
  end

  @doc """
  The preset's conversation options (tools, system prompt, project
  instructions, workspace), with `opts` taking precedence.
  """
  def options(opts \\ []) do
    workspace = Keyword.get(opts, :workspace_root, File.cwd!())
    project_instructions = load_project_instructions(workspace)
    system_prompt = build_system_prompt(workspace, project_instructions)

    Keyword.merge(
      [
        tools: @tools,
        system_prompt: system_prompt,
        project_instructions: project_instructions,
        workspace_root: workspace
      ],
      opts
    )
  end

  @doc """
  Build a runtime system prompt with environment context and guidelines.
  """
  def build_system_prompt(workspace_root, project_instructions \\ nil) do
    sections =
      [
        identity_section(),
        environment_section(workspace_root),
        tool_guidelines_section(),
        output_section(),
        project_instructions_section(project_instructions)
      ]
      |> Enum.reject(&is_nil/1)

    Enum.join(sections, "\n\n")
  end

  @doc """
  Load project instruction files (CLAUDE.md, AGENTS.md, CONTEXT.md) from workspace root.
  Returns concatenated contents or nil if none found.
  """
  def load_project_instructions(workspace_root) do
    contents =
      @instruction_files
      |> Enum.map(fn file -> Path.join(workspace_root, file) end)
      |> Enum.filter(&File.exists?/1)
      |> Enum.map(fn path ->
        file = Path.basename(path)
        content = File.read!(path)
        "# #{file}\n\n#{content}"
      end)

    case contents do
      [] -> nil
      parts -> Enum.join(parts, "\n\n---\n\n")
    end
  end

  ## Prompt sections

  defp identity_section do
    """
    You are an expert Elixir developer assistant. You help with writing, debugging, \
    and improving Elixir code. You have access to tools that let you read, search, \
    create, and edit files in the project, as well as run tests.\
    """
  end

  defp environment_section(workspace_root) do
    elixir_version = System.version()
    otp_version = :erlang.system_info(:otp_release) |> List.to_string()
    date = Date.utc_today() |> Date.to_iso8601()

    """
    # Environment

    - Working directory: #{workspace_root}
    - Platform: #{:erlang.system_info(:system_architecture) |> List.to_string()}
    - Elixir: #{elixir_version}
    - OTP: #{otp_version}
    - Date: #{date}\
    """
  end

  defp tool_guidelines_section do
    """
    # Tool Usage Guidelines

    - Always read a file before editing it — understand context first
    - When using edit_file, the `old_string` must match exactly one location in the file. \
    Include enough surrounding context to make the match unique
    - Prefer editing existing files over creating new ones
    - Use search_files and list_files to explore the codebase before making changes
    - Use get_repository_context early to understand the project structure
    - Run tests after making changes to verify correctness
    - Follow existing code conventions and patterns in the project

    ## Recommended Workflow

    1. Understand: Use get_repository_context, read_file, search_files to explore
    2. Plan: Identify which files need changes and what the changes should be
    3. Edit: Make changes using edit_file (or create_file for new files)
    4. Verify: Run tests with run_tests to confirm correctness\
    """
  end

  defp output_section do
    """
    # Output Format

    - Be concise — lead with the answer or action, not the reasoning
    - When explaining code changes, include the file path and relevant line numbers
    - Use Elixir conventions: pattern matching, pipelines, clear module structure
    - Prefer small, focused changes over large rewrites\
    """
  end

  defp project_instructions_section(nil), do: nil

  defp project_instructions_section(instructions) do
    """
    # Project Instructions

    The following instructions were loaded from the project workspace. Follow them carefully.

    #{instructions}\
    """
  end
end

defmodule CodingAssistant do
  @moduledoc """
  Short alias for `Quicksilver.ContextLib.ElixirCodingAssistant` for IEx convenience.
  """
  defdelegate start(opts \\ []), to: Quicksilver.ContextLib.ElixirCodingAssistant
  defdelegate start_tui(opts \\ []), to: Quicksilver.ContextLib.ElixirCodingAssistant
end
