defmodule SoundShelf.Audio.GapScan do
  @moduledoc """
  Scans one trusted local media file for quiet gaps with the pinned FFmpeg's
  `silencedetect`.

  The scan is the chapter helper's suggestion pass: it reports the *ends* of
  quiet gaps as candidate chapter starts, in time order. A gap end is a
  suggestion only when real audio follows it, so a silence that runs to the
  end of the file never becomes one. The suggestions are bounded in count
  and the scan is bounded in time and output: the detector runs at
  −40 dB / 2.5 s with a shared 30 second budget for the scan and its
  duration probe, and at most 150 suggestions are kept. Truncation is
  reported instead of implying a complete scan.

  The input restrictions are the probe's own: local file protocols only,
  the one approved demuxer forced, and MOV external data references and
  absolute aliases disabled. The path must already belong to the caller's
  storage boundary.

  The scan never writes, never decodes to a file and never keeps the
  process output. Its result is a list of positions in seconds; what the
  user does with them is not this module's business.
  """

  alias SoundShelf.Audio.Formats
  alias SoundShelf.Audio.Probe
  alias SoundShelf.Audio.Runner

  # The one useful threshold of the phase-1 spike: quiet enough and long
  # enough to be a chapter boundary, not an ordinary pause.
  @noise_floor "-40"
  @minimum_gap_seconds "2.5"

  # The finite bounds of one scan: a shared time budget for the scan and
  # its duration probe, and a bounded number of suggestions.
  @timeout_ms 30_000
  @max_suggestions 150

  # A gap end this close to the end of the file has no real audio after it.
  @eof_margin_seconds 0.1

  defmodule Result do
    @moduledoc "The bounded suggestions of one finished scan."

    @type t :: %__MODULE__{
            suggestions: [float()],
            total: non_neg_integer(),
            truncated: boolean()
          }

    @enforce_keys [:suggestions, :total, :truncated]
    defstruct [:suggestions, :total, :truncated]
  end

  @doc """
  Scans one trusted local path for quiet gaps.

  Returns the bounded suggestions in time order, or a fixed atom. A scan
  that runs out of its time budget reports `:timeout` and no suggestions;
  an incomplete scan never implies a complete one.
  """
  @spec scan(String.t(), keyword()) :: {:ok, Result.t()} | {:error, atom()}
  def scan(path, opts \\ []) do
    started = System.monotonic_time(:millisecond)

    with {:ok, format} <- Formats.for_path(path),
         executable when is_binary(executable) <- System.find_executable("ffmpeg"),
         {:ok, media} <- Probe.probe(path, timeout: Keyword.get(opts, :timeout, @timeout_ms)),
         {:ok, output} <- run_scan(executable, path, format, started, opts) do
      {:ok, suggestions(output.stderr, media.duration, opts)}
    else
      nil -> {:error, :scan_failed}
      {:error, reason} when is_atom(reason) -> {:error, reason}
      _invalid -> {:error, :scan_failed}
    end
  end

  defp run_scan(executable, path, format, started, opts) do
    elapsed = System.monotonic_time(:millisecond) - started
    remaining = Keyword.get(opts, :timeout, @timeout_ms) - elapsed

    if remaining <= 0 do
      {:error, :timeout}
    else
      Runner.run(executable, arguments(path, format), timeout: remaining)
    end
  end

  # The scan decodes the first audio stream through the silence detector
  # and produces nothing. The input restrictions are the probe's own. The
  # detector's findings are read from stderr, so the statistics line stays
  # out of it.
  defp arguments(path, format) do
    isolation =
      if format.demuxer == "mov", do: ["-enable_drefs", "0", "-use_absolute_path", "0"], else: []

    ["-nostdin", "-nostats", "-hide_banner", "-protocol_whitelist", "file", "-f", format.demuxer] ++
      isolation ++
      [
        "-i",
        Path.expand(path),
        "-map",
        "0:a:0",
        "-af",
        "silencedetect=n=#{@noise_floor}dB:d=#{@minimum_gap_seconds}",
        "-f",
        "null",
        "-"
      ]
  end

  # The end of every quiet gap, in time order, except the ones no real
  # audio follows. At most max_suggestions are kept; truncation is reported
  # instead of implying a complete scan.
  defp suggestions(stderr, duration, opts) do
    max_suggestions = Keyword.get(opts, :max_suggestions, @max_suggestions)

    ends =
      for [_all, ending] <- Regex.scan(~r/silence_end: (\d+(?:\.\d+)?)/, stderr) do
        # The detector prints a whole-second end as a bare integer —
        # `silence_end: 4` without a decimal point — which String.to_float/1
        # rejects. Float.parse/1 reads both forms.
        {seconds, ""} = Float.parse(ending)
        seconds
      end

    usable = Enum.filter(ends, &(&1 < duration - @eof_margin_seconds))
    total = length(usable)

    %Result{
      suggestions: Enum.take(usable, max_suggestions),
      total: total,
      truncated: total > max_suggestions
    }
  end
end
