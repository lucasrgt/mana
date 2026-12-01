defmodule Mana.Telemetry.Exporter do
  @moduledoc """
  Bounded batching OTLP/HTTP JSON span exporter (`POST <endpoint>/v1/traces`).
  Drops oldest spans on saturation so an unreachable collector never grows memory.
  """
  use GenServer

  require Logger

  @default_name __MODULE__
  @default_batch_size 128
  @default_max_queue 2048
  @default_flush_ms 5_000
  @default_timeout_ms 5_000

  def start_link(opts) do
    name = Keyword.get(opts, :name, @default_name)
    GenServer.start_link(__MODULE__, opts, name: name)
  end

  @doc "Enqueues a completed span map if the exporter process is running."
  def record(span, name \\ @default_name) when is_map(span) do
    if Process.whereis(name) do
      GenServer.cast(name, {:record, span})
    end

    :ok
  end

  @doc "Synchronously flushes all buffered spans."
  def flush(name \\ @default_name, timeout \\ 10_000) do
    if Process.whereis(name) do
      GenServer.call(name, :flush, timeout)
    else
      :ok
    end
  end

  @doc "Builds an OTLP/HTTP JSON payload map from `service_name` and `spans`."
  def encode_payload(service_name, spans) do
    %{
      "resourceSpans" => [
        %{
          "resource" => %{
            "attributes" => [
              %{"key" => "service.name", "value" => %{"stringValue" => to_string(service_name)}}
            ]
          },
          "scopeSpans" => [
            %{
              "scope" => %{"name" => "mana.telemetry", "version" => "0.1.0"},
              "spans" => Enum.map(spans, &format_span/1)
            }
          ]
        }
      ]
    }
  end

  @impl true
  def init(opts) do
    Process.flag(:trap_exit, true)
    flush_ms = Keyword.get(opts, :flush_interval_ms, @default_flush_ms)

    state = %{
      mode: Keyword.get(opts, :mode, :disabled),
      endpoint: Keyword.get(opts, :endpoint),
      service_name: Keyword.get(opts, :service_name, "mana-app"),
      headers: Keyword.get(opts, :headers, []),
      transport: Keyword.get(opts, :transport),
      batch_size: Keyword.get(opts, :max_batch_size, @default_batch_size),
      max_queue: Keyword.get(opts, :max_queue_size, @default_max_queue),
      flush_ms: flush_ms,
      timeout_ms: Keyword.get(opts, :timeout_ms, @default_timeout_ms),
      buffer: [],
      count: 0
    }

    schedule_flush(state)
    {:ok, state}
  end

  @impl true
  def handle_cast({:record, _span}, %{mode: :disabled} = state), do: {:noreply, state}

  def handle_cast({:record, span}, state) do
    {buffer, count} = append_bounded(state.buffer, state.count, span, state.max_queue)
    state = %{state | buffer: buffer, count: count}

    if state.count >= state.batch_size do
      {:noreply, do_flush(state)}
    else
      {:noreply, state}
    end
  end

  @impl true
  def handle_call(:flush, _from, state) do
    {:reply, :ok, do_flush(state)}
  end

  @impl true
  def handle_info(:flush, state) do
    state = do_flush(state)
    schedule_flush(state)
    {:noreply, state}
  end

  @impl true
  def terminate(_reason, state) do
    _ = do_flush(state)
    :ok
  end

  defp append_bounded(buffer, count, span, max_queue) when count >= max_queue do
    {[span | Enum.drop(buffer, -1)], max_queue}
  end

  defp append_bounded(buffer, count, span, _max_queue) do
    {[span | buffer], count + 1}
  end

  defp schedule_flush(%{mode: :otlp, flush_ms: ms}) when is_integer(ms) and ms > 0 do
    Process.send_after(self(), :flush, ms)
  end

  defp schedule_flush(_), do: :ok

  defp do_flush(%{count: 0} = state), do: state
  defp do_flush(%{mode: :disabled} = state), do: %{state | buffer: [], count: 0}

  defp do_flush(state) do
    spans = Enum.reverse(state.buffer)
    payload = encode_payload(state.service_name, spans)
    deliver(state, payload)
    %{state | buffer: [], count: 0}
  end

  defp deliver(%{transport: transport}, payload) when is_function(transport, 1) do
    transport.(payload)
    :ok
  end

  defp deliver(%{endpoint: endpoint, headers: headers, timeout_ms: timeout_ms}, payload)
       when is_binary(endpoint) do
    url = traces_url(endpoint)
    body = payload |> :json.encode() |> IO.iodata_to_binary()

    req_headers =
      Enum.map(headers, fn {k, v} -> {String.to_charlist(k), String.to_charlist(v)} end)

    http_opts = [timeout: timeout_ms, connect_timeout: min(timeout_ms, 3_000)] ++ ssl_opts(url)

    case :httpc.request(
           :post,
           {String.to_charlist(url), req_headers, ~c"application/json", body},
           http_opts,
           body_format: :binary
         ) do
      {:ok, {{_, status, _}, _, _}} when status in 200..299 ->
        :ok

      {:ok, {{_, status, _}, _, _}} ->
        Logger.warning("Mana.Telemetry OTLP export rejected with HTTP #{status}")
        :ok

      {:error, reason} ->
        Logger.warning("Mana.Telemetry OTLP export failed: #{inspect(reason)}")
        :ok
    end
  end

  defp deliver(_, _), do: :ok

  defp traces_url(endpoint) do
    trimmed = String.trim_trailing(endpoint, "/")
    if String.ends_with?(trimmed, "/v1/traces"), do: trimmed, else: trimmed <> "/v1/traces"
  end

  defp ssl_opts("https://" <> _ = url) do
    host = url |> URI.parse() |> Map.get(:host, "") |> String.to_charlist()

    [
      ssl: [
        verify: :verify_peer,
        cacerts: :public_key.cacerts_get(),
        depth: 10,
        server_name_indication: host,
        customize_hostname_check: [match_fun: :public_key.pkix_verify_hostname_match_fun(:https)]
      ]
    ]
  end

  defp ssl_opts(_), do: []

  defp format_span(span) do
    base = %{
      "traceId" => span.trace_id,
      "spanId" => span.span_id,
      "name" => to_string(span.name),
      "kind" => span_kind(Map.get(span, :kind, :internal)),
      "startTimeUnixNano" => Integer.to_string(span.start_time_ns),
      "endTimeUnixNano" => Integer.to_string(span.end_time_ns),
      "attributes" => format_attributes(Map.get(span, :attributes, %{})),
      "status" => encode_status(Map.get(span, :status, :ok))
    }

    case Map.get(span, :parent_span_id) do
      nil -> base
      parent -> Map.put(base, "parentSpanId", parent)
    end
  end

  defp span_kind(:internal), do: 1
  defp span_kind(:server), do: 2
  defp span_kind(:client), do: 3
  defp span_kind(:producer), do: 4
  defp span_kind(:consumer), do: 5
  defp span_kind(_), do: 1

  defp encode_status(:ok), do: %{"code" => 1}
  defp encode_status({:error, message}), do: %{"code" => 2, "message" => to_string(message)}
  defp encode_status(:error), do: %{"code" => 2}

  defp format_attributes(attrs) do
    Enum.map(attrs, fn {k, v} -> %{"key" => to_string(k), "value" => attr_value(v)} end)
  end

  defp attr_value(v) when is_boolean(v), do: %{"boolValue" => v}
  defp attr_value(v) when is_integer(v), do: %{"intValue" => Integer.to_string(v)}
  defp attr_value(v) when is_float(v), do: %{"doubleValue" => v}
  defp attr_value(v), do: %{"stringValue" => to_string(v)}
end
