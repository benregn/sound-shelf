defmodule AudioToYotoWeb.PageHTML do
  @moduledoc """
  Templates live in the `page_html` directory and are embedded at compile time.
  """
  use AudioToYotoWeb, :html

  embed_templates "page_html/*"
end
