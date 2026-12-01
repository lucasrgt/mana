defmodule Mana.Telemetry.Context do
  @moduledoc "W3C Trace Context (`traceparent`) parsing, formatting and per-process span stack."

  @stack_key :mana_telemetry_span_stack
  @traceparent_regex ~r/\A00-([0-9a-f]{32})-([0-9a-f]{16})-([0-9a-f]{2})\z/

  @doc "Generates a 16-byte lowercase hex W3C trace id."
  def new_trace_id, do: 16 |> :crypto.strong_rand_bytes() |> Base.encode16(case: :lower)

  @doc "Generates an 8-byte lowercase hex W3C span id."
  def new_span_id, do: 8 |> :crypto.strong_rand_bytes() |> Base.encode16(case: :lower)

  @doc "Parses a W3C `traceparent` header string."
  def parse_traceparent(value) when is_binary(value) do
    case Regex.run(@traceparent_regex, value |> String.trim() |> String.downcase()) do
      [_, trace_id, span_id, flags]
      when trace_id != "00000000000000000000000000000000" and span_id != "0000000000000000" ->
        {:ok, %{trace_id: trace_id, span_id: span_id, sampled?: flags == "01"}}

      _ ->
        :error
    end
  end

  def parse_traceparent(_), do: :error

  @doc "Formats a span context map as a W3C `traceparent` header."
  def format_traceparent(%{trace_id: trace_id, span_id: span_id} = ctx) do
    flags = if Map.get(ctx, :sampled?, true), do: "01", else: "00"
    "00-#{trace_id}-#{span_id}-#{flags}"
  end

  @doc "Returns the active span context for the current process, or `nil`."
  def current do
    case Process.get(@stack_key, []) do
      [head | _] -> head
      [] -> nil
    end
  end

  @doc "Pushes a span onto the current process stack and updates Logger metadata."
  def push(%{trace_id: trace_id, span_id: span_id} = span) do
    stack = Process.get(@stack_key, [])
    Process.put(@stack_key, [span | stack])
    :logger.update_process_metadata(%{trace_id: trace_id, span_id: span_id})
    span
  end

  @doc "Pops the top span from the current process stack and restores Logger metadata."
  def pop do
    case Process.get(@stack_key, []) do
      [head | rest] ->
        if rest == [], do: Process.delete(@stack_key), else: Process.put(@stack_key, rest)
        restore_logger_metadata(rest)
        head

      [] ->
        nil
    end
  end

  @doc "Clears the current process span stack."
  def clear do
    Process.delete(@stack_key)
    restore_logger_metadata([])
    :ok
  end

  defp restore_logger_metadata([%{trace_id: trace_id, span_id: span_id} | _]) do
    :logger.update_process_metadata(%{trace_id: trace_id, span_id: span_id})
  end

  defp restore_logger_metadata([]) do
    case :logger.get_process_metadata() do
      %{} = meta ->
        :logger.set_process_metadata(Map.drop(meta, [:trace_id, :span_id]))

      _ ->
        :ok
    end
  end
end
