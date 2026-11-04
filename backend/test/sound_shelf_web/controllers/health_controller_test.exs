defmodule SoundShelfWeb.HealthControllerTest do
  use SoundShelfWeb.ConnCase, async: true

  test "GET /health answers ok when the database answers", %{conn: conn} do
    conn = get(conn, ~p"/health")

    assert response(conn, :ok) == "ok"
  end

  test "GET /health sets no session cookie", %{conn: conn} do
    conn = get(conn, ~p"/health")

    assert get_resp_header(conn, "set-cookie") == []
  end
end
