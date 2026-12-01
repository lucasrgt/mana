defmodule ManaLint.Check.UnclassifiedRouterRouteTest do
  use Credo.Test.Case

  alias ManaLint.Check.UnclassifiedRouterRoute, as: Check

  test "flags Phoenix router routes without classified pipeline or mana_auth metadata" do
    """
    defmodule AppWeb.Router do
      use Phoenix.Router

      get "/healthz", AppWeb.Health, :show
      get "/secret-leak", AppWeb.AdminController, :index
      post "/webhook-forgotten", AppWeb.WebhookController, :create
    end
    """
    |> to_source_file()
    |> run_check(Check)
    |> assert_issues(fn issues ->
      assert Enum.map(issues, & &1.line_no) == [5, 6]
    end)
  end

  test "allows classified pipelines, explicit mana_auth metadata and dev-gated routes" do
    """
    defmodule AppWeb.Router do
      use AppWeb, :router

      get "/healthz", AppWeb.Health, :show
      get "/livez", AppWeb.Health, :live
      get "/readyz", AppWeb.Health, :show

      get "/c/:slug", AppWeb.CatalogController, :show, private: %{mana_auth: :public}
      get "/f/:token", AppWeb.FiadoController, :show, metadata: %{mana_auth: :public}

      scope "/public" do
        pipe_through :public
        get "/status", AppWeb.StatusController, :show
      end

      scope "/webhooks", private: %{mana_auth: :webhook_signed} do
        post "/stripe", AppWeb.StripeWebhook, :create
      end

      scope "/api" do
        pipe_through :api
        get "/billing/save-offer", AppWeb.SaveOfferController, :show
      end

      if Application.compile_env(:app, :dev_routes, false) do
        get "/dev/mail", AppWeb.DevMail, :index
      end
    end
    """
    |> to_source_file()
    |> run_check(Check)
    |> refute_issues()
  end
end
