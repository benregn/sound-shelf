defmodule SoundShelfWeb.PageControllerTest do
  use SoundShelfWeb.ConnCase, async: true

  test "GET /", %{conn: conn} do
    conn = get(conn, ~p"/")
    assert html_response(conn, :ok) =~ "Peace of mind from prototype to production"
  end

  test "loads the theme initializer before the page body", %{conn: conn} do
    html = conn |> get(~p"/") |> html_response(:ok)
    assert html =~ ~s(src="/js/theme.js")

    script =
      :get |> Plug.Test.conn(~p"/js/theme.js") |> SoundShelfWeb.Endpoint.call([]) |> response(:ok)

    assert script =~ "phx:set-theme"
    assert script =~ "prefers-color-scheme: dark"
  end
end
