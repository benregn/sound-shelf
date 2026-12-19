defmodule SoundShelf.Storage.ChapterBackupSweepWorker do
  @moduledoc """
  Deletes chapter backups older than thirty days inside owned library
  folders.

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
    with {:ok, _removed} <- Storage.sweep_chapter_backups(opts) do
      :ok
    end
  end

  def perform(%Oban.Job{}, _opts), do: {:error, :invalid_arguments}
end
