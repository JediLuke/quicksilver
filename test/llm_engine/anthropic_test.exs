defmodule Quicksilver.LlmEngine.Backends.AnthropicTest do
  # Changes application env and OS env
  use ExUnit.Case, async: false

  alias Quicksilver.LlmEngine
  alias Quicksilver.LlmEngine.Backends.Anthropic

  @tools [
    %{
      name: "read_file",
      description: "Read a file",
      parameters_schema: %{type: "object", properties: %{path: %{type: "string"}}, required: ["path"]}
    }
  ]

  setup do
    original = Application.get_env(:quicksilver, Anthropic)
    Application.put_env(:quicksilver, Anthropic, api_key: "sk-ant-test", model: "claude-opus-5-5")
    on_exit(fn -> Application.put_env(:quicksilver, Anthropic, original) end)
  end

  # Fake Req adapter: reports each outgoing request, replies with the next response
  defp respond_with(responses) do
    test_pid = self()
    Process.put(:responses, List.wrap(responses))

    [
      adapter: fn request ->
        send(test_pid, {:request, request})
        [response | rest] = Process.get(:responses)
        Process.put(:responses, if(rest == [], do: [response], else: rest))
        {request, response}
      end
    ]
  end

  defp reply(content, stop_reason \\ "end_turn") do
    Req.Response.json(%{"model" => "claude-opus-5-5", "content" => content, "stop_reason" => stop_reason})
  end

  defp sent_body(request), do: request.body |> IO.iodata_to_binary() |> Jason.decode!()

  test "is a native tool calling backend" do
    assert LlmEngine.native_tools?(:anthropic)
  end

  describe "build_request/3" do
    test "maps an OpenAI-style tool loop history onto Messages API turns" do
      messages = [
        %{role: "system", content: "Be brief."},
        %{role: "user", content: "Read mix.exs and lib/a.ex"},
        %{
          role: "assistant",
          content: "",
          tool_calls: [
            %{"id" => "c1", "type" => "function", "function" => %{"name" => "read_file", "arguments" => ~s({"path":"mix.exs"})}},
            %{"id" => "c2", "type" => "function", "function" => %{"name" => "read_file", "arguments" => ~s({"path":"lib/a.ex"})}}
          ]
        },
        %{role: "tool", tool_call_id: "c1", content: "defmodule Mix"},
        %{role: "tool", tool_call_id: "c2", content: "defmodule A"},
        %{role: "user", content: [%{type: "text", text: "Images:"}, %{type: "image_url", image_url: %{url: "data:image/png;base64,AAAA"}}]},
        %{role: "system", content: "Stop repeating yourself."}
      ]

      body = Anthropic.build_request(Anthropic.config(), messages, tools: @tools)

      assert body.system == [%{type: "text", text: "Be brief."}]
      assert body.cache_control == %{type: "ephemeral"}
      assert [%{name: "read_file", description: "Read a file", input_schema: %{type: "object"}}] = body.tools
      refute Map.has_key?(body, :temperature)
      refute Map.has_key?(body, :output_config)

      assert [
               %{role: "user", content: [%{type: "text", text: "Read mix.exs and lib/a.ex"}]},
               %{
                 role: "assistant",
                 content: [
                   %{type: "tool_use", id: "c1", name: "read_file", input: %{"path" => "mix.exs"}},
                   %{type: "tool_use", id: "c2", input: %{"path" => "lib/a.ex"}}
                 ]
               },
               # Both results in one user turn, ahead of the images and the note
               %{
                 role: "user",
                 content: [
                   %{type: "tool_result", tool_use_id: "c1", content: "defmodule Mix"},
                   %{type: "tool_result", tool_use_id: "c2", content: "defmodule A"},
                   %{type: "text", text: "Images:"},
                   %{type: "image", source: %{type: "base64", media_type: "image/png", data: "AAAA"}},
                   %{type: "text", text: "[System note]\nStop repeating yourself."}
                 ]
               }
             ] = body.messages
    end

    test "replays Claude's own content blocks unchanged" do
      blocks = [
        %{"type" => "thinking", "thinking" => "", "signature" => "sig"},
        %{"type" => "tool_use", "id" => "t1", "name" => "read_file", "input" => %{"path" => "x"}}
      ]

      messages = [%{role: "user", content: "hi"}, %{role: "assistant", content: "", tool_calls: [], anthropic_content: blocks}]
      assert [_, %{role: "assistant", content: ^blocks}] = Anthropic.build_request(Anthropic.config(), messages, []).messages
    end

    test "sends effort when set, and refusal fallbacks only for models that take them" do
      body = Anthropic.build_request(Anthropic.config(), [%{role: "user", content: "hi"}], effort: "high")
      assert body.output_config == %{effort: "high"}
      assert body.fallbacks == "default"

      body = Anthropic.build_request(Anthropic.config(model: "claude-haiku-4-5"), [%{role: "user", content: "hi"}], [])
      refute Map.has_key?(body, :fallbacks)
      assert body.model == "claude-haiku-4-5"
    end
  end

  describe "complete/2" do
    test "posts to /v1/messages with the key, API version and fallback beta" do
      assert {:ok, "pong"} =
               Anthropic.complete([%{role: "user", content: "ping"}],
                 temperature: 0.7,
                 req_options: respond_with(reply([%{"type" => "text", "text" => "pong"}]))
               )

      assert_received {:request, request}
      assert URI.to_string(request.url) == "https://api.anthropic.com/v1/messages"
      assert Req.Request.get_header(request, "x-api-key") == ["sk-ant-test"]
      assert Req.Request.get_header(request, "anthropic-version") == ["2026-10-21"]
      assert Req.Request.get_header(request, "anthropic-beta") == ["server-side-fallback-2026-07-01"]

      body = sent_body(request)
      assert body["model"] == "claude-opus-5-5"
      assert body["max_tokens"] == 16_000
      refute Map.has_key?(body, "temperature")
    end

    test "returns tool calls with an assistant message that keeps the raw blocks" do
      content = [
        %{"type" => "thinking", "thinking" => "", "signature" => "sig"},
        %{"type" => "text", "text" => "Reading it."},
        %{"type" => "tool_use", "id" => "toolu_1", "name" => "read_file", "input" => %{"path" => "mix.exs"}}
      ]

      assert {:ok, {:tool_calls, [call], message}} =
               Anthropic.complete([%{role: "user", content: "read mix.exs"}],
                 tools: @tools,
                 req_options: respond_with(reply(content, "tool_use"))
               )

      assert call == %{id: "toolu_1", name: "read_file", arguments: {:ok, %{"path" => "mix.exs"}}}
      assert message.content == "Reading it."
      assert message.anthropic_content == content
      assert [%{"id" => "toolu_1", "function" => %{"name" => "read_file", "arguments" => ~s({"path":"mix.exs"})}}] = message.tool_calls
    end

    test "after a refusal fallback, keeps only text from before the switch" do
      content = [
        %{"type" => "thinking", "thinking" => "", "signature" => "a"},
        %{"type" => "text", "text" => "Partial "},
        %{"type" => "tool_use", "id" => "declined", "name" => "read_file", "input" => %{}},
        %{"type" => "fallback", "from" => %{"model" => "claude-opus-5-5"}, "to" => %{"model" => "claude-opus-4-8"}},
        %{"type" => "tool_use", "id" => "toolu_2", "name" => "read_file", "input" => %{"path" => "a"}}
      ]

      assert {:ok, {:tool_calls, [%{id: "toolu_2"}], message}} =
               Anthropic.complete([%{role: "user", content: "x"}], tools: @tools, req_options: respond_with(reply(content, "tool_use")))

      assert Enum.map(message.anthropic_content, & &1["type"]) == ["text", "fallback", "tool_use"]
      assert message.content == ""
    end

    test "reports refusals and tool calls cut off by max_tokens as errors" do
      refusal =
        Req.Response.json(%{"content" => [], "stop_reason" => "refusal", "stop_details" => %{"type" => "refusal", "category" => "cyber"}})

      assert {:error, "Claude declined to answer (refusal, category: cyber)"} =
               Anthropic.complete([%{role: "user", content: "x"}], req_options: respond_with(refusal))

      cut = reply([%{"type" => "tool_use", "id" => "t", "name" => "read_file", "input" => %{}}], "max_tokens")
      assert {:error, "Claude hit max_tokens" <> _} = Anthropic.complete([%{role: "user", content: "x"}], req_options: respond_with(cut))
    end

    test "resends once without thinking blocks when the history was edited under them" do
      history = [
        %{role: "user", content: "read it"},
        %{
          role: "assistant",
          content: "",
          tool_calls: [],
          anthropic_content: [
            %{"type" => "thinking", "thinking" => "", "signature" => "sig"},
            %{"type" => "tool_use", "id" => "t1", "name" => "read_file", "input" => %{}}
          ]
        },
        %{role: "tool", tool_call_id: "t1", content: "[Result cleared — 900 chars]"}
      ]

      rejected =
        Req.Response.json(%Req.Response{status: 400}, %{
          "type" => "error",
          "error" => %{
            "type" => "invalid_request_error",
            "message" => "messages.1.content.0: Invalid `signature` in `thinking` block. The block is bound to a different conversation."
          }
        })

      assert {:ok, "done"} =
               Anthropic.complete(history, req_options: respond_with([rejected, reply([%{"type" => "text", "text" => "done"}])]))

      assert_received {:request, first}
      assert_received {:request, second}
      assert [_, %{"content" => [%{"type" => "thinking"}, _]}, _] = sent_body(first)["messages"]
      assert [_, %{"content" => [%{"type" => "tool_use"}]}, _] = sent_body(second)["messages"]
    end

    test "returns other API errors without retrying" do
      denied = Req.Response.json(%Req.Response{status: 401}, %{"error" => %{"message" => "invalid x-api-key"}})

      assert {:error, "Anthropic API error (401): invalid x-api-key"} =
               Anthropic.complete([%{role: "user", content: "x"}], req_options: respond_with(denied))

      assert_received {:request, _}
      refute_received {:request, _}
    end
  end

  describe "credentials" do
    setup do
      saved = System.get_env("ANTHROPIC_AUTH_TOKEN")
      on_exit(fn -> if saved, do: System.put_env("ANTHROPIC_AUTH_TOKEN", saved), else: System.delete_env("ANTHROPIC_AUTH_TOKEN") end)
    end

    test "falls back to ANTHROPIC_AUTH_TOKEN as a bearer token" do
      Application.put_env(:quicksilver, Anthropic, api_key: nil, api_key_env: "QS_TEST_ANTHROPIC_UNSET")
      System.put_env("ANTHROPIC_AUTH_TOKEN", "oauth-token")

      assert {:ok, "hi"} =
               Anthropic.complete([%{role: "user", content: "x"}], req_options: respond_with(reply([%{"type" => "text", "text" => "hi"}])))

      assert_received {:request, request}
      assert Req.Request.get_header(request, "authorization") == ["Bearer oauth-token"]
      assert Req.Request.get_header(request, "x-api-key") == []
    end
  end
end
