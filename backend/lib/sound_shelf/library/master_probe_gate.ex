defmodule SoundShelf.Library.MasterProbeGate do
  @moduledoc """
  The probe gates of the owned master read.

  The master-read composition probes through a trusted per-call probe, and a
  feature with its own ordering speaks through a gate of its own. The pieces
  every such gate agrees on live here once: the master's readability — it
  has to open and it has to hold something — and the probe adaptation whose
  failure is the bounded invalid media. The chapter-write eligibility speaks
  the standard gate as it is; the delivery validation composes the same
  pieces around its own size limit, so the readability rule has exactly one
  home no matter which feature ordered what around it.

  The vocabulary is the composition's own: an unreadable or empty master is
  `:master_unavailable`, a failure of the probe itself is `:invalid_media`,
  and the raw substrate reason never leaves the gate. The composition's
  default probe stays the bare adaptation — the restore answers an
  unreadable or empty master as invalid media, exactly as it always has —
  so nothing here is part of the default path.
  """

  @doc """
  Builds the standard probe gate of an owned master read.

  The gate answers `:master_unavailable` for a master that cannot even be
  opened or that holds nothing, and never probes it; a master that reads is
  probed, and a failure of the probe itself is `:invalid_media`. The probe
  is trusted application code — never user input.
  """
  @spec readable_probe((String.t() -> {:ok, map()} | {:error, atom()})) ::
          (String.t() -> {:ok, map()} | {:error, :master_unavailable | :invalid_media})
  def readable_probe(probe) do
    fn path ->
      with :ok <- readable_master(path) do
        probe_media(path, probe)
      end
    end
  end

  @doc """
  The readability of the owned master every master read shares.

  The master has to be readable and it has to hold something: open failure
  is unavailable, and so is a master that holds no bytes at all. The size is
  read from the opened file itself, so no second path is looked up. Nothing
  is read and nothing is decoded.
  """
  @spec readable_master(String.t()) :: :ok | {:error, :master_unavailable}
  def readable_master(path) do
    case File.open(path, [:read, :binary, :non_blocking]) do
      {:ok, file} ->
        size = :file.position(file, :eof)
        _closed = File.close(file)

        case size do
          {:ok, bytes} when is_integer(bytes) and bytes > 0 -> :ok
          _empty_or_unknown -> {:error, :master_unavailable}
        end

      {:error, _reason} ->
        {:error, :master_unavailable}
    end
  end

  @doc """
  The probe adaptation of an owned master read.

  The media truth passes through untouched; every failure of the probe
  itself is the bounded invalid media, and the raw substrate reason never
  leaves the gate.
  """
  @spec probe_media(String.t(), (String.t() -> {:ok, map()} | {:error, atom()})) ::
          {:ok, map()} | {:error, :invalid_media}
  def probe_media(path, probe) do
    case probe.(path) do
      {:ok, media} -> {:ok, media}
      {:error, _reason} -> {:error, :invalid_media}
    end
  end
end
