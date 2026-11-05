defmodule SoundShelfWeb.Plugs.ExtensionRequestProtection do
  @moduledoc """
  The browser-request protection of the extension API.

  The gate runs in the endpoint before the body parsers and the routers, so
  a rejected request is never parsed, never routed and never touches the
  library, the job queue or the storage. It protects the API against
  website-triggered requests; it is not authentication.

  A request under `/api` passes only when it names an exactly trusted
  extension origin or no origin at all, uses one of the three API methods,
  carries exactly one `x-sound-shelf-client: extension` header and declares
  `application/vnd.api+json` (without parameters) on writes. A status GET
  must not carry a body. Preflights must announce the same protected shape
  and name a trusted origin. Every rejection is a native JSON:API error;
  passing requests still reach the routers, where the empty JSON:API router
  answers its native 404 until business routes are enabled.
  """

  @behaviour Plug

  import Plug.Conn

  @methods ~w(GET POST PATCH)
  @client_header "x-sound-shelf-client"
  @client_value "extension"
  @header_token ~r/\A[0-9a-z!#$%&'*+\-.^_`|~]+\z/
  @extension_origin ~r/\Achrome-extension:\/\/[a-p]{32}\z/

  @impl Plug
  def init(opts), do: opts

  @impl Plug
  def call(conn, _opts) do
    if api_path?(conn), do: protect(conn), else: conn
  end

  # Path segments stay percent-encoded until the router decodes each one for
  # matching, so the gate decodes the first segment exactly like Phoenix to
  # see the same boundary the router will see.
  @doc false
  def api_path?(%{path_info: [first | _rest]}), do: URI.decode(first) == "api"
  def api_path?(_conn), do: false

  # The endpoint rechecks the method after Plug.MethodOverride has run, on
  # the method the router will see.
  @doc false
  def allowed_method?(method), do: method in @methods

  @doc false
  def forbid(conn), do: reject(conn, 403, :protection)

  defp protect(conn) do
    case trusted_origins() do
      {:ok, origins} when conn.method == "OPTIONS" -> preflight(conn, origins)
      {:ok, origins} -> ordinary(conn, origins)
      :error -> reject(conn, 403, :protection)
    end
  end

  defp ordinary(conn, origins) do
    case get_req_header(conn, "origin") do
      [] ->
        check_method(conn)

      [origin] ->
        if origin in origins do
          conn
          |> put_resp_header("access-control-allow-origin", origin)
          |> put_resp_header("vary", "Origin")
          |> check_method()
        else
          reject(conn, 403, :protection)
        end

      _other ->
        reject(conn, 403, :protection)
    end
  end

  defp check_method(conn) do
    if conn.method in @methods do
      check_client_header(conn)
    else
      reject(conn, 403, :protection)
    end
  end

  defp check_client_header(conn) do
    case get_req_header(conn, @client_header) do
      [@client_value] -> check_body(conn)
      _other -> reject(conn, 403, :protection)
    end
  end

  defp check_body(%{method: "GET"} = conn) do
    cond do
      body_indicated?(conn) -> reject(conn, 403, :protection)
      not empty_body?(conn) -> reject(conn, 403, :protection)
      get_req_header(conn, "content-type") == [] -> conn
      true -> check_media_type(conn)
    end
  end

  defp check_body(conn), do: check_media_type(conn)

  defp check_media_type(conn) do
    case get_req_header(conn, "content-type") do
      [value] -> if media_type?(value), do: conn, else: reject(conn, 415, :media_type)
      _other -> reject(conn, 415, :media_type)
    end
  end

  # Every parameter is refused, so a semicolon refuses the type before the
  # parser can silently drop a malformed one. The media type itself stays
  # case-insensitive.
  defp media_type?(value) do
    not String.contains?(value, ";") and
      match?(
        {:ok, "application", "vnd.api+json", params} when map_size(params) == 0,
        Plug.Conn.Utils.media_type(value)
      )
  end

  defp body_indicated?(conn) do
    get_req_header(conn, "transfer-encoding") != [] or
      case get_req_header(conn, "content-length") do
        [] -> false
        [value] -> Integer.parse(value) != {0, ""}
        _other -> true
      end
  end

  # HTTP/2 carries DATA without a framing header, so the absence of one only
  # means the read must prove the body empty. One byte bounds the proof.
  defp empty_body?(conn) do
    match?({:ok, "", _conn}, read_body(conn, length: 1, read_timeout: 1_000))
  end

  defp preflight(conn, origins) do
    with [origin] when is_binary(origin) <- get_req_header(conn, "origin"),
         true <- origin in origins,
         [method] when method in @methods <-
           get_req_header(conn, "access-control-request-method"),
         :ok <- check_request_headers(conn, method) do
      conn
      |> put_resp_header("access-control-allow-origin", origin)
      |> put_resp_header("access-control-allow-methods", method)
      |> put_resp_header("access-control-allow-headers", allow_headers(method))
      |> put_resp_header(
        "vary",
        "Origin, Access-Control-Request-Method, Access-Control-Request-Headers"
      )
      |> send_resp(:no_content, "")
      |> halt()
    else
      _other -> reject(conn, 403, :protection)
    end
  end

  defp check_request_headers(conn, method) do
    case get_req_header(conn, "access-control-request-headers") do
      [value] ->
        names =
          value
          |> String.split(",")
          |> Enum.map(&(&1 |> String.trim() |> String.downcase()))

        required =
          if method == "GET", do: [@client_header], else: [@client_header, "content-type"]

        allowed = required ++ ["accept"]

        if Enum.all?(names, &(&1 =~ @header_token)) and
             Enum.all?(required, &(&1 in names)) and
             Enum.all?(names, &(&1 in allowed)) do
          :ok
        else
          :error
        end

      _other ->
        :error
    end
  end

  defp allow_headers("GET"), do: "x-sound-shelf-client, accept"
  defp allow_headers(_write), do: "x-sound-shelf-client, content-type, accept"

  defp trusted_origins do
    case Application.get_env(:sound_shelf, :trusted_extension_origins, []) do
      origins when is_list(origins) and origins != [] ->
        # The canonical check is intentionally duplicated from
        # config/runtime.exs: a request-time value can come from anywhere, so
        # one invalid entry denies the whole list.
        if Enum.all?(origins, &(is_binary(&1) and &1 =~ @extension_origin)) do
          {:ok, origins}
        else
          :error
        end

      _other ->
        :error
    end
  end

  defp reject(conn, status, kind) do
    body = AshJsonApi.Serializer.serialize_errors(nil, [error(status, kind)])

    conn
    |> put_resp_content_type("application/vnd.api+json")
    |> send_resp(status, body)
    |> halt()
  end

  defp error(403, :protection) do
    %AshJsonApi.Error{
      status_code: 403,
      code: "request_protection_failed",
      title: "RequestProtectionFailed",
      detail: "This API request is not permitted.",
      meta: %{}
    }
  end

  defp error(415, :media_type) do
    %AshJsonApi.Error{
      status_code: 415,
      code: "unsupported_media_type",
      title: "UnsupportedMediaType",
      detail: "Use Content-Type: application/vnd.api+json without parameters.",
      meta: %{}
    }
  end
end
