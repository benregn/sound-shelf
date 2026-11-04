defmodule SoundShelfWeb.HealthControllerTest do
  use SoundShelfWeb.ConnCase, async: true

  alias SoundShelf.Repo

  test "GET /health answers ok with the commit sha when the database answers", %{conn: conn} do
    conn = get(conn, ~p"/health")

    assert json_response(conn, :ok) == %{
             "status" => "ok",
             "commit" => Application.get_env(:sound_shelf, :commit_sha, "unknown")
           }
  end

  test "GET /health reports unknown when the build named no commit", %{conn: conn} do
    conn = get(conn, ~p"/health")

    assert json_response(conn, :ok)["commit"] == "unknown"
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
