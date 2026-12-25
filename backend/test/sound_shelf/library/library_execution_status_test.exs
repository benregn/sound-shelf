defmodule SoundShelf.Library.LibraryExecutionStatusTest do
  @moduledoc """
  The library execution status calculation over the records it is loaded on.

  The calculation projects the transient execution status of every record a
  read returns, in record order. The job query it issues per projection stays
  bounded to the IDs of that projection, whatever size the read returns.
  """

  use SoundShelf.DataCase, async: true

  import Ecto.Query
  import SoundShelf.Generator

  alias SoundShelf.Library
  alias SoundShelf.Library.Audiobook
  alias SoundShelf.Repo

  require Ash.Query

  @master_path "A. Writer/The Long Book/The Long Book.m4a"

  # The ready record sits inside the first projection batch of every size.
  @ready_position 32

  test "projects the matching recorded activity of an executing attempt" do
    audiobook = generate(audiobook())
    attempted_at = DateTime.utc_now(:microsecond)
    job = import_job(audiobook.id)

    Oban.Job
    |> where([row], row.id == ^job.id)
    |> Repo.update_all(set: [state: "executing", attempt: 1, attempted_at: attempted_at])

    {:ok, _observed} =
      Library.record_import_stage(audiobook, %{},
        private_arguments: %{
          stage: :checking_published,
          job_id: job.id,
          attempt: 1,
          attempted_at: attempted_at
        }
      )

    [record] =
      Audiobook
      |> Ash.Query.filter(id == ^audiobook.id)
      |> Ash.Query.load(:library_execution_status)
      |> Ash.read!()

    assert record.library_execution_status.status == :running
    assert record.library_execution_status.activity == :verifying
  end

  test "a 63-record read projects every record with one bounded job query" do
    assert_projected(63, 1)
  end

  test "a 64-record read projects every record with one bounded job query" do
    assert_projected(64, 1)
  end

  test "a 65-record read projects every record with two bounded job queries" do
    assert_projected(65, 2)
  end

  test "a 50-record library list page projects every record with one scoped job query" do
    audiobooks = for _index <- 1..50, do: generate(audiobook())

    {page, queries} =
      capture_oban_queries(fn ->
        Audiobook
        |> Ash.Query.for_read(:list)
        |> Ash.Query.load(:library_execution_status)
        |> Ash.read!(page: [limit: 50])
      end)

    %{results: results} = page

    ids_desc =
      audiobooks
      |> Enum.map(& &1.id)
      |> Enum.sort(:desc)

    assert Enum.map(results, & &1.id) == ids_desc

    expected_statuses = List.duplicate(:queued, 50)

    assert Enum.map(results, & &1.library_execution_status.status) == expected_statuses

    assert [{query, params}] = queries
    assert query =~ "DISTINCT ON"

    queried_ids =
      params
      |> id_params()
      |> Enum.sort()

    assert queried_ids == Enum.sort(ids_desc)
  end

  # Generates count processing audiobooks, marks the one at @ready_position of
  # the ID order ready, reads them back with the calculation and checks the
  # projection: one status per record in record order, one bounded job query
  # per expected batch that reads only the supplied processing IDs.
  defp assert_projected(count, expected_queries) do
    audiobooks = for _index <- 1..count, do: generate(audiobook())

    sorted_ids =
      audiobooks
      |> Enum.map(& &1.id)
      |> Enum.sort()

    ready_id = Enum.at(sorted_ids, @ready_position)
    ready = Enum.find(audiobooks, &(&1.id == ready_id))

    {:ok, _ready} =
      Library.mark_ready(ready, %{}, private_arguments: %{master_path: @master_path})

    {records, queries} =
      capture_oban_queries(fn ->
        Audiobook
        |> Ash.Query.sort(id: :asc)
        |> Ash.Query.load(:library_execution_status)
        |> Ash.read!()
      end)

    assert Enum.map(records, & &1.id) == sorted_ids

    expected_statuses =
      Enum.map(sorted_ids, fn id -> if id == ready_id, do: :ready, else: :queued end)

    assert Enum.map(records, & &1.library_execution_status.status) == expected_statuses

    expected_id_sets =
      sorted_ids
      |> Enum.chunk_every(64)
      |> Enum.map(fn ids -> Enum.reject(ids, &(&1 == ready_id)) end)
      |> Enum.reject(&(&1 == []))

    assert length(queries) == expected_queries
    assert length(queries) == length(expected_id_sets)

    for {{query, params}, ids} <- Enum.zip(queries, expected_id_sets) do
      assert query =~ "DISTINCT ON"
      queried_ids = params |> id_params() |> Enum.sort()
      assert queried_ids == Enum.sort(ids)
    end
  end

  # The job of an audiobook, as the queue holds it.
  defp import_job(audiobook_id) do
    Oban.Job
    |> where([job], job.args["audiobook_id"] == ^audiobook_id)
    |> Repo.one!()
  end

  # Runs fun and returns its result together with every oban_jobs query it
  # issued, in the order the queries ran.
  defp capture_oban_queries(fun) do
    owner = self()
    handler = "library-status-query-#{System.unique_integer([:positive])}"
    event = Repo.config()[:telemetry_prefix] ++ [:query]

    :ok =
      :telemetry.attach(
        handler,
        event,
        fn _event, _measurements, metadata, owner ->
          if self() == owner and String.contains?(metadata.query, "oban_jobs") do
            send(owner, {:oban_query, metadata.query, metadata.params})
          end
        end,
        owner
      )

    try do
      result = fun.()
      {result, collect_oban_queries([])}
    after
      :telemetry.detach(handler)
    end
  end

  defp collect_oban_queries(queries) do
    receive do
      {:oban_query, query, params} -> collect_oban_queries([{query, params} | queries])
    after
      0 -> Enum.reverse(queries)
    end
  end

  # The bound audiobook IDs of an active-job query: the parameter that is a
  # list of UUIDs.
  defp id_params(params) do
    Enum.find(params, fn
      param when is_list(param) -> Enum.all?(param, &uuid?/1)
      _param -> false
    end)
  end

  defp uuid?(value), do: is_binary(value) and match?({:ok, _}, Ecto.UUID.cast(value))
end
