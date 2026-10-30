defmodule SoundShelfWeb.PageHTML do
  @moduledoc """
  Templates live in the `page_html` directory and are embedded at compile time.
  """
  use SoundShelfWeb, :html

  # The generated welcome page includes Phoenix branding and decorative artwork,
  # not application icons; preserve its original SVGs in the embedded template.
  # credo:disable-for-next-line Rbtz.CredoChecks.Design.RawSvgInHeex
  embed_templates "page_html/*"
end
