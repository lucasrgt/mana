defmodule Mana.GateTest do
  use ExUnit.Case, async: true

  defmodule SecureResource do
    use Ash.Resource,
      domain: Mana.GateTest.Domain,
      data_layer: Ash.DataLayer.Ets,
      authorizers: [Ash.Policy.Authorizer],
      extensions: [Mana.Resource]

    attributes do
      uuid_primary_key :id
      attribute :name, :string, public?: true
      attribute :hashed_password, :string, sensitive?: true, public?: false
      attribute :token_id, :string, public?: true
    end

    actions do
      defaults [:read, :destroy, create: [:name]]
    end

    policies do
      policy always() do
        authorize_if always()
      end
    end
  end

  defmodule InsecureResource do
    use Ash.Resource,
      domain: Mana.GateTest.BadDomain,
      data_layer: Ash.DataLayer.Ets,
      extensions: [Mana.Resource]

    attributes do
      uuid_primary_key :id
      attribute :user_id, :uuid
      attribute :provider_token, :string, public?: true, sensitive?: false
      attribute :api_key, :string, public?: false, sensitive?: false
    end

    privacy do
      subject(:user_id)
      export([:provider_token])
      erase(:delete)
    end

    actions do
      defaults [:read, :destroy]
    end
  end

  defmodule Domain do
    use Ash.Domain, validate_config_inclusion?: false

    resources do
      resource SecureResource
    end
  end

  defmodule BadDomain do
    use Ash.Domain, validate_config_inclusion?: false

    resources do
      resource InsecureResource
    end
  end

  defmodule FakeRouter do
    def __routes__ do
      [
        %{
          verb: :get,
          path: "/healthz",
          plug: FakeHealth,
          plug_opts: :show,
          private: %{},
          metadata: %{}
        },
        %{
          verb: :get,
          path: "/c/:slug",
          plug: FakeCatalog,
          plug_opts: :show,
          private: %{mana_auth: :public},
          metadata: %{}
        },
        %{
          verb: :get,
          path: "/api/billing/save-offer",
          plug: FakeBilling,
          plug_opts: :show,
          private: %{},
          metadata: %{pipe_through: [:api]}
        },
        %{
          verb: :post,
          path: "/__moments",
          plug: Moments.Recipes,
          plug_opts: [],
          private: %{},
          metadata: %{}
        }
      ]
    end
  end

  defmodule LeakyRouter do
    def __routes__ do
      [
        %{
          verb: :post,
          path: "/admin/nuke",
          plug: FakeAdmin,
          plug_opts: :nuke,
          private: %{},
          metadata: %{pipe_through: []}
        }
      ]
    end
  end

  test "passes when routes, policies, secrets and SQL are all valid" do
    dir = Path.join(System.tmp_dir!(), "mana_gate_ok_#{System.unique_integer([:positive])}")
    File.mkdir_p!(dir)
    on_exit(fn -> File.rm_rf!(dir) end)

    File.write!(
      Path.join(dir, "safe.ex"),
      """
      defmodule SafeSql do
        def run(id), do: App.Repo.query!("SELECT $1::text", [id])
      end
      """
    )

    result =
      Mana.Gate.run(
        domains: [Domain],
        router: FakeRouter,
        pipeline_auth: %{api: :authenticated},
        webhooks: [{"/webhooks", ["stripe"]}],
        source_paths: [dir],
        explain?: false
      )

    assert result.status == :passed
    assert result.findings == []
    assert result.judges.route_auth.status == :passed
    assert result.judges.ash_policies.status == :passed
    assert result.judges.pii_secrets.status == :passed
    assert result.judges.sql_safety.status == :passed
    assert result.judges.sql_safety.static_queries == 1

    paths = Enum.map(result.manifest.routes, &{&1.method, &1.path, &1.auth})
    assert {"GET", "/healthz", "public"} in paths
    assert {"GET", "/c/:slug", "public"} in paths
    assert {"GET", "/api/billing/save-offer", "authenticated"} in paths
    assert {"POST", "/webhooks/stripe", "webhook_signed"} in paths
    assert {"POST", "/__moments", "dev_only"} in paths

    manifest_path = Path.join(dir, "contract_manifest.json")
    assert :ok == Mana.Gate.write_manifest!(result, manifest_path)
    decoded = manifest_path |> File.read!() |> Jason.decode!()
    assert decoded["version"] == 1
    assert length(decoded["routes"]) == 5
  end

  test "fails on unclassified route, missing policy, exposed secret and interpolated SQL" do
    dir = Path.join(System.tmp_dir!(), "mana_gate_bad_#{System.unique_integer([:positive])}")
    File.mkdir_p!(dir)
    on_exit(fn -> File.rm_rf!(dir) end)

    File.write!(
      Path.join(dir, "bad.ex"),
      """
      defmodule BadSql do
        def run(id), do: App.Repo.query!("SELECT * FROM users WHERE id = '\#{id}'", [])
      end
      """
    )

    result =
      Mana.Gate.run(
        domains: [BadDomain],
        router: LeakyRouter,
        source_paths: [dir],
        explain?: false
      )

    assert result.status == :failed
    codes = Enum.map(result.findings, & &1.code)
    assert "unclassified_route" in codes
    assert "missing_authorizer" in codes
    assert "public_secret_attribute" in codes
    assert "unsensitive_secret_attribute" in codes
    assert "exported_secret_attribute" in codes
    assert "sql_interpolation" in codes
    assert Mana.Gate.format_report(result) =~ "Mana.Gate FAILED"
  end

  test "fails with router_not_found if configured router module does not exist" do
    result =
      Mana.Gate.run(
        domains: [Domain],
        router: Mana.GateTest.NonExistentRouter,
        source_paths: [],
        explain?: false
      )

    assert result.status == :failed
    assert Enum.any?(result.findings, &(&1.code == "router_not_found"))
  end
end
