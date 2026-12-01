defmodule Mana.Mail.PreviewStore do
  @moduledoc "In-memory ETS inbox capturing emails delivered in development for `/dev/mail`."
  use GenServer

  @default_table __MODULE__
  @max_entries 100

  def start_link(opts \\ []) do
    name = Keyword.get(opts, :name, @default_table)
    GenServer.start_link(__MODULE__, name, name: name)
  end

  @doc "Records a `%Mana.Mail{}` (or map with `:subject`, `:html`, `:text`) into the dev inbox."
  def record(entry, table \\ @default_table) do
    if :ets.whereis(table) != :undefined do
      GenServer.call(table, {:record, entry})
    else
      :ok
    end
  end

  @doc "Lists captured emails, newest first."
  def list(table \\ @default_table) do
    if :ets.whereis(table) != :undefined do
      table
      |> :ets.tab2list()
      |> Enum.sort_by(fn {seq, _} -> seq end, :desc)
      |> Enum.map(fn {_seq, item} -> item end)
    else
      []
    end
  end

  @doc "Clears captured emails."
  def clear(table \\ @default_table) do
    if :ets.whereis(table) != :undefined, do: :ets.delete_all_objects(table)
    :ok
  end

  @impl true
  def init(table) do
    :ets.new(table, [:named_table, :set, :protected, read_concurrency: true])
    {:ok, %{table: table, seq: 0}}
  end

  @impl true
  def handle_call({:record, entry}, _from, %{table: table, seq: seq} = state) do
    next = seq + 1
    item = normalize(entry, next)
    :ets.insert(table, {next, item})
    if next > @max_entries, do: :ets.delete(table, next - @max_entries)
    {:reply, {:ok, item.id}, %{state | seq: next}}
  end

  defp normalize(%Mana.Mail{} = mail, seq) do
    rendered = Mana.Mail.render(mail)

    %{
      id: "sent-#{seq}",
      name: mail.subject,
      source: "inbox",
      subject: rendered.subject,
      preheader: rendered.preheader,
      to: format_addr(mail.to),
      from: format_addr(mail.from),
      html: rendered.html,
      text: rendered.text,
      sent_at: DateTime.utc_now() |> DateTime.to_iso8601()
    }
  end

  defp normalize(%{} = map, seq) do
    %{
      id: Map.get(map, :id, "sent-#{seq}"),
      name: Map.get(map, :name) || Map.get(map, :subject, "Email ##{seq}"),
      source: "inbox",
      subject: Map.get(map, :subject, ""),
      preheader: Map.get(map, :preheader),
      to: format_addr(Map.get(map, :to)),
      from: format_addr(Map.get(map, :from)),
      html: Map.get(map, :html) || Map.get(map, :html_body, ""),
      text: Map.get(map, :text) || Map.get(map, :text_body, ""),
      sent_at: DateTime.utc_now() |> DateTime.to_iso8601()
    }
  end

  defp format_addr(nil), do: nil
  defp format_addr(v) when is_binary(v), do: v
  defp format_addr({name, addr}), do: "#{name} <#{addr}>"
  defp format_addr(list) when is_list(list), do: Enum.map_join(list, ", ", &format_addr/1)
  defp format_addr(other), do: inspect(other)
end

