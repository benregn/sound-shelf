defmodule SoundShelfWeb.HealthControllerTest do
  use SoundShelfWeb.ConnCase, async: false

  alias SoundShelf.Repo

  test "GET /health reports configured and absent commit SHAs in isolated applications" do
    script = """
    :ok = Ecto.Adapters.SQL.Sandbox.checkout(SoundShelf.Repo)
    conn = Phoenix.ConnTest.dispatch(Phoenix.ConnTest.build_conn(), SoundShelfWeb.Endpoint, :get, "/health", nil)
    IO.puts("HEALTH_RESPONSE=" <> conn.resp_body)
    """

    for {configured, expected} <- [{"a11d17", "a11d17"}, {"", "unknown"}] do
      {output, 0} =
        System.cmd("mix", ["run", "-e", script],
          env: [{"MIX_ENV", "test"}, {"COMMIT_SHA", configured}],
          stderr_to_stdout: true
        )

      assert [_match, response] = Regex.run(~r/HEALTH_RESPONSE=([^\n]+)/, output)
      assert Jason.decode!(response) == %{"status" => "ok", "commit" => expected}
    end
  end

  test "GET /health answers unavailable when the database cannot answer", %{conn: conn} do
    # A statement that fails outside the savepoint of the sandbox leaves the
    # transaction of this test in the failed state of the database, so the
    # statement of the probe fails with the error of the database. The
    # failure stays inside the transaction of the test, so the database
    # itself keeps every row it had.
    assert {:error, %Postgrex.Error{}} =
             Ecto.Adapters.SQL.query(
               Repo,
               "SELECT 1 FROM sound_shelf_table_that_does_not_exist",
               [],
               sandbox_subtransaction: false
             )

    conn = get(conn, ~p"/health")

    assert json_response(conn, :service_unavailable) == %{
             "status" => "unavailable",
             "commit" => Application.get_env(:sound_shelf, :commit_sha, "unknown")
           }
  end

  test "GET /health sets no session cookie", %{conn: conn} do
    conn = get(conn, ~p"/health")

    assert get_resp_header(conn, "set-cookie") == []
  end
end
