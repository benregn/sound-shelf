defmodule SoundShelf.ObanJobActivity do
  @moduledoc """
  Low-level reads of Oban job ownership.

  This module owns the `oban_jobs` table shape for callers that need a
  persisted queue-ownership answer. It carries no meaning about any one
  worker or queue; callers supply the exact identity they are asking about.
  A failed read raises: absence is an answer only when the read succeeds.
  """

  import Ecto.Query

  alias SoundShelf.Repo

  @doc """
  Whether one active job exists for the exact queue, worker, argument member
  and states.
  """
  @spec active?(String.t(), String.t(), String.t(), String.t(), [String.t()]) :: boolean()
  def active?(queue, worker, args_key, args_value, states)
      when is_binary(queue) and is_binary(worker) and is_binary(args_key) and
             is_binary(args_value) and is_list(states) do
    query =
      from(job in Oban.Job,
        where: job.worker == ^worker and job.queue == ^queue,
        where: fragment("?->>?", job.args, ^args_key) == ^args_value,
        where: job.state in ^states,
        select: true,
        limit: 1
      )

    Repo.one(query) == true
  end

  @doc """
  The values of one string argument member for the given job IDs, limited to
  one exact queue and worker. Jobs without the member are absent from the
  result.
  """
  @spec args_values([integer()], String.t(), String.t(), String.t()) :: [String.t()]
  def args_values(job_ids, queue, worker, args_key)
      when is_list(job_ids) and is_binary(queue) and is_binary(worker) and is_binary(args_key) do
    query =
      from(job in Oban.Job,
        where: job.id in ^job_ids and job.worker == ^worker and job.queue == ^queue,
        where: not is_nil(fragment("?->>?", job.args, ^args_key)),
        select: fragment("?->>?", job.args, ^args_key)
      )

    Repo.all(query)
  end
end
