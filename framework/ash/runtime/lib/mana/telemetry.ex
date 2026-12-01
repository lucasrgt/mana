defmodule Mana.Telemetry do
  @moduledoc """
  Zero-dependency OpenTelemetry OTLP/HTTP JSON tracing for Mana apps.

  Configured from environment variables via `load!/1` (disabled when
  `OTEL_EXPORTER_OTLP_ENDPOINT` is unset). Automatically instruments HTTP
  (`Mana.Telemetry.Plug`), Ecto queries, Oban jobs, outbound `Req` requests,
  and `Mana.Workflow` steps, while propagating W3C `traceparent` headers.
  """

  alias Mana.Telemetry.{Context, Exporter}

  @doc """
  Loads OTLP tracing configuration from environment variables:
  - `OTEL_EXPORTER_OTLP_ENDPOINT` (optional; HTTPS or loopback HTTP; absent disables tracing)
  - `OTEL_SERVICE_NAME` (default `"mana-app"`)
  - `OTEL_EXPORTER_OTLP_HEADERS` (`key=value,key2=value2`)
  - `OTEL_TRACES_SAMPLER_ARG` (`0.0`..`1.0`, default `1.0`)
  """
  def load!(get \\ &System.get_env/1, opts \\ []) do
    default_service = Keyword.get(opts, :service_name, "mana-app")

    case blank_to_nil(get.("OTEL_EXPORTER_OTLP_ENDPOINT")) do
      nil ->
        %{
          mode: :disabled,
          endpoint: nil,
          service_name: blank_to_nil(get.("OTEL_SERVICE_NAME")) || default_service,
          headers: [],
          sample_rate: 1.0
        }

      endpoint ->
        %{
          mode: :otlp,
          endpoint: validate_endpoint!(endpoint),
          service_name: blank_to_nil(get.("OTEL_SERVICE_NAME")) || default_service,
          headers: parse_headers!(get.("OTEL_EXPORTER_OTLP_HEADERS")),
          sample_rate: parse_sample_rate!(get.("OTEL_TRACES_SAMPLER_ARG"))
        }
    end
  end

  @doc "Child spec for the supervision tree (`{Mana.Telemetry, config}`)."
  def child_spec(config) when is_map(config) do
    child_spec(Map.to_list(config))
  end

  def child_spec(opts) when is_list(opts) do
    %{
      id: Keyword.get(opts, :name, Exporter),
      start: {Exporter, :start_link, [opts]}
    }
  end

  @doc """
  Attaches `:telemetry` handlers for Ecto, Oban, outbound `Req` and `Mana.Workflow`.
  Idempotent per `:handler_id` (defaults to `"mana-telemetry"`).
  """
  def attach(opts \\ []) do
    id = Keyword.get(opts, :handler_id, "mana-telemetry")
    exporter = Keyword.get(opts, :exporter, Exporter)
    repo_events = Keyword.get(opts, :repo_events, [])
    repo_event = Keyword.get(opts, :repo_event)
    all_repo_events = if(repo_event, do: [repo_event | repo_events], else: repo_events)

    detach(id)

    events =
      all_repo_events ++
        [
          [:oban, :job, :start],
          [:oban, :job, :stop],
          [:oban, :job, :exception],
          [:req, :request, :stop],
          [:req, :request, :exception],
          [:mana, :workflow, :run, :stop],
          [:mana, :workflow, :run, :exception],
          [:mana, :workflow, :step, :stop],
          [:mana, :workflow, :step, :exception]
        ]

    config = %{exporter: exporter, repo_events: MapSet.new(all_repo_events)}
    :telemetry.attach_many(id, events, &__MODULE__.handle_event/4, config)
  end

  @doc "Detaches previously attached telemetry handlers."
  def detach(id \\ "mana-telemetry") do
    :telemetry.detach(id)
    :ok
  end

  @doc "Returns the current process's W3C `traceparent` header value, or `nil`."
  def traceparent do
    case Context.current() do
      nil -> nil
      ctx -> Context.format_traceparent(ctx)
    end
  end

  @doc """
  Wraps `fun` in a child (or root) OTLP span and exports it when finished.
  """
  def span(name, attrs \\ %{}, fun, opts \\ []) when is_binary(name) and is_function(fun, 0) do
    exporter = Keyword.get(opts, :exporter, Exporter)
    kind = Keyword.get(opts, :kind, :internal)
    parent = Context.current()
    start_ns = System.system_time(:nanosecond)
    start_mono = System.monotonic_time(:nanosecond)

    ctx = %{
      trace_id: (parent && parent.trace_id) || Context.new_trace_id(),
      span_id: Context.new_span_id(),
      parent_span_id: parent && parent.span_id,
      sampled?: if(parent, do: parent.sampled?, else: true)
    }

    Context.push(ctx)

    try do
      result = fun.()
      record_span(exporter, ctx, name, kind, start_ns, start_mono, attrs, :ok)
      result
    rescue
      error ->
        record_span(
          exporter,
          ctx,
          name,
          kind,
          start_ns,
          start_mono,
          attrs,
          {:error, Exception.message(error)}
        )

        reraise error, __STACKTRACE__
    after
      Context.pop()
    end
  end

  @doc """
  Returns a `Req` request step function that injects `traceparent` when a trace
  is active, propagating traces into outbound HTTP calls.
  """
  def req_step(request) when is_map(request) do
    case traceparent() do
      nil ->
        request

      header ->
        headers = Map.get(request, :headers, %{})
        Map.put(request, :headers, Map.put(headers, "traceparent", [header]))
    end
  end

  @doc false
  def handle_event([:oban, :job, :start], _measurements, metadata, _config) do
    parent =
      metadata
      |> get_in([:job, Access.key(:meta), "traceparent"])
      |> Context.parse_traceparent()

    {trace_id, parent_span_id, sampled?} =
      case parent do
        {:ok, p} -> {p.trace_id, p.span_id, p.sampled?}
        :error -> {Context.new_trace_id(), nil, true}
      end

    Context.push(%{
      trace_id: trace_id,
      span_id: Context.new_span_id(),
      parent_span_id: parent_span_id,
      sampled?: sampled?
    })

    :ok
  end

  def handle_event([:oban, :job, event], measurements, metadata, %{exporter: exporter})
      when event in [:stop, :exception] do
    ctx = Context.pop()
    job = Map.get(metadata, :job)

    if ctx && ctx.sampled? && job do
      duration_ns = native_to_ns(Map.get(measurements, :duration, 0))
      end_ns = System.system_time(:nanosecond)

      Exporter.record(
        %{
          trace_id: ctx.trace_id,
          span_id: ctx.span_id,
          parent_span_id: ctx.parent_span_id,
          name: "oban #{job.worker}",
          kind: :consumer,
          start_time_ns: max(0, end_ns - duration_ns),
          end_time_ns: end_ns,
          status: if(event == :exception, do: {:error, exception_message(metadata)}, else: :ok),
          attributes: %{
            "messaging.system" => "oban",
            "messaging.destination.name" => job.queue,
            "oban.worker" => job.worker,
            "oban.attempt" => job.attempt
          }
        },
        exporter
      )
    end

    :ok
  end

  def handle_event([:req, :request, event], measurements, metadata, %{exporter: exporter})
      when event in [:stop, :exception] do
    duration_ns = native_to_ns(Map.get(measurements, :duration, 0))
    req = Map.get(metadata, :request) || %{}
    resp = Map.get(metadata, :response)
    method = req |> Map.get(:method, :get) |> to_string() |> String.upcase()
    host = req |> Map.get(:url) |> extract_host()

    status =
      cond do
        event == :exception ->
          {:error, exception_message(metadata)}

        is_map(resp) and is_integer(resp.status) and resp.status >= 500 ->
          {:error, "HTTP #{resp.status}"}

        true ->
          :ok
      end

    attrs =
      %{"http.request.method" => method, "server.address" => host}
      |> maybe_put("http.response.status_code", is_map(resp) && resp.status)

    record_child_event(exporter, "HTTP #{method} #{host}", :client, duration_ns, attrs, status)
  end

  def handle_event([:mana, :workflow, scope, event], measurements, metadata, %{exporter: exporter})
      when scope in [:run, :step] and event in [:stop, :exception] do
    duration_ns = native_to_ns(Map.get(measurements, :duration, 0))
    name = workflow_span_name(scope, metadata)
    status = if(event == :exception, do: {:error, exception_message(metadata)}, else: :ok)

    attrs =
      %{"workflow.name" => Map.get(metadata, :workflow, "")}
      |> maybe_put("workflow.step_key", Map.get(metadata, :step_key))

    record_child_event(exporter, name, :internal, duration_ns, attrs, status)
  end

  def handle_event(event, measurements, metadata, %{exporter: exporter, repo_events: repo_events}) do
    if MapSet.member?(repo_events, event) do
      duration_ns = native_to_ns(Map.get(measurements, :total_time, 0))
      source = Map.get(metadata, :source) || "sql"

      status =
        if match?({:error, _}, Map.get(metadata, :result)), do: {:error, "db_error"}, else: :ok

      record_child_event(
        exporter,
        "db #{source}",
        :client,
        duration_ns,
        %{"db.system" => "postgresql", "db.sql.table" => source},
        status
      )
    end

    :ok
  end

  defp record_child_event(exporter, name, kind, duration_ns, attrs, status) do
    case Context.current() do
      %{sampled?: true} = parent ->
        end_ns = System.system_time(:nanosecond)

        Exporter.record(
          %{
            trace_id: parent.trace_id,
            span_id: Context.new_span_id(),
            parent_span_id: parent.span_id,
            name: name,
            kind: kind,
            start_time_ns: max(0, end_ns - duration_ns),
            end_time_ns: end_ns,
            status: status,
            attributes: attrs
          },
          exporter
        )

      _ ->
        :ok
    end
  end

  defp record_span(
         exporter,
         %{sampled?: true} = ctx,
         name,
         kind,
         start_ns,
         start_mono,
         attrs,
         status
       ) do
    duration_ns = max(0, System.monotonic_time(:nanosecond) - start_mono)

    Exporter.record(
      %{
        trace_id: ctx.trace_id,
        span_id: ctx.span_id,
        parent_span_id: ctx.parent_span_id,
        name: name,
        kind: kind,
        start_time_ns: start_ns,
        end_time_ns: start_ns + duration_ns,
        status: status,
        attributes: attrs
      },
      exporter
    )
  end

  defp record_span(_, _, _, _, _, _, _, _), do: :ok

  defp workflow_span_name(:run, %{workflow: wf}), do: "workflow #{wf}"
  defp workflow_span_name(:step, %{workflow: wf, step_key: key}), do: "workflow.step #{wf}.#{key}"
  defp workflow_span_name(scope, _), do: "workflow.#{scope}"

  defp extract_host(%URI{host: host}) when is_binary(host), do: host
  defp extract_host(url) when is_binary(url), do: URI.parse(url).host || "unknown"
  defp extract_host(_), do: "unknown"

  defp exception_message(%{reason: reason}) when is_exception(reason),
    do: Exception.message(reason)

  defp exception_message(%{reason: reason}), do: inspect(reason)
  defp exception_message(_), do: "exception"

  defp native_to_ns(native) when is_integer(native),
    do: System.convert_time_unit(max(0, native), :native, :nanosecond)

  defp native_to_ns(_), do: 0

  defp maybe_put(map, _key, nil), do: map
  defp maybe_put(map, _key, false), do: map
  defp maybe_put(map, key, value), do: Map.put(map, key, value)

  defp validate_endpoint!(endpoint) do
    uri = URI.parse(endpoint)

    valid? =
      uri.scheme in ["http", "https"] and is_binary(uri.host) and uri.host != "" and
        is_nil(uri.userinfo) and
        (uri.scheme == "https" or uri.host in ["localhost", "127.0.0.1", "::1"])

    if valid?,
      do: endpoint,
      else: raise(ArgumentError, "Invalid telemetry setting: OTEL_EXPORTER_OTLP_ENDPOINT")
  end

  defp parse_headers!(nil), do: []
  defp parse_headers!(""), do: []

  defp parse_headers!(raw) when is_binary(raw) do
    raw
    |> String.split(",", trim: true)
    |> Enum.map(&parse_header_pair!/1)
  end

  defp parse_header_pair!(pair) do
    case String.split(pair, "=", parts: 2) do
      [k, v] ->
        k = String.trim(k)
        v = String.trim(v)

        if k == "" or v == "",
          do: raise(ArgumentError, "Invalid telemetry setting: OTEL_EXPORTER_OTLP_HEADERS")

        {k, v}

      _ ->
        raise ArgumentError, "Invalid telemetry setting: OTEL_EXPORTER_OTLP_HEADERS"
    end
  end

  defp parse_sample_rate!(nil), do: 1.0
  defp parse_sample_rate!(""), do: 1.0

  defp parse_sample_rate!(raw) when is_binary(raw) do
    case Float.parse(raw) do
      {val, ""} when val >= 0.0 and val <= 1.0 -> val
      _ -> raise ArgumentError, "Invalid telemetry setting: OTEL_TRACES_SAMPLER_ARG"
    end
  end

  defp blank_to_nil(nil), do: nil

  defp blank_to_nil(val) when is_binary(val) do
    case String.trim(val) do
      "" -> nil
      trimmed -> trimmed
    end
  end
end
