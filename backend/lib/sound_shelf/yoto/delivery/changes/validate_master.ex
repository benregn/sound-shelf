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
  alias SoundShelf.Yoto

  @max_size_bytes 100_000_000
  @max_duration_seconds 3_600

  @impl Ash.Resource.Change
  def change(changeset, _opts, _context) do
    changeset
    |> cast_accepted_audiobook_id()
    |> Ash.Changeset.before_transaction(fn changeset ->
      case validate_master(changeset) do
        :ok -> changeset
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
    with :ok <- validate_master(changeset) do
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

  # Acceptance takes the ID as a string so malformed input receives the same
  # bounded not-found refusal as an unknown ID rather than a type-cast error.
  defp cast_accepted_audiobook_id(changeset) do
    case Ash.Changeset.get_argument(changeset, :audiobook_id) do
      nil ->
        changeset

      audiobook_id when is_binary(audiobook_id) ->
        case Ecto.UUID.cast(audiobook_id) do
          {:ok, uuid} -> Ash.Changeset.change_attribute(changeset, :audiobook_id, uuid)
          :error -> Ash.Changeset.add_error(changeset, refusal(:not_found))
        end
    end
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
    opts = [
      storage_root: storage_root(changeset),
      probe: probe(changeset),
      stat: stat(changeset)
    ]

    case check_master(audiobook_id, opts) do
      :ok -> :ok
      {:error, code} -> {:error, refusal(code)}
    end
  end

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

  defp probe(changeset) do
    case Ash.Changeset.get_argument(changeset, :probe) do
      nil -> &Audio.probe/1
      probe when is_function(probe, 1) -> probe
    end
  end

  defp stat(changeset) do
    case Ash.Changeset.get_argument(changeset, :stat) do
      nil -> &File.stat/1
      stat when is_function(stat, 1) -> stat
    end
  end

  # The owned ready master, resolved and probed by the library's own
  # composition. The probe it speaks with is the validation's own gate: the
  # size is stated and bounded before the probe runs, exactly as the inlined
  # chain ordered it, so an unreadable or oversized master never pays for a
  # probe. The gate's own refusals become the composition's outcome
  # untouched, because the probe is trusted application code; only a failure
  # of the probe itself is invalid media.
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
      with :ok <- readable(path),
           {:ok, size} <- size(path, stat),
           :ok <- size_within_limit(size) do
        probe_media(path, probe)
      end
    end
  end

  # The gate's own probe answer. The media truth passes through untouched;
  # every failure of the probe itself is the bounded invalid media, and the
  # raw substrate reason never leaves the gate.
  defp probe_media(path, probe) do
    case probe.(path) do
      {:ok, media} -> {:ok, media}
      {:error, _reason} -> {:error, :invalid_media}
    end
  end

  # The delivery never probes a master it cannot even open: an unreadable
  # master is the bounded unavailability of the master itself, exactly as
  # the served resolution ordered it, never invalid media.
  defp readable(path) do
    case File.open(path, [:read, :binary, :non_blocking]) do
      {:ok, file} ->
        _closed = File.close(file)
        :ok

      {:error, _reason} ->
        {:error, :master_unavailable}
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

  defp duration(media) when is_map(media) do
    case Map.get(media, :duration) do
      duration when is_number(duration) and duration > 0 and duration < @max_duration_seconds ->
        :ok

      duration when is_number(duration) and duration >= @max_duration_seconds ->
        {:error, :too_long}

      _unknown_or_invalid ->
        {:error, :unknown_duration}
    end
  end

  defp duration(_media), do: {:error, :unknown_duration}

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
  defp message(:too_long), do: "Audio must be shorter than 60 minutes"
  defp message(:too_large), do: "Audio must be no larger than 100,000,000 bytes"
  defp message(:not_connected), do: "Yoto is not connected"
  defp message(:reconnect_required), do: "Yoto must be reconnected"
  defp message(:duplicate), do: "this audiobook already has a delivery; use retry"
end
