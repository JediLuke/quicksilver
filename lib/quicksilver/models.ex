defmodule Quicksilver.Models do
  @moduledoc """
  The model catalog: short aliases for the models worth switching between, in
  the spirit of Claude Code's `/model opus`.

  A model spec is one of:

    * an alias from the catalog - `"opus"`, `"glm"`, `"local"`
    * `"backend:model"` - `"anthropic:claude-opus-4-8"`, `"scx:Kimi-K3"`
    * a bare backend name - `"scx"` (its configured default model)
    * a model ID that appears in the catalog - `"claude-opus-5-5"`

  The catalog is `config :quicksilver, :models, [...]`, a list of
  `{alias, backend, model, description}` tuples (`model` nil means the
  backend's configured default). Without that key, `default_catalog/0` applies.
  """

  alias Quicksilver.LlmEngine

  @type entry :: %{alias: String.t(), backend: atom(), model: String.t() | nil, description: String.t()}

  @default_catalog [
    {"opus", :anthropic, "claude-opus-5-5", "Claude Opus 5.5 - strongest for coding ($4 / $20 per MTok)"},
    {"sonnet", :anthropic, "claude-sonnet-5-5", "Claude Sonnet 5.5 - fast, capable ($2 / $10)"},
    {"haiku", :anthropic, "claude-haiku-5-5", "Claude Haiku 5.5 - fastest, cheapest Claude ($0.10 / $0.50)"},
    {"glm", :scx, "GLM-5.3-Flash", "SCX GLM-5.3-Flash - Australian-hosted (A$0.20 / A$0.60)"},
    {"kimi", :scx, "Kimi-K2.7-Code", "SCX Kimi-K2.7-Code - coding-tuned (A$1.29 / A$5.35)"},
    {"deepseek", :scx, "DeepSeek-V4.1-flash", "SCX DeepSeek-V4.1-flash (A$0.48 / A$1.92)"},
    {"qwen", :scx, "Qwen3.8-Max", "SCX Qwen3.8-Max (A$2.64 / A$7.99)"},
    {"local", :llama_cpp, nil, "Local llama.cpp server - whatever model it has loaded"}
  ]

  @doc "The built-in catalog, used when `config :quicksilver, :models` is unset."
  def default_catalog, do: Enum.map(@default_catalog, &to_entry/1)

  @doc "The configured catalog."
  @spec catalog() :: [entry()]
  def catalog do
    case Application.get_env(:quicksilver, :models) do
      nil -> default_catalog()
      entries -> Enum.map(entries, &to_entry/1)
    end
  end

  @doc """
  Resolve a model spec to `{:ok, {backend, model}}`. `model` is nil when the
  backend's configured default applies.
  """
  @spec resolve(String.t()) :: {:ok, {atom(), String.t() | nil}} | {:error, String.t()}
  def resolve(spec) when is_binary(spec) do
    spec = String.trim(spec)
    catalog = catalog()

    cond do
      entry = Enum.find(catalog, &(String.downcase(&1.alias) == String.downcase(spec))) ->
        {:ok, {entry.backend, entry.model}}

      entry = Enum.find(catalog, &(&1.model == spec)) ->
        {:ok, {entry.backend, entry.model}}

      backend = find_backend(spec) ->
        {:ok, {backend, nil}}

      String.contains?(spec, ":") ->
        [backend_name, model] = String.split(spec, ":", parts: 2)

        case find_backend(backend_name) do
          nil -> {:error, "unknown backend #{inspect(backend_name)}; known: #{backend_names()}"}
          backend -> {:ok, {backend, non_empty(model)}}
        end

      true ->
        {:error, "unknown model #{inspect(spec)}: use an alias (#{Enum.map_join(catalog, ", ", & &1.alias)}) or backend:model"}
    end
  end

  @doc """
  Check that `backend` is reachable and serves `model`. Backends that can't
  list their models are taken at their word. A short alias such as
  `claude-haiku-4-5` matches the dated ID it stands for.
  """
  @spec check(atom(), String.t() | nil) :: :ok | {:error, String.t()}
  def check(backend, model) do
    with :ok <- health(backend) do
      case {model, LlmEngine.list_models(backend)} do
        {nil, _} ->
          :ok

        {model, {:ok, ids}} ->
          if Enum.any?(ids, &(&1 == model or String.starts_with?(&1, model <> "-"))),
            do: :ok,
            else: {:error, "#{backend} doesn't serve #{model} - `models #{backend}` lists what it does"}

        {_model, _not_listable} ->
          :ok
      end
    end
  end

  defp health(backend) do
    case LlmEngine.health_check(backend: backend) do
      :ok -> :ok
      {:error, reason} -> {:error, "#{backend} isn't ready: #{inspect(reason)}"}
    end
  end

  @doc "The model a backend uses when none is chosen, from its config."
  @spec default_model(atom()) :: String.t() | nil
  def default_model(backend) do
    module = LlmEngine.resolve_backend(backend)

    config =
      if Code.ensure_loaded?(module) and function_exported?(module, :config, 0),
        do: module.config(),
        else: Application.get_env(:quicksilver, module) || []

    config[:model]
  end

  @doc "A display label: `backend:model`, falling back to the backend's default model."
  @spec label(atom(), String.t() | nil) :: String.t()
  def label(backend, model) do
    case model || default_model(backend) do
      nil -> to_string(backend)
      model -> "#{backend}:#{model}"
    end
  end

  defp find_backend(name), do: Enum.find(LlmEngine.available_backends(), &(Atom.to_string(&1) == name))

  defp backend_names, do: Enum.map_join(LlmEngine.available_backends(), ", ", &Atom.to_string/1)

  defp to_entry({alias_name, backend, model, description}),
    do: %{alias: alias_name, backend: backend, model: model, description: description}

  defp to_entry({alias_name, backend, model}), do: to_entry({alias_name, backend, model, ""})

  defp non_empty(""), do: nil
  defp non_empty(value), do: value
end
