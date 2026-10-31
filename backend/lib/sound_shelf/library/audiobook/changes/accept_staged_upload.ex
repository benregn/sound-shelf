defmodule SoundShelf.Library.Audiobook.Changes.AcceptStagedUpload do
  @moduledoc """
  Accepts the identity of a staged upload reservation.

  A trusted caller stages an upload with `SoundShelf.Storage.stage_upload/3`
  and passes the returned reference as the private `staged_source` argument of
  the `accept_upload` action. The reference carries exactly three values: the
  reserved `audiobook_id`, the reserved `storage_directory` and the relative
  `source_path` of the staged source. The action copies them into the
  record's identity, its directory and its retained source reference, so no
  ordinary input can choose them.

  A rejected upload leaves its staged files behind, so the action cleans them
  up after its transaction: the known source is deleted first and the empty
  reservation afterwards. Only a known rejection is cleaned up. An unknown
  outcome, such as a database error that cannot say whether the record was
  written, keeps the staged source and stays an uncertain acceptance. The
  cleanup never touches a committed identity: a record with the same identity
  keeps its source, and a lookup that cannot read the outcome keeps the files
  too.

  `cleanup_rejected_source/2` is that same cleanup as a callable path. A
  rejection that Ash finds before the transaction, such as a missing or
  malformed staged reference, never reaches the transaction hook, so the
  trusted caller runs this path for those errors.

  The acceptance also starts the import. The action's own `after_action`
  hook inserts the import job inside the acceptance transaction, so the
  record and its job commit together or not at all. The job carries nothing
  but the audiobook ID; its worker, its queue and its three attempts are the
  worker's own defaults. An active job for the same identity is a conflict:
  the record is rolled back, so an audiobook never owns two active import
  jobs. A refused insert rolls the record back as well.

  A rolled-back acceptance is a known rejection. The cleanup after the
  transaction removes the staged source as well, because nothing was
  committed.
  """

  use Ash.Resource.Change

  alias Ash.Error.Changes.InvalidArgument
  alias Ash.Error.Framework
  alias Ash.Error.Invalid
  alias Ash.Error.Unknown
  alias SoundShelf.Library.Audiobook
  alias SoundShelf.Library.ImportWorker
  alias SoundShelf.Storage

  require Logger

  @reference_keys [:audiobook_id, :source_path, :storage_directory]

  # An active job is one the queue still owns: available, scheduled,
  # executing, retryable or suspended. The period is infinite, so an active
  # job blocks a second one for as long as it is active.
  @unique_states [:available, :scheduled, :executing, :retryable, :suspended]

  @impl Ash.Resource.Change
  def change(changeset, _opts, _context) do
    case staged_reference(changeset) do
      {:ok, reference} ->
        changeset
        |> Ash.Changeset.force_change_attribute(:id, reference.audiobook_id)
        |> Ash.Changeset.force_change_attribute(:storage_directory, reference.storage_directory)
        |> Ash.Changeset.force_change_attribute(:upload_path, reference.source_path)
        |> attach_cleanup(reference)
        |> attach_enqueue()

      :missing ->
        changeset

      {:error, reason} ->
        Ash.Changeset.add_error(changeset, invalid_reference(reason))
    end
  end

  @doc """
  Removes the staged source of a rejected upload.

  The reference is the one the trusted caller passed to the action. The
  cleanup is skipped when a record with the same identity exists, so a
  committed audiobook keeps its source.

  It returns `:ok` when the staged files are gone, `{:error, :committed}`
  when a committed audiobook owns the source, `{:error, :uncertain}` when the
  outcome of the acceptance could not be read, and `{:error, reason}` when
  the cleanup was refused.
  """
  @spec cleanup_rejected_source(map(), keyword()) :: :ok | {:error, atom()}
  def cleanup_rejected_source(reference, opts \\ []) do
    with {:ok, reference} <- validate_reference(reference),
         :ok <- ensure_uncommitted(reference.audiobook_id) do
      remove_staged_source(reference, opts)
    end
  end

  # The import job is inserted inside the acceptance transaction, so the
  # record and its job commit together. A failed insert or a conflict
  # returns an error, which rolls the record back with the job.
  defp attach_enqueue(changeset) do
    Ash.Changeset.after_action(changeset, fn _changeset, record ->
      enqueue_import(record)
    end)
  end

  # The job carries nothing but the audiobook ID. The worker, the queue and
  # the three attempts are the worker's own defaults. Oban's repo is
  # `SoundShelf.Repo`, the same repo as the action's transaction, so the
  # insert joins that transaction.
  defp enqueue_import(record) do
    job =
      ImportWorker.new(%{"audiobook_id" => record.id},
        unique: [
          fields: [:args, :queue, :worker],
          keys: [:audiobook_id],
          period: :infinity,
          states: @unique_states
        ]
      )

    case Oban.insert(job) do
      {:ok, %{conflict?: false}} -> {:ok, record}
      {:ok, %{conflict?: true}} -> {:error, conflict_error()}
      {:error, _changeset} -> refuse_enqueue(record)
    end
  rescue
    _exception -> refuse_enqueue(record)
  end

  # The job could not be inserted, so the acceptance is refused and the
  # record is rolled back. The report carries the generated identity only.
  defp refuse_enqueue(record) do
    Logger.warning("upload_acceptance_enqueue_failed event=upload_acceptance_enqueue_failed id=#{record.id}")

    {:error, insertion_error()}
  end

  # An active job for this identity already exists, so the acceptance is
  # refused and the record is rolled back.
  defp conflict_error do
    Invalid.exception(
      errors: [
        InvalidArgument.exception(
          field: :staged_source,
          message: "an import job for this upload is already active"
        )
      ]
    )
  end

  # The job could not be inserted, so the acceptance is refused and the
  # record is rolled back.
  defp insertion_error do
    Invalid.exception(
      errors: [
        InvalidArgument.exception(
          field: :staged_source,
          message: "the import job of this upload could not be started"
        )
      ]
    )
  end

  # The reference is private input, so it never arrives as ordinary input.
  defp staged_reference(changeset) do
    case Ash.Changeset.fetch_argument(changeset, :staged_source) do
      {:ok, reference} -> validate_reference(reference)
      :error -> :missing
    end
  end

  # The reference has to be exactly the three values of a staged source, and
  # the source has to live inside the reserved directory.
  defp validate_reference(reference) when is_map(reference) do
    keys = reference |> Map.keys() |> Enum.sort()

    with true <- keys == @reference_keys,
         %{audiobook_id: audiobook_id, storage_directory: directory, source_path: source_path} <-
           reference,
         true <- is_binary(audiobook_id) and is_binary(directory) and is_binary(source_path),
         true <- uuid_v7?(audiobook_id) do
      if String.starts_with?(source_path, directory <> "/") do
        {:ok, %{audiobook_id: audiobook_id, storage_directory: directory, source_path: source_path}}
      else
        {:error, :invalid_source_path}
      end
    else
      _invalid -> {:error, :invalid_reference}
    end
  end

  defp validate_reference(_reference), do: {:error, :invalid_reference}

  defp uuid_v7?(identity),
    do: match?({:ok, _uuid}, Ecto.UUID.dump(identity)) and String.at(identity, 14) == "7"

  defp invalid_reference(:invalid_source_path),
    do:
      InvalidArgument.exception(
        field: :staged_source,
        message: "must name a source inside the reserved directory"
      )

  defp invalid_reference(_reason),
    do:
      InvalidArgument.exception(
        field: :staged_source,
        message: "must be a staged source reference"
      )

  # The cleanup runs after the transaction, so a committed record is never
  # cleaned and a rolled back record leaves nothing behind.
  defp attach_cleanup(changeset, reference) do
    root = Ash.Changeset.get_argument(changeset, :storage_root)

    Ash.Changeset.after_transaction(changeset, fn _changeset, result ->
      case result do
        {:ok, record} -> {:ok, record}
        {:error, error} -> reject(reference, root, error)
      end
    end)
  end

  defp reject(reference, root, error) do
    if known_rejection?(error) do
      case cleanup_rejected_source(reference, root: root) do
        :ok -> {:error, rejection(error)}
        {:error, :committed} -> {:error, rejection(error)}
        {:error, :uncertain} -> {:error, uncertain(error)}
        {:error, _reason} -> {:error, rejection(error)}
      end
    else
      {:error, uncertain(error)}
    end
  end

  # Only a known rejection cleans up. An unknown outcome, such as a database
  # error that cannot say whether the record was written, keeps the staged
  # source and stays uncertain, so the caller never replays it blindly.
  defp known_rejection?(%Invalid{}), do: true

  defp known_rejection?(%Ash.Changeset{errors: errors}),
    do: errors != [] and Enum.all?(errors, &invalid_error?/1)

  defp known_rejection?(_error), do: false

  defp invalid_error?(%{class: :invalid}), do: true
  defp invalid_error?(_error), do: false

  # A known rejection is invalid input: nothing was committed, so the caller
  # may correct the upload and try again. A rejected changeset carries its
  # own errors.
  defp rejection(%Invalid{} = error), do: error
  defp rejection(error), do: Invalid.exception(errors: error_errors(error))

  # The outcome of the acceptance could not be read, so the caller has to
  # treat the acceptance as uncertain.
  defp uncertain(%Unknown{} = error), do: error
  defp uncertain(%Framework{} = error), do: error
  defp uncertain(error), do: Unknown.exception(errors: error_errors(error))

  defp error_errors(error), do: error |> Ash.Error.to_error_class() |> Map.get(:errors)

  # A record with the same identity owns the staged source, so it is kept.
  defp ensure_uncommitted(audiobook_id) do
    case Ash.get(Audiobook, audiobook_id) do
      {:ok, nil} -> :ok
      {:ok, _record} -> {:error, :committed}
      {:error, error} -> if not_found?(error), do: :ok, else: {:error, :uncertain}
    end
  end

  # A missing record is the known outcome of a rejected acceptance. Any other
  # failure leaves the outcome unknown.
  defp not_found?(%Ash.Error.Query.NotFound{}), do: true
  defp not_found?(%{errors: errors}) when is_list(errors), do: Enum.any?(errors, &not_found?/1)
  defp not_found?(_error), do: false

  defp remove_staged_source(reference, opts) do
    storage_opts = storage_options(opts)

    with {:ok, format} <- source_format(reference),
         :ok <- Storage.discard_source_attempt(reference, format, storage_opts),
         :ok <- Storage.discard_reservation(reference, storage_opts) do
      :ok
    else
      {:error, reason} ->
        Logger.warning(
          "upload_acceptance_cleanup_refused event=upload_acceptance_cleanup_refused id=#{reference.audiobook_id} reason=#{reason}"
        )

        {:error, reason}
    end
  end

  defp source_format(%{source_path: source_path}) do
    case Path.extname(source_path) do
      ".mp3" -> {:ok, :mp3}
      ".m4a" -> {:ok, :m4a}
      _extension -> {:error, :invalid_format}
    end
  end

  # Production uses the configured storage root; a test may pass its own.
  defp storage_options(opts) do
    case Keyword.get(opts, :root) do
      root when is_binary(root) -> [root: root]
      _root -> []
    end
  end
end
