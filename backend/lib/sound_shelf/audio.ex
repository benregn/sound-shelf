defmodule SoundShelf.Audio do
  @moduledoc """
  The FFmpeg/FFprobe substrate: bounded process execution, media probing and
  the supported-format allowlist.

  Nothing here knows about audiobooks, the library or the local files.
  `SoundShelf.Media` prepares and verifies masters on top of it,
  `SoundShelf.Storage` validates the files it owns with it, and
  `SoundShelf.HLS` runs its acquisition commands through it.

  `run/3` executes one trusted executable path with a literal argument array.
  It interpolates no shell, applies a finite deadline and finite output limits,
  and returns fixed failure atoms instead of raw diagnostics.

  `probe/2` autodetects the container restricted to the one approved demuxer of
  the supported formats and probes it again with that demuxer forced. It permits
  only local file protocols, disables MOV external data references and absolute
  aliases, and returns the validated, normalized result or a fixed atom.

  The supported formats are the single upload allowlist: MP3 audio in MP3 files
  and AAC audio in approved MPEG-4/M4A containers. `formats/0` returns them for
  a caller that builds its own input guidance, and `format_for_path/1` resolves
  one by filename extension.
  """

  alias SoundShelf.Audio.Formats
  alias SoundShelf.Audio.GapScan
  alias SoundShelf.Audio.Probe
  alias SoundShelf.Audio.Runner

  @type probe_result :: Probe.t()

  @doc "Runs one trusted executable with a literal argument array and finite limits."
  @spec run(String.t(), [String.t()], keyword()) :: {:ok, map()} | {:error, atom()}
  defdelegate run(executable, args, opts \\ []), to: Runner

  @doc "Probes one trusted local path with the approved demuxer of its format."
  @spec probe(String.t(), keyword()) :: {:ok, probe_result()} | {:error, atom()}
  defdelegate probe(path, opts \\ []), to: Probe

  @doc """
  Scans one trusted local path for quiet gaps and reports their ends, in
  seconds, as bounded chapter-start suggestions.
  """
  @spec scan_gaps(String.t(), keyword()) :: {:ok, GapScan.Result.t()} | {:error, atom()}
  defdelegate scan_gaps(path, opts \\ []), to: GapScan, as: :scan

  @doc "Returns the supported source formats."
  @spec formats() :: [map()]
  defdelegate formats(), to: Formats, as: :all

  @doc "Resolves the supported source format of a filename."
  @spec format_for_path(String.t()) :: {:ok, map()} | {:error, :unsupported_format}
  defdelegate format_for_path(path), to: Formats, as: :for_path
end
