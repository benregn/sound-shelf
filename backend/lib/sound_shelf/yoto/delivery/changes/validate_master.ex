defmodule SoundShelf.Yoto.Delivery.Changes.ValidateMaster do
  @moduledoc """
  Validates delivery eligibility before the write transaction starts.

  Filesystem size reads and FFprobe must not run inside the short database
  transaction. The ordinary path therefore runs them in a `before_transaction`
  hook. A fully atomic update cannot replay that hook, so the atomic path runs
  the same validation while the atomic changeset is being built — still before
  its transaction starts — preserving the persisted transition guard.

  The connection status is checked separately in the short action transaction.
  """

  use Ash.Resource.Change

  import Ash.Expr

  alias Ash.Error.Changes.InvalidArgument
  alias SoundShelf.Audio
  alias SoundShelf.Library
  alias SoundShelf.Library.MasterProbeGate
  alias SoundShelf.Yoto
  alias SoundShelf.Yoto.MarkedChapters
  alias SoundShelf.Yoto.MediaLimits
  alias SoundShelf.Yoto.ValidationOptions

  @max_size_bytes 100_000_000

  @impl Ash.Resource.Change
  def change(changeset, _opts, _context) do
    changeset
    |> cast_accepted_audiobook_id()
    |> Ash.Changeset.before_transaction(fn changeset ->
      case validate_master(changeset) do
        {:ok, positions} -> freeze_positions(changeset, positions)
        {:error, error} -> Ash.Changeset.add_error(changeset, error)
      end
    end)
    |> Ash.Changeset.before_action(fn changeset ->
      case connection() do
        :ok -> changeset
        {:error, error} -> Ash.Changeset.add_error(changeset, error)
      end
    end)
  end

  @impl Ash.Resource.Change
  def atomic(changeset, _opts, _context) do
    with {:ok, _positions} <- validate_master(changeset) do
      {:atomic, changeset, %{}, connection_validations()}
    end
  end

  @doc """
  Checks the owned master eligibility of one audiobook without a write.

  The options are trusted server options: `storage_root` chooses the root only
  in tests, while `probe` and `stat` are narrow seams used by the existing
  acceptance tests. The function reads filesystem metadata and probes media,
  but it never writes, enqueues or performs network input.
  """
  @spec check_master(String.t(), keyword()) :: :ok | {:error, atom()}
  def check_master(audiobook_id, opts) when is_binary(audiobook_id) do
    case probed_master(audiobook_id, opts) do
      {:ok, %{outcome: :available, media: media}} -> duration(media)
      {:ok, %{outcome: outcome}} -> {:error, outcome}
    end
  end

  def check_master(_audiobook_id, _opts), do: {:error, :not_found}

  @doc """
  Checks the explicitly accepted selection without consulting chapter drafts
  again. `nil` is the unchanged whole-master check; a stored list is the exact
  marked snapshot the retry must continue to use.
  """
  @spec check_stored_selection(String.t(), [integer()] | nil, keyword()) ::
          :ok | {:error, atom()}
  def check_stored_selection(audiobook_id, nil, opts), do: check_master(audiobook_id, opts)

  def check_stored_selection(audiobook_id, positions, opts)
      when is_binary(audiobook_id) and is_list(positions) do
    MarkedChapters.check_positions(audiobook_id, positions, opts)
  end

  def check_stored_selection(_audiobook_id, _positions, _opts),
    do: {:error, :marked_chapters_do_not_fit}

  @doc """
  Validates one explicit acceptance segmentation. A marked acceptance reads
  and returns the ordered draft positions once; whole-book acceptance returns
  `nil` and keeps every existing guard unchanged.
  """
  @spec check_accepted_selection(String.t(), atom() | nil, keyword()) ::
          {:ok, [integer()] | nil} | {:error, atom()}
  def check_accepted_selection(audiobook_id, segmentation, opts)
      when segmentation in [nil, :whole_book] do
    with :ok <- check_master(audiobook_id, opts) do
      {:ok, nil}
    end
  end

  def check_accepted_selection(audiobook_id, :marked_chapters, opts)
      when is_binary(audiobook_id) do
    MarkedChapters.acceptance_positions(audiobook_id, opts)
  end

  def check_accepted_selection(_audiobook_id, _segmentation, _opts),
    do: {:error, :marked_chapters_do_not_fit}

  # A fully atomic retry cannot replay a before_action hook. These atomic
  # validations make the same singleton-row status test part of the UPDATE
  # statement itself, so it is still read inside the short write transaction
  # without fetching or decrypting a credential. They intentionally mirror
  # SoundShelf.Yoto.Connection's singleton table (`yoto_connection`) and
  # fixed slot (1); keep them greppable with that resource if either moves.
  defp connection_validations do
    [
      {:atomic, [], expr(fragment("NOT EXISTS (SELECT 1 FROM yoto_connection WHERE slot = 1)")),
       connection_error(:not_connected)},
      {:atomic, [], expr(fragment("EXISTS (SELECT 1 FROM yoto_connection WHERE slot = 1 AND reconnect_required)")),
       connection_error(:reconnect_required)}
    ]
  end

  defp connection_error(code) do
    expr(
      error(^InvalidArgument, %{
        field: :audiobook_id,
        message: ^message(code),
        vars: %{code: ^code}
      })
    )
  end

  defp cast_accepted_audiobook_id(changeset) do
    SoundShelf.Yoto.Changes.CastAudiobookId.cast(changeset)
  end

  defp validate_master(changeset) do
    case audiobook_id(changeset) do
      nil ->
        {:error, refusal(:not_found)}

      audiobook_id ->
        validate_new_master(changeset, audiobook_id)
    end
  end

  defp validate_new_master(changeset, audiobook_id) do
    if duplicate_delivery?(changeset, audiobook_id) do
      {:error, refusal(:duplicate)}
    else
      validate_eligible_master(changeset, audiobook_id)
    end
  end

  defp validate_eligible_master(changeset, audiobook_id) do
    opts =
      [
        storage_root: storage_root(changeset),
        stat: ValidationOptions.stat(changeset)
      ] ++ ValidationOptions.probe_option(changeset)

    result =
      case changeset.action.name do
        :accept_delivery ->
          check_accepted_selection(
            audiobook_id,
            Ash.Changeset.get_argument(changeset, :segmentation),
            opts
          )

        _retry_or_recovery ->
          with :ok <-
                 check_stored_selection(audiobook_id, changeset.data.marked_positions_ms, opts) do
            {:ok, changeset.data.marked_positions_ms}
          end
      end

    selection_result(result)
  end

  defp selection_result({:ok, positions}), do: {:ok, positions}
  defp selection_result({:error, code}), do: {:error, refusal(code)}

  # Positions are never caller input. Acceptance freezes the server-read
  # snapshot through the same controlled force-change pattern as frozen
  # provider metadata; retries merely revalidate the stored value.
  defp freeze_positions(%{action: %{name: :accept_delivery}} = changeset, positions) do
    Ash.Changeset.force_change_attribute(changeset, :marked_positions_ms, positions)
  end

  defp freeze_positions(changeset, _positions), do: changeset

  # A delivery already owned by this audiobook always wins over the current
  # master/connection state: the useful answer is to use retry, not to make
  # the reason depend on whether the book is still eligible right now. The
  # unique index and its constraint translation still decide concurrent races.
  defp duplicate_delivery?(%{action: %{name: :accept_delivery}} = changeset, audiobook_id) do
    changeset.resource
    |> Ash.Query.filter(audiobook_id == ^audiobook_id)
    |> Ash.exists?()
  end

  defp duplicate_delivery?(_changeset, _audiobook_id), do: false

  defp audiobook_id(changeset) do
    Ash.Changeset.get_attribute(changeset, :audiobook_id) || changeset.data.audiobook_id
  end

  defp storage_root(changeset), do: Ash.Changeset.get_argument(changeset, :storage_root)

  # The owned ready master, resolved and probed by the library's own
  # composition. The probe it speaks with composes the shared pieces of the
  # owned master read around the delivery's own size limit: readability
  # first, then the size stated and bounded, then the probe — exactly as
  # the inlined chain ordered it, so an unreadable or oversized master
  # never pays for a probe. The gate's own refusals become the
  # composition's outcome untouched, because the probe is trusted
  # application code; only a failure of the probe itself is invalid media.
  defp probed_master(audiobook_id, opts) do
    private_arguments = %{probe: probe_gate(opts)}

    private_arguments =
      case Keyword.get(opts, :storage_root) do
        storage_root when is_binary(storage_root) ->
          Map.put(private_arguments, :storage_root, storage_root)

        _no_storage_root ->
          private_arguments
      end

    Library.probed_master(audiobook_id, private_arguments: private_arguments)
  end

  defp probe_gate(opts) do
    stat = Keyword.get(opts, :stat, &File.stat/1)
    probe = Keyword.get(opts, :probe, &Audio.probe/1)

    fn path ->
      with :ok <- MasterProbeGate.readable_master(path),
           {:ok, size} <- size(path, stat),
           :ok <- size_within_limit(size) do
        MasterProbeGate.probe_media(path, probe)
      end
    end
  end

  defp size(path, stat) do
    case stat.(path) do
      {:ok, %{size: size}} when is_integer(size) and size > 0 -> {:ok, size}
      _unavailable -> {:error, :master_unavailable}
    end
  end

  defp size_within_limit(size) when size <= @max_size_bytes, do: :ok
  defp size_within_limit(_size), do: {:error, :too_large}

  defp duration(media), do: MediaLimits.source_duration(media)

  defp connection do
    case Yoto.connection_status() do
      {:ok, nil} -> {:error, refusal(:not_connected)}
      {:ok, %{reconnect_required: true}} -> {:error, refusal(:reconnect_required)}
      {:ok, %{reconnect_required: false}} -> :ok
    end
  end

  defp refusal(code) do
    InvalidArgument.exception(
      field: :audiobook_id,
      message: message(code),
      vars: [code: code]
    )
  end

  defp message(:not_found), do: "Audiobook not found"

  defp message(:not_ready), do: "Audiobook is not ready"

  defp message(:master_unavailable), do: "The master file is missing or unreadable"

  defp message(:invalid_media), do: "The master audio could not be validated"

  defp message(:unknown_duration), do: "A valid audio duration could not be determined"

  defp message(:too_large), do: "Audio must be no larger than 100,000,000 bytes"

  defp message(:not_connected), do: "Yoto is not connected"

  defp message(:reconnect_required), do: "Yoto must be reconnected"

  defp message(:duplicate), do: "this audiobook already has a delivery; use retry"

  defp message(:no_chapter_marks), do: "mark a chapter first"

  defp message(:chapter_conflict),
    do: "chapter marks and the master file disagree, or a chapter save is in progress"

  defp message(:marked_chapters_do_not_fit),
    do: "the marked chapters cannot fit the Yoto playlist constraints"

  defp message(:chapter_audio_failed), do: "a playable chapter part could not be prepared"
end
