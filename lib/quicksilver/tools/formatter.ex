defmodule Quicksilver.Tools.Formatter do
  @moduledoc """
  Formats tool information for LLM prompts and parses tool calls from LLM responses.

  This module bridges the gap between human-readable tool descriptions and
  LLM-friendly formats, as well as parsing various JSON formats that different
  models might produce.
  """

  @doc """
  Build a system prompt that includes available tools.

  Takes a list of tool info maps (from Registry.list_tools/0) and generates
  a comprehensive system prompt instructing the LLM how to use tools.
  """
  @spec system_prompt_with_tools([map()]) :: String.t()
  def system_prompt_with_tools(tools) do
    tools_json = Jason.encode!(tools, pretty: true)

    """
    You are a helpful AI assistant with access to tools that can help you complete tasks.

    When you need to use a tool, respond with a JSON object in the following format:
    {
      "tool": "tool_name",
      "arguments": {
        "param1": "value1",
        "param2": "value2"
      }
    }

    Available tools:
    #{tools_json}

    Guidelines:
    - Only use tools when necessary to complete the task
    - Use the exact tool names as specified
    - Provide all required parameters in the arguments object
    - If you don't need a tool, respond normally with text
    - After receiving tool results, you can use additional tools or provide a final answer

    Example tool call:
    {
      "tool": "read_file",
      "arguments": {
        "path": "src/main.ex"
      }
    }
    """
  end

  @doc """
  System prompt for backends with native (structured) tool calling.

  Tool schemas travel in the request's `tools` field, so the prompt only
  describes the agent's role.
  """
  @spec native_system_prompt() :: String.t()
  def native_system_prompt do
    """
    You are a coding agent working in the user's project workspace. Use the provided tools to inspect and modify files and to run tests.

    Guidelines:
    - Read the relevant files before editing them; never guess at file contents
    - Call tools when needed to complete the task; otherwise answer normally with text
    - If a tool fails, read the error and try a different approach
    - When the task is complete, reply with a concise summary of what you did or found
    """
  end

  @doc """
  Convert tool info maps (from Registry.list_tools/0) to the OpenAI `tools`
  format used by `/v1/chat/completions`.

  Entries already in OpenAI format (a `"type"`/`:type` key, e.g. built by a
  caller) are passed through unchanged. A missing description becomes `""`
  and the parameters schema is normalized to a JSON-schema object.
  """
  @spec to_openai_tools([map()]) :: [map()]
  def to_openai_tools(tools), do: Enum.map(tools, &to_openai_tool/1)

  @doc """
  Alias of `to_openai_tools/1`, kept for callers written against that name.
  """
  @spec tools_to_openai_format([map()]) :: [map()]
  def tools_to_openai_format(tools), do: to_openai_tools(tools)

  defp to_openai_tool(%{"type" => _} = tool), do: tool
  defp to_openai_tool(%{type: _} = tool), do: tool

  defp to_openai_tool(%{name: name} = tool) do
    %{
      type: "function",
      function: %{
        name: name,
        description: tool[:description] || "",
        parameters: normalize_schema(tool[:parameters_schema])
      }
    }
  end

  @doc """
  Parse an LLM response to detect tool calls.

  Returns:
  - {:tool_call, name, args} if a tool call is detected
  - {:text_response, text} if it's a normal text response
  - {:error, reason} if parsing fails
  """
  @spec parse_tool_call(String.t()) ::
          {:tool_call, String.t(), map()}
          | {:text_response, String.t()}
          | {:error, String.t()}
  def parse_tool_call(response) do
    response = String.trim(response)

    # Strategy 1: Try to parse entire response as JSON
    case Jason.decode(response) do
      {:ok, json} when is_map(json) ->
        extract_tool_call(json)

      _ ->
        # Strategy 2: Look for JSON embedded in text
        parse_embedded_json(response)
    end
  end

  ## Private Functions

  defp extract_tool_call(%{"tool" => tool_name, "arguments" => args})
       when is_binary(tool_name) and is_map(args) do
    {:tool_call, tool_name, args}
  end

  defp extract_tool_call(%{"tool_name" => tool_name, "arguments" => args})
       when is_binary(tool_name) and is_map(args) do
    {:tool_call, tool_name, args}
  end

  defp extract_tool_call(%{"name" => tool_name, "parameters" => args})
       when is_binary(tool_name) and is_map(args) do
    {:tool_call, tool_name, args}
  end

  defp extract_tool_call(%{"function" => %{"name" => name, "arguments" => args}})
       when is_binary(name) do
    # Handle OpenAI-style function calls
    args_map =
      case args do
        args when is_map(args) -> args
        args when is_binary(args) -> Jason.decode!(args)
      end

    {:tool_call, name, args_map}
  end

  defp extract_tool_call(_json) do
    {:error, "Invalid tool call format"}
  end

  defp parse_embedded_json(text) do
    json_regex = ~r/\{[^{}]*"tool"[^{}]*"arguments"[^{}]*\{[^{}]*\}[^{}]*\}/s

    case Regex.run(json_regex, text) do
      [json_str] ->
        case Jason.decode(json_str) do
          {:ok, json} ->
            extract_tool_call(json)

          {:error, _} ->
            extract_json_from_text(text)
        end

      nil ->
        extract_json_from_text(text)
    end
  end

  defp extract_json_from_text(text) do
    case find_balanced_json(text) do
      {:ok, json_str} ->
        case Jason.decode(json_str) do
          {:ok, json} -> extract_tool_call(json)
          {:error, _} -> {:text_response, text}
        end

      :error ->
        {:text_response, text}
    end
  end

  defp find_balanced_json(text) do
    case String.split(text, "{", parts: 2) do
      [_before, after_open] ->
        case find_closing_brace(after_open, 1, "") do
          {:ok, json_content} ->
            {:ok, "{" <> json_content}

          :error ->
            :error
        end

      _ ->
        :error
    end
  end

  defp find_closing_brace("", _depth, _acc), do: :error

  defp find_closing_brace(<<char::utf8, rest::binary>>, depth, acc) do
    cond do
      char == ?{ ->
        find_closing_brace(rest, depth + 1, acc <> <<char::utf8>>)

      char == ?} ->
        if depth == 1 do
          {:ok, acc <> <<char::utf8>>}
        else
          find_closing_brace(rest, depth - 1, acc <> <<char::utf8>>)
        end

      true ->
        find_closing_brace(rest, depth, acc <> <<char::utf8>>)
    end
  end

  # Tool APIs require an object schema; tolerate tools that omit it or its type
  defp normalize_schema(nil), do: %{type: "object", properties: %{}}
  defp normalize_schema(%{type: _} = schema), do: schema
  defp normalize_schema(%{"type" => _} = schema), do: schema
  defp normalize_schema(schema) when is_map(schema), do: Map.put(schema, :type, "object")

  @doc """
  Format tool result for inclusion in conversation history.
  """
  @spec format_tool_result(String.t(), String.t() | map()) :: String.t()
  def format_tool_result(tool_name, result) when is_binary(result) do
    """
    Tool '#{tool_name}' returned:
    #{result}
    """
  end

  def format_tool_result(tool_name, {:ok, result}) do
    format_tool_result(tool_name, result)
  end

  def format_tool_result(tool_name, {:error, reason}) do
    """
    Tool '#{tool_name}' failed:
    Error: #{reason}
    """
  end

  @doc """
  Build a simple prompt without tool instructions.

  Used by bare conversations (no tools). Includes the system prompt (if any)
  and formatted conversation history.
  """
  @spec simple_prompt(String.t() | nil, [map()]) :: String.t()
  def simple_prompt(nil, history) do
    conversation = format_conversation_history(history)

    """
    #{conversation}

    Assistant:
    """
  end

  def simple_prompt(system_prompt, history) do
    conversation = format_conversation_history(history)

    """
    #{system_prompt}

    #{conversation}

    Assistant:
    """
  end

  @doc """
  Build conversation history string for the LLM.

  Takes a list of message maps and formats them into a prompt.
  """
  @spec format_conversation_history([map()]) :: String.t()
  def format_conversation_history(history) do
    history
    |> Enum.map(&format_message/1)
    |> Enum.join("\n\n")
  end

  defp format_message(%{role: "user", content: content}) do
    "User: #{content}"
  end

  defp format_message(%{role: "assistant", content: content}) do
    "Assistant: #{content}"
  end

  defp format_message(%{role: "tool", content: content}) do
    "#{content}"
  end

  defp format_message(%{role: "system", content: content}) do
    "System: #{content}"
  end

  defp format_message(_) do
    ""
  end
end
