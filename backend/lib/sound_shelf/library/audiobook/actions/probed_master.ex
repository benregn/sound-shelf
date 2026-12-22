defmodule SoundShelf.Library.Audiobook.Actions.ProbedMaster do
  @moduledoc """
  The shared trusted resolution of an action's ready master, probed.

  One reload, ready check and owned resolution through `ReadyMaster`, then
  one probe of the resolved master. Every consumer that needs the master's
  own media truth — the chapter-write eligibility, the delivery validation,
  the restore action and the chapters page — reads it through this one
  composition instead of rebuilding the resolution and probe chain itself.
  The chapter-write worker is deliberately not one of them: it needs only
  the owned reference because the media operation now probes and decides
  the file whole.

  The outcome vocabulary is the composition's own: an absent record is
  `:not_found`, a record that is not ready is `:not_ready`, every other
  resolution failure of the owned master is `:master_unavailable`, and a
  failure of the default probe is `:invalid_media`. The probe function is
  a trusted per-call option, so a feature with its own ordering or its own
  seam speaks through its own probe; its refusal becomes the outcome
  untouched, because trusted input is never laundered.

  Only an available outcome carries the resolution: the typed owned-master
  reference, the absolute path of the master and its probed media. Every
  other outcome is only the outcome.
  """

  use Ash.TypedStruct

  alias SoundShelf.Audio
  alias SoundShelf.Library.Audiobook.Actions.ReadyMaster
  alias SoundShelf.Library.MasterProbeGate

  typed_struct do
    field :outcome, :atom, allow_nil?: false

    # The typed owned-master reference the resolution built and storage
    # validated. It is set only for an available master and never leaves
    # trusted server code.
    field :reference, :struct, constraints: [instance_of: SoundShelf.Storage.Master]

    # The absolute path of the owned master. It is set only for an available
    # master and never leaves trusted server code.
    field :path, :string

    # The probed media truth of the owned master. It is set only for an
    # available master.
    field :media, :map
  end

  @doc """
  Resolves the owned master of one audiobook ID and probes it.

  The audiobook ID is ordinary input; the storage root is trusted per-call
  input. Without it the resolution uses the configured root. The `:probe`
  option is trusted application code for this call — never user input — and
  defaults to the bounded audio probe whose failure is `:invalid_media`.
  """
  @spec resolve(String.t(), String.t() | nil, keyword()) :: {:ok, struct()}
  def resolve(audiobook_id, storage_root, opts \\ []) when is_binary(audiobook_id) do
    probe = Keyword.get(opts, :probe, &probe/1)

    case ready_master(audiobook_id, storage_root) do
      {:ok, reference, _master_path, path} ->
        {:ok, of_probe(probe.(path), reference, path)}

      {:error, outcome} ->
        {:ok, struct!(__MODULE__, outcome: outcome)}
    end
  end

  # The probe answer of an available master. The probe's own refusal passes
  # through as the outcome: a feature speaking through its own trusted probe
  # is answered in its own vocabulary, and the default probe's refusal is
  # the composition's invalid media.
  defp of_probe({:ok, media}, reference, path) do
    struct!(__MODULE__, outcome: :available, reference: reference, path: path, media: media)
  end

  defp of_probe({:error, reason}, _reference, _path) when is_atom(reason) do
    struct!(__MODULE__, outcome: reason)
  end

  # The owned ready master. The shared resolution decides existence and
  # readiness; everything else it refuses is the one bounded unavailability
  # of the master itself.
  defp ready_master(audiobook_id, storage_root) do
    case ReadyMaster.resolve(audiobook_id, storage_root) do
      {:ok, reference, master_path, path} ->
        {:ok, reference, master_path, path}

      {:error, reason} when reason in [:not_found, :not_ready] ->
        {:error, reason}

      {:error, _reason} ->
        {:error, :master_unavailable}
    end
  end

  # The default probe of the composition is the shared probe adaptation and
  # nothing more: a master that does not probe is invalid media, with no
  # readability gate of its own, exactly as the restore was always answered.
  defp probe(path), do: MasterProbeGate.probe_media(path, &Audio.probe/1)
end
