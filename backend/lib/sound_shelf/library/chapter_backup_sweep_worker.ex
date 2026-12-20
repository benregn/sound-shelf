defmodule SoundShelf.Library.ChapterBackupSweepWorker do
  @moduledoc """
  Deletes aged chapter-write artifacts inside owned library folders.

  The worker is a plain Oban worker on the `maintenance` queue, scheduled
  monthly through the cron service. Its job arguments carry nothing: the
  storage root and every other technical setting come from the server's
  own configuration, never from the job. The sweep itself lives in the
  storage module, which owns the ownership validation and the deletion;
  the worker only reports a refusal as a failed job.
  """

  use Oban.Worker,
    queue: :maintenance,
    max_attempts: 3

  alias SoundShelf.Library
  alias SoundShelf.PubSubBroadcast
  alias SoundShelf.Storage

  @impl Oban.Worker
  def perform(%Oban.Job{} = job), do: perform(job, [])

  @doc """
  Runs the job with trusted per-call options.

  The options are application code for this call, never job arguments: the
  `:root` is the storage root and the remaining options are the storage
  module's own technical options.
  """
  def perform(%Oban.Job{args: args}, opts) when map_size(args) == 0 do
    with {:ok, removed} <- Storage.sweep_chapter_backups(opts) do
      announce_sweep(removed)
      :ok
    end
  end

  def perform(%Oban.Job{}, _opts), do: {:error, :invalid_arguments}

  # The sweep is monthly and the application is single-user, so one small
  # topic is enough. The announcement is best-effort invalidation only: the
  # files are already swept, and a missed publication never changes them.
  defp announce_sweep(removed) when removed > 0 do
    PubSubBroadcast.broadcast(
      SoundShelf.PubSub,
      Library.chapter_backup_sweep_topic!(),
      {:chapter_backups_swept}
    )

    :ok
  end

  defp announce_sweep(_removed), do: :ok
end
