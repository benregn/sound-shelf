defmodule SoundShelfWeb.Api.AudiobookTest do
  @moduledoc """
  `GET /api/audiobooks/:id` — the JSON:API read of one audiobook.

  The response is the fixed status projection: only the safe fields, in
  their public names, and never a path, a URL or raw execution data.
  """

  use SoundShelfWeb.ConnCase, async: true

  import Ecto.Query
  import SoundShelf.Generator

  alias SoundShelf.Library
  alias SoundShelf.Repo

  test "returns the audiobook with exactly the status fields", %{conn: conn} do
    audiobook = generate(audiobook())

    conn = get(conn, ~p"/api/audiobooks/#{audiobook.id}")

    assert conn.status == 200
    assert ["application/vnd.api+json"] = get_resp_header(conn, "content-type")

    %{"data" => data} = Jason.decode!(conn.resp_body)

    assert data["type"] == "audiobooks"
    assert data["id"] == audiobook.id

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
  end

  test "a matching milestone maps to the nested activity without exposing it", %{conn: conn} do
    audiobook = generate(audiobook())
    attempted_at = DateTime.utc_now(:microsecond)
    job = import_job(audiobook.id)

    Oban.Job
    |> where([row], row.id == ^job.id)
    |> Repo.update_all(set: [state: "executing", attempt: 1, attempted_at: attempted_at])

    {:ok, observed} =
      Library.record_import_stage(audiobook, %{},
        private_arguments: %{
          stage: :publishing,
          job_id: job.id,
          attempt: 1,
          attempted_at: attempted_at
        }
      )

    conn = get(conn, ~p"/api/audiobooks/#{audiobook.id}")

    assert conn.status == 200

    %{"data" => %{"attributes" => attributes}} = Jason.decode!(conn.resp_body)

    assert attributes["execution_status"] == %{
             "status" => "running",
             "activity" => "preparing",
             "last_error" => nil
           }

    refute Map.has_key?(attributes, "import_stage")
    refute Map.has_key?(attributes, "import_finished_at")

    # The private values are no JSON value of their own. A search of the raw
    # body would also match the digits of an unrelated UUID or URL, so the
    # response is searched as decoded scalars instead.
    scalars = conn.resp_body |> Jason.decode!() |> json_scalars()

    refute Integer.to_string(job.id) in scalars
    refute DateTime.to_iso8601(attempted_at) in scalars
    refute observed.import_stage["reached_at"] in scalars
  end

  test "the projection carries no private value", %{conn: conn} do
    audiobook = generate(audiobook())

    conn = get(conn, ~p"/api/audiobooks/#{audiobook.id}")

    assert conn.status == 200
    body = conn.resp_body

    refute body =~ audiobook.storage_directory
    refute body =~ audiobook.upload_path

    for key <-
          ~w(storage_directory master_path upload_path cover_path playlist_url
             source_url cover_image_url title author cover_error
             library_execution_status import_stage import_finished_at inserted_at updated_at) do
      refute body =~ ~s("#{key}")
    end
  end

  test "a fieldset of a private field is rejected", %{conn: conn} do
    audiobook = generate(audiobook())

    conn =
      get(conn, ~p"/api/audiobooks/#{audiobook.id}?fields[audiobooks]=storage_directory")

    assert conn.status == 400

    %{"errors" => [error | _rest]} = Jason.decode!(conn.resp_body)
    assert error["status"] == "400"
    refute conn.resp_body =~ audiobook.storage_directory
  end

  test "a failed audiobook reports only the safe messages", %{conn: conn} do
    audiobook = generate(audiobook())

    {:ok, audiobook} =
      Library.record_artwork_warning(audiobook, %{},
        private_arguments: %{cover_error: "https://private.example/cover?token=secret"}
      )

    {:ok, _audiobook} =
      Library.mark_failed(audiobook, %{}, private_arguments: %{last_error: "/tmp/private/source.mp3: decoder output"})

    conn = get(conn, ~p"/api/audiobooks/#{audiobook.id}")

    assert conn.status == 200

    %{"data" => %{"attributes" => attributes}} = Jason.decode!(conn.resp_body)

    assert attributes["state"] == "failed"
    assert attributes["execution_status"]["status"] == "failed"
    assert attributes["audio_error"] == "The import failed with an unexpected error."
    assert attributes["cover_warning"] == "the cover could not be used"

    refute conn.resp_body =~ "/tmp/private"
    refute conn.resp_body =~ "private.example"
    refute Map.has_key?(attributes, "last_error")
    refute Map.has_key?(attributes, "cover_error")

    allowlisted = generate(audiobook())

    {:ok, allowlisted} =
      Library.record_artwork_warning(allowlisted, %{},
        private_arguments: %{cover_error: "supplied cover could not be fetched"}
      )

    {:ok, _allowlisted} =
      Library.mark_failed(allowlisted, %{}, private_arguments: %{last_error: "The import ran out of time."})

    conn = get(conn, ~p"/api/audiobooks/#{allowlisted.id}")

    %{"data" => %{"attributes" => attributes}} = Jason.decode!(conn.resp_body)

    assert attributes["audio_error"] == "The import ran out of time."
    assert attributes["cover_warning"] == "supplied cover could not be fetched"
  end

  test "an unknown audiobook is a JSON:API not found", %{conn: conn} do
    conn = get(conn, ~p"/api/audiobooks/#{Ash.UUIDv7.generate()}")

    assert conn.status == 404
    assert ["application/vnd.api+json"] = get_resp_header(conn, "content-type")

    %{"errors" => [error | _rest]} = Jason.decode!(conn.resp_body)
    assert error["status"] == "404"
  end

  test "no other operation is exposed", %{conn: conn} do
    audiobook = generate(audiobook())

    # The routed operations are named exactly, so a new route fails here
    # before any probe has to.
    assert exposed_operations() == [
             {"GET", "/audiobooks/:id"},
             {"PATCH", "/audiobooks/:id/retry"},
             {"POST", "/audiobooks"}
           ]

    assert patch(conn, ~p"/api/audiobooks/#{audiobook.id}").status == 404
    assert delete(conn, ~p"/api/audiobooks/#{audiobook.id}").status == 404
  end

  test "the browser routes are unchanged", %{conn: conn} do
    audiobook = generate(audiobook())

    root = get(conn, ~p"/")
    assert root.status == 302
    assert redirected_to(root) == ~p"/audiobooks"

    assert get(conn, ~p"/audiobooks").status == 200
    assert get(conn, ~p"/audiobooks/#{audiobook.id}").status == 200
  end

  defp import_job(audiobook_id) do
    Oban.Job
    |> where([job], job.args["audiobook_id"] == ^audiobook_id)
    |> Repo.one!()
  end

  # Every scalar of a decoded JSON document, in its textual form.
  defp json_scalars(value) when is_map(value) do
    value |> Map.values() |> Enum.flat_map(&json_scalars/1)
  end

  defp json_scalars(value) when is_list(value), do: Enum.flat_map(value, &json_scalars/1)

  defp json_scalars(value), do: [to_string(value)]

  defp exposed_operations do
    SoundShelf.Library
    |> AshJsonApi.Domain.Info.routes()
    |> Enum.map(fn %{method: method, route: route} ->
      {method |> to_string() |> String.upcase(), route}
    end)
    |> Enum.sort()
  end
end
