defmodule SoundShelf.Yoto.CredentialError do
  @moduledoc "A bounded failure for AshCloak's required bang vault interface."
  defexception [:reason]

  @impl Exception
  def message(%{reason: reason}), do: "Yoto credentials: #{reason}"
end
