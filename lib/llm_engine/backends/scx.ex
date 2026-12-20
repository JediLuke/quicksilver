defmodule Quicksilver.LlmEngine.Backends.Scx do
  @moduledoc """
  SCX (Southern Cross AI, scx.ai) backend: an `OpenAICompatible` preset for
  api.scx.ai, an Australian-hosted inference API, with native tool calling.

  Stateless module — no GenServer needed. Each call is an independent HTTP request.

  ## Configuration

      config :quicksilver, Quicksilver.LlmEngine.Backends.Scx,
        api_key_env: "SCX_API_KEY",
        model: "GLM-5.3-Flash"

  Accepts every `OpenAICompatible` key; `base_url` defaults to SCX's. Put an
  `api_key` only in `config/dev.secret.exs`, or export `SCX_API_KEY`.

  Model IDs are whatever `GET /v1/models` lists — `mix run scripts/smoke.exs scx`
  prints them. GLM models reason before answering, so `max_tokens` defaults
  higher than the shared 4096.
  """

  @behaviour Quicksilver.LlmEngine.Backend

  alias Quicksilver.LlmEngine.Backends.OpenAICompatible

  @defaults %{
    base_url: "https://api.scx.ai/v1",
    api_key_env: "SCX_API_KEY",
    model: "GLM-5.3-Flash",
    max_tokens: 16_384
  }

  @impl true
  def complete(messages, options \\ []), do: OpenAICompatible.chat(config(), messages, options)

  @impl true
  def health_check(_options \\ []), do: OpenAICompatible.check_models_endpoint(config())

  @impl true
  def native_tools?, do: true

  @doc "Model IDs available to the configured key (`GET /v1/models`)."
  def list_models, do: OpenAICompatible.list_models(config())

  @doc "The effective config: `@defaults` overlaid with the app env (nil values ignored)."
  def config do
    configured =
      (Application.get_env(:quicksilver, __MODULE__) || [])
      |> Map.new()
      |> Map.reject(fn {_key, value} -> is_nil(value) end)

    Map.merge(@defaults, configured)
  end
end
