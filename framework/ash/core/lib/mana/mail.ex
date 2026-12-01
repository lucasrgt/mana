defmodule Mana.Mail do
  @moduledoc """
  Structured transactional email builder that compiles one block tree into both
  inline-CSS HTML and clean automatic plain-text, eliminating manual HTML/text
  duplication. Pairs with `Mana.Mail.PreviewPlug` for local `/dev/mail` preview.
  """

  @compile {:no_warn_undefined, [Swoosh.Email]}

  @default_theme %{
    brand: "Mana",
    accent: "#111827",
    background: "#F4F4F5",
    surface: "#FFFFFF",
    text: "#18181B",
    muted: "#71717A",
    border: "#E4E4E7",
    logo_url: nil,
    footer: nil,
    unsubscribe_url: nil
  }

  defstruct subject: "",
            preheader: nil,
            theme: @default_theme,
            blocks: [],
            to: nil,
            from: nil,
            reply_to: nil,
            headers: %{}

  @type block ::
          {:heading, String.t()}
          | {:paragraph, String.t()}
          | {:callout, String.t(), atom()}
          | {:button, String.t(), String.t()}
          | {:list, [String.t()]}
          | {:key_value, [{String.t(), String.t()}]}
          | {:code, String.t()}
          | :divider
          | {:muted, String.t()}

  @type t :: %__MODULE__{
          subject: String.t(),
          preheader: String.t() | nil,
          theme: map(),
          blocks: [block()],
          to: term(),
          from: term(),
          reply_to: term(),
          headers: map()
        }

  @doc "Creates a new structured mail with `subject` and optional `:preheader`, `:theme`, `:to`, `:from`, `:reply_to`, `:headers`."
  def new(subject, opts \\ []) when is_binary(subject) do
    theme = Map.merge(@default_theme, Map.new(Keyword.get(opts, :theme, %{})))

    %__MODULE__{
      subject: subject,
      preheader: Keyword.get(opts, :preheader),
      theme: theme,
      to: Keyword.get(opts, :to),
      from: Keyword.get(opts, :from),
      reply_to: Keyword.get(opts, :reply_to),
      headers: Map.new(Keyword.get(opts, :headers, %{}))
    }
  end

  def heading(%__MODULE__{} = mail, text) when is_binary(text), do: append(mail, {:heading, text})

  def paragraph(%__MODULE__{} = mail, text) when is_binary(text),
    do: append(mail, {:paragraph, text})

  def callout(%__MODULE__{} = mail, text, opts \\ []) when is_binary(text) do
    tone = Keyword.get(opts, :tone, :info)
    append(mail, {:callout, text, tone})
  end

  def button(%__MODULE__{} = mail, label, url) when is_binary(label) and is_binary(url),
    do: append(mail, {:button, label, url})

  def list(%__MODULE__{} = mail, items) when is_list(items),
    do: append(mail, {:list, Enum.map(items, &to_string/1)})

  def key_value(%__MODULE__{} = mail, pairs) when is_list(pairs) do
    normalized = Enum.map(pairs, fn {k, v} -> {to_string(k), to_string(v)} end)
    append(mail, {:key_value, normalized})
  end

  def code(%__MODULE__{} = mail, value) when is_binary(value), do: append(mail, {:code, value})
  def divider(%__MODULE__{} = mail), do: append(mail, :divider)
  def muted(%__MODULE__{} = mail, text) when is_binary(text), do: append(mail, {:muted, text})

  @doc "Compiles `mail` into `%{subject:, preheader:, html:, text:}`."
  def render(%__MODULE__{} = mail) do
    %{
      subject: mail.subject,
      preheader: mail.preheader,
      html: render_html(mail),
      text: render_text(mail)
    }
  end

  @doc """
  Renders `mail` and builds a `%Swoosh.Email{}` (when Swoosh is loaded) or a
  plain delivery map with `:subject`, `:html_body`, `:text_body`, `:to`, `:from`,
  `:reply_to` and `:headers`.
  """
  def to_swoosh(%__MODULE__{} = mail, opts \\ []) do
    rendered = render(mail)
    to = Keyword.get(opts, :to, mail.to)
    from = Keyword.get(opts, :from, mail.from)
    reply_to = Keyword.get(opts, :reply_to, mail.reply_to)
    headers = Map.merge(mail.headers, Map.new(Keyword.get(opts, :headers, %{})))

    if Code.ensure_loaded?(Swoosh.Email) do
      Swoosh.Email.new(
        to: to,
        from: from,
        reply_to: reply_to,
        subject: rendered.subject,
        html_body: rendered.html,
        text_body: rendered.text,
        headers: headers
      )
    else
      %{
        to: to,
        from: from,
        reply_to: reply_to,
        subject: rendered.subject,
        html_body: rendered.html,
        text_body: rendered.text,
        headers: headers
      }
    end
  end

  defp append(%__MODULE__{blocks: blocks} = mail, block),
    do: %{mail | blocks: blocks ++ [block]}

  defp render_html(%__MODULE__{theme: theme} = mail) do
    preheader_html =
      if is_binary(mail.preheader) and mail.preheader != "" do
        ~s(<div style="display:none;max-height:0;overflow:hidden;opacity:0;color:transparent;">#{escape(mail.preheader)}</div>)
      else
        ""
      end

    body_html = Enum.map_join(mail.blocks, "\n", &block_to_html(&1, theme))
    footer_html = footer_to_html(theme)
    brand_html = header_to_html(theme)

    """
    <!doctype html>
    <html lang="pt-BR">
    <head>
      <meta charset="utf-8" />
      <meta name="viewport" content="width=device-width,initial-scale=1" />
      <title>#{escape(mail.subject)}</title>
    </head>
    <body style="margin:0;padding:24px 12px;background:#{escape(theme.background)};font-family:-apple-system,BlinkMacSystemFont,'Segoe UI',Roboto,Helvetica,Arial,sans-serif;color:#{escape(theme.text)};line-height:1.55;">
      #{preheader_html}
      <table role="presentation" width="100%" cellspacing="0" cellpadding="0" style="max-width:560px;margin:0 auto;">
        <tr>
          <td style="padding:0 0 16px 0;">#{brand_html}</td>
        </tr>
        <tr>
          <td style="background:#{escape(theme.surface)};border:1px solid #{escape(theme.border)};border-radius:12px;padding:28px 24px;">
            #{body_html}
          </td>
        </tr>
        #{footer_html}
      </table>
    </body>
    </html>
    """
    |> String.trim()
  end

  defp header_to_html(%{logo_url: url, brand: brand, text: text})
       when is_binary(url) and url != "" do
    ~s(<img src="#{escape(url)}" alt="#{escape(brand)}" height="28" style="display:block;height:28px;width:auto;" /><span style="display:none;color:#{escape(text)};">#{escape(brand)}</span>)
  end

  defp header_to_html(%{brand: brand, text: text}) do
    ~s(<span style="font-size:15px;font-weight:700;letter-spacing:-0.01em;color:#{escape(text)};">#{escape(brand)}</span>)
  end

  defp footer_to_html(%{footer: nil, unsubscribe_url: nil}), do: ""

  defp footer_to_html(%{footer: footer, unsubscribe_url: unsub, muted: muted}) do
    parts =
      []
      |> maybe_append(is_binary(footer) and footer != "", escape(footer))
      |> maybe_append(
        is_binary(unsub) and unsub != "",
        ~s(<a href="#{escape(unsub)}" style="color:#{escape(muted)};text-decoration:underline;">Descadastrar</a>)
      )

    if parts == [] do
      ""
    else
      """
      <tr>
        <td style="padding:16px 4px 0 4px;font-size:12px;color:#{escape(muted)};text-align:center;">
          #{Enum.join(parts, " &middot; ")}
        </td>
      </tr>
      """
    end
  end

  defp block_to_html({:heading, text}, theme) do
    ~s(<h1 style="margin:0 0 14px 0;font-size:21px;line-height:1.3;font-weight:700;color:#{escape(theme.text)};">#{escape(text)}</h1>)
  end

  defp block_to_html({:paragraph, text}, theme) do
    ~s(<p style="margin:0 0 14px 0;font-size:15px;color:#{escape(theme.text)};">#{escape(text)}</p>)
  end

  defp block_to_html({:callout, text, tone}, _theme) do
    {bg, border, fg} = callout_colors(tone)

    ~s(<div style="margin:16px 0;padding:12px 14px;background:#{bg};border-left:3px solid #{border};border-radius:6px;font-size:14px;color:#{fg};">#{escape(text)}</div>)
  end

  defp block_to_html({:button, label, url}, theme) do
    ~s(<div style="margin:20px 0;"><a href="#{escape(url)}" style="display:inline-block;padding:12px 22px;background:#{escape(theme.accent)};color:#FFFFFF;text-decoration:none;font-weight:600;font-size:15px;border-radius:8px;">#{escape(label)}</a></div>)
  end

  defp block_to_html({:list, items}, theme) do
    lis =
      Enum.map_join(items, "", fn item ->
        ~s(<li style="margin:0 0 6px 0;font-size:15px;color:#{escape(theme.text)};">#{escape(item)}</li>)
      end)

    ~s(<ul style="margin:0 0 14px 0;padding-left:20px;">#{lis}</ul>)
  end

  defp block_to_html({:key_value, pairs}, theme) do
    rows =
      Enum.map_join(pairs, "", fn {k, v} ->
        ~s(<tr><td style="padding:6px 0;font-size:14px;color:#{escape(theme.muted)};border-bottom:1px solid #{escape(theme.border)};">#{escape(k)}</td><td style="padding:6px 0;font-size:14px;font-weight:600;color:#{escape(theme.text)};text-align:right;border-bottom:1px solid #{escape(theme.border)};">#{escape(v)}</td></tr>)
      end)

    ~s(<table role="presentation" width="100%" cellspacing="0" cellpadding="0" style="margin:14px 0;border-collapse:collapse;">#{rows}</table>)
  end

  defp block_to_html({:code, value}, theme) do
    ~s(<div style="margin:18px 0;padding:14px;background:#{escape(theme.background)};border:1px solid #{escape(theme.border)};border-radius:8px;text-align:center;font-family:ui-monospace,SFMono-Regular,Menlo,monospace;font-size:24px;font-weight:700;letter-spacing:0.18em;color:#{escape(theme.text)};">#{escape(value)}</div>)
  end

  defp block_to_html(:divider, theme) do
    ~s(<hr style="margin:20px 0;border:none;border-top:1px solid #{escape(theme.border)};" />)
  end

  defp block_to_html({:muted, text}, theme) do
    ~s(<p style="margin:12px 0 0 0;font-size:13px;color:#{escape(theme.muted)};">#{escape(text)}</p>)
  end

  defp callout_colors(:warning), do: {"#FFFBEB", "#D97706", "#92400E"}
  defp callout_colors(:success), do: {"#ECFDF5", "#059669", "#065F46"}
  defp callout_colors(:danger), do: {"#FEF2F2", "#DC2626", "#991B1B"}
  defp callout_colors(_info), do: {"#F4F4F5", "#52525B", "#27272A"}

  defp render_text(%__MODULE__{theme: theme} = mail) do
    blocks = Enum.map(mail.blocks, &block_to_text/1)

    footer =
      []
      |> maybe_append(is_binary(theme.footer) and theme.footer != "", theme.footer)
      |> maybe_append(
        is_binary(theme.unsubscribe_url) and theme.unsubscribe_url != "",
        "Descadastrar: #{theme.unsubscribe_url}"
      )

    sections =
      [theme.brand, String.duplicate("=", String.length(theme.brand))] ++
        [""] ++
        Enum.intersperse(blocks, "") ++
        if(footer == [], do: [], else: ["", "---"] ++ footer)

    sections
    |> Enum.join("\n")
    |> String.trim()
  end

  defp block_to_text({:heading, text}), do: text
  defp block_to_text({:paragraph, text}), do: text
  defp block_to_text({:callout, text, :warning}), do: "[!] #{text}"
  defp block_to_text({:callout, text, :danger}), do: "[!] #{text}"
  defp block_to_text({:callout, text, _}), do: "> #{text}"
  defp block_to_text({:button, label, url}), do: "#{label}: #{url}"
  defp block_to_text({:list, items}), do: Enum.map_join(items, "\n", &"- #{&1}")

  defp block_to_text({:key_value, pairs}),
    do: Enum.map_join(pairs, "\n", fn {k, v} -> "#{k}: #{v}" end)

  defp block_to_text({:code, value}), do: "Codigo: #{value}"
  defp block_to_text(:divider), do: "---"
  defp block_to_text({:muted, text}), do: text

  defp maybe_append(list, true, item), do: list ++ [item]
  defp maybe_append(list, false, _item), do: list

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
