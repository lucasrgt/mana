defmodule ManaLint.Check.UnclassifiedRouterRoute do
  use Credo.Check,
    base_priority: :high,
    category: :warning,
    param_defaults: [
      classified_pipelines: [
        :api,
        :authenticated,
        :operator,
        :browser_auth,
        :public,
        :credentials
      ],
      health_paths: ["/healthz", "/livez", "/readyz"],
      allowed_paths: ManaLint.Code.fixture_paths()
    ],
    explanations: [
      check: """
      Flags Phoenix router routes (`get`, `post`, `put`, `patch`, `delete`,
      `match`) that neither sit inside a classified pipeline nor declare an
      explicit `metadata: %{mana_auth: ...}` (or `private: %{mana_auth: ...}`)
      classification (`:public`, `:authenticated`, `:operator`, `:webhook_signed`,
      `:dev_only`).

      Leaving a controller route outside an authenticated pipeline without an
      explicit access declaration lets an agent accidentally publish an
      unprotected endpoint.

      Instead, move the route into a classified scope/pipeline or mark its
      access explicitly on the route:

          scope "/public" do
            pipe_through :public
            get "/catalog/:slug", CatalogController, :show
          end

          get "/c/:slug", CatalogController, :show, metadata: %{mana_auth: :public}
      """,
      params: [
        classified_pipelines: "Pipelines that enforce authentication/access control.",
        health_paths: "Probe paths exempted from explicit `mana_auth` metadata.",
        allowed_paths: "Paths (regexes or substrings) exempted from this check."
      ]
    ]

  alias ManaLint.Code

  @http_verbs ~w(get post put patch delete match)a
  @valid_levels ~w(public authenticated operator webhook_signed dev_only)a

  @impl true
  def run(%SourceFile{} = source_file, params) do
    if Code.listed?(Params.get(params, :allowed_paths, __MODULE__), source_file.filename) do
      []
    else
      issue_meta = IssueMeta.for(source_file, params)
      pipelines = MapSet.new(Params.get(params, :classified_pipelines, __MODULE__))
      health = MapSet.new(Params.get(params, :health_paths, __MODULE__))

      for module <- source_file |> Code.ast() |> Code.modules(),
          phoenix_router?(module),
          node <- unclassified_routes(module.body, %{classified?: false}, pipelines, health),
          do: Code.issue(__MODULE__, issue_meta, node, message(node))
    end
  end

  defp phoenix_router?(%{uses: uses, body: body}) do
    "Phoenix.Router" in uses or
      body
      |> Code.nodes(&match?({:defmodule, _, _}, &1))
      |> Enum.any?(&match?({:use, _, [_, :router]}, &1))
  end

  defp unclassified_routes(ast, ctx, pipelines, health) do
    ast |> Code.exprs() |> walk_exprs(ctx, pipelines, health, []) |> elem(1)
  end

  defp walk_exprs(exprs, ctx, pipelines, health, acc) do
    Enum.reduce(exprs, {ctx, acc}, fn expr, {cur, issues} ->
      walk_expr(expr, cur, pipelines, health, issues)
    end)
  end

  defp walk_expr({:pipe_through, _, [arg]}, ctx, pipelines, _health, issues) do
    names = arg |> List.wrap() |> Enum.filter(&is_atom/1)
    classified? = ctx.classified? or Enum.any?(names, &MapSet.member?(pipelines, &1))
    {%{ctx | classified?: classified?}, issues}
  end

  defp walk_expr({:scope, _, args}, ctx, pipelines, health, issues) do
    {opts, body} = extract_scope_parts(args)
    child_ctx = %{ctx | classified?: ctx.classified? or has_mana_auth?(opts)}
    {_, nested} = walk_exprs(Code.exprs(body), child_ctx, pipelines, health, [])
    {ctx, issues ++ nested}
  end

  defp walk_expr({:if, _, [condition, blocks]}, ctx, pipelines, health, issues) do
    if dev_gate?(condition) do
      {ctx, issues}
    else
      body = Keyword.get(blocks, :do)
      else_body = Keyword.get(blocks, :else)
      {_, a} = walk_exprs(Code.exprs(body), ctx, pipelines, health, [])
      {_, b} = walk_exprs(Code.exprs(else_body), ctx, pipelines, health, [])
      {ctx, issues ++ a ++ b}
    end
  end

  defp walk_expr({verb, _, args} = node, ctx, _pipelines, health, issues)
       when verb in @http_verbs and is_list(args) do
    {path, opts} = route_path_and_opts(verb, args)

    flagged? =
      not ctx.classified? and
        not has_mana_auth?(opts) and
        not MapSet.member?(health, path)

    {ctx, if(flagged?, do: issues ++ [node], else: issues)}
  end

  defp walk_expr(_, ctx, _pipelines, _health, issues), do: {ctx, issues}

  defp extract_scope_parts(args) do
    case List.last(args) do
      blocks when is_list(blocks) ->
        if Keyword.has_key?(blocks, :do) do
          rest_opts =
            args
            |> Enum.drop(-1)
            |> Enum.filter(&Keyword.keyword?/1)
            |> List.flatten()

          {rest_opts ++ Keyword.delete(blocks, :do), Keyword.get(blocks, :do)}
        else
          {[], nil}
        end

      _ ->
        {[], nil}
    end
  end

  defp route_path_and_opts(:match, [_verb, path | rest]) when is_binary(path),
    do: {path, trailing_opts(rest)}

  defp route_path_and_opts(_, [path | rest]) when is_binary(path),
    do: {path, trailing_opts(rest)}

  defp route_path_and_opts(_, _), do: {nil, []}

  defp trailing_opts(rest) do
    case List.last(rest) do
      opts when is_list(opts) -> if(Keyword.keyword?(opts), do: opts, else: [])
      _ -> []
    end
  end

  defp has_mana_auth?(opts) do
    Enum.any?([:metadata, :private], fn key ->
      case Keyword.get(opts, key) do
        {:%{}, _, pairs} -> Keyword.get(pairs, :mana_auth) in @valid_levels
        _ -> false
      end
    end)
  end

  defp dev_gate?(ast) do
    ast
    |> Code.nodes()
    |> Enum.any?(fn
      {{:., _, [{:__aliases__, _, [:Application]}, :compile_env]}, _, _} -> true
      _ -> false
    end)
  end

  defp message({verb, _, args}) do
    {path, _} = route_path_and_opts(verb, args)

    label =
      if is_binary(path), do: "`#{String.upcase(to_string(verb))} #{path}`", else: "`#{verb}`"

    "#{label} has no explicit access classification: place it in a classified pipeline or pass `metadata: %{mana_auth: :public | :authenticated | :operator | :webhook_signed | :dev_only}`."
  end
end
