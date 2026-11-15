defmodule SoundShelfWeb.PageController do
  use SoundShelfWeb, :controller

  def home(conn, _params) do
    redirect(conn, to: ~p"/audiobooks")
  end
end
