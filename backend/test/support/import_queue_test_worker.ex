defmodule SoundShelf.Library.ImportQueueTestWorker do
  @moduledoc """
  A test-only worker for the import queue.

  The production import worker takes its audiobook ID from the job and
  nothing else. This worker keeps that contract: the job carries only the
  audiobook ID. The storage root of the test and the callback that reports
  the finished preparation come from the test that owns the queue, never
  from the job arguments and never from a global setting.

  The worker holds the job until the test releases it, so a test can keep
  one import waiting while it inspects the queue.

  This worker exists only in the test build. It shows how the queue
  behaves with one consumer; it is not the production dispatch. The
  production worker itself is exercised by its own tests.
  """

  use Oban.Worker, queue: :imports, max_attempts: 3

  alias SoundShelf.Library.ImportWorker

  # The process that owns the queue in the test.
  @controller :sound_shelf_import_queue_test

  @impl Oban.Worker
  def perform(%Oban.Job{args: %{"audiobook_id" => audiobook_id}} = job)
      when is_binary(audiobook_id) do
    case Process.whereis(@controller) do
      nil -> {:error, :unknown_audiobook}
      controller -> import_audiobook(controller, audiobook_id, job)
    end
  end

  def perform(%Oban.Job{}, _controller), do: {:error, :invalid_arguments}

  defp import_audiobook(controller, audiobook_id, job) do
    with {:ok, options} <- options(controller, audiobook_id),
         :ok <- hold(controller, audiobook_id) do
      result = ImportWorker.perform(job, options)

      send(controller, {:import_finished, audiobook_id})

      result
    end
  end

  # The trusted options of this call: the storage root of the test and the
  # callback that reports the finished preparation.
  defp options(controller, audiobook_id) do
    send(controller, {:import_request, audiobook_id, self()})

    receive do
      {:import_options, options} when is_list(options) -> {:ok, options}
    after
      5_000 -> {:error, :no_options}
    end
  end

  # The hold: the test releases the import when it is ready for it.
  defp hold(controller, audiobook_id) do
    send(controller, {:import_started, audiobook_id, self()})

    receive do
      {:import_release, ^audiobook_id} -> :ok
    after
      60_000 -> {:error, :not_released}
    end
  end
end
