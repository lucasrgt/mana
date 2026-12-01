defmodule Mana.Gate do
  @moduledoc """
  Compile-and-introspect verification gate for AI agents and pre-push checks.

  Runs four BEAM-backed judges over the compiled application:
  - `:route_auth` — every Phoenix and AshJsonApi route has an explicit access classification
  - `:ash_policies` — every Ash resource declares `Ash.Policy.Authorizer` and policies
  - `:pii_secrets` — sensitive credential attributes are never `public?: true`, unsensitive or exported
  - `:sql_safety` — raw SQL forbids interpolation/concatenation and validates against PostgreSQL via `PREPARE`

  Produces a deterministic contract manifest (`manifest/1`) consumed by `mana gate`
  for cross-repo Flutter/Web route verification.
  """

  alias Mana.Gate.{Policies, Routes, Sql}

  @doc """
  Runs all configured judges and returns a structured result map:

      %{
        status: :passed | :failed,
        judges: %{...},
        findings: [...],
        manifest: %{version: 1, routes: [...], resources: [...]}
      }
  """
  def run(opts \\ []) do
    domains = Keyword.get(opts, :domains, [])
    {routes, route_findings} = Routes.check(opts)
    {resources, policy_findings, secret_findings} = Policies.check(domains, opts)
    {sql_stats, sql_findings} = Sql.check(opts)
    migration_findings = Keyword.get(opts, :migration_findings, [])

    findings =
      route_findings ++ policy_findings ++ secret_findings ++ sql_findings ++ migration_findings

    judges = %{
      route_auth: judge_result(route_findings, %{routes: length(routes)}),
      ash_policies: judge_result(policy_findings, %{resources: length(resources)}),
      pii_secrets: judge_result(secret_findings, %{resources: length(resources)}),
      sql_safety: judge_result(sql_findings, sql_stats),
      migrations:
        judge_result(migration_findings, %{
          checked: Keyword.get(opts, :migrations_checked?, false)
        })
    }

    %{
      status: if(findings == [], do: :passed, else: :failed),
      judges: judges,
      findings: findings,
      manifest: %{
        version: 1,
        routes: routes,
        resources: resources
      }
    }
  end

  @doc "Writes `result.manifest` as pretty JSON to `path`, creating parent directories."
  def write_manifest!(result, path) do
    path |> Path.dirname() |> File.mkdir_p!()
    File.write!(path, Jason.encode!(result.manifest, pretty: true))
    :ok
  end

  @doc "Formats a human-readable summary of a `Mana.Gate.run/1` result."
  def format_report(result) do
    header =
      "Mana.Gate #{result.status |> Atom.to_string() |> String.upcase()} · " <>
        "#{length(result.manifest.routes)} routes · " <>
        "#{length(result.manifest.resources)} resources · " <>
        "#{length(result.findings)} findings"

    lines =
      Enum.map(result.findings, fn f ->
        "  [#{f.judge}] #{f.code} (#{f.location}): #{f.message}"
      end)

    Enum.join([header | lines], "\n")
  end

  defp judge_result(findings, meta) do
    Map.merge(meta, %{
      status: if(findings == [], do: :passed, else: :failed),
      findings: length(findings)
    })
  end
end
