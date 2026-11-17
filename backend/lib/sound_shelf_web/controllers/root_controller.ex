defmodule SoundShelfWeb.RootController do
  use SoundShelfWeb, :controller

  def index(conn, _params) do
    redirect(conn, to: ~p"/audiobooks")
  end
end
