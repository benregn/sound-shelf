defmodule SoundShelf.Library.Audiobook.AcceptanceOutcome do
  @moduledoc """
  The shared outcome rules of the acceptance transactions.

  An acceptance commits its record and its import job together. A rejected
  acceptance cleans up its own files after the transaction, and an unknown
  outcome keeps them, so the caller never replays an acceptance blindly.

  Both acceptance changes follow these rules, so they are written once here
  instead of once per source kind.
  """

  alias Ash.Error.Framework
  alias Ash.Error.Invalid
  alias Ash.Error.Unknown
  alias SoundShelf.Library.Audiobook

  @doc """
  Cleans up after the transaction of an acceptance.

  The cleanup runs only for a known rejection. The `cleanup` function removes
  the files of the rejected acceptance and answers `:ok` or
  `{:error, reason}`. A refused or uncertain cleanup keeps the files and
  answers the rejection of the acceptance.
  """
  @spec attach_cleanup(Ash.Changeset.t(), (-> :ok | {:error, atom()})) ::
          Ash.Changeset.t()
  def attach_cleanup(changeset, cleanup) do
    Ash.Changeset.after_transaction(changeset, fn _changeset, result ->
      case result do
        {:ok, record} -> {:ok, record}
        {:error, error} -> reject(cleanup, error)
      end
    end)
  end

  @doc """
  Answers whether the identity of an acceptance is already committed.

  A committed identity owns its files, so they are kept. A missing record is
  the known outcome of a rejected acceptance. Any other failure leaves the
  outcome unknown.
  """
  @spec ensure_uncommitted(String.t()) :: :ok | {:error, :committed} | {:error, :uncertain}
  def ensure_uncommitted(audiobook_id) do
    case Ash.get(Audiobook, audiobook_id) do
      {:ok, nil} -> :ok
      {:ok, _record} -> {:error, :committed}
      {:error, error} -> if not_found?(error), do: :ok, else: {:error, :uncertain}
    end
  end

  # Only a known rejection cleans up. An unknown outcome, such as a database
  # error that cannot say whether the record was written, keeps the files, so
  # the caller never replays it blindly.
  defp reject(cleanup, error) do
    if known_rejection?(error) do
      case cleanup.() do
        :ok -> {:error, rejection(error)}
        {:error, :uncertain} -> {:error, uncertain(error)}
        {:error, _reason} -> {:error, rejection(error)}
      end
    else
      {:error, uncertain(error)}
    end
  end

  @doc """
  Answers whether an acceptance failed in a known way.

  Only a known rejection cleans up. An unknown outcome, such as a database
  error that cannot say whether the record was written, keeps the files.
  """
  @spec known_rejection?(term()) :: boolean()
  def known_rejection?(%Invalid{}), do: true

  def known_rejection?(%Ash.Changeset{errors: errors}),
    do: errors != [] and Enum.all?(errors, &invalid_error?/1)

  def known_rejection?(_error), do: false

  defp invalid_error?(%{class: :invalid}), do: true
  defp invalid_error?(_error), do: false

  @doc """
  The error of a known rejection.

  A known rejection is invalid input: nothing was committed, so the caller
  may correct the input and try again. A rejected changeset carries its own
  errors.
  """
  @spec rejection(term()) :: Ash.Error.Invalid.t()
  def rejection(%Invalid{} = error), do: error
  def rejection(error), do: Invalid.exception(errors: error_errors(error))

  @doc """
  The error of an unknown outcome.

  The outcome of the acceptance could not be read, so the caller has to treat
  the acceptance as uncertain.
  """
  @spec uncertain(term()) :: Ash.Error.Unknown.t() | Ash.Error.Framework.t()
  def uncertain(%Unknown{} = error), do: error
  def uncertain(%Framework{} = error), do: error
  def uncertain(error), do: Unknown.exception(errors: error_errors(error))

  defp error_errors(error), do: error |> Ash.Error.to_error_class() |> Map.get(:errors)

  # A missing record is the known outcome of a rejected acceptance. Any other
  # failure leaves the outcome unknown.
  defp not_found?(%Ash.Error.Query.NotFound{}), do: true
  defp not_found?(%{errors: errors}) when is_list(errors), do: Enum.any?(errors, &not_found?/1)
  defp not_found?(_error), do: false
end
