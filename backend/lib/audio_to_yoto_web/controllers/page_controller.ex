defmodule AudioToYotoWeb.PageController do
  use AudioToYotoWeb, :controller

  def home(conn, _params) do
    render(conn, :home)
  end
end
