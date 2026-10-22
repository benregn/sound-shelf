defmodule SoundShelfWeb.PageController do
  use SoundShelfWeb, :controller

  def home(conn, _params) do
    render(conn, :home)
  end
end
