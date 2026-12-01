defmodule Mana.TelemetryTest do
  use ExUnit.Case, async: false
  import Plug.Conn
  import Plug.Test

  alias Mana.Telemetry
  alias Mana.Telemetry.{Context, Exporter}
  alias Mana.Telemetry.Plug, as: TelemetryPlug

  setup do
    Context.clear()
    on_exit(fn -> Context.clear() end)
    :ok
  end

  test "load!/1 disables tracing when OTEL_EXPORTER_OTLP_ENDPOINT is absent and validates when set" do
    disabled = Telemetry.load!(fn _ -> nil end, service_name: "lucro-api")
    assert disabled.mode == :disabled
    assert disabled.service_name == "lucro-api"

    env = %{
      "OTEL_EXPORTER_OTLP_ENDPOINT" => "https://otlp.example.com",
      "OTEL_SERVICE_NAME" => "hostpoint-api",
      "OTEL_EXPORTER_OTLP_HEADERS" => "Authorization=Bearer test123,X-Tenant=br",
      "OTEL_TRACES_SAMPLER_ARG" => "0.5"
    }

    enabled = Telemetry.load!(&Map.get(env, &1))
    assert enabled.mode == :otlp
    assert enabled.endpoint == "https://otlp.example.com"
    assert enabled.service_name == "hostpoint-api"
    assert enabled.headers == [{"Authorization", "Bearer test123"}, {"X-Tenant", "br"}]
    assert enabled.sample_rate == 0.5

    assert_raise ArgumentError, ~r/OTEL_EXPORTER_OTLP_ENDPOINT/, fn ->
      Telemetry.load!(fn
        "OTEL_EXPORTER_OTLP_ENDPOINT" -> "http://insecure.example.com"
        _ -> nil
      end)
    end
  end

  test "Plug propagates W3C traceparent, sets Logger metadata, and exports OTLP HTTP + child Ecto/Req/Workflow spans" do
    parent_pid = self()
    exporter_name = :"exporter_#{System.unique_integer([:positive])}"
    handler_id = "test-handler-#{System.unique_integer([:positive])}"

    start_supervised!(
      {Telemetry,
       name: exporter_name,
       mode: :otlp,
       service_name: "test-service",
       flush_interval_ms: 60_000,
       transport: fn payload -> send(parent_pid, {:otlp, payload}) end}
    )

    :ok =
      Telemetry.attach(
        handler_id: handler_id,
        exporter: exporter_name,
        repo_event: [:test_app, :repo, :query]
      )

    on_exit(fn -> Telemetry.detach(handler_id) end)

    incoming_trace = "0af7651916cd43dd8448eb211c80319c"
    incoming_parent = "b7ad6b7169203331"
    opts = TelemetryPlug.init(exporter: exporter_name, sample_rate: 1.0)

    conn =
      conn(:post, "/api/billing/save-offer")
      |> put_req_header("traceparent", "00-#{incoming_trace}-#{incoming_parent}-01")
      |> TelemetryPlug.call(opts)

    assert Logger.metadata()[:trace_id] == incoming_trace
    assert String.starts_with?(Telemetry.traceparent(), "00-#{incoming_trace}-")

    # Outbound Req header injection
    req = Telemetry.req_step(%{headers: %{}})
    assert [injected] = req.headers["traceparent"]
    assert String.starts_with?(injected, "00-#{incoming_trace}-")

    # Simulate child Ecto, Req, Workflow and manual spans inside the HTTP request
    :telemetry.execute([:test_app, :repo, :query], %{total_time: 1000}, %{
      source: "users",
      result: {:ok, %{}}
    })

    :telemetry.execute([:req, :request, :stop], %{duration: 2000}, %{
      request: %{method: :post, url: URI.parse("https://api.stripe.com/v1/credits")},
      response: %{status: 200}
    })

    :telemetry.execute([:mana, :workflow, :step, :stop], %{duration: 500}, %{
      workflow: "TrialWorkflow",
      step_key: "welcome"
    })

    result =
      Telemetry.span("billing.apply_save_offer", %{plan: "pro"}, fn -> :applied end,
        exporter: exporter_name
      )

    assert result == :applied

    conn = send_resp(conn, 200, "ok")
    assert [resp_tp] = get_resp_header(conn, "traceparent")
    assert String.starts_with?(resp_tp, "00-#{incoming_trace}-")

    assert :ok == Exporter.flush(exporter_name)
    assert_receive {:otlp, payload}

    [%{"resource" => resource, "scopeSpans" => [%{"spans" => spans}]}] = payload["resourceSpans"]

    assert %{"key" => "service.name", "value" => %{"stringValue" => "test-service"}} in resource[
             "attributes"
           ]

    names = Enum.map(spans, & &1["name"])
    assert "POST /api/billing/save-offer" in names
    assert "db users" in names
    assert "HTTP POST api.stripe.com" in names
    assert "workflow.step TrialWorkflow.welcome" in names
    assert "billing.apply_save_offer" in names
    assert Enum.all?(spans, &(&1["traceId"] == incoming_trace))
  end

  test "Oban telemetry restores traceparent from job.meta" do
    parent_pid = self()
    exporter_name = :"oban_exporter_#{System.unique_integer([:positive])}"
    handler_id = "oban-handler-#{System.unique_integer([:positive])}"

    start_supervised!(
      {Telemetry,
       name: exporter_name,
       mode: :otlp,
       service_name: "oban-service",
       flush_interval_ms: 60_000,
       transport: fn payload -> send(parent_pid, {:otlp, payload}) end}
    )

    :ok = Telemetry.attach(handler_id: handler_id, exporter: exporter_name)
    on_exit(fn -> Telemetry.detach(handler_id) end)

    trace_id = "11111111111111111111111111111111"
    parent_span = "2222222222222222"

    job = %{
      worker: "Mana.Workflow.Worker",
      queue: "workflows",
      attempt: 1,
      meta: %{"traceparent" => "00-#{trace_id}-#{parent_span}-01"}
    }

    :telemetry.execute([:oban, :job, :start], %{}, %{job: job})
    :telemetry.execute([:oban, :job, :stop], %{duration: 1000}, %{job: job})

    assert :ok == Exporter.flush(exporter_name)
    assert_receive {:otlp, payload}
    [%{"scopeSpans" => [%{"spans" => [span]}]}] = payload["resourceSpans"]
    assert span["traceId"] == trace_id
    assert span["parentSpanId"] == parent_span
    assert span["name"] == "oban Mana.Workflow.Worker"
  end
end
