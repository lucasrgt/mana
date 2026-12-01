defmodule Mana.Gate.Routes do
  @moduledoc """
  Introspects compiled Phoenix and AshJsonApi routes, classifies each route's
  access level, and reports any route without an explicit classification.
  """

  @compile {:no_warn_undefined, [AshJsonApi.Domain.Info, Ash.Domain.Info, Phoenix.Router]}

  @valid_levels [:public, :authenticated, :operator, :webhook_signed, :dev_only]
  @default_health_paths ["/healthz", "/livez", "/readyz"]
  @default_dev_prefixes ["/__moments", "/__storage", "/dev/mail"]

  @doc "Valid access levels for `metadata: %{mana_auth: level}` or `pipeline_auth`."
  def valid_levels, do: @valid_levels

  @doc """
  Evaluates all routes from `:router`, `:domains` (AshJsonApi) and `:webhooks`.
  Returns `{routes, findings}` where each route is a normalized map suitable for
  `contract_manifest.json`.
  """
  def check(opts) do
    domains = Keyword.get(opts, :domains, [])
    router = Keyword.get(opts, :router)
    json_api_prefix = Keyword.get(opts, :json_api_prefix, "/api")
    pipeline_auth = Map.new(Keyword.get(opts, :pipeline_auth, %{}))
    health_paths = MapSet.new(Keyword.get(opts, :health_paths, @default_health_paths))
    dev_prefixes = Keyword.get(opts, :dev_prefixes, @default_dev_prefixes)
    json_api_routers = MapSet.new(Keyword.get(opts, :json_api_routers, []))

    ash_routes = collect_ash_json_api_routes(domains, json_api_prefix)
    webhook_routes = collect_webhook_routes(Keyword.get(opts, :webhooks, []))

    {phoenix_routes, findings} =
      collect_phoenix_routes(router, %{
        pipeline_auth: pipeline_auth,
        health_paths: health_paths,
        dev_prefixes: dev_prefixes,
        json_api_routers: json_api_routers
      })

    routes =
      (phoenix_routes ++ ash_routes ++ webhook_routes)
      |> Enum.uniq_by(&{&1.method, &1.path})
      |> Enum.sort_by(&{&1.path, &1.method})

    {routes, findings}
  end

  defp collect_phoenix_routes(nil, _ctx), do: {[], []}

  defp collect_phoenix_routes(router, ctx) do
    if Code.ensure_loaded?(router) and function_exported?(router, :__routes__, 0) do
      Enum.reduce(router.__routes__(), {[], []}, fn route, {routes, findings} ->
        handle_phoenix_route(route, router, ctx, routes, findings)
      end)
    else
      finding = %{
        judge: :route_auth,
        severity: :error,
        code: "router_not_found",
        location: inspect(router),
        message:
          "Configured router #{inspect(router)} is not loaded or does not export __routes__/0"
      }

      {[], [finding]}
    end
  end

  defp handle_phoenix_route(route, router, ctx, routes, findings) do
    if ash_json_api_forward?(route, ctx.json_api_routers) do
      {routes, findings}
    else
      record_phoenix_route(route, router, ctx, routes, findings)
    end
  end

  defp record_phoenix_route(route, router, ctx, routes, findings) do
    auth = classify_route(route, router, ctx)
    entry = build_route_entry(route, auth, :router)

    if is_nil(auth) do
      finding = %{
        judge: :route_auth,
        severity: :error,
        code: "unclassified_route",
        location: inspect(router),
        message:
          "Route #{entry.method} #{entry.path} has no explicit mana_auth classification or mapped pipeline"
      }

      {[entry | routes], [finding | findings]}
    else
      {[entry | routes], findings}
    end
  end

  defp ash_json_api_forward?(%{plug: plug}, known) do
    MapSet.member?(known, plug) or
      (Code.ensure_loaded?(plug) and function_exported?(plug, :__ash_json_api_domains__, 0)) or
      (Code.ensure_loaded?(plug) and
         match?("Elixir." <> _, Atom.to_string(plug)) and
         String.ends_with?(Atom.to_string(plug), ".JsonApi"))
  end

  defp ash_json_api_forward?(_, _), do: false

  defp classify_route(route, router, ctx) do
    private = Map.get(route, :private, %{}) || %{}
    metadata = Map.get(route, :metadata, %{}) || %{}
    info = phoenix_route_info(router, route)
    pipelines = Map.get(metadata, :pipe_through) || Map.get(info, :pipe_through, []) || []
    path = route.path

    explicit_auth(private) ||
      explicit_auth(metadata) ||
      explicit_auth(info) ||
      pipeline_classification(pipelines, ctx.pipeline_auth) ||
      builtin_classification(route, path, ctx)
  end

  defp phoenix_route_info(router, route) do
    if route_info_available?(router) do
      method = route_info_method(route.verb)
      sample = sample_path(route.path)

      case Phoenix.Router.route_info(router, method, sample, "") do
        %{} = info -> info
        _ -> %{}
      end
    else
      %{}
    end
  end

  defp route_info_available?(router) do
    Code.ensure_loaded?(Phoenix.Router) and
      function_exported?(Phoenix.Router, :route_info, 4) and
      function_exported?(router, :__match_route__, 3)
  end

  defp route_info_method(:*), do: "GET"
  defp route_info_method(verb) when is_atom(verb), do: verb |> Atom.to_string() |> String.upcase()
  defp route_info_method(verb) when is_binary(verb), do: String.upcase(verb)

  defp sample_path(path) do
    segments =
      path
      |> String.split("/", trim: true)
      |> Enum.map(&sample_segment/1)

    "/" <> Enum.join(segments, "/")
  end

  defp sample_segment(":" <> _), do: "sample"
  defp sample_segment("*" <> _), do: "sample"
  defp sample_segment(segment), do: segment

  defp explicit_auth(map) when is_map(map) do
    case Map.get(map, :mana_auth) do
      level when level in @valid_levels -> level
      _ -> nil
    end
  end

  defp explicit_auth(_), do: nil

  defp pipeline_classification(pipelines, pipeline_auth) do
    Enum.find_value(pipelines, fn pipe ->
      case Map.get(pipeline_auth, pipe) do
        level when level in @valid_levels -> level
        _ -> nil
      end
    end)
  end

  defp builtin_classification(route, path, ctx) do
    cond do
      MapSet.member?(ctx.health_paths, path) -> :public
      route.plug == Mana.Webhook -> :webhook_signed
      dev_plug?(route.plug) or dev_path?(path, ctx.dev_prefixes) -> :dev_only
      true -> nil
    end
  end

  defp dev_plug?(plug) do
    plug in [Mana.Mail.PreviewPlug, Mana.Storage.LocalPlug, Moments.Recipes]
  end

  defp dev_path?(path, prefixes) do
    Enum.any?(prefixes, fn prefix ->
      path == prefix or String.starts_with?(path, prefix <> "/")
    end)
  end

  defp build_route_entry(route, auth, source) do
    method = normalize_method(route.verb)
    path = normalize_path(route.path)

    %{
      method: method,
      path: path,
      auth: auth && Atom.to_string(auth),
      source: Atom.to_string(source),
      plug: inspect(route.plug),
      action: route |> Map.get(:plug_opts) |> format_action()
    }
  end

  defp normalize_method(:*), do: "ANY"
  defp normalize_method(verb) when is_atom(verb), do: verb |> Atom.to_string() |> String.upcase()
  defp normalize_method(verb) when is_binary(verb), do: String.upcase(verb)

  defp format_action(action) when is_atom(action), do: Atom.to_string(action)
  defp format_action(other), do: inspect(other)

  defp collect_ash_json_api_routes(domains, prefix) do
    if Code.ensure_loaded?(AshJsonApi.Domain.Info) do
      for domain <- domains, route <- safe_json_api_routes(domain) do
        ash_route_entry(route, prefix)
      end
    else
      []
    end
  end

  defp ash_route_entry(route, prefix) do
    auth =
      if Mana.Resource.Info.public?(route.resource, route.action),
        do: "public",
        else: "authenticated"

    %{
      method: route.method |> to_string() |> String.upcase(),
      path: join_path(prefix, route.route),
      auth: auth,
      source: "ash_json_api",
      resource: inspect(route.resource),
      action: Atom.to_string(route.action)
    }
  end

  defp safe_json_api_routes(domain) do
    if Code.ensure_loaded?(domain) and AshJsonApi.Domain in Spark.extensions(domain),
      do: AshJsonApi.Domain.Info.routes(domain),
      else: []
  end

  defp collect_webhook_routes(webhooks) do
    for {prefix, paths} <- webhooks, sub <- List.wrap(paths) do
      %{
        method: "POST",
        path: join_path(prefix, sub),
        auth: "webhook_signed",
        source: "webhook"
      }
    end
  end

  defp join_path(prefix, suffix) do
    segments =
      String.split(to_string(prefix), "/", trim: true) ++
        String.split(to_string(suffix), "/", trim: true)

    "/" <> Enum.join(segments, "/")
  end

  defp normalize_path(path) do
    segments = String.split(path, "/", trim: true)
    "/" <> Enum.join(segments, "/")
  end
end
