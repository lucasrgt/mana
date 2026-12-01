defmodule Mana.Telemetry.Plug do
  @moduledoc """
  Plug that establishes W3C Trace Context (`traceparent`), populates Logger
  metadata (`trace_id`, `span_id`), and exports an OTLP server span per request.
  """
  import Plug.Conn

  alias Mana.Telemetry.{Context, Exporter}

  def init(opts) do
    %{
      exporter: Keyword.get(opts, :exporter, Exporter),
      sample_rate: Keyword.get(opts, :sample_rate, 1.0),
      ignore_paths:
        MapSet.new(
          Keyword.get(opts, :ignore_paths, ["/healthz", "/livez", "/readyz", "/metrics"])
        )
    }
  end

  def call(conn, config) do
    if MapSet.member?(config.ignore_paths, conn.request_path) do
      conn
    else
      trace_request(conn, config)
    end
  end

  defp trace_request(conn, config) do
    parent =
      conn
      |> get_req_header("traceparent")
      |> List.first()
      |> Context.parse_traceparent()

    {trace_id, parent_span_id, sampled?} = resolve_trace(parent, config.sample_rate)
    span_id = Context.new_span_id()
    start_ns = System.system_time(:nanosecond)
    start_mono = System.monotonic_time(:nanosecond)

    ctx = %{
      trace_id: trace_id,
      span_id: span_id,
      parent_span_id: parent_span_id,
      sampled?: sampled?
    }

    Context.push(ctx)

    conn
    |> put_resp_header("traceparent", Context.format_traceparent(ctx))
    |> register_before_send(fn resp_conn ->
      finish_request(resp_conn, ctx, start_ns, start_mono, config.exporter)
      resp_conn
    end)
  end

  defp resolve_trace({:ok, %{trace_id: trace_id, span_id: parent_id, sampled?: sampled?}}, _rate) do
    {trace_id, parent_id, sampled?}
  end

  defp resolve_trace(:error, sample_rate) do
    {Context.new_trace_id(), nil, sample_rate >= 1.0 or :rand.uniform() <= sample_rate}
  end

  defp finish_request(conn, ctx, start_ns, start_mono, exporter) do
    _ = Context.pop()

    if ctx.sampled? do
      duration_ns = max(0, System.monotonic_time(:nanosecond) - start_mono)

      status =
        if is_integer(conn.status) and conn.status >= 500,
          do: {:error, "HTTP #{conn.status}"},
          else: :ok

      Exporter.record(
        %{
          trace_id: ctx.trace_id,
          span_id: ctx.span_id,
          parent_span_id: ctx.parent_span_id,
          name: "#{conn.method} #{conn.request_path}",
          kind: :server,
          start_time_ns: start_ns,
          end_time_ns: start_ns + duration_ns,
          status: status,
          attributes: %{
            "http.request.method" => conn.method,
            "url.path" => conn.request_path,
            "http.response.status_code" => conn.status || 200
          }
        },
        exporter
      )
    end
  end
end
