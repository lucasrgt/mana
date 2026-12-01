defmodule ManaLint.Check.SensitiveDataExposureTest do
  use Credo.Test.Case

  alias ManaLint.Check.SensitiveDataExposure, as: Check

  test "flags sensitive variables and fields passed to Logger or broadcasts" do
    """
    defmodule App.Auth do
      require Logger

      def login(user, password, access_token) do
        Logger.info("login failed for \#{user.email} with \#{password}")
        Logger.debug("token", access_token: access_token)
        AppWeb.Endpoint.broadcast("user:1", "auth", %{secret: user.provider_token})
      end
    end
    """
    |> to_source_file()
    |> run_check(Check)
    |> assert_issues(fn issues ->
      assert length(issues) == 3
    end)
  end

  test "allows safe identifiers, predicates, literals and redacted/length wrappers" do
    """
    defmodule App.Auth do
      require Logger

      def login(user, token, token_valid?) do
        Logger.info("webhook endpoint has no url or secret")
        Logger.info("login ok", user_id: user.id, valid: token_valid?, len: byte_size(token))
        Logger.warning("refresh", token_id: user.token_id, has_token: true)
      end
    end
    """
    |> to_source_file()
    |> run_check(Check)
    |> refute_issues()
  end
end
