defmodule SoundShelf.Yoto.Connection.Validations.RequiredGrants do
  @moduledoc """
  The stored scopes must include every grant SoundShelf needs: the caller
  supplies the grants the provider confirmed, and this check refuses a save
  that would store a pair missing `user:content:manage`,
  `user:content:view` or `offline_access`. Requested-but-unconfirmed scopes
  can never reach this attribute.
  """
  use Ash.Resource.Validation

  @required ["user:content:manage", "user:content:view", "offline_access"]

  @doc "Returns the grants required both in authorization requests and in stored credentials."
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
