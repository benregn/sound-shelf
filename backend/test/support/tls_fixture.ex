defmodule SoundShelf.TLSFixture do
  @moduledoc """
  Throwaway TLS server for the bounded transport tests.

  The certificate authority and every leaf certificate are generated with
  `openssl` when the fixture starts, so no private key, certificate or signed
  URL is committed to the repository. The server listens on an ephemeral
  loopback port and speaks plain HTTP/1.1 over TLS.

  A handler receives the parsed request and the TLS socket and writes the
  response itself, which keeps slow, partial and oversized responses easy to
  script.
  """

  @hostname "media.test"
  @other_hostname "other.test"
  @certificates_key {__MODULE__, :certificates}

  @type request :: %{
          method: String.t(),
          path: String.t(),
          headers: [{String.t(), String.t()}],
          peer: :inet.ip_address() | nil
        }

  @doc """
  Returns the generated certificates.

  The map holds the DER encoded trusted certificate authority and, per leaf
  name, the certificate and key file paths:

    * `:trusted_ca` - the DER encoded trusted certificate authority, as a list.
    * `:media` - a leaf for `media.test` signed by the trusted authority.
    * `:other` - a leaf for `other.test` signed by the trusted authority.
    * `:untrusted` - a leaf for `media.test` signed by a second, untrusted
      authority.

  The generation happens once. Two test files that ask for the certificates
  at the same time share one authority instead of replacing each other's
  trusted authority, which would make a server present a leaf the client
  does not trust.
  """
  @spec certificates() :: {:ok, map()} | {:error, term()}
  def certificates do
    case :persistent_term.get(@certificates_key, nil) do
      nil -> generate_once()
      certificates -> {:ok, certificates}
    end
  end

  # The named generator serializes the callers: the first one generates the
  # certificates and every other one waits for the same authority. A failed
  # generation is reported as a failure and leaves the generator in a state
  # that reports the same failure, instead of a success that carries an
  # error.
  defp generate_once do
    case Agent.start(fn -> {:pending, nil} end, name: __MODULE__) do
      {:ok, pid} -> generate(pid)
      {:error, {:already_started, pid}} -> generate(pid)
    end
  end

  defp generate(pid) do
    Agent.get_and_update(pid, fn
      {:pending, _reason} -> generate_now()
      {:ready, certificates} -> {{:ok, certificates}, {:ready, certificates}}
      {:failed, reason} -> {{:error, reason}, {:failed, reason}}
    end)
  end

  defp generate_now do
    case generate_certificates() do
      {:ok, certificates} ->
        :persistent_term.put(@certificates_key, certificates)
        {{:ok, certificates}, {:ready, certificates}}

      {:error, reason} ->
        {{:error, reason}, {:failed, reason}}
    end
  end

  @doc """
  Starts a TLS server for the given handler.

  The handler is called with the request and the TLS socket. The server closes
  the connection when the handler returns.

  Options:

    * `:certificate` - the leaf to present, defaults to `:media`.
    * `:family` - `:inet` (default) or `:inet6` to listen on the IPv6 loopback.
    * `:handshake` - set to `false` to accept the connection without ever
      completing the TLS handshake.
  """
  @spec start_server((request(), :ssl.sslsocket() -> :ok), keyword()) ::
          {:ok, %{port: :inet.port_number(), socket: :ssl.listen_socket(), hostname: String.t()}}
          | {:error, term()}
  def start_server(handler, opts \\ []) do
    certificate = Keyword.get(opts, :certificate, :media)
    family = Keyword.get(opts, :family, :inet)
    handshake? = Keyword.get(opts, :handshake, true)

    with {:ok, certificates} <- certificates(),
         {:ok, listen_socket} <- listen(certificates, certificate, family) do
      spawn(fn -> accept_loop(listen_socket, handler, handshake?) end)

      {:ok,
       %{
         port: listen_port(listen_socket),
         socket: listen_socket,
         hostname: @hostname
       }}
    end
  end

  @doc """
  Writes a complete response with a content length.
  """
  @spec respond(:ssl.sslsocket(), pos_integer(), [{String.t(), String.t()}], binary()) :: :ok
  def respond(socket, status, headers, body) do
    header_lines = Enum.map_join(headers, "", fn {name, value} -> "#{name}: #{value}\r\n" end)

    :ssl.send(
      socket,
      "HTTP/1.1 #{status} #{reason_phrase(status)}\r\n#{header_lines}" <>
        "content-length: #{byte_size(body)}\r\nconnection: close\r\n\r\n#{body}"
    )
  catch
    :error, _reason -> :ok
  end

  @doc """
  Writes only the response head, for tests that dribble a body afterwards.
  """
  @spec respond_head(
          :ssl.sslsocket(),
          pos_integer(),
          [{String.t(), String.t()}],
          non_neg_integer()
        ) ::
          :ok
  def respond_head(socket, status, headers, length) do
    header_lines = Enum.map_join(headers, "", fn {name, value} -> "#{name}: #{value}\r\n" end)

    :ssl.send(
      socket,
      "HTTP/1.1 #{status} #{reason_phrase(status)}\r\n#{header_lines}" <>
        "content-length: #{length}\r\nconnection: close\r\n\r\n"
    )
  catch
    :error, _reason -> :ok
  end

  defp listen(certificates, certificate, family) do
    leaf = Map.fetch!(certificates, certificate)

    :ssl.listen(
      0,
      listen_options(family) ++
        [
          certs_keys: [%{certfile: leaf.cert, keyfile: leaf.key}],
          active: false,
          reuseaddr: true
        ]
    )
  end

  defp listen_options(:inet6), do: [:inet6, ip: {0, 0, 0, 0, 0, 0, 0, 1}]
  defp listen_options(:inet), do: []

  defp listen_port(listen_socket) do
    {:ok, {_address, port}} = :ssl.sockname(listen_socket)
    port
  end

  defp accept_loop(listen_socket, handler, handshake?) do
    case :ssl.transport_accept(listen_socket, 1_000) do
      {:ok, socket} ->
        spawn(fn -> serve(socket, handler, handshake?) end)
        accept_loop(listen_socket, handler, handshake?)

      {:error, :timeout} ->
        accept_loop(listen_socket, handler, handshake?)

      {:error, _reason} ->
        :ok
    end
  end

  defp serve(socket, handler, handshake?) do
    case handshake? do
      true -> handshake_and_handle(socket, handler)
      false -> :ok
    end
  end

  defp handshake_and_handle(socket, handler) do
    case :ssl.handshake(socket, 5_000) do
      {:ok, socket} -> handle_request(socket, handler)
      {:error, _reason} -> :ssl.close(socket)
    end
  end

  defp handle_request(socket, handler) do
    case read_request(socket, "") do
      {:ok, request} ->
        handler.(%{request | peer: peer_address(socket)}, socket)
        :ssl.close(socket)

      {:error, _reason} ->
        :ssl.close(socket)
    end
  end

  defp read_request(socket, buffer) do
    if String.contains?(buffer, "\r\n\r\n") do
      parse_request(buffer)
    else
      with {:ok, data} <- :ssl.recv(socket, 0, 5_000) do
        read_request(socket, buffer <> IO.iodata_to_binary(data))
      end
    end
  end

  defp parse_request(buffer) do
    [request_line | header_lines] = String.split(buffer, "\r\n", trim: true)
    [method, path | _rest] = String.split(request_line, " ")
    headers = Enum.map(header_lines, &parse_header/1)

    {:ok, %{method: method, path: path, headers: headers, peer: nil}}
  end

  defp peer_address(socket) do
    case :ssl.peername(socket) do
      {:ok, {address, _port}} -> address
      {:error, _reason} -> nil
    end
  end

  defp parse_header(line) do
    case String.split(line, ":", parts: 2) do
      [name, value] -> {String.downcase(name), String.trim(value)}
      _other -> {"", ""}
    end
  end

  defp reason_phrase(200), do: "OK"
  defp reason_phrase(206), do: "Partial Content"
  defp reason_phrase(302), do: "Found"
  defp reason_phrase(404), do: "Not Found"
  defp reason_phrase(_status), do: "Status"

  defp generate_certificates do
    directory =
      Path.join(
        System.tmp_dir!(),
        "sound_shelf_tls_fixture_#{System.unique_integer([:positive])}"
      )

    File.mkdir_p!(directory)

    with {:ok, trusted_ca} <- generate_authority(directory, "trusted"),
         {:ok, untrusted_ca} <- generate_authority(directory, "untrusted"),
         {:ok, media} <- generate_leaf(directory, trusted_ca, @hostname, "media"),
         {:ok, other} <- generate_leaf(directory, trusted_ca, @other_hostname, "other"),
         {:ok, untrusted} <- generate_leaf(directory, untrusted_ca, @hostname, "untrusted") do
      {:ok,
       %{
         trusted_ca: [certificate_der(trusted_ca.cert)],
         media: media,
         other: other,
         untrusted: untrusted
       }}
    end
  end

  defp generate_authority(directory, name) do
    key = Path.join(directory, "#{name}_ca.key")
    cert = Path.join(directory, "#{name}_ca.crt")

    with :ok <-
           openssl([
             "req",
             "-x509",
             "-newkey",
             "rsa:2048",
             "-nodes",
             "-keyout",
             key,
             "-out",
             cert,
             "-days",
             "1",
             "-subj",
             "/CN=HLS Transport Test #{name} CA",
             "-addext",
             "basicConstraints=critical,CA:TRUE",
             "-addext",
             "keyUsage=critical,keyCertSign,cRLSign"
           ]) do
      {:ok, %{key: key, cert: cert}}
    end
  end

  defp generate_leaf(directory, authority, hostname, name) do
    key = Path.join(directory, "#{name}.key")
    request = Path.join(directory, "#{name}.csr")
    cert = Path.join(directory, "#{name}.crt")
    extensions = Path.join(directory, "#{name}.ext")

    File.write!(
      extensions,
      "basicConstraints=CA:FALSE\n" <>
        "keyUsage=digitalSignature,keyEncipherment\n" <>
        "extendedKeyUsage=serverAuth\n" <>
        "subjectAltName=DNS:#{hostname}\n"
    )

    with :ok <-
           openssl([
             "req",
             "-newkey",
             "rsa:2048",
             "-nodes",
             "-keyout",
             key,
             "-out",
             request,
             "-subj",
             "/CN=#{hostname}"
           ]),
         :ok <-
           openssl([
             "x509",
             "-req",
             "-in",
             request,
             "-CA",
             authority.cert,
             "-CAkey",
             authority.key,
             "-CAcreateserial",
             "-out",
             cert,
             "-days",
             "1",
             "-extfile",
             extensions
           ]) do
      {:ok, %{key: key, cert: cert}}
    end
  end

  defp certificate_der(path) do
    path
    |> File.read!()
    |> :public_key.pem_decode()
    |> Enum.find_value(fn
      {:Certificate, der, :not_encrypted} -> der
      _other -> nil
    end)
  end

  defp openssl(arguments) do
    case System.cmd("openssl", arguments, stderr_to_stdout: true) do
      {_output, 0} -> :ok
      {output, status} -> {:error, {:openssl_failed, status, output}}
    end
  rescue
    error -> {:error, {:openssl_missing, error}}
  end
end
