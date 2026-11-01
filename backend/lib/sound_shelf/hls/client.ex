defmodule SoundShelf.HLS.Client do
  @moduledoc """
  A small HLS client for one completed HLS recording.

  The client fetches one media playlist, optionally the single identity
  AES-128 key that playlist declares, and then streams the segments of that
  playlist in order. The playlist and the key are fetched eagerly; the
  segments are fetched lazily, one at a time, while the stream is consumed.

  The playlist is parsed with the locked `HLS` dependency and every request
  is made with `Req`. There is no custom parser, no custom transport, no
  custom name resolution and no custom TLS handling.

  ## URL validation

  The client is not tied to a particular source or host. A playlist, key or
  segment URL is accepted when it is an HTTPS URL with a nonempty hostname,
  no userinfo and either no port or the default port 443. A non-HTTPS
  scheme, a URL with credentials and a URL with a port other than 443 are
  refused before any request is made. The check is on the URL alone: the
  name is resolved and connected to by the ordinary `Req`/`Mint` stack with
  its ordinary certificate verification.

  The client sends no authorization header and no cookie, and it does not
  attempt to bypass DRM.

  ## Limits

  The playlist body, one segment body and the total plain text are bounded.
  Every request has a connect timeout, a receive timeout and a whole-request
  timeout, and a transient failure is retried at most twice.

  ## Results

  `stream/1` returns the ordered segment stream or a safe failure reason. A
  failing segment raises `SoundShelf.HLS.Client.DownloadError`. No reason
  contains a URL, a host, a key, a token or a path.
  """

  alias HLS.Manifest

  @playlist_limit 2 * 1024 * 1024
  @segment_limit 64 * 1024 * 1024
  @total_limit 4 * 1024 * 1024 * 1024
  @max_segments 10_000

  defmodule DownloadError do
    @moduledoc """
    A segment could not be acquired.

    The reason is a plain atom or an HTTP status tuple, so it can be
    recorded safely. It never contains a URL, a host, a key, a token or a
    path.
    """

    defexception [:stage, :reason, :index]

    @impl Exception
    def message(%__MODULE__{stage: stage, reason: reason, index: nil}),
      do: "HLS #{stage} download failed: #{format_reason(reason)}"

    def message(%__MODULE__{stage: stage, reason: reason, index: index}),
      do: "HLS #{stage} download failed at segment #{index}: #{format_reason(reason)}"

    defp format_reason({:http_error, status}), do: "HTTP status #{status}"
    defp format_reason(reason), do: Atom.to_string(reason)
  end

  @doc """
  Fetches the playlist of one recording and returns its segment stream.

  The playlist and its key are fetched before this returns. The segments are
  fetched while the stream is consumed, in playlist order, one at a time.
  """
  @spec stream(String.t()) :: {:ok, Enumerable.t()} | {:error, map()}
  def stream(playlist_url) do
    with :ok <- validate_url(playlist_url),
         {:ok, body} <- fetch(playlist_url, @playlist_limit),
         {:ok, manifest} <- parse_playlist(body),
         :ok <- validate_segments(manifest.segments),
         {:ok, encryption} <- encryption_setup(manifest) do
      {:ok, segment_stream(manifest.segments, encryption)}
    else
      {:error, %{stage: _stage} = error} -> {:error, error}
      {:error, reason} -> {:error, %{stage: :playlist, reason: reason}}
    end
  rescue
    _error -> {:error, %{stage: :playlist, reason: :invalid_playlist}}
  end

  defp parse_playlist(body) do
    manifest = HLS.parse(body)

    with :ok <- validate_manifest(manifest) do
      {:ok, manifest}
    end
  rescue
    _error in [ArgumentError, FunctionClauseError, MatchError] -> {:error, :invalid_playlist}
  end

  defp validate_manifest(%Manifest{type: :vod, end_list: true, segments: segments} = manifest)
       when is_list(segments) and length(segments) in 1..@max_segments do
    cond do
      manifest.x_map != nil ->
        {:error, :unsupported_playlist}

      unsupported_tags?(manifest.lines) or unsupported_segments?(segments) ->
        {:error, :unsupported_playlist}

      true ->
        :ok
    end
  end

  defp validate_manifest(_manifest), do: {:error, :unsupported_playlist}

  defp unsupported_tags?(lines) do
    Enum.any?(lines, &(&1.tag_name in ["EXT-X-MAP", "EXT-X-BYTERANGE", "EXT-X-DISCONTINUITY"]))
  end

  defp encryption_setup(manifest) do
    keys = Enum.filter(manifest.lines, &(&1.tag_name == "EXT-X-KEY"))

    case keys do
      [] -> {:ok, nil}
      [key] -> setup_key(manifest, key)
      _multiple_keys -> {:error, %{stage: :key, reason: :unsupported_playlist}}
    end
  end

  defp setup_key(manifest, key_line) do
    attrs = key_line.attributes
    uri = Map.get(attrs, "URI")
    iv = Map.get(attrs, "IV")
    key_index = Enum.find_index(manifest.lines, &(&1 == key_line))
    first_segment_index = Enum.find_index(manifest.lines, &(&1.type == :uri))
    key_format = Map.get(attrs, "KEYFORMAT")

    with true <- Map.get(attrs, "METHOD") == "AES-128",
         true <- key_format in [nil, "identity"],
         true <-
           is_integer(key_index) and is_integer(first_segment_index) and
             key_index < first_segment_index,
         :ok <- validate_url(uri),
         {:ok, iv} <- decode_iv(iv),
         {:ok, key} <- fetch(uri, 16),
         true <- byte_size(key) == 16 do
      {:ok, {key, iv}}
    else
      {:error, reason} -> {:error, %{stage: :key, reason: reason}}
      _invalid_key -> {:error, %{stage: :key, reason: :unsupported_playlist}}
    end
  end

  defp decode_iv("0x" <> hex) when byte_size(hex) == 32 do
    case Base.decode16(hex, case: :mixed) do
      {:ok, <<iv::binary-size(16)>>} -> {:ok, iv}
      _decoded -> {:error, :unsupported_playlist}
    end
  end

  defp decode_iv(_iv), do: {:error, :unsupported_playlist}

  defp unsupported_segments?(segments) do
    Enum.any?(segments, fn segment ->
      segment.byte_range != nil or segment.discontinuity
    end)
  end

  defp validate_segments(segments) do
    if Enum.all?(segments, &(validate_url(&1.uri) == :ok)) do
      :ok
    else
      {:error, :unsupported_playlist}
    end
  end

  @doc """
  Checks one URL against the ordinary-HTTPS rule of this client.

  The rule is the rule the client applies to a playlist, a key and a segment:
  an HTTPS URL with a nonempty host, no credentials and either no port or the
  default port 443. The check is on the URL alone.

  The library accepts an approved playlist with the same rule, so both places
  name one rule.
  """
  @spec validate_url(term()) :: :ok | {:error, :unsupported_url}
  def validate_url(url) when is_binary(url) do
    case URI.parse(url) do
      %URI{scheme: "https", host: host, port: port, userinfo: nil}
      when is_binary(host) and host != "" and port in [nil, 443] ->
        :ok

      _uri ->
        {:error, :unsupported_url}
    end
  rescue
    _error -> {:error, :unsupported_url}
  end

  def validate_url(_url), do: {:error, :unsupported_url}

  defp fetch(url, limit) do
    into = fn {:data, data}, {request, response} ->
      body = if response.body in [nil, ""], do: {0, []}, else: response.body

      case body do
        {size, chunks} when size + byte_size(data) <= limit ->
          {:cont, {request, %{response | body: {size + byte_size(data), [data | chunks]}}}}

        _over_limit ->
          request = Req.Request.put_private(request, :hls_body_too_large, true)
          {:halt, {request, %{response | body: :body_too_large}}}
      end
    end

    options = [
      url: url,
      into: into,
      raw: true,
      decode_body: false,
      redirect: false,
      max_redirects: 0,
      retry: :safe_transient,
      max_retries: 2,
      retry_log_level: false,
      connect_options: [timeout: 15_000],
      receive_timeout: 60_000,
      request_timeout: 120_000
    ]

    # A test seam only: the locked `Req.Test` plug is injected through the
    # process dictionary by the test suite. Production code never sets it.
    options = Keyword.merge(options, Process.get({__MODULE__, :req_test_options}, []))
    request = Req.new(options)

    request =
      Req.Request.prepend_response_steps(request, hls_size_limit: &halt_size_limited_response/1)

    case Req.request(request) do
      {:ok, %{body: :body_too_large}} ->
        {:error, :body_too_large}

      {:ok, %{status: 200, body: {size, chunks}}} when size > 0 ->
        {:ok, chunks |> Enum.reverse() |> IO.iodata_to_binary()}

      {:ok, %{status: 200}} ->
        {:error, :empty_body}

      {:ok, %{status: status}} ->
        {:error, {:http_error, status}}

      {:error, _reason} ->
        {:error, :request_failed}
    end
  rescue
    _error -> {:error, :request_failed}
  end

  defp halt_size_limited_response({request, response}) do
    if Req.Request.get_private(request, :hls_body_too_large, false) do
      Req.Request.halt(request, response)
    else
      {request, response}
    end
  end

  defp segment_stream(segments, encryption) do
    Stream.transform(segments, {0, 0}, &fetch_segment(&1, &2, encryption))
  end

  defp fetch_segment(segment, {index, total}, encryption) do
    case fetch(segment.uri, @segment_limit) do
      {:ok, ciphertext} ->
        bytes = decrypt(ciphertext, encryption, index)
        emit_segment(bytes, index, total)

      {:error, reason} ->
        raise DownloadError, stage: :segment, reason: error_reason(reason), index: index
    end
  end

  defp emit_segment(bytes, index, total) do
    size = byte_size(bytes)

    if total + size > @total_limit do
      raise DownloadError, stage: :segment, reason: :total_size_exceeded, index: index
    end

    {[bytes], {index + 1, total + size}}
  end

  defp decrypt(bytes, nil, _index), do: bytes

  defp decrypt(bytes, {key, iv}, index) do
    :crypto.crypto_one_time(:aes_128_cbc, key, iv, bytes,
      encrypt: false,
      padding: :pkcs_padding
    )
  rescue
    _error in [ErlangError, ArgumentError] ->
      raise_decryption_error(index)
  end

  defp raise_decryption_error(index) do
    raise DownloadError, stage: :segment, reason: :decryption_failed, index: index
  end

  defp error_reason({:http_error, status}), do: {:http_error, status}
  defp error_reason(reason), do: reason
end
