defmodule SoundShelf.Yoto.ProviderStub do
  @moduledoc """
  The controlled HTTP provider boundary of the Yoto delivery tests.

  The stub is a `Req.Test` plug bound to the test process with an ordered
  response queue. Every ordinary request is recorded as a
  `{:provider_request, observation}` message before its response is
  dispatched, so the recorded request sequence is the controlled provider's
  own playlist state: a create the provider never recorded cannot exist in
  the Yoto app, and one it recorded was written there. `{:before_dispatch, fun}`
  runs before any recording, which models a crash at create entry.

  Response shorthands: `{:json, status, map}`, `{:empty, status}`,
  `{:transport, reason}` or a function of the connection. The standard
  upload/poll/create builders cover the controlled happy path.
  """

  import ExUnit.Assertions

  @upload_id "-JTCEUt18dYMVDUx_8Ncy"
  @signed_url "https://signed-upload.example.test/upload/#{@upload_id}?X-Amz-Signature=signed-query-canary&x-id=PutObject"
  @transcoded_hash "ZCLKqoOhYCsXwwANZyIoaKSPHO8np9ohLD36dtGfjQE"
  @card_id "31yYU"

  def upload_id, do: @upload_id
  def signed_url, do: @signed_url
  def transcoded_hash, do: @transcoded_hash
  def card_id, do: @card_id

  @doc "The successful upload-url response with a signed PUT destination."
  def upload_url_response do
    {:upload_url, {:json, 200, %{"upload" => %{"uploadId" => @upload_id, "uploadUrl" => @signed_url}}}}
  end

  @doc "The checksum-reuse upload-url response without a PUT destination."
  def reuse_upload_url_response do
    {:upload_url, {:json, 200, %{"upload" => %{"uploadId" => @upload_id, "uploadUrl" => nil}}}}
  end

  @doc "The successful create response with the controlled card ID."
  def create_response do
    {:create, {:json, 200, %{"card" => %{"cardId" => @card_id}}}}
  end

  @doc "The successful update response."
  def update_response do
    {:update, {:json, 200, %{"card" => %{"cardId" => @card_id}}}}
  end

  @doc "A validated write rejection (4xx)."
  def update_rejected_response(status \\ 400) do
    {:update, {:json, status, %{"error" => %{"code" => "bad-request"}}}}
  end

  @doc "A controlled list-mine response with the given entries."
  def list_mine_response(entries) do
    {:list_mine,
     {:json, 200,
      %{
        "cards" =>
          Enum.map(entries, fn {card_id, title} ->
            %{"cardId" => card_id, "title" => title}
          end)
      }}}
  end

  @doc "A controlled get-card response with the given card body."
  def get_card_response(card) do
    {:get_card, {:json, 200, %{"card" => card}}}
  end

  @doc "A controlled get-card not-found response."
  def get_card_not_found_response do
    {:get_card, {:empty, 404}}
  end

  @doc "A controlled get-card forbidden response."
  def get_card_forbidden_response do
    {:get_card, {:empty, 403}}
  end

  @doc "The complete ready transcode poll body."
  def ready_transcode do
    %{
      "transcode" => %{
        "transcodedSha256" => @transcoded_hash,
        "transcodedInfo" => %{
          "duration" => 59.5,
          "fileSize" => 1_536_000,
          "channels" => 2,
          "format" => "aac"
        }
      }
    }
  end

  @doc "The four controlled responses of a successful PUT delivery."
  def put_success_responses do
    [
      upload_url_response(),
      {:put, {:empty, 200}},
      {:poll, {:json, 200, ready_transcode()}},
      create_response()
    ]
  end

  @doc "The three controlled responses of a successful checksum-reuse delivery."
  def reuse_success_responses do
    [
      reuse_upload_url_response(),
      {:poll, {:json, 200, ready_transcode()}},
      create_response()
    ]
  end

  @doc """
  Builds the ordered-response plug of the test's controlled provider.

  The test module installs it with `Req.Test.stub(self(), plug)` itself, so
  static test checks can pair every stub with the module's `verify_on_exit!`.
  """
  def plug(test, responses) do
    {:ok, agent} = Agent.start_link(fn -> responses end)

    fn conn ->
      {body, conn} = read_all(conn)
      kind = request_kind(conn, body)
      response = Agent.get_and_update(agent, fn [next | rest] -> {next, rest} end)
      respond_expected(conn, kind, body, response, test)
    end
  end

  defp respond_expected(conn, kind, body, {kind, responder}, test) do
    case responder do
      {:before_dispatch, fun} ->
        fun.(conn)

      _ordinary_response ->
        send(test, {:provider_request, observe_request(conn, kind, body)})
        respond(conn, responder)
    end
  end

  defp respond_expected(conn, kind, _body, response, test) do
    send(test, {:unexpected_provider_request, kind, response})
    Plug.Conn.send_resp(conn, :internal_server_error, "unexpected request")
  end

  defp respond(conn, {:json, status, body}), do: send_json(conn, status, body)
  defp respond(conn, {:empty, status}), do: Plug.Conn.send_resp(conn, status, "")
  defp respond(conn, {:transport, reason}), do: Req.Test.transport_error(conn, reason)
  defp respond(conn, fun) when is_function(fun, 1), do: fun.(conn)

  defp request_kind(%{method: "POST", host: "login.yotoplay.com"}, _body), do: :token

  defp request_kind(%{method: "GET", request_path: "/media/transcode/audio/uploadUrl"}, _body),
    do: :upload_url

  defp request_kind(%{method: "PUT"}, _body), do: :put

  defp request_kind(%{method: "GET", request_path: "/media/upload/" <> upload_path}, _body) do
    if upload_path == @upload_id <> "/transcoded", do: :poll, else: :unexpected
  end

  defp request_kind(%{method: "POST", request_path: "/content"}, body) do
    case decode_json(body) do
      %{"cardId" => card_id} when is_binary(card_id) -> :update
      _no_card_id -> :create
    end
  end

  defp request_kind(%{method: "GET", request_path: "/content/mine"}, _body), do: :list_mine

  defp request_kind(%{method: "GET", request_path: "/content/" <> card_id}, _body) do
    if byte_size(card_id) == 5, do: :get_card, else: :unexpected
  end

  defp request_kind(_conn, _body), do: :unexpected

  defp observe_request(conn, kind, body) do
    conn = Plug.Conn.fetch_query_params(conn)

    %{
      kind: kind,
      method: conn.method,
      host: conn.host,
      path: conn.request_path,
      query: conn.query_params,
      authorization: req_header(conn, "authorization"),
      content_type: req_header(conn, "content-type"),
      content_length: req_header(conn, "content-length"),
      body: body,
      json: decode_json(body)
    }
  end

  defp req_header(conn, name) do
    case Plug.Conn.get_req_header(conn, name) do
      [] -> nil
      values -> Enum.join(values, ", ")
    end
  end

  defp decode_json(""), do: nil

  defp decode_json(body) do
    case Jason.decode(body) do
      {:ok, decoded} -> decoded
      {:error, _error} -> nil
    end
  end

  defp read_all(conn, body \\ "") do
    case Plug.Conn.read_body(conn, length: 65_536) do
      {:ok, chunk, conn} -> {body <> chunk, conn}
      {:more, chunk, conn} -> read_all(conn, body <> chunk)
    end
  end

  @doc "Sends one JSON response."
  def send_json(conn, status, body) do
    conn
    |> Plug.Conn.put_resp_content_type("application/json")
    |> Plug.Conn.send_resp(status, Jason.encode!(body))
  end

  @doc "Receives exactly `count` recorded provider requests in order."
  def receive_provider_requests(count) do
    for _request_index <- 1..count do
      assert_received {:provider_request, request}
      request
    end
  end

  @doc "The kinds of exactly `count` recorded provider requests in order."
  def provider_request_kinds(count) do
    count
    |> receive_provider_requests()
    |> Enum.map(& &1.kind)
  end
end
