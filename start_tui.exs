#!/usr/bin/env elixir

# Full-screen coding harness (Breeze) with the coding tools.
#
#   mix run start_tui.exs              # default backend (QUICKSILVER_BACKEND)
#   mix run start_tui.exs opus         # any model spec /model accepts:
#   mix run start_tui.exs scx:Kimi-K2.7-Code
#
# Ctrl+C or /exit quits. The line-based chat is still start_chat.exs.

model_opts =
  case System.argv() do
    [] ->
      []

    [spec | _] ->
      case Quicksilver.Models.resolve(spec) do
        {:ok, {backend, model}} ->
          [backend: backend, model: model]

        {:error, reason} ->
          IO.puts(:stderr, reason)
          System.halt(1)
      end
  end

Quicksilver.ContextLib.ElixirCodingAssistant.start_tui(model_opts)
