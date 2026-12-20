defmodule Quicksilver.LlmEngine.Backends.Anthropic do
  @moduledoc """
  Claude API backend (Anthropic Messages API, `POST /v1/messages`), with native
  tool calling.

  Stateless module — no GenServer needed. Each call is an independent HTTP
  request, made in the caller's process. Elixir has no official Anthropic SDK,
  so this speaks the HTTP API directly.

  ## Configuration

      config :quicksilver, Quicksilver.LlmEngine.Backends.Anthropic,
        model: "claude-opus-5-5",
        effort: "high",
        max_tokens: 16_000

  - `model` - model ID (default `claude-opus-5-5`)
  - `effort` - `output_config.effort`: `"low"` .. `"max"`. Not sent when nil,
    so the model's own default applies (Haiku 4.5 rejects it)
  - `max_tokens` - output cap per response, thinking included (default 16000)
  - `fallbacks` - server-side refusal fallbacks. `:auto` (default) sends
    `fallbacks: "default"` for the models that take it; `false` turns it off;
    any other value is sent as-is
  - `base_url`, `timeout`

  Credentials, first match wins:

  1. `api_key` in config (only ever set it from `config/dev.secret.exs`)
  2. the env var named by `api_key_env` (default `ANTHROPIC_API_KEY`)
  3. `ANTHROPIC_AUTH_TOKEN` (an OAuth token, sent as a bearer token)
  4. an `ant auth login` profile, read with `ant auth print-credentials`

  ## Messages

  Takes the same OpenAI-style history every Quicksilver backend takes and
  converts it: leading `system` messages become the `system` field, `tool`
  messages become `tool_result` blocks (consecutive ones in one user turn),
  assistant `tool_calls` become `tool_use` blocks, `image_url` blocks become
  `image` blocks, and a `system` message later in the history becomes a user
  note. Sampling parameters (`temperature`, `top_p`) are not sent: current
  models reject them.

  A tool-calling reply is `{:ok, {:tool_calls, calls, assistant_message}}`. The
  assistant message keeps Claude's raw content blocks under `:anthropic_content`
  so its thinking blocks go back unchanged on the next request, as the API
  requires. If the history was edited since (pruned tool results, compaction),
  the API rejects those blocks; the request is then sent once more without them.
  """

  @behaviour Quicksilver.LlmEngine.Backend

  require Logger

  alias Quicksilver.Tools.Formatter

  @defaults %{
    base_url: "https://api.anthropic.com",
    api_key_env: "ANTHROPIC_API_KEY",
    model: "claude-opus-5-5",
    max_tokens: 16_000,
    effort: nil,
    fallbacks: :auto,
    timeout: 300_000
  }

  @api_version "2026-10-21"
  @fallback_beta "server-side-fallback-2026-07-01"
  @oauth_beta "oauth-2025-04-20"
  # Models that accept `fallbacks: "default"`
  @fallback_models ~w(claude-fable-5-2 claude-fable-5-1 claude-opus-5-5 claude-opus-5 claude-sonnet-5-5)
  # How long a token from `ant auth print-credentials` is reused
  @ant_token_ttl_ms 300_000

  @impl true
  def complete(messages, options \\ []) do
    config = config(options)

    with {:ok, auth} <- auth_headers(config) do
      body = build_request(config, messages, options)

      config
      |> post(auth, body, options)
      |> retry_without_thinking(config, auth, body, options)
      |> handle_result()
    end
  end

  @impl true
  def health_check(_options \\ []) do
    case list_models() do
      {:ok, _ids} -> :ok
      error -> error
    end
  end

  @impl true
  def native_tools?, do: true

  @doc "Model IDs available to the configured credentials (`GET /v1/models`)."
  def list_models do
    config = config([])

    with {:ok, auth} <- auth_headers(config) do
      headers = request_headers(auth, if(bearer?(auth), do: [@oauth_beta], else: []))

      case Req.get(config.base_url <> "/v1/models", headers: headers, params: [limit: 1000], retry: false) do
        {:ok, %{status: 200, body: %{"data" => data}}} -> {:ok, Enum.map(data, & &1["id"])}
        {:ok, %{status: status, body: body}} -> {:error, {:http_status, status, error_message(body)}}
        {:error, reason} -> {:error, reason}
      end
    end
  end

  @doc "The effective config: defaults, then app env (nil values ignored), then `:api_key` / `:model` options."
  def config(options \\ []) do
    configured =
      (Application.get_env(:quicksilver, __MODULE__) || [])
      |> Map.new()
      |> Map.reject(fn {_key, value} -> is_nil(value) end)

    overrides = options |> Keyword.take([:api_key, :model]) |> Map.new()
    @defaults |> Map.merge(configured) |> Map.merge(overrides)
  end

  ## ── Request ───────────────────────────────────────────────────────

  @doc """
  Build the `/v1/messages` request body.

  Options: `:tools` (registry tool info maps, or entries in OpenAI format),
  `:tool_choice`, `:model`, `:max_tokens`, `:effort`.
  """
  def build_request(config, messages, options) do
    {system, rest} = split_leading_system(messages)
    model = Keyword.get(options, :model, config.model)
    tools = options |> Keyword.get(:tools) |> encode_tools()

    %{
      model: model,
      max_tokens: Keyword.get(options, :max_tokens, config.max_tokens),
      messages: encode_messages(rest),
      # Automatic prompt caching: caches the prefix up to the last block, so
      # each step of a tool loop reads the previous step's prefix from cache
      cache_control: %{type: "ephemeral"}
    }
    |> maybe_put(:system, system && [%{type: "text", text: system}])
    |> maybe_put(:tools, tools)
    |> maybe_put(:tool_choice, tools && encode_tool_choice(Keyword.get(options, :tool_choice)))
    |> maybe_put(:output_config, effort_config(Keyword.get(options, :effort, config.effort)))
    |> maybe_put(:fallbacks, fallbacks(config.fallbacks, model))
  end

  defp post(config, auth, body, options) do
    betas = if Map.has_key?(body, :fallbacks), do: [@fallback_beta], else: []

    req_options =
      [
        json: body,
        headers: request_headers(auth, betas),
        receive_timeout: Keyword.get(options, :timeout, config.timeout),
        # 408/429/5xx, honouring retry-after
        retry: :transient,
        max_retries: 2
      ] ++ Keyword.get(options, :req_options, [])

    case Req.post(config.base_url <> "/v1/messages", req_options) do
      {:ok, %{status: 200, body: response}} -> {:ok, response}
      {:ok, %{status: status, body: response}} -> {:error, {:http_status, status, response}}
      {:error, reason} -> {:error, {:request_failed, reason}}
    end
  end

  defp request_headers(auth, betas) do
    headers = auth ++ [{"anthropic-version", @api_version}]
    if betas == [], do: headers, else: headers ++ [{"anthropic-beta", Enum.join(betas, ",")}]
  end

  # Thinking blocks are bound to the exact history that produced them. When
  # Conversation has pruned or compacted that history, the API answers 400;
  # dropping every thinking block is the documented one-time recovery.
  defp retry_without_thinking({:error, {:http_status, 400, response}} = error, config, auth, body, options) do
    if thinking_binding_error?(response) and has_thinking?(body) do
      Logger.warning("[anthropic] history changed since Claude's earlier reasoning; resending without its thinking blocks")
      post(config, auth, strip_thinking(body), options)
    else
      error
    end
  end

  defp retry_without_thinking(result, _config, _auth, _body, _options), do: result

  defp thinking_binding_error?(response),
    do: error_message(response) =~ ~r/signature.*thinking|thinking.*signature/is

  defp has_thinking?(%{messages: messages}),
    do: Enum.any?(messages, fn msg -> Enum.any?(msg.content, &thinking_block?/1) end)

  defp strip_thinking(body) do
    messages =
      body.messages
      |> Enum.map(fn msg -> %{msg | content: Enum.reject(msg.content, &thinking_block?/1)} end)
      |> Enum.reject(&(&1.content == []))
      |> merge_consecutive()

    %{body | messages: messages}
  end

  defp thinking_block?(block), do: field(block, :type) in ["thinking", "redacted_thinking"]

  defp handle_result({:ok, response}), do: parse_response(response)

  defp handle_result({:error, {:http_status, status, response}}) do
    message = error_message(response)
    Logger.error("Anthropic API error (#{status}): #{message}")
    {:error, "Anthropic API error (#{status}): #{message}"}
  end

  defp handle_result({:error, {:request_failed, reason}}) do
    Logger.error("Anthropic request failed: #{inspect(reason)}")
    {:error, "Request failed: #{inspect(reason)}"}
  end

  ## ── Message encoding ──────────────────────────────────────────────

  # Leading system messages become the top-level `system` field
  defp split_leading_system(messages) do
    {system_msgs, rest} = Enum.split_while(messages, &(field(&1, :role) == "system"))

    system =
      case Enum.map(system_msgs, &text_of/1) |> Enum.reject(&(&1 == "")) do
        [] -> nil
        texts -> Enum.join(texts, "\n\n")
      end

    {system, rest}
  end

  @doc false
  def encode_messages(messages) do
    messages
    |> Enum.flat_map(&encode_message/1)
    |> merge_consecutive()
  end

  defp encode_message(msg) do
    case field(msg, :role) do
      "user" -> wrap("user", encode_user_content(field(msg, :content)))
      "assistant" -> wrap("assistant", encode_assistant_content(msg))
      "tool" -> wrap("user", [encode_tool_result(msg)])
      "system" -> wrap("user", text_blocks("[System note]\n" <> text_of(msg)))
      _ -> []
    end
  end

  defp wrap(_role, []), do: []
  defp wrap(role, content), do: [%{role: role, content: content}]

  defp encode_user_content(content) when is_binary(content), do: text_blocks(content)
  defp encode_user_content(content) when is_list(content), do: Enum.flat_map(content, &encode_block/1)
  defp encode_user_content(_), do: []

  defp encode_block(block) do
    case field(block, :type) do
      "text" -> text_blocks(field(block, :text))
      "image_url" -> [encode_image(field(field(block, :image_url), :url))]
      # Already in Anthropic format (image, document, tool_result, ...)
      _ -> [block]
    end
  end

  defp encode_image("data:" <> rest) do
    [meta, data] = String.split(rest, ",", parts: 2)
    media_type = meta |> String.split(";") |> hd()
    %{type: "image", source: %{type: "base64", media_type: media_type, data: data}}
  end

  defp encode_image(url), do: %{type: "image", source: %{type: "url", url: url}}

  # Claude's own reply goes back exactly as it came; replies from other
  # backends (OpenAI-style `tool_calls`) are converted
  defp encode_assistant_content(msg) do
    case field(msg, :anthropic_content) do
      blocks when is_list(blocks) and blocks != [] ->
        blocks

      _ ->
        text_blocks(text_of(msg)) ++ Enum.map(field(msg, :tool_calls) || [], &encode_tool_call/1)
    end
  end

  defp encode_tool_call(call) do
    function = field(call, :function)

    input =
      case field(function, :arguments) do
        args when is_map(args) -> args
        args when is_binary(args) and args != "" -> Jason.decode!(args)
        _ -> %{}
      end

    %{type: "tool_use", id: field(call, :id), name: field(function, :name), input: input}
  end

  defp encode_tool_result(msg) do
    case field(msg, :tool_call_id) do
      nil -> %{type: "text", text: "Tool result:\n" <> text_of(msg)}
      id -> %{type: "tool_result", tool_use_id: id, content: text_of(msg)}
    end
  end

  # The API wants roles to alternate, and every tool_result for one assistant
  # turn in a single user message, ahead of any other content
  defp merge_consecutive(messages) do
    messages
    |> Enum.chunk_by(& &1.role)
    |> Enum.map(fn [first | _] = run ->
      content = Enum.flat_map(run, & &1.content)
      content = if first.role == "user", do: tool_results_first(content), else: content
      %{role: first.role, content: content}
    end)
  end

  defp tool_results_first(content) do
    {results, rest} = Enum.split_with(content, &(field(&1, :type) == "tool_result"))
    results ++ rest
  end

  defp text_blocks(text) when is_binary(text) and text != "", do: [%{type: "text", text: text}]
  defp text_blocks(_), do: []

  defp text_of(msg) do
    case field(msg, :content) do
      text when is_binary(text) ->
        text

      blocks when is_list(blocks) ->
        blocks |> Enum.filter(&(field(&1, :type) == "text")) |> Enum.map_join("\n", &field(&1, :text))

      _ ->
        ""
    end
  end

  defp encode_tools(none) when none in [nil, []], do: nil

  defp encode_tools(tools) do
    tools
    |> Formatter.to_openai_tools()
    |> Enum.map(fn tool ->
      function = field(tool, :function)

      %{name: field(function, :name), input_schema: field(function, :parameters) || %{type: "object", properties: %{}}}
      |> maybe_put(:description, non_empty(field(function, :description)))
    end)
  end

  defp encode_tool_choice(nil), do: nil
  defp encode_tool_choice("auto"), do: %{type: "auto"}
  defp encode_tool_choice("none"), do: %{type: "none"}
  # Newer models (Claude Opus 5.5, Sonnet 5.5, Fable 5.1+) reject forced tool use
  defp encode_tool_choice("required"), do: %{type: "any"}
  defp encode_tool_choice(choice) when is_map(choice), do: choice

  defp effort_config(nil), do: nil
  defp effort_config(effort), do: %{effort: to_string(effort)}

  defp fallbacks(:auto, model), do: if(model in @fallback_models, do: "default")
  defp fallbacks(false, _model), do: nil
  defp fallbacks(value, _model), do: value

  ## ── Response decoding ─────────────────────────────────────────────

  @doc """
  Parse a `/v1/messages` response body.

  Returns `{:ok, text}`, `{:ok, {:tool_calls, calls, assistant_message}}` (each
  call `%{id, name, arguments: {:ok, map}}`), or `{:error, reason}` for a
  refusal, an empty reply, or a tool call cut off by `max_tokens`.
  """
  def parse_response(%{"content" => content, "stop_reason" => stop_reason} = response) do
    log_usage(response)

    if stop_reason == "refusal" do
      category = get_in(response, ["stop_details", "category"]) || "unspecified"
      {:error, "Claude declined to answer (refusal, category: #{category})"}
    else
      blocks = echoable_blocks(content)
      answer = blocks |> after_last_fallback() |> Enum.filter(&(&1["type"] == "text")) |> Enum.map_join("", & &1["text"])
      tool_uses = Enum.filter(blocks, &(&1["type"] == "tool_use"))

      cond do
        tool_uses != [] and stop_reason == "max_tokens" ->
          {:error, "Claude hit max_tokens in the middle of a tool call; raise :max_tokens"}

        tool_uses != [] ->
          calls = Enum.map(tool_uses, &%{id: &1["id"], name: &1["name"], arguments: {:ok, &1["input"] || %{}}})

          assistant_message = %{
            role: "assistant",
            content: answer,
            # OpenAI shape, so the history still reads right on other backends
            tool_calls: Enum.map(tool_uses, &openai_tool_call/1),
            anthropic_content: blocks
          }

          {:ok, {:tool_calls, calls, assistant_message}}

        answer != "" ->
          if stop_reason == "max_tokens", do: Logger.warning("[anthropic] reply cut off at max_tokens")
          {:ok, answer}

        true ->
          {:error, {:empty_response, stop_reason}}
      end
    end
  end

  def parse_response(body), do: {:error, "Unexpected response format: #{inspect(body)}"}

  # After a refusal fallback, the blocks before the last `fallback` block came
  # from the model that declined: only its text (and the fallback markers,
  # which must stay in place) may be echoed back, and its tool calls don't run
  defp echoable_blocks(content) do
    case last_fallback_index(content) do
      nil ->
        content

      index ->
        {before, rest} = Enum.split(content, index)
        Enum.filter(before, &(&1["type"] in ["text", "fallback"])) ++ rest
    end
  end

  defp after_last_fallback(blocks) do
    case last_fallback_index(blocks) do
      nil -> blocks
      index -> Enum.drop(blocks, index + 1)
    end
  end

  defp last_fallback_index(blocks) do
    blocks
    |> Enum.with_index()
    |> Enum.filter(fn {block, _} -> block["type"] == "fallback" end)
    |> List.last()
    |> case do
      nil -> nil
      {_, index} -> index
    end
  end

  defp openai_tool_call(%{"id" => id, "name" => name} = tool_use) do
    %{
      "id" => id,
      "type" => "function",
      "function" => %{"name" => name, "arguments" => Jason.encode!(tool_use["input"] || %{})}
    }
  end

  defp log_usage(%{"usage" => usage} = response) when is_map(usage) do
    Logger.debug(
      "[anthropic] #{response["model"]}: #{usage["input_tokens"]} in " <>
        "(+#{usage["cache_read_input_tokens"] || 0} cache read, #{usage["cache_creation_input_tokens"] || 0} cache write), " <>
        "#{usage["output_tokens"]} out"
    )
  end

  defp log_usage(_), do: :ok

  defp error_message(%{"error" => %{"message" => message}}), do: message
  defp error_message(body) when is_binary(body), do: body
  defp error_message(body), do: inspect(body)

  ## ── Credentials ───────────────────────────────────────────────────

  defp auth_headers(config) do
    cond do
      key = non_empty(config[:api_key]) ->
        {:ok, [{"x-api-key", key}]}

      key = config.api_key_env && non_empty(System.get_env(config.api_key_env)) ->
        {:ok, [{"x-api-key", key}]}

      token = non_empty(System.get_env("ANTHROPIC_AUTH_TOKEN")) ->
        {:ok, [{"authorization", "Bearer " <> token}]}

      token = ant_token() ->
        {:ok, [{"authorization", "Bearer " <> token}]}

      true ->
        {:error, :missing_api_key}
    end
  end

  defp bearer?(auth), do: List.keymember?(auth, "authorization", 0)

  # Short-lived OAuth token from an `ant auth login` profile. `print-credentials`
  # refreshes it when needed; reused for a few minutes to skip the subprocess.
  defp ant_token do
    now = System.monotonic_time(:millisecond)

    case :persistent_term.get({__MODULE__, :ant_token}, nil) do
      {token, fetched_at} when now - fetched_at < @ant_token_ttl_ms ->
        token

      _ ->
        with exe when is_binary(exe) <- System.find_executable("ant"),
             {out, 0} <- System.cmd(exe, ["auth", "print-credentials", "--access-token"]),
             token when is_binary(token) <- non_empty(String.trim(out)),
             false <- String.contains?(token, [" ", "\n"]) do
          :persistent_term.put({__MODULE__, :ant_token}, {token, now})
          token
        else
          _ -> nil
        end
    end
  rescue
    _ -> nil
  end

  ## ── Helpers ───────────────────────────────────────────────────────

  defp field(map, key) when is_map(map), do: Map.get(map, key, Map.get(map, Atom.to_string(key)))
  defp field(_, _key), do: nil

  defp non_empty(value) when is_binary(value) and value != "", do: value
  defp non_empty(_), do: nil

  defp maybe_put(map, _key, nil), do: map
  defp maybe_put(map, key, value), do: Map.put(map, key, value)
end