if Code.ensure_loaded?(Plug.Conn) do
  defmodule Mana.Mail.PreviewPlug do
    @moduledoc """
    Development-only browser preview UI for `Mana.Mail` templates and captured dev
    emails. Mount under `/dev/mail` only when dev routes are enabled:

        if Application.compile_env(:my_app, :dev_routes, false) do
          forward "/dev/mail", Mana.Mail.PreviewPlug, previews: MyApp.Mail.Previews
        end

    Pass `previews: MyModule` where `MyModule.previews/0` returns a list of maps:
    `%{id: "welcome", name: "Welcome", mail: fn -> %Mana.Mail{} end}`.
    """
    import Plug.Conn

    alias Mana.Mail
    alias Mana.Mail.PreviewStore

    def init(opts) do
      %{
        previews: Keyword.get(opts, :previews),
        store: Keyword.get(opts, :store, PreviewStore),
        enabled?: Keyword.get(opts, :enabled?, true)
      }
    end

    def call(conn, %{enabled?: false}), do: send_resp(conn, 404, "")

    def call(%{method: "GET", path_info: []} = conn, config) do
      items = load_all(config)
      selected = List.first(items)
      send_html(conn, 200, render_shell(conn, items, selected))
    end

    def call(%{method: "GET", path_info: ["json"]} = conn, config) do
      items =
        config
        |> load_all()
        |> Enum.map(&Map.take(&1, [:id, :name, :source, :subject, :to, :from]))

      conn
      |> put_resp_content_type("application/json")
      |> send_resp(200, Jason.encode!(%{previews: items}))
    end

    def call(%{method: "GET", path_info: [id]} = conn, config) do
      items = load_all(config)

      case Enum.find(items, &(&1.id == id)) do
        nil -> send_resp(conn, 404, "Preview not found")
        selected -> send_html(conn, 200, render_shell(conn, items, selected))
      end
    end

    def call(%{method: "GET", path_info: [id, "html"]} = conn, config) do
      case find_item(config, id) do
        nil -> send_resp(conn, 404, "Preview not found")
        item -> send_html(conn, 200, item.html)
      end
    end

    def call(%{method: "GET", path_info: [id, "text"]} = conn, config) do
      case find_item(config, id) do
        nil ->
          send_resp(conn, 404, "Preview not found")

        item ->
          conn
          |> put_resp_content_type("text/plain")
          |> send_resp(200, item.text)
      end
    end

    def call(conn, _config), do: send_resp(conn, 404, "")

    defp find_item(config, id), do: config |> load_all() |> Enum.find(&(&1.id == id))

    defp load_all(%{previews: mod, store: store}) do
      declared = load_declared(mod)
      inbox = PreviewStore.list(store)
      declared ++ inbox
    end

    defp load_declared(nil), do: []

    defp load_declared(mod) when is_atom(mod) do
      if Code.ensure_loaded?(mod) and function_exported?(mod, :previews, 0) do
        Enum.map(mod.previews(), &materialize_preview/1)
      else
        []
      end
    end

    defp materialize_preview(%{id: id, name: name, mail: builder} = entry) do
      built = if is_function(builder, 0), do: builder.(), else: builder

      {rendered, mail_to, mail_from} =
        case built do
          %Mail{} = mail ->
            {Mail.render(mail), format_optional(mail.to), format_optional(mail.from)}

          %{} = map ->
            {%{
               subject: Map.get(map, :subject, ""),
               preheader: Map.get(map, :preheader),
               html: Map.get(map, :html) || Map.get(map, :html_body, ""),
               text: Map.get(map, :text) || Map.get(map, :text_body, "")
             }, format_optional(Map.get(map, :to)), format_optional(Map.get(map, :from))}
        end

      %{
        id: to_string(id),
        name: to_string(name),
        source: "template",
        subject: rendered.subject,
        preheader: rendered.preheader,
        to: Map.get(entry, :to) || mail_to,
        from: Map.get(entry, :from) || mail_from,
        html: rendered.html,
        text: rendered.text
      }
    end

    defp format_optional(nil), do: nil
    defp format_optional(v) when is_binary(v), do: v
    defp format_optional({name, addr}), do: "#{name} <#{addr}>"
    defp format_optional(other), do: inspect(other)

    defp send_html(conn, status, html) do
      conn
      |> put_resp_content_type("text/html")
      |> send_resp(status, html)
    end

    defp base_prefix(%{script_name: []}), do: ""
    defp base_prefix(%{script_name: parts}), do: "/" <> Enum.join(parts, "/")

    defp render_shell(conn, items, selected) do
      base = base_prefix(conn)
      sidebar = render_sidebar(base, items, selected)
      main = render_main(base, selected)

      """
      <!doctype html>
      <html lang="en">
      <head>
        <meta charset="utf-8" />
        <meta name="viewport" content="width=device-width,initial-scale=1" />
        <title>Mana Mail Preview</title>
        <style>
          *{box-sizing:border-box}
          body{margin:0;font-family:-apple-system,BlinkMacSystemFont,'Segoe UI',Roboto,sans-serif;background:#f4f4f5;color:#18181b;display:flex;min-height:100vh}
          aside{width:280px;background:#fff;border-right:1px solid #e4e4e7;padding:16px;overflow-y:auto}
          main{flex:1;padding:24px;display:flex;flex-direction:column;gap:16px}
          .item{display:block;padding:10px 12px;border-radius:8px;text-decoration:none;color:#18181b;margin-bottom:6px;border:1px solid transparent}
          .item:hover{background:#f4f4f5}
          .item.active{background:#f4f4f5;border-color:#d4d4d8;font-weight:600}
          .tag{font-size:11px;text-transform:uppercase;color:#71717a}
          .bar{display:flex;justify-content:space-between;align-items:center;gap:12px;background:#fff;border:1px solid #e4e4e7;border-radius:10px;padding:14px 16px}
          .btn{display:inline-block;padding:6px 12px;border-radius:6px;border:1px solid #d4d4d8;background:#fff;color:#18181b;text-decoration:none;font-size:13px;cursor:pointer}
          .pane{background:#fff;border:1px solid #e4e4e7;border-radius:10px;overflow:hidden}
          iframe{width:100%;height:680px;border:0;display:block;background:#f4f4f5}
          pre{margin:0;padding:18px;font-family:ui-monospace,Menlo,monospace;font-size:13px;white-space:pre-wrap;line-height:1.5}
          .hidden{display:none}
        </style>
      </head>
      <body>
        <aside>
          <h2 style="margin:0 0 12px 0;font-size:15px;">Mana Mail (/dev/mail)</h2>
          #{sidebar}
        </aside>
        <main>#{main}</main>
      </body>
      </html>
      """
    end

    defp render_sidebar(_base, [], _selected) do
      ~s(<p style="font-size:13px;color:#71717a;">No previews registered or sent yet.</p>)
    end

    defp render_sidebar(base, items, selected) do
      Enum.map_join(items, "\n", fn item ->
        active = if selected && selected.id == item.id, do: " active", else: ""

        """
        <a class="item#{active}" href="#{escape(base)}/#{escape(item.id)}">
          <div class="tag">#{escape(item.source)}</div>
          <div>#{escape(item.name)}</div>
          <div style="font-size:12px;color:#71717a;">#{escape(item.subject)}</div>
        </a>
        """
      end)
    end

    defp render_main(_base, nil) do
      ~s(<div class="bar">Select a preview on the left to inspect HTML and automatic plain-text.</div>)
    end

    defp render_main(base, item) do
      """
      <div class="bar">
        <div>
          <div style="font-weight:700;font-size:16px;">#{escape(item.subject)}</div>
          <div style="font-size:12px;color:#71717a;">From: #{escape(item.from || "—")} &middot; To: #{escape(item.to || "—")}</div>
        </div>
        <div style="display:flex;gap:8px;">
          <button class="btn" onclick="showTab('html')">HTML</button>
          <button class="btn" onclick="showTab('text')">Plain Text</button>
          <button class="btn" onclick="setWidth('100%')">Desktop</button>
          <button class="btn" onclick="setWidth('390px')">Mobile</button>
          <a class="btn" href="#{escape(base)}/#{escape(item.id)}/html" target="_blank">Raw HTML</a>
          <a class="btn" href="#{escape(base)}/#{escape(item.id)}/text" target="_blank">Raw Text</a>
        </div>
      </div>
      <div id="tab-html" class="pane">
        <iframe id="frame" sandbox="" srcdoc="#{escape(item.html)}"></iframe>
      </div>
      <div id="tab-text" class="pane hidden">
        <pre>#{escape(item.text)}</pre>
      </div>
      <script>
        function showTab(t){
          document.getElementById('tab-html').classList.toggle('hidden', t !== 'html');
          document.getElementById('tab-text').classList.toggle('hidden', t !== 'text');
        }
        function setWidth(w){
          var f = document.getElementById('frame');
          f.style.width = w;
          f.style.margin = w === '100%' ? '0' : '0 auto';
        }
      </script>
      """
    end

    defp escape(nil), do: ""

    defp escape(text) when is_binary(text) do
      text
      |> String.replace("&", "&amp;")
      |> String.replace("<", "&lt;")
      |> String.replace(">", "&gt;")
      |> String.replace("\"", "&quot;")
      |> String.replace("'", "&#39;")
    end
  end
end
