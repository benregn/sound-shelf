defmodule SoundShelf.Library.Audiobook.ReservedIdentity do
  @moduledoc """
  The shared reserved-identity contract of the acceptance changes.

  Both acceptance changes take the private reference of a reservation that a
  trusted caller made through `SoundShelf.Storage`. Whatever the source kind,
  the reference names the same two reserved values: a UUIDv7 `audiobook_id`
  and a `storage_directory` of one author and one book inside the relative
  path bound. Those invariants are written once here; the source-specific
  shape of each reference stays with its own change.

  The module only reads values. The storage module owns the reservation on
  disk and the resource owns the attribute constraints, so nothing here
  touches the filesystem.
  """

  @max_relative_bytes 1024

  @doc """
  Answers whether the shared fields of a reference name a reserved identity.

  The identity is a UUIDv7 and the directory is an author and a book below
  the storage root: exactly two nonempty components, neither `.` nor `..`,
  inside the relative path bound. Source-specific fields are not read.
  """
  @spec validate(term()) :: :ok | {:error, :invalid_reference}
  def validate(%{audiobook_id: identity, storage_directory: directory})
      when is_binary(identity) and is_binary(directory) do
    if uuid_v7?(identity) and reserved_directory?(directory) do
      :ok
    else
      {:error, :invalid_reference}
    end
  end

  def validate(_reference), do: {:error, :invalid_reference}

  @doc """
  The storage options of a call.

  Production uses the configured storage root; a test may pass its own binary
  root. Anything else leaves the configured root in place.
  """
  @spec storage_options(keyword()) :: keyword()
  def storage_options(opts) do
    case Keyword.get(opts, :root) do
      root when is_binary(root) -> [root: root]
      _root -> []
    end
  end

  # The reserved directory is an author and a book below the storage root.
  defp reserved_directory?(directory) do
    case String.split(directory, "/") do
      [author, book] ->
        author not in ["", ".", ".."] and book not in ["", ".", ".."] and
          byte_size(directory) <= @max_relative_bytes

      _other ->
        false
    end
  end

  defp uuid_v7?(identity),
    do: match?({:ok, _uuid}, Ecto.UUID.dump(identity)) and String.at(identity, 14) == "7"
end
