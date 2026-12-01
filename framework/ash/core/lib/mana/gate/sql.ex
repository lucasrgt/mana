defmodule Mana.Gate.Sql do
  @moduledoc """
  Scans Elixir source files for raw SQL calls (`Repo.query*`,
  `Ecto.Adapters.SQL.query*`, `Ecto.Adapters.SQL.stream`, `fragment/1+`),
  rejects runtime interpolation/concatenation, and optionally validates every
  static SQL query against a migrated PostgreSQL database using `PREPARE`.
  """

  alias Ecto.Adapters.SQL

  @compile {:no_warn_undefined, [SQL]}

  @sql_funs ~w(query query! query_many query_many! stream)a
  @default_excluded_modules ["Mana.Snapshot"]
  @preparable_prefix ~r/\A\s*(?:WITH|SELECT|INSERT|UPDATE|DELETE|VALUES)\b/i

  @doc """
  Scans `source_paths` for raw SQL queries. When `:repo` is given and
  `:explain?` is true, validates static queries against PostgreSQL via `PREPARE`.
  Returns `{stats, findings}`.
  """
  def check(opts \\ []) do
    source_paths = Keyword.get(opts, :source_paths, ["lib"])
    excluded_paths = Keyword.get(opts, :excluded_paths, [])
    excluded_modules = Keyword.get(opts, :excluded_modules, @default_excluded_modules)
    repo = Keyword.get(opts, :repo)
    explain? = Keyword.get(opts, :explain?, not is_nil(repo))

    files = collect_files(source_paths, excluded_paths)
    {static_queries, interp_findings} = scan_files(files, excluded_modules)

    {explained_count, explain_findings} =
      if explain? and not is_nil(repo) do
        verify_with_prepare(repo, static_queries)
      else
        {0, []}
      end

    stats = %{
      files_scanned: length(files),
      static_queries: length(static_queries),
      prepared_queries: explained_count,
      explain_ran: explain? and not is_nil(repo)
    }

    {stats, interp_findings ++ explain_findings}
  end

  defp collect_files(paths, excluded) do
    paths
    |> Enum.flat_map(fn path ->
      cond do
        File.regular?(path) -> [path]
        File.dir?(path) -> Path.wildcard(Path.join(path, "**/*.ex"))
        true -> []
      end
    end)
    |> Enum.reject(&excluded_path?(&1, excluded))
    |> Enum.uniq()
    |> Enum.sort()
  end

  defp excluded_path?(file, patterns) do
    Enum.any?(patterns, fn
      %Regex{} = r -> Regex.match?(r, file)
      sub when is_binary(sub) -> String.contains?(file, sub)
    end)
  end

  defp scan_files(files, excluded_modules) do
    Enum.reduce(files, {[], []}, fn file, {queries, findings} ->
      case File.read!(file) |> Code.string_to_quoted(file: file) do
        {:ok, ast} ->
          {q, f} = scan_ast(ast, file, excluded_modules)
          {queries ++ q, findings ++ f}

        {:error, _} ->
          {queries, findings}
      end
    end)
  end

  defp scan_ast(ast, file, excluded_modules) do
    {_, {queries, findings}} =
      Macro.prewalk(ast, {[], []}, fn
        {:defmodule, _, [alias_ast, [do: body]]}, acc ->
          mod_name = module_name(alias_ast)

          if Enum.any?(excluded_modules, &String.contains?(mod_name, &1)) do
            {nil, acc}
          else
            attrs = module_string_attrs(body)
            {q, f} = scan_body(body, file, attrs)
            {nil, {elem(acc, 0) ++ q, elem(acc, 1) ++ f}}
          end

        node, acc ->
          {node, acc}
      end)

    {queries, findings}
  end

  defp module_name({:__aliases__, _, parts}), do: Enum.map_join(parts, ".", &to_string/1)
  defp module_name(other), do: inspect(other)

  defp module_string_attrs(body) do
    {_, attrs} =
      Macro.prewalk(body, %{}, fn
        {:defmodule, _, _}, acc ->
          {nil, acc}

        {:@, _, [{key, _, [val]}]}, acc when is_atom(key) and is_binary(val) ->
          {nil, Map.put(acc, key, val)}

        node, acc ->
          {node, acc}
      end)

    attrs
  end

  defp scan_body(body, file, attrs) do
    {_, acc} =
      Macro.prewalk(body, {[], []}, fn
        {:defmodule, _, _}, acc ->
          {nil, acc}

        node, {queries, findings} ->
          case extract_sql_call(node) do
            nil ->
              {node, {queries, findings}}

            {kind, sql_ast, line} ->
              {node, classify_sql(sql_ast, kind, file, line, attrs, queries, findings)}
          end
      end)

    acc
  end

  defp extract_sql_call({{:., meta, [target, fun]}, _, args})
       when fun in @sql_funs and is_list(args) do
    cond do
      sql_adapter?(target) and match?([_, _ | _], args) ->
        {:query, Enum.at(args, 1), meta[:line] || 1}

      repo_target?(target) and args != [] ->
        {:query, hd(args), meta[:line] || 1}

      true ->
        nil
    end
  end

  defp extract_sql_call({:fragment, meta, [sql | _]}), do: {:fragment, sql, meta[:line] || 1}

  defp extract_sql_call({{:., meta, [target, :fragment]}, _, [sql | _]}) do
    if fragment_target?(target), do: {:fragment, sql, meta[:line] || 1}
  end

  defp extract_sql_call(_), do: nil

  defp sql_adapter?({:__aliases__, _, parts}),
    do: List.last(parts) == :SQL or parts == [:Ecto, :Adapters, :SQL]

  defp sql_adapter?(_), do: false

  defp repo_target?({:__aliases__, _, parts}), do: List.last(parts) == :Repo
  defp repo_target?(_), do: false

  defp fragment_target?({:__aliases__, _, parts}),
    do: parts in [[:Ecto, :Query, :API], [:Ash, :Expr]]

  defp fragment_target?(_), do: false

  defp classify_sql(sql_ast, kind, file, line, attrs, queries, findings) do
    cond do
      dynamic_sql?(sql_ast) ->
        finding = %{
          judge: :sql_safety,
          severity: :error,
          code: "sql_interpolation",
          location: "#{file}:#{line}",
          message:
            "Raw SQL at #{file}:#{line} uses interpolation or <> concatenation; bind values as $1/? parameters"
        }

        {queries, findings ++ [finding]}

      sql = static_sql(sql_ast, attrs) ->
        {queries ++ [%{file: file, line: line, kind: kind, sql: sql}], findings}

      true ->
        {queries, findings}
    end
  end

  defp dynamic_sql?(ast) do
    {_, found} =
      Macro.prewalk(ast, false, fn
        {:<<>>, _, parts} = node, acc ->
          {node, acc or Enum.any?(parts, &(not is_binary(&1)))}

        {:<>, _, [_, _]} = node, _acc ->
          {node, true}

        node, acc ->
          {node, acc}
      end)

    found
  end

  defp static_sql(sql, _attrs) when is_binary(sql), do: sql

  defp static_sql({:@, _, [{key, _, nil}]}, attrs) when is_atom(key), do: Map.get(attrs, key)

  defp static_sql(_, _attrs), do: nil

  defp verify_with_prepare(repo, queries) do
    preparable =
      Enum.filter(queries, fn q ->
        q.kind == :query and Regex.match?(@preparable_prefix, q.sql)
      end)

    Enum.reduce(preparable, {0, []}, fn query, {count, findings} ->
      case prepare_query(repo, query) do
        :ok ->
          {count + 1, findings}

        {:error, reason} ->
          finding = %{
            judge: :sql_safety,
            severity: :error,
            code: "sql_prepare_failed",
            location: "#{query.file}:#{query.line}",
            message: "PostgreSQL rejected SQL at #{query.file}:#{query.line}: #{reason}"
          }

          {count, findings ++ [finding]}
      end
    end)
  end

  # PREPARE parses, resolves tables/columns/functions and checks parameter types
  # against the real migrated schema without executing mutations.
  defp prepare_query(repo, %{sql: sql}) do
    stmt = "__mana_gate_#{System.unique_integer([:positive])}"
    clean_sql = String.trim_trailing(String.trim(sql), ";")

    case SQL.query(repo, "PREPARE #{stmt} AS #{clean_sql}", []) do
      {:ok, _} ->
        _ = SQL.query(repo, "DEALLOCATE #{stmt}", [])
        :ok

      {:error, error} ->
        {:error, format_pg_error(error)}
    end
  end

  defp format_pg_error(%{postgres: %{message: msg} = pg}) do
    case Map.get(pg, :detail) do
      detail when is_binary(detail) and detail != "" -> "#{msg} (#{detail})"
      _ -> msg
    end
  end

  defp format_pg_error(error), do: Exception.message(error)
end
