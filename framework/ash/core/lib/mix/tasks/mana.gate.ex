defmodule Mix.Tasks.Mana.Gate do
  @shortdoc "Runs Mana.Gate (route auth, Ash policies, PII secrets, SQL safety, migrations) and exports contract_manifest.json"
  @moduledoc """
      mix mana.gate [--manifest path] [--json] [--check-migrations] [--no-sql-explain]

  Reads defaults from `config :my_app, :mana_gate` (e.g. `router:`, `repo:`,
  `domains:`, `pipeline_auth:`, `allow_unpolicied_resources:`,
  `allow_public_attributes:`, `webhooks:`, `json_api_prefix:`, `source_paths:`).
  """
  use Mix.Task

  alias Mana.Gate

  @impl true
  def run(args) do
    {opts, _rest} =
      OptionParser.parse!(args,
        strict: [
          manifest: :string,
          json: :boolean,
          check_migrations: :boolean,
          sql_explain: :boolean,
          source_path: :keep,
          router: :string,
          repo: :string
        ]
      )

    Mix.Task.run("app.config")
    Mix.Task.run("compile")

    app = Mix.Project.config()[:app]
    config = build_config(app, opts)
    config = maybe_start_repo(config)
    {mig_checked?, mig_findings} = maybe_check_migrations(opts[:check_migrations] == true)

    result =
      config
      |> Keyword.put(:migrations_checked?, mig_checked?)
      |> Keyword.put(:migration_findings, mig_findings)
      |> Gate.run()

    if manifest = opts[:manifest] do
      Gate.write_manifest!(result, manifest)
    end

    output(result, opts[:json] == true)

    if result.status != :passed do
      Mix.raise("Mana.Gate failed with #{length(result.findings)} finding(s)")
    end
  end

  defp build_config(app, opts) do
    base = Application.get_env(app, :mana_gate, [])
    domains = Keyword.get(base, :domains, Application.get_env(app, :ash_domains, []))
    repo = parse_module(opts[:repo]) || Keyword.get(base, :repo) || default_repo(app)
    router = parse_module(opts[:router]) || Keyword.get(base, :router)
    source_paths = source_paths(opts, base)
    explain? = Keyword.get(opts, :sql_explain, Keyword.get(base, :sql_explain?, not is_nil(repo)))

    base
    |> Keyword.put(:domains, domains)
    |> Keyword.put(:repo, repo)
    |> Keyword.put(:router, router)
    |> Keyword.put(:source_paths, source_paths)
    |> Keyword.put(:explain?, explain?)
  end

  defp default_repo(app) do
    app |> Application.get_env(:ecto_repos, []) |> List.first()
  end

  defp source_paths(opts, base) do
    case Keyword.get_values(opts, :source_path) do
      [] -> Keyword.get(base, :source_paths, ["lib"])
      paths -> paths
    end
  end

  defp parse_module(nil), do: nil
  defp parse_module(name), do: Module.concat([name])

  defp maybe_start_repo(config) do
    repo = config[:repo]

    if config[:explain?] and repo != nil and Code.ensure_loaded?(repo) do
      ensure_repo_started(repo, config)
    else
      Keyword.put(config, :explain?, false)
    end
  end

  defp ensure_repo_started(repo, config) do
    _ = Application.ensure_all_started(:ecto_sql)
    _ = Application.ensure_all_started(:postgrex)

    case repo.start_link(pool_size: 2, log: false) do
      {:ok, _pid} -> config
      {:error, {:already_started, _pid}} -> config
      {:error, _reason} -> Keyword.put(config, :explain?, false)
    end
  end

  defp maybe_check_migrations(false), do: {false, []}

  defp maybe_check_migrations(true) do
    if Code.ensure_loaded?(Mix.Tasks.AshPostgres.GenerateMigrations) do
      try do
        Mix.Task.reenable("ash_postgres.generate_migrations")
        Mix.Task.run("ash_postgres.generate_migrations", ["--check"])
        {true, []}
      rescue
        error ->
          {true,
           [
             %{
               judge: :migrations,
               severity: :error,
               code: "migration_drift",
               location: "priv/repo/migrations",
               message: Exception.message(error)
             }
           ]}
      end
    else
      {false, []}
    end
  end

  defp output(result, true), do: Mix.shell().info(Jason.encode!(result, pretty: true))
  defp output(result, false), do: Mix.shell().info(Gate.format_report(result))
end
