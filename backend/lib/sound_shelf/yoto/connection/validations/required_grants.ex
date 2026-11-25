defmodule SoundShelf.Yoto.Connection.Validations.RequiredGrants do
  @moduledoc """
  The stored scopes must include every grant SoundShelf needs: the caller
  supplies the grants the provider confirmed, and this check refuses a save
  that would store a pair missing `user:content:manage` or `offline_access`.
  Requested-but-unconfirmed scopes can never reach this attribute.
  """
  use Ash.Resource.Validation

  # The order is the requested-scope order of the authorization request —
  # `user:content:manage offline_access` — so the same list builds the
  # scope string and validates the confirmed grants.
  @required ["user:content:manage", "offline_access"]

  @doc false
  def required, do: @required

  @impl Ash.Resource.Validation
  def init(opts), do: {:ok, opts}

  @impl Ash.Resource.Validation
  def validate(changeset, _opts, _context) do
    scopes = Ash.Changeset.get_attribute(changeset, :scopes) || []

    if Enum.all?(@required, &(&1 in scopes)) do
      :ok
    else
      {:error, field: :scopes, message: "is missing required grants"}
    end
  end
end
