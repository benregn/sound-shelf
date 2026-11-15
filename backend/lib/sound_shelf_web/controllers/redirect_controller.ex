defmodule SoundShelfWeb.RedirectController do
  use SoundShelfWeb, :controller

  def audiobooks(conn, _params) do
    redirect(conn, to: ~p"/audiobooks")
  end
end
