defmodule Quicksilver.LlmEngine.Backends.ScxTest do
  # Changes application env
  use ExUnit.Case, async: false

  alias Quicksilver.LlmEngine
  alias Quicksilver.LlmEngine.Backends.Scx

  setup do
    original = Application.get_env(:quicksilver, Scx)
    on_exit(fn -> Application.put_env(:quicksilver, Scx, original) end)
  end

  test "resolves :scx and uses native tool calling" do
    assert LlmEngine.resolve_backend(:scx) == Scx
    assert LlmEngine.native_tools?(:scx)
  end

  test "defaults to api.scx.ai with SCX_API_KEY, and app env overrides non-nil keys" do
    Application.put_env(:quicksilver, Scx, model: "GLM-5.3", api_key: nil)
    config = Scx.config()

    assert config.base_url == "https://api.scx.ai/v1"
    assert config.api_key_env == "SCX_API_KEY"
    assert config.model == "GLM-5.3"
    refute Map.has_key?(config, :api_key)
  end

  test "complete/2 posts an OpenAI-format request to SCX" do
    Application.put_env(:quicksilver, Scx, api_key: "sk-scx-test", model: "GLM-5.3-Flash")
    test_pid = self()

    adapter = fn request ->
      send(test_pid, {:request, request})
      body = %{"choices" => [%{"message" => %{"role" => "assistant", "content" => "pong"}}]}
      {request, Req.Response.json(body)}
    end

    assert {:ok, "pong"} =
             Scx.complete([%{role: "user", content: "ping"}], req_options: [adapter: adapter])

    assert_received {:request, request}
    assert URI.to_string(request.url) == "https://api.scx.ai/v1/chat/completions"
    assert Req.Request.get_header(request, "authorization") == ["Bearer sk-scx-test"]

    body = request.body |> IO.iodata_to_binary() |> Jason.decode!()
    assert body["model"] == "GLM-5.3-Flash"
    assert body["max_tokens"] == 16_384
  end
end
