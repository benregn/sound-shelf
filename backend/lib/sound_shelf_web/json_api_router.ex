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
  # `attributes`, when present, is the empty object. The schema the
  # package generates enforces none of that, so the document is checked
  # against this schema first — the same JsonXema validation the package
  # itself applies, with the path's id bound in as the constant — and a
  # document that breaks it gets the package's own InvalidBody answer.
  # The body is already parsed — the endpoint parses whatever its parser
  # accepts — so a body without a readable `data` object falls through to
  # the package's own validation untouched.
  @impl Plug
  def call(conn, opts) do
    case retry_envelope_error(conn) do
      nil -> super(conn, opts)
      error -> refuse_invalid_body(conn, error)
    end
  end

  defp retry_envelope_error(conn) do
    with "PATCH" <- conn.method,
         ["audiobooks", _id, "retry"] <- conn.path_info,
         %{"data" => %{} = _document} <- conn.body_params do
      result =
        conn
        |> retry_path_id()
        |> retry_schema()
        |> JsonXema.validate(conn.body_params)

      case result do
        :ok -> nil
        {:error, error} -> error
      end
    else
      _no_retry_document -> nil
    end
  end

  defp retry_path_id(conn) do
    [_audiobooks, id, _retry] = conn.path_info
    URI.decode(id)
  end

  defp retry_schema(path_id) do
    JsonXema.new(%{
      "type" => "object",
      "required" => ["data"],
      "properties" => %{
        "data" => %{
          "type" => "object",
          "required" => ["type", "id"],
          "properties" => %{
            "type" => %{"const" => "audiobooks"},
            "id" => %{"const" => path_id},
            "attributes" => %{"type" => "object", "maxProperties" => 0}
          }
        }
      }
    })
  end

  defp refuse_invalid_body(conn, json_xema_error) do
    errors =
      AshJsonApi.Error.to_json_api_errors(
        SoundShelf.Library,
        SoundShelf.Library.Audiobook,
        AshJsonApi.Error.InvalidBody.exception(json_xema_error: json_xema_error),
        :update
      )

    request = %AshJsonApi.Request{domain: SoundShelf.Library, errors: errors}

    conn
    |> AshJsonApi.Controllers.Response.render_errors(request)
    |> Plug.Conn.halt()
  end
end
