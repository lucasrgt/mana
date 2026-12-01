defmodule ManaLint.Check.RawSqlInterpolation do
  use Credo.Check,
    base_priority: :high,
    category: :warning,
    param_defaults: [
      repos: [~r/(^|\.)Repo$/],
      allowed_paths: ManaLint.Code.fixture_paths() ++ [~r"(^|/)priv/repo/migrations/"],
      allowed_modules: [~r/^Mana\.Snapshot(\.|$)/, ~r/^Mana\.Gate\.Sql$/]
    ],
    explanations: [
      check: """
      Flags raw SQL strings built with interpolation (`\#{...}`) or runtime
      concatenation (`<>`) in `Repo.query*`, `Ecto.Adapters.SQL.query*`,
      `Ecto.Adapters.SQL.stream` or `fragment/1+`.

      Interpolating values into SQL bypasses parameter binding and opens SQL
      injection, and prevents `mix mana.gate` from validating the query against
      PostgreSQL with `PREPARE`.

      Instead, pass a literal SQL string with positional parameters (`$1`, `$2`
      or `?` in `fragment`) and pass runtime values in the params list:

          Repo.query!("SELECT id FROM orders WHERE org_id = $1", [org_id])
      """,
      params: [
        repos: "Modules that are Ecto repos (regexes or names).",
        allowed_paths: "Paths (regexes or substrings) exempted from this check.",
        allowed_modules: "Modules (regexes or substrings) exempted from this check."
      ]
    ]

  alias ManaLint.Code

  @sql_funs ~w(query query! query_many query_many! stream)a

  @impl true
  def run(%SourceFile{} = source_file, params) do
    if Code.listed?(Params.get(params, :allowed_paths, __MODULE__), source_file.filename) do
      []
    else
      issue_meta = IssueMeta.for(source_file, params)
      repos = Params.get(params, :repos, __MODULE__)
      allowed = Params.get(params, :allowed_modules, __MODULE__)

      for module <- source_file |> Code.ast() |> Code.modules(),
          not Code.listed?(allowed, module.name),
          node <- Code.module_calls(module),
          %{} = call <- [Code.call(node, module)],
          sql_arg = sql_argument(call, repos),
          dynamic_sql?(sql_arg),
          do: Code.issue(__MODULE__, issue_meta, node, message(call))
    end
  end

  defp sql_argument(%{module: "Ecto.Adapters.SQL", fun: fun, args: [_repo, sql | _]}, _)
       when fun in @sql_funs,
       do: sql

  defp sql_argument(%{module: module, fun: fun, args: [sql | _]}, repos)
       when is_binary(module) and fun in @sql_funs do
    if Code.listed?(repos, module), do: sql
  end

  defp sql_argument(%{module: m, fun: :fragment, args: [sql | _]}, _)
       when m in [nil, "Ecto.Query.API", "Ash.Expr"],
       do: sql

  defp sql_argument(_, _), do: nil

  defp dynamic_sql?(nil), do: false

  defp dynamic_sql?(ast) do
    ast
    |> Code.nodes()
    |> Enum.any?(fn
      {:<<>>, _, parts} -> Enum.any?(parts, &(not is_binary(&1)))
      {:<>, _, [_, _]} -> true
      _ -> false
    end)
  end

  defp message(call) do
    "`#{Code.name(call)}` builds SQL with string interpolation or `<>`: bind values as `$1` / `?` parameters instead."
  end
end
