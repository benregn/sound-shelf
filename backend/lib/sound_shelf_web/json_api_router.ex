defmodule SoundShelfWeb.JsonApiRouter do
  @moduledoc """
  The JSON:API router of the backend's HTTP boundary.

  The Phoenix router forwards `/api` here. Only the domain's allowlisted
  routes exist; every other path under `/api` is a JSON:API not-found.
  """

  use AshJsonApi.Router,
    domains: [SoundShelf.Library],
    prefix: "/api"

  # The retry route documents the native update envelope: `data.type` is
  # "audiobooks", `data.id` names the resource the path names, and
  # `attributes`, when present, is the empty object. The package checks the
  # document's shape but none of those three rules, so they live here and a
  # document that breaks them is refused before the action runs. The body
  # is already parsed — the endpoint parses whatever its parser accepts,
  # whatever the header's spelling — so the guard reads it and nothing
  # else; a body without a readable `data` object is for the package's own
  # validation to refuse.
  @impl Plug
  def call(conn, opts) do
    case retry_envelope_failure(conn) do
      nil -> super(conn, opts)
      refusal -> refuse_envelope(conn, refusal)
    end
  end

  defp retry_envelope_failure(conn) do
    with "PATCH" <- conn.method,
         ["audiobooks", _id, "retry"] <- conn.path_info,
         %{"data" => %{} = data} <- conn.body_params do
      envelope_failure(data, retry_path_id(conn))
    else
      _no_retry_document -> nil
    end
  end

  defp retry_path_id(conn) do
    [_audiobooks, id, _retry] = conn.path_info
    URI.decode(id)
  end

  defp envelope_failure(data, path_id) do
    cond do
      data["type"] != "audiobooks" ->
        {"/data/type", ~s(the request document's type is not "audiobooks")}

      data["id"] != path_id ->
        {"/data/id", "the id in the path and the id in the request document do not match"}

      not empty_attributes?(data) ->
        {"/data/attributes", "the request document's attributes must be an empty object"}

      true ->
        nil
    end
  end

  # `attributes` may be absent or the empty object; anything else —
  # including null — is refused input.
  defp empty_attributes?(data) do
    case Map.fetch(data, "attributes") do
      :error -> true
      {:ok, attributes} -> attributes == %{}
    end
  end

  defp refuse_envelope(conn, {pointer, detail}) do
    error = %AshJsonApi.Error{
      id: Ash.UUID.generate(),
      status_code: 400,
      code: "invalid_body",
      title: "InvalidBody",
      detail: detail,
      source_pointer: pointer,
      meta: %{}
    }

    request = %AshJsonApi.Request{domain: SoundShelf.Library, errors: [error]}

    conn
    |> AshJsonApi.Controllers.Response.render_errors(request)
    |> Plug.Conn.halt()
  end
end
