defmodule SoundShelf.Yoto.MarkedChapters do
  @moduledoc """
  Shared marked-chapter preflight, stable-master validation and interval planning.

  Acceptance snapshots the ordered draft positions once. Retries and workers
  revalidate only the persisted snapshot against the actual stable master
  version. A chapter operation that crosses that validation, a save or
  restore in flight, foreign embedded chapters and malformed positions all
  refuse before any playlist write.
  """

  alias SoundShelf.Audio
  alias SoundShelf.Library
  alias SoundShelf.Media
  alias SoundShelf.Storage
  alias SoundShelf.Yoto.MediaLimits

  @max_tracks 100
  @max_playlist_duration_seconds 18_000

  @type interval :: %{
          title: String.t(),
          start_ms: non_neg_integer(),
          end_ms: pos_integer(),
          duration_ms: pos_integer(),
          final?: boolean()
        }

  @type stable :: %{
          reference: Storage.Master.t(),
          filename: String.t(),
          media_type: String.t(),
          media: map(),
          path: String.t(),
          intervals: [interval()]
        }

  @type failure ::
          :no_chapter_marks
          | :chapter_conflict
          | :marked_chapters_do_not_fit
          | :master_unavailable
          | :invalid_media
          | :unknown_duration

  @doc """
  Reads and validates the acceptance-time draft positions of one audiobook.

  The positions are read once, after the chapter-operation state has already
  refused an active write or restore. The returned ordered list is the only
  snapshot the caller may persist; this function never falls back to whole
  book.
  """
  @spec acceptance_positions(String.t(), keyword()) ::
          {:ok, [non_neg_integer()]} | {:error, failure()}
  def acceptance_positions(audiobook_id, opts \\ []) when is_binary(audiobook_id) do
    with {:ok, state} <- chapter_state(audiobook_id),
         :ok <- usable_state(state),
         {:ok, positions} <- read_positions(audiobook_id),
         :ok <- check_positions_from_state(audiobook_id, positions, state, opts) do
      {:ok, positions}
    end
  end

  @doc """
  Validates one already accepted position snapshot without reading the draft again.
  """
  @spec check_positions(String.t(), term(), keyword()) :: :ok | {:error, failure()}
  def check_positions(audiobook_id, positions, opts \\ []) when is_binary(audiobook_id) do
    with_stable(audiobook_id, positions, opts, fn _stable -> :ok end)
  end

  @doc """
  Validates and uses one stable master version inside the stable-view bracket.

  The callback receives the typed master reference, safe filename, media type,
  probe result and planned delivery intervals. The bracket remains open for the
  callback, so every encoding or upload read inside it uses the same inode.
  """
  @spec with_stable(String.t(), term(), keyword(), (stable() -> result)) ::
          result | {:error, failure()}
        when result: var
  def with_stable(audiobook_id, positions, opts, use_stable)
      when is_binary(audiobook_id) and is_function(use_stable, 1) do
    with {:ok, initial_state} <- chapter_state(audiobook_id),
         :ok <- usable_state(initial_state) do
      with_stable_from_state(audiobook_id, positions, initial_state, opts, use_stable)
    end
  end

  # Acceptance brackets the draft snapshot with the state read that preceded
  # it. Re-reading the initial state after the marks query would miss a write
  # or restore that started and finished between those two reads.
  defp check_positions_from_state(audiobook_id, positions, initial_state, opts) do
    with_stable_from_state(audiobook_id, positions, initial_state, opts, fn _stable -> :ok end)
  end

  defp with_stable_from_state(audiobook_id, positions, initial_state, opts, use_stable) do
    with :ok <- positions_shape(positions),
         {:ok, master} <- master(audiobook_id, opts) do
      stable_read(master, audiobook_id, positions, initial_state, opts, use_stable)
    end
  end

  @doc """
  Plans the ordered half-open delivery intervals of one valid snapshot.

  A first mark after zero adds an `Introduction` interval for `[0, mark)`.
  Every mark starts `Chapter N`; the final chapter runs to EOF. Intervals are
  validated against the playlist duration ceiling and the current new-track
  duration policy.
  """
  @spec plan_intervals(term(), term()) :: {:ok, [interval()]} | {:error, failure()}
  def plan_intervals(duration, positions) when is_number(duration) and is_list(positions) do
    with :ok <- valid_duration(duration),
         :ok <- positions_shape(positions),
         :ok <- positions_within_duration(positions, duration) do
      duration_ms = round(duration * 1000)
      ends = tl(positions) ++ [duration_ms]

      chapters =
        positions
        |> Enum.zip(ends)
        |> Enum.with_index(1)
        |> Enum.map(fn {{start_ms, end_ms}, number} ->
          interval(start_ms, end_ms, "Chapter #{number}", duration_ms)
        end)

      intervals =
        case positions do
          [first | _rest] when first > 0 ->
            [interval(0, first, "Introduction", duration_ms) | chapters]

          _starts_at_zero ->
            chapters
        end

      if length(intervals) <= @max_tracks and Enum.all?(intervals, &interval_fits?/1) do
        {:ok, intervals}
      else
        {:error, :marked_chapters_do_not_fit}
      end
    end
  end

  def plan_intervals(duration, _positions) when is_number(duration) and duration <= 0,
    do: {:error, :unknown_duration}

  def plan_intervals(duration, _positions) when not is_number(duration),
    do: {:error, :unknown_duration}

  def plan_intervals(_duration, _positions), do: {:error, :marked_chapters_do_not_fit}

  defp stable_read(master, audiobook_id, positions, initial_state, opts, use_stable) do
    result =
      Storage.with_stable_view(
        master.reference,
        fn path ->
          with {:ok, media} <- probe_stable(path, master, opts),
               :ok <- unchanged_state(audiobook_id, initial_state),
               :ok <- embedded_chapters(media, positions),
               {:ok, intervals} <- plan_intervals(media.duration, positions) do
            use_stable.(%{
              reference: master.reference,
              filename: master.filename,
              media_type: master.media_type,
              media: media,
              path: path,
              intervals: intervals
            })
          end
        end,
        storage_options(opts)
      )

    case result do
      {:error, reason}
      when reason in [
             :master_missing,
             :not_owned,
             :unsafe_file,
             :unsafe_storage_root,
             :invalid_reference,
             :view_failed
           ] ->
        {:error, :master_unavailable}

      result ->
        result
    end
  end

  defp probe_stable(path, master, opts) do
    case Keyword.get(opts, :probe) do
      probe when is_function(probe, 1) -> probe_result(probe.(path))
      _default -> probe_result(Audio.probe(path, format_path: master.filename))
    end
  end

  defp probe_result({:ok, media}) when is_map(media), do: {:ok, media}
  defp probe_result({:error, _reason}), do: {:error, :invalid_media}
  defp probe_result(_unexpected), do: {:error, :invalid_media}

  defp embedded_chapters(media, positions) do
    case Media.check_marked_chapters(media, positions) do
      :ok ->
        :ok

      {:error, :chapter_mismatch} ->
        {:error, :chapter_conflict}

      {:error, :invalid_chapters} ->
        {:error, :marked_chapters_do_not_fit}

      {:error, reason}
      when reason in [
             :invalid_media,
             :unsupported_format,
             :unsupported_channels,
             :unsupported_sample_rate
           ] ->
        {:error, :invalid_media}

      {:error, _reason} ->
        {:error, :chapter_conflict}
    end
  end

  defp master(audiobook_id, opts) do
    private_arguments = private_arguments(opts)

    case Library.master_download(audiobook_id, private_arguments: private_arguments) do
      {:ok, %{outcome: :available} = master} -> {:ok, master}
      {:ok, %{outcome: :not_ready}} -> {:error, :master_unavailable}
      {:ok, _unavailable} -> {:error, :master_unavailable}
      {:error, _error} -> {:error, :master_unavailable}
    end
  end

  defp private_arguments(opts) do
    case Keyword.get(opts, :storage_root) do
      storage_root when is_binary(storage_root) -> %{storage_root: storage_root}
      _default -> %{}
    end
  end

  defp storage_options(opts) do
    case Keyword.get(opts, :storage_root) do
      storage_root when is_binary(storage_root) -> [root: storage_root]
      _default -> []
    end
  end

  defp read_positions(audiobook_id) do
    case Library.list_chapter_marks(audiobook_id) do
      {:ok, marks} when is_list(marks) ->
        positions = Enum.map(marks, & &1.position_ms)

        case positions do
          [] -> {:error, :no_chapter_marks}
          positions -> {:ok, positions}
        end

      {:error, _error} ->
        {:error, :chapter_conflict}
    end
  end

  defp chapter_state(audiobook_id) do
    case Library.chapter_write_state(audiobook_id) do
      {:ok, state} -> {:ok, state}
      {:error, _error} -> {:error, :chapter_conflict}
    end
  end

  defp usable_state(%{saving: false}), do: :ok
  defp usable_state(_state), do: {:error, :chapter_conflict}

  defp unchanged_state(audiobook_id, initial_state) do
    with {:ok, state} <- chapter_state(audiobook_id),
         :ok <- usable_state(state) do
      if state.latest_job_id == initial_state.latest_job_id do
        :ok
      else
        {:error, :chapter_conflict}
      end
    end
  end

  defp valid_duration(duration) when is_number(duration) and duration > 0 do
    if duration <= @max_playlist_duration_seconds do
      :ok
    else
      {:error, :marked_chapters_do_not_fit}
    end
  end

  defp valid_duration(_duration), do: {:error, :unknown_duration}

  # The accepted order is the order being validated. Sorting here would turn
  # a nonconforming stored snapshot into a different snapshot.
  defp positions_shape(positions) when is_list(positions) do
    cond do
      positions == [] ->
        {:error, :no_chapter_marks}

      not Enum.all?(positions, &(is_integer(&1) and &1 >= 0)) ->
        {:error, :marked_chapters_do_not_fit}

      not strictly_increasing?(positions) ->
        {:error, :marked_chapters_do_not_fit}

      true ->
        :ok
    end
  end

  defp positions_shape(_positions), do: {:error, :marked_chapters_do_not_fit}

  defp strictly_increasing?([first, second | rest]),
    do: first < second and strictly_increasing?([second | rest])

  defp strictly_increasing?(_single_or_empty), do: true

  defp positions_within_duration(positions, duration) do
    if List.last(positions) < round(duration * 1000) do
      :ok
    else
      {:error, :marked_chapters_do_not_fit}
    end
  end

  defp interval(start_ms, end_ms, title, duration_ms) do
    %{
      title: title,
      start_ms: start_ms,
      end_ms: end_ms,
      duration_ms: end_ms - start_ms,
      final?: end_ms == duration_ms
    }
  end

  defp interval_fits?(interval) do
    interval.duration_ms > 0 and
      MediaLimits.source_duration(%{duration: interval.duration_ms / 1000}) == :ok
  end
end
