defmodule ManaLint.Check.SensitiveDataExposure do
  use Credo.Check,
    base_priority: :high,
    category: :warning,
    param_defaults: [
      sinks: [
        ~r/^Logger\.(debug|info|notice|warning|warn|error|critical|alert|emergency|log)$/,
        ~r/(^|\.)(PubSub|Endpoint)\.(local_)?broadcast(_from)?!?$/
      ],
      sensitive_names:
        ~r/(^|_)(password|hashed_password|secret|token|access_token|refresh_token|provider_token|api_key|private_key|webhook_secret|authorization|credit_card|cvv)$/i,
      safe_wrappers: ~w(byte_size bit_size String.length redact mask)a,
      allowed_paths: ManaLint.Code.fixture_paths()
    ],
    explanations: [
      check: """
      Flags sensitive values (`password`, `secret`, `token`, `api_key`,
      `private_key`, `provider_token`, `authorization`, `credit_card`, `cvv`)
      passed to `Logger.*` or `PubSub`/`Endpoint` broadcasts.

      Logs and realtime broadcasts leave the trust boundary of the action and
      are retained in third-party log drains or delivered to subscribed clients.

      Instead, log only stable non-secret identifiers (such as `user_id` or
      `token_id`) or pass the value through a redaction helper before logging.
      """,
      params: [
        sinks: "Calls (patterns) that must not receive sensitive values.",
        sensitive_names: "Regex matching variable, key or field names treated as sensitive.",
        safe_wrappers: "Function names whose result is safe to log (such as `byte_size`).",
        allowed_paths: "Paths (regexes or substrings) exempted from this check."
      ]
    ]

  alias ManaLint.Code

  @impl true
  def run(%SourceFile{} = source_file, params) do
    if Code.listed?(Params.get(params, :allowed_paths, __MODULE__), source_file.filename) do
      []
    else
      issue_meta = IssueMeta.for(source_file, params)
      sinks = Params.get(params, :sinks, __MODULE__)
      sensitive = Params.get(params, :sensitive_names, __MODULE__)
      wrappers = Params.get(params, :safe_wrappers, __MODULE__)

      for module <- source_file |> Code.ast() |> Code.modules(),
          node <- Code.module_calls(module),
          %{} = call <- [Code.call(node, module)],
          is_binary(call.module),
          Code.matches?(sinks, call.module, call.fun),
          exposed = exposed_name(call.args, sensitive, wrappers),
          exposed != nil,
          do: Code.issue(__MODULE__, issue_meta, node, message(call, exposed))
    end
  end

  defp exposed_name(args, sensitive, wrappers) do
    args
    |> Code.nodes(&safe_wrapper?(&1, wrappers))
    |> Enum.find_value(&sensitive_ref(&1, sensitive))
  end

  defp safe_wrapper?({fun, _, [_ | _]}, wrappers) when is_atom(fun), do: fun in wrappers

  defp safe_wrapper?({{:., _, [_, fun]}, _, [_ | _]}, wrappers) when is_atom(fun),
    do: fun in wrappers

  defp safe_wrapper?(_, _), do: false

  # Field access: `user.password`, `conn.assigns.token`
  defp sensitive_ref({{:., _, [_, field]}, _, []}, regex) when is_atom(field),
    do: match_name(field, regex)

  # Keyword entry whose value is dynamic (not a literal boolean/nil/number/string message)
  defp sensitive_ref({key, value}, regex) when is_atom(key) do
    if not literal_safe?(value), do: match_name(key, regex)
  end

  # Local variable reference: `token`, `api_key`, `password`
  defp sensitive_ref({var, _, context}, regex) when is_atom(var) and is_atom(context) do
    if var not in [:_, :__MODULE__], do: match_name(var, regex)
  end

  defp sensitive_ref(_, _), do: nil

  defp literal_safe?(v) when is_boolean(v) or is_nil(v) or is_number(v) or is_binary(v), do: true
  defp literal_safe?(_), do: false

  defp match_name(atom, regex) do
    name = Atom.to_string(atom)

    cond do
      String.ends_with?(name, "?") -> nil
      String.starts_with?(name, "has_") -> nil
      Regex.match?(regex, name) -> name
      true -> nil
    end
  end

  defp message(call, name) do
    "`#{Code.name(call)}` passes sensitive value `#{name}` to a log or broadcast: redact it or log only its id."
  end
end
