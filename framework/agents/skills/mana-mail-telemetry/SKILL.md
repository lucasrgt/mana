---
name: mana-mail-telemetry
description: Build transactional emails with `Mana.Mail` (+ `/dev/mail` preview) and wire automatic OpenTelemetry OTLP tracing with `Mana.Telemetry`. Use instead of duplicating HTML/plain-text email strings or ad-hoc trace IDs.
---

# Mana.Mail & Mana.Telemetry — guide for agents

## 1. Transactional Emails (`Mana.Mail`)
- Build every email once from structured blocks; never maintain separate manual HTML and plain-text templates.
  ```elixir
  Mana.Mail.new("Sua cortesia vence em 3 dias",
    preheader: "Ative o Pro sem perder seus dados",
    theme: %{brand: "Lucro Caseiro", accent: "#0F766E", footer: "OrionSeven Software", unsubscribe_url: unsub_url}
  )
  |> Mana.Mail.heading("Oi, #{first_name}!")
  |> Mana.Mail.paragraph("Seus dias de cortesia terminam em breve.")
  |> Mana.Mail.callout("Seus dias restantes sao somados ao primeiro mes.", tone: :info)
  |> Mana.Mail.key_value([{"Plano", "Pro Mensal"}, {"Valor", "R$ 69,90/mes"}])
  |> Mana.Mail.button("Continuar no Pro", url)
  |> Mana.Mail.muted("Responda este e-mail se precisar de ajuda.")
  |> Mana.Mail.to_swoosh(to: user.email, from: from)
  ```
- Register every template in a dev preview module implementing `previews/0` and mount `/dev/mail` inside a dev-only compile guard:
  ```elixir
  if Application.compile_env(:my_app, :dev_routes, false) do
    forward "/dev/mail", Mana.Mail.PreviewPlug, previews: MyApp.Mail.Previews
  end
  ```
- All text inputs are HTML-escaped automatically; never inject raw HTML strings into blocks.

## 2. Automatic OpenTelemetry Tracing (`Mana.Telemetry`)
- Load env config in `config/runtime.exs`:
  ```elixir
  telemetry = Mana.Telemetry.load!(&System.get_env/1, service_name: "my-api")
  config :my_app, :telemetry, telemetry
  ```
- When `OTEL_EXPORTER_OTLP_ENDPOINT` is unset, `mode` is `:disabled` (zero network traffic).
- Add `{Mana.Telemetry, Application.get_env(:my_app, :telemetry, mode: :disabled)}` to `Application.start/2` and call `Mana.Telemetry.attach(repo_event: [:my_app, :repo, :query])`.
- Add `plug Mana.Telemetry.Plug` to the Endpoint before routing.
- Propagate traces across outbound HTTP (`Req.Request.prepend_request_steps(req, mana_trace: &Mana.Telemetry.req_step/1)`) and into Oban jobs (`meta: %{"traceparent" => Mana.Telemetry.traceparent()}`).
- Wrap key business flows with `Mana.Telemetry.span("domain.op", %{key: val}, fn -> ... end)` — never put secrets or PII into span attributes.
