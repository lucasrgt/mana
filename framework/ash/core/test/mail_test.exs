defmodule Mana.MailTest do
  use ExUnit.Case, async: true
  import Plug.Test

  alias Mana.Mail
  alias Mana.Mail.{PreviewPlug, PreviewStore}

  defmodule SamplePreviews do
    def previews do
      [
        %{
          id: "courtesy_d3",
          name: "Cortesia 3 dias",
          mail: fn ->
            Mail.new("Sua cortesia termina em 3 dias",
              preheader: "Ative o Pro sem perder seus dados",
              to: "ana@example.com",
              from: "oi@uselucro.com.br",
              theme: %{
                brand: "Lucro Caseiro",
                accent: "#0F766E",
                footer: "OrionSeven Software",
                unsubscribe_url: "https://uselucro.com.br/unsub/abc"
              }
            )
            |> Mail.heading("Oi, Ana <script>alert(1)</script>!")
            |> Mail.paragraph("Seus dias de cortesia no Pro terminam em breve.")
            |> Mail.callout("Seus dias restantes sao somados ao primeiro mes.", tone: :warning)
            |> Mail.key_value([{"Plano", "Pro Mensal"}, {"Valor", "R$ 69,90/mes"}])
            |> Mail.list(["Pedidos ilimitados", "Relatorios completos"])
            |> Mail.code("482910")
            |> Mail.button("Continuar no Pro", "https://app.uselucro.com.br/plans")
            |> Mail.divider()
            |> Mail.muted("Responda este e-mail se precisar de ajuda.")
          end
        }
      ]
    end
  end

  test "renders escaped HTML and matching automatic plain-text from one structured block tree" do
    [%{mail: builder}] = SamplePreviews.previews()
    rendered = builder.() |> Mail.render()

    assert rendered.subject == "Sua cortesia termina em 3 dias"
    refute rendered.html =~ "<script>"
    assert rendered.html =~ "&lt;script&gt;alert(1)&lt;/script&gt;"
    assert rendered.html =~ "Continuar no Pro"
    assert rendered.html =~ "https://app.uselucro.com.br/plans"
    assert rendered.html =~ "482910"

    assert rendered.text =~ "Lucro Caseiro"
    assert rendered.text =~ "Oi, Ana <script>alert(1)</script>!"
    assert rendered.text =~ "[!] Seus dias restantes sao somados ao primeiro mes."
    assert rendered.text =~ "Plano: Pro Mensal"
    assert rendered.text =~ "- Pedidos ilimitados"
    assert rendered.text =~ "Codigo: 482910"
    assert rendered.text =~ "Continuar no Pro: https://app.uselucro.com.br/plans"
    assert rendered.text =~ "Descadastrar: https://uselucro.com.br/unsub/abc"

    payload = Mail.to_swoosh(builder.())
    assert payload.subject == "Sua cortesia termina em 3 dias"
    assert payload.html_body == rendered.html
    assert payload.text_body == rendered.text
  end

  test "PreviewPlug serves declared previews and captured dev inbox, and disables cleanly" do
    store = :"mail_store_#{System.unique_integer([:positive])}"
    start_supervised!({PreviewStore, name: store})

    {:ok, sent_id} =
      Mail.new("Confirmacao de pedido", to: "cliente@example.com")
      |> Mail.paragraph("Pedido #42 recebido.")
      |> PreviewStore.record(store)

    opts = PreviewPlug.init(previews: SamplePreviews, store: store)

    index_conn = conn(:get, "/") |> PreviewPlug.call(opts)
    assert index_conn.status == 200
    assert index_conn.resp_body =~ "Mana Mail (/dev/mail)"
    assert index_conn.resp_body =~ "Cortesia 3 dias"
    assert index_conn.resp_body =~ "Confirmacao de pedido"

    html_conn = conn(:get, "/courtesy_d3/html") |> PreviewPlug.call(opts)
    assert html_conn.status == 200
    assert html_conn.resp_body =~ "Continuar no Pro"

    text_conn = conn(:get, "/#{sent_id}/text") |> PreviewPlug.call(opts)
    assert text_conn.status == 200
    assert text_conn.resp_body =~ "Pedido #42 recebido."

    json_conn = conn(:get, "/json") |> PreviewPlug.call(opts)
    assert json_conn.status == 200
    decoded = Jason.decode!(json_conn.resp_body)
    assert length(decoded["previews"]) == 2

    disabled_opts = PreviewPlug.init(previews: SamplePreviews, enabled?: false)
    assert conn(:get, "/") |> PreviewPlug.call(disabled_opts) |> Map.get(:status) == 404
  end
end
