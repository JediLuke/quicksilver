defmodule Quicksilver.ModelsTest do
  # Changes application env and registers a process name
  use ExUnit.Case, async: false

  alias Quicksilver.{Conversation, Models}

  defmodule EchoBackend do
    @behaviour Quicksilver.LlmEngine.Backend

    @impl true
    def complete(_messages, options) do
      send(:models_test, {:options, options})
      {:ok, "ok"}
    end

    @impl true
    def health_check(_options \\ []), do: :ok
  end

  setup do
    original = Application.get_env(:quicksilver, :models)
    on_exit(fn -> Application.put_env(:quicksilver, :models, original) end)
  end

  describe "resolve/1" do
    test "takes aliases (any case), catalog model IDs, backend:model and bare backends" do
      assert Models.resolve("opus") == {:ok, {:anthropic, "claude-opus-5-5"}}
      assert Models.resolve("GLM") == {:ok, {:scx, "GLM-5.3-Flash"}}
      assert Models.resolve("claude-haiku-5-5") == {:ok, {:anthropic, "claude-haiku-5-5"}}
      assert Models.resolve("scx:Kimi-K3") == {:ok, {:scx, "Kimi-K3"}}
      assert Models.resolve("scx") == {:ok, {:scx, nil}}
      assert Models.resolve("local") == {:ok, {:llama_cpp, nil}}
    end

    test "explains what it accepts when nothing matches" do
      assert {:error, "unknown model \"gpt-9\"" <> _} = Models.resolve("gpt-9")
      assert {:error, "unknown backend \"nope\"" <> _} = Models.resolve("nope:x")
    end

    test "uses the configured catalog when there is one" do
      Application.put_env(:quicksilver, :models, [{"fast", :scx, "GLM-5.3-Flash", "cheap"}])
      assert Models.resolve("fast") == {:ok, {:scx, "GLM-5.3-Flash"}}
      assert {:error, _} = Models.resolve("opus")
    end
  end

  describe "Conversation model switching" do
    setup do
      Process.register(self(), :models_test)
      :ok
    end

    test "sends the chosen model with every request" do
      ctx = Conversation.new(backend: EchoBackend, model: "m1")
      assert {:ok, "ok", ctx} = Conversation.send(ctx, "hi")
      assert_receive {:options, options}
      assert options[:model] == "m1"

      ctx = Conversation.set_model(ctx, EchoBackend, nil)
      assert {:ok, "ok", _ctx} = Conversation.send(ctx, "again")
      assert_receive {:options, options}
      refute Keyword.has_key?(options, :model)
    end

    test "keeps the history and drops backend state when the backend changes" do
      ctx = %{Conversation.new(backend: EchoBackend, history: [%{role: "user", content: "hi"}]) | backend_state: %{session_id: "s"}}

      same = Conversation.set_model(ctx, EchoBackend, "m2")
      assert same.backend_state == %{session_id: "s"}

      switched = Conversation.set_model(ctx, :scx, "GLM-5.3-Flash")
      assert {switched.backend, switched.model, switched.backend_state} == {:scx, "GLM-5.3-Flash", %{}}
      assert switched.history == ctx.history
    end
  end
end
