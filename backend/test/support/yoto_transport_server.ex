defmodule SoundShelf.Yoto.TransportServer do
  @moduledoc """
  Local HTTPS server used by transport-level Yoto client tests.
  """

  import Plug.Conn

  @upload_id "-JTCEUt18dYMVDUx_8Ncy"
  @signed_url "https://signed-upload.example.test/upload/#{@upload_id}?X-Amz-Signature=signed-query-canary&x-id=PutObject"

  def start(test_pid, before_upload_url_response \\ nil) when is_pid(test_pid) do
    directory =
      Path.join(System.tmp_dir!(), "yoto-transport-#{System.unique_integer([:positive])}")

    File.mkdir_p!(directory)
    paths = generate_certificates!(directory)

    {:ok, server} =
      Bandit.start_link(
        plug: {__MODULE__, {test_pid, before_upload_url_response}},
        scheme: :https,
        ip: :loopback,
        port: 0,
        certfile: paths.certfile,
        keyfile: paths.keyfile,
        startup_log: false,
        http_options: [log_protocol_errors: false, log_client_closures: false]
      )

    {:ok, {_address, port}} = ThousandIsland.listener_info(server)

    %{
      server: server,
      port: port,
      cacertfile: paths.cacertfile,
      directory: directory
    }
  end

  def stop(%{server: server, directory: directory}) do
    if Process.alive?(server) do
      reference = Process.monitor(server)
      Process.exit(server, :shutdown)

      receive do
        {:DOWN, ^reference, :process, ^server, _reason} -> :ok
      after
        500 -> :ok
      end
    end

    File.rm_rf!(directory)
    :ok
  end

  def init(options), do: options

  def call(conn, {test_pid, before_upload_url_response}) do
    {_body, conn} =
      case read_all_body(conn, []) do
        {:ok, body, conn} ->
          send(
            test_pid,
            {:yoto_transport_request, conn.method, conn.request_path, conn.query_string, body, conn.req_headers}
          )

          {body, conn}

        {:error, _reason, conn} ->
          {"", conn}
      end

    if conn.method == "GET" and conn.request_path == "/media/transcode/audio/uploadUrl" do
      if before_upload_url_response, do: before_upload_url_response.()

      body =
        Jason.encode!(%{
          "upload" => %{"uploadId" => @upload_id, "uploadUrl" => @signed_url}
        })

      conn
      |> put_resp_content_type("application/json")
      |> send_resp(:ok, body)
    else
      send_resp(conn, :ok, "")
    end
  end

  defp read_all_body(conn, chunks) do
    case read_body(conn) do
      {:ok, chunk, conn} ->
        {:ok, [chunk | chunks] |> Enum.reverse() |> IO.iodata_to_binary(), conn}

      {:more, chunk, conn} ->
        read_all_body(conn, [chunk | chunks])

      {:error, reason} ->
        {:error, reason, conn}
    end
  end

  defp generate_certificates!(directory) do
    cacertfile = Path.join(directory, "ca.pem")
    ca_keyfile = Path.join(directory, "ca-key.pem")
    certfile = Path.join(directory, "cert.pem")
    keyfile = Path.join(directory, "key.pem")
    csrfile = Path.join(directory, "cert.csr")
    extfile = Path.join(directory, "cert.ext")

    openssl!([
      "req",
      "-x509",
      "-newkey",
      "rsa:2048",
      "-keyout",
      ca_keyfile,
      "-out",
      cacertfile,
      "-days",
      "1",
      "-nodes",
      "-subj",
      "/CN=SoundShelf Test CA",
      "-addext",
      "basicConstraints=critical,CA:TRUE",
      "-addext",
      "keyUsage=critical,keyCertSign,cRLSign"
    ])

    openssl!([
      "req",
      "-newkey",
      "rsa:2048",
      "-keyout",
      keyfile,
      "-out",
      csrfile,
      "-nodes",
      "-subj",
      "/CN=localhost"
    ])

    File.write!(
      extfile,
      "basicConstraints=critical,CA:FALSE\n" <>
        "keyUsage=critical,digitalSignature,keyEncipherment\n" <>
        "extendedKeyUsage=serverAuth\n" <>
        "subjectAltName=DNS:localhost\n"
    )

    openssl!([
      "x509",
      "-req",
      "-in",
      csrfile,
      "-CA",
      cacertfile,
      "-CAkey",
      ca_keyfile,
      "-CAcreateserial",
      "-out",
      certfile,
      "-days",
      "1",
      "-extfile",
      extfile
    ])

    %{cacertfile: cacertfile, certfile: certfile, keyfile: keyfile}
  end

  defp openssl!(args) do
    case System.cmd("openssl", args, stderr_to_stdout: true) do
      {_output, 0} -> :ok
      {output, status} -> raise "openssl #{hd(args)} failed with #{status}: #{output}"
    end
  end
end
