defmodule SoundShelfWeb.Api.RetryTest do
  @moduledoc """
  `PATCH /api/audiobooks/:id/retry` — the JSON:API retry of a failed import.

  The envelope is the native update document — `data.id` names the same
  audiobook as the path and `data.attributes` is empty — and a refusal
  changes nothing and enqueues nothing.
  """

  use SoundShelfWeb.ConnCase, async: true

  import Ecto.Query
  import SoundShelf.Generator

  alias SoundShelf.Library
  alias SoundShelf.Repo

  # The states the queue still owns.
  @active_states ["available", "scheduled", "executing", "retryable", "suspended"]

  test "retries a failed audiobook and commits one fresh import job", %{conn: conn} do
    audiobook = failed_audiobook()

    conn = retry(conn, audiobook.id)

    assert conn.status == 200
    assert ["application/vnd.api+json"] = get_resp_header(conn, "content-type")

    %{"data" => data} = Jason.decode!(conn.resp_body)
    assert data["type"] == "audiobooks"
    assert data["id"] == audiobook.id

    # the response is the same fixed status projection as the read route
    assert data["attributes"] == %{
             "state" => "processing",
             "execution_status" => %{
               "status" => "queued",
               "activity" => nil,
               "last_error" => nil
             },
             "activity" => nil,
             "audio_error" => nil,
             "cover_warning" => nil,
             "web_path" => "/audiobooks/#{audiobook.id}"
           }

    # the transition committed with the identity, the book and the approved
    # metadata untouched, and the error of the failed attempt cleared
    retried = Library.get_audiobook!(audiobook.id)
    assert retried.state == :processing
    assert retried.last_error == nil
    assert retried.id == audiobook.id
    assert retried.title == audiobook.title
    assert retried.author == audiobook.author
    assert retried.storage_directory == audiobook.storage_directory

    # exactly one fresh import job, carrying only the audiobook ID, beside
    # the finished job of the first attempt
    assert [job] = jobs(audiobook.id, @active_states)
    assert job.worker == "SoundShelf.Library.ImportWorker"
    assert job.queue == "imports"
    assert job.state == "available"
    assert job.args == %{"audiobook_id" => audiobook.id}
    assert [%Oban.Job{state: "completed"}] = jobs(audiobook.id, ~w(completed cancelled discarded))
  end

  test "a non-failed audiobook is refused and starts no import", %{conn: conn} do
    audiobook = generate(audiobook())

    conn = retry(conn, audiobook.id)

    assert conn.status == 400
    assert ["application/vnd.api+json"] = get_resp_header(conn, "content-type")

    # the guarded action's refusal comes back as the package's native
    # error for the failed state transition
    %{"errors" => [error]} = Jason.decode!(conn.resp_body)
    assert error["status"] == "400"
    assert error["code"] == "something_went_wrong"
    assert error["title"] == "SomethingWentWrong"

    # the state is unchanged and the only job is the first attempt's
    assert Library.get_audiobook!(audiobook.id).state == :processing
    assert [%Oban.Job{}] = jobs(audiobook.id, @active_states)
    assert Repo.aggregate(Oban.Job, :count) == 1
  end

  test "the envelope must name the path's id and carry empty attributes", %{conn: _conn} do
    audiobook = failed_audiobook()

    resource_data = resource(audiobook.id)

    refused_documents = [
      # an `id` that is not the path's
      %{"data" => Map.put(resource_data, "id", Ash.UUIDv7.generate())},
      # no `id` at all
      %{"data" => %{"type" => "audiobooks", "attributes" => %{}}},
      # no `type` at all
      %{"data" => %{"id" => audiobook.id, "attributes" => %{}}},
      # an `id` beside attributes
      %{"data" => Map.put(resource_data, "attributes", %{"title" => "chosen"})},
      # a `null` where the empty object belongs
      %{"data" => Map.put(resource_data, "attributes", nil)},
      # a type that is not the resource's
      %{"data" => Map.put(resource_data, "type", "imports")}
    ]

    for document <- refused_documents do
      refused =
        build_conn()
        |> put_req_header("content-type", "application/vnd.api+json")
        |> put_req_header("accept", "application/vnd.api+json")
        |> patch(~p"/api/audiobooks/#{audiobook.id}/retry", Jason.encode!(document))

      assert refused.status in 400..499, "#{inspect(document)} was not refused"
      assert %{"errors" => [_error | _rest]} = Jason.decode!(refused.resp_body)
    end

    # the parser accepts the media type however its case is spelled, so the
    # envelope check cannot depend on the header's spelling either
    for document <- [
          %{"data" => Map.put(resource_data, "id", Ash.UUIDv7.generate())},
          %{"data" => %{"type" => "audiobooks", "attributes" => %{}}}
        ] do
      refused =
        build_conn()
        |> put_req_header("content-type", "Application/Vnd.Api+Json")
        |> put_req_header("accept", "application/vnd.api+json")
        |> patch(~p"/api/audiobooks/#{audiobook.id}/retry", Jason.encode!(document))

      assert refused.status in 400..499, "#{inspect(document)} was not refused"
      assert %{"errors" => [_error | _rest]} = Jason.decode!(refused.resp_body)
    end

    # nothing changed and nothing was enqueued
    persisted = Library.get_audiobook!(audiobook.id)
    assert persisted.state == :failed
    assert persisted.last_error == "the import failed"
    assert jobs(audiobook.id, @active_states) == []
    assert Repo.aggregate(Oban.Job, :count) == 1

    # an absent `attributes` is the empty object: the document without it
    # is the same valid envelope and retries as usual
    allowed =
      build_conn()
      |> put_req_header("content-type", "application/vnd.api+json")
      |> put_req_header("accept", "application/vnd.api+json")
      |> patch(
        ~p"/api/audiobooks/#{audiobook.id}/retry",
        Jason.encode!(%{"data" => Map.delete(resource_data, "attributes")})
      )

    assert allowed.status == 200
    assert Library.get_audiobook!(audiobook.id).state == :processing
    assert [%Oban.Job{}] = jobs(audiobook.id, @active_states)
  end

  defp resource(id), do: %{"type" => "audiobooks", "id" => id, "attributes" => %{}}

  defp retry(conn, id) do
    conn
    |> put_req_header("content-type", "application/vnd.api+json")
    |> put_req_header("accept", "application/vnd.api+json")
    |> patch(~p"/api/audiobooks/#{id}/retry", Jason.encode!(%{"data" => resource(id)}))
  end

  # A failed audiobook whose first attempt's job is over, as the deliberate
  # retry requires.
  defp failed_audiobook do
    audiobook = generate(audiobook())

    {:ok, failed} =
      Library.mark_failed(audiobook, %{}, private_arguments: %{last_error: "the import failed"})

    query = from(job in Oban.Job, where: job.args["audiobook_id"] == ^audiobook.id)
    Repo.update_all(query, set: [state: "completed", attempted_at: DateTime.utc_now()])

    failed
  end

  defp jobs(audiobook_id, states) do
    query =
      from job in Oban.Job,
        where: job.args["audiobook_id"] == ^audiobook_id and job.state in ^states

    Repo.all(query)
  end
end
