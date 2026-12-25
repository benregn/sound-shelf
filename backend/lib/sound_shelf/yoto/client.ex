defmodule SoundShelf.Yoto.Client do
  @moduledoc """
  The narrow technical HTTP boundary for Yoto audiobook delivery and append.

  The client uses the fixed Yoto API origin with ordinary verified TLS, no
  redirects and no automatic request retry. Signed upload URLs are separate
  provider capabilities: they are validated before use, never receive the
  Yoto bearer token and are never logged or returned in errors. Transcode
  polling is the one explicit retry loop; playlist creation and update are
  single-shot.

  Transcode polling assumes no pending shape at all: only a present
  transcodedSha256 completes a result, per the guide, and everything else
  stays pending until the finite deadline. The numeric `1/2` to
  `"mono"/"stereo"` channel mapping remains a controlled-contract assumption
  to verify with the live provider in #177, not observed provider behavior.
  """

  alias SoundShelf.Isolated

  @api_base_url "https://api.yotoplay.com"
  @api_timeout_ms 30_000
  @put_timeout_ms 10 * 60 * 1_000
  @poll_deadline_ms 30 * 60 * 1_000
  @initial_backoff_ms 1_000
  @max_backoff_ms 15_000
  @max_file_size 100_000_000
  @stream_chunk_bytes 65_536
  @max_url_bytes 8_192

  @upload_id_pattern ~r/\A[A-Za-z0-9_-]{1,128}\z/
  @transcoded_hash_pattern ~r/\A(?:[A-Za-z0-9_-]{43}|[A-Fa-f0-9]{64})\z/
  @card_id_pattern ~r/\A[A-Za-z0-9]{5}\z/
  @control_or_space_pattern ~r/[\x00-\x20\x7F]/
  @supported_formats ~w(mp3 aac alac flac pcm_s16le opus ogg x-m4a wav aiff mpeg)
  @http_months %{
    "Jan" => 1,
    "Feb" => 2,
    "Mar" => 3,
    "Apr" => 4,
    "May" => 5,
    "Jun" => 6,
    "Jul" => 7,
    "Aug" => 8,
    "Sep" => 9,
    "Oct" => 10,
    "Nov" => 11,
    "Dec" => 12
  }

  @type upload :: %{upload_id: String.t(), upload_url: String.t() | nil}
  @type media :: %{
          transcoded_sha256: String.t(),
          duration: number(),
          fileSize: pos_integer(),
          channels: String.t(),
          format: String.t()
        }
  @type failure ::
          :invalid_response
          | :unsafe_upload_url
          | :upstream_rejected
          | :upstream_error
          | :upload_rejected
          | :request_failed
          | :transcode_rejected
          | :transcode_timeout
          | :ambiguous

  @doc """
  Requests an upload URL for a lowercase hexadecimal source SHA256.

  A `nil` upload URL is the provider's documented checksum-reuse response.
  """
  @spec request_upload(String.t(), String.t(), String.t(), keyword()) ::
          {:ok, upload()} | {:error, failure()}
  def request_upload(token, sha_256, filename, opts \\ [])
      when is_binary(token) and is_binary(sha_256) and is_binary(filename) do
    options = [
      method: :get,
      url: "/media/transcode/audio/uploadUrl",
      params: [sha256: sha_256, filename: filename]
    ]

    case api_request(token, Keyword.get(opts, :timeout, @api_timeout_ms), options) do
      {:ok, %{status: 200, body: body}} when is_binary(body) ->
        upload_response(body)

      {:ok, %{status: status}} when status in 400..499 ->
        {:error, :upstream_rejected}

      {:ok, _response} ->
        {:error, :upstream_error}

      {:error, _exception} ->
        {:error, :request_failed}
    end
  end

  @doc """
  Streams the master to a validated signed upload URL.

  No authorization header is constructed for this request, even when the
  signed destination happens to share the API host.
  """
  @spec put_master(String.t(), String.t(), String.t(), pos_integer(), keyword()) ::
          :ok | {:error, failure()}
  def put_master(url, path, media_type, size, opts \\ [])

  def put_master(url, path, media_type, size, opts)
      when is_binary(url) and is_binary(path) and is_binary(media_type) and is_integer(size) do
    with :ok <- validate_signed_url(url),
         :ok <- validate_master_size(size) do
      timeout = Keyword.get(opts, :timeout, @put_timeout_ms)

      options = [
        method: :put,
        url: url,
        body: File.stream!(path, @stream_chunk_bytes),
        headers: [
          {"content-type", media_type},
          {"content-length", Integer.to_string(size)}
        ],
        redirect: false,
        retry: false,
        raw: true,
        decode_body: false,
        receive_timeout: timeout,
        request_timeout: timeout,
        finch: [pool_timeout: timeout]
      ]

      request = options |> merge_test_transport() |> Req.new()

      case isolated_put_request(request) do
        {:ok, %{status: status}} when status in 200..299 -> :ok
        {:ok, %{status: status}} when status in 400..499 -> {:error, :upload_rejected}
        {:ok, _response} -> {:error, :upstream_error}
        {:error, _exception} -> {:error, :request_failed}
      end
    end
  end

  def put_master(_url, _path, _media_type, _size, _opts), do: {:error, :invalid_response}

  @doc """
  Polls one upload until its validated transcode media is ready or the finite
  deadline is exhausted.
  """
  @spec await_transcode(String.t(), String.t(), keyword()) :: {:ok, media()} | {:error, failure()}
  def await_transcode(token, upload_id, opts \\ [])
      when is_binary(token) and is_binary(upload_id) do
    if valid_upload_id?(upload_id) do
      local_deadline = monotonic_ms() + @poll_deadline_ms

      deadline =
        case Keyword.get(opts, :deadline_ms) do
          overall when is_integer(overall) -> min(local_deadline, overall)
          _none -> local_deadline
        end

      token_fetch = Keyword.get(opts, :token_fetch, fn -> {:ok, token} end)
      poll_transcode(token_fetch, upload_id, deadline, @initial_backoff_ms)
    else
      {:error, :invalid_response}
    end
  end

  @doc """
  Uploads owned cover bytes for conversion and returns the cover's media URL.

  The bytes go to the fixed API origin as the raw request body with the
  saved media type — never as multipart, JSON or the vendor's URL-fetch
  option. The returned media URL is validated as a usable absolute HTTPS
  URL and passed through verbatim for the one playlist create; it is never
  probed or fetched, and neither it nor the raw response leaves the client
  in an error.
  """
  @spec upload_cover(String.t(), binary(), String.t()) ::
          {:ok, String.t()} | {:error, failure()}
  # The media type is the backend's own allowlist — the same two values the
  # trusted cover read derives from the fixed cover names — because it is
  # placed verbatim in a request header to the provider.
  def upload_cover(token, bytes, media_type)
      when is_binary(token) and is_binary(bytes) and media_type in ["image/jpeg", "image/png"] do
    options = [
      method: :post,
      url: "/media/coverImage/user/me/upload",
      params: [autoconvert: "true", coverType: "default"],
      headers: [{"content-type", media_type}],
      body: bytes
    ]

    case api_request(token, @api_timeout_ms, options) do
      {:ok, %{status: 200, body: body}} when is_binary(body) ->
        cover_response(body)

      {:ok, %{status: status}} when status in 400..499 ->
        {:error, :upstream_rejected}

      {:ok, _response} ->
        {:error, :upstream_error}

      {:error, _exception} ->
        {:error, :request_failed}
    end
  end

  def upload_cover(token, bytes, media_type)
      when is_binary(token) and is_binary(bytes) and is_binary(media_type) do
    {:error, :invalid_response}
  end

  @doc """
  Creates one playlist. Every unusable or unproven response is ambiguous:
  this client never retries a create because the request may have reached Yoto.
  """
  @spec create_playlist(String.t(), map()) :: {:ok, String.t()} | {:error, :ambiguous}
  def create_playlist(token, payload) when is_binary(token) and is_map(payload) do
    options = [method: :post, url: "/content", json: payload]

    case api_request(token, @api_timeout_ms, options) do
      {:ok, %{status: 200, body: body}} when is_binary(body) ->
        card_response(body)

      _unproven_response_or_error ->
        {:error, :ambiguous}
    end
  end

  @doc """
  Updates one existing playlist. The payload must carry the target's
  `cardId`; this function never creates. A missing, blank or malformed
  `cardId` is refused before any request leaves, because the same endpoint
  without a `cardId` creates a new playlist.

  Only a 200 is proof of a completed write. Every other outcome — 4xx,
  5xx, timeout, transport failure, malformed response — is ambiguous:
  the request may have reached Yoto and may still be applied, and no
  response status proves otherwise.
  """
  @spec update_playlist(String.t(), map()) :: :ok | {:error, :invalid_card_id | :ambiguous}
  def update_playlist(token, payload) when is_binary(token) and is_map(payload) do
    case Map.get(payload, "cardId") do
      card_id when is_binary(card_id) ->
        if Regex.match?(@card_id_pattern, card_id) do
          post_update(token, payload)
        else
          {:error, :invalid_card_id}
        end

      _missing_or_nil ->
        {:error, :invalid_card_id}
    end
  end

  defp post_update(token, payload) do
    options = [method: :post, url: "/content", json: payload]

    case api_request(token, @api_timeout_ms, options) do
      {:ok, %{status: 200}} ->
        :ok

      _unproven_response_or_error ->
        {:error, :ambiguous}
    end
  end

  @doc """
  Lists the owned MYO cards of the authenticated account.

  The vendored schema exposes no pagination: the one `cards` array is the
  complete owned listing, with deleted cards excluded by default. Every entry
  must carry a well-formed card ID and a string title; a malformed entry
  invalidates the whole listing, because authorization reads it fail closed.
  Only the bounded identity fields are returned — never the raw response.
  """
  @spec list_mine(String.t()) ::
          {:ok, [%{card_id: String.t(), title: String.t()}]} | {:error, failure()}
  def list_mine(token) when is_binary(token) do
    options = [method: :get, url: "/content/mine"]

    case api_request(token, @api_timeout_ms, options) do
      {:ok, %{status: 200, body: body}} when is_binary(body) ->
        mine_response(body)

      {:ok, %{status: status}} when status in 400..499 ->
        {:error, :upstream_rejected}

      {:ok, _response} ->
        {:error, :upstream_error}

      {:error, _exception} ->
        {:error, :request_failed}
    end
  end

  @doc """
  Reads the canonical detail of one card, including its chapters.

  The returned map is the decoded provider card with string keys; deep shape
  validation belongs to the caller's projection extraction. A missing card is
  `:not_found` and a foreign one `:forbidden` — both are definite read answers
  the authorization boundary can act on, never ambiguous write evidence.
  """
  @spec get_card(String.t(), String.t()) ::
          {:ok, map()} | {:error, :not_found | :forbidden | failure()}
  def get_card(token, card_id) when is_binary(token) and is_binary(card_id) do
    if Regex.match?(@card_id_pattern, card_id) do
      options = [method: :get, url: "/content/" <> card_id]

      case api_request(token, @api_timeout_ms, options) do
        {:ok, %{status: 200, body: body}} when is_binary(body) ->
          detail_response(body, card_id)

        {:ok, %{status: 404}} ->
          {:error, :not_found}

        {:ok, %{status: 403}} ->
          {:error, :forbidden}

        {:ok, %{status: status}} when status in 400..499 ->
          {:error, :upstream_rejected}

        {:ok, _response} ->
          {:error, :upstream_error}

        {:error, _exception} ->
          {:error, :request_failed}
      end
    else
      {:error, :invalid_response}
    end
  end

  # The documented envelope is `{"cards": [...]}`. Every card needs a
  # well-formed ID and a string title; deleted cards are excluded by the
  # default query, so a `deleted: true` member invalidates the listing rather
  # than silently authorizing against unexpected provider behavior.
  defp mine_response(body) do
    with {:ok, decoded} when is_map(decoded) <- Jason.decode(body),
         true <- is_nil(Map.get(decoded, "error")),
         {:ok, cards} <- mine_cards(decoded) do
      {:ok, cards}
    else
      _invalid_response -> {:error, :invalid_response}
    end
  end

  defp mine_cards(decoded) do
    case Map.fetch(decoded, "cards") do
      {:ok, cards} when is_list(cards) ->
        entries = Enum.map(cards, &mine_entry/1)

        if Enum.all?(entries, &match?({:ok, _entry}, &1)) do
          {:ok, Enum.map(entries, fn {:ok, entry} -> entry end)}
        else
          :error
        end

      _missing_or_invalid ->
        :error
    end
  end

  defp mine_entry(card) when is_map(card) do
    with card_id when is_binary(card_id) <- Map.get(card, "cardId"),
         true <- Regex.match?(@card_id_pattern, card_id),
         title when is_binary(title) <- Map.get(card, "title"),
         true <- Map.get(card, "deleted") in [nil, false] do
      {:ok, %{card_id: card_id, title: title}}
    else
      _invalid_entry -> :error
    end
  end

  defp mine_entry(_card), do: :error

  # The canonical detail envelope. The returned card must be the one asked
  # for: a different or missing card ID is not the target's answer.
  defp detail_response(body, card_id) do
    with {:ok, decoded} when is_map(decoded) <- Jason.decode(body),
         true <- is_nil(Map.get(decoded, "error")),
         %{"card" => card} when is_map(card) <- decoded,
         true <- Map.get(card, "cardId") == card_id do
      {:ok, card}
    else
      _invalid_response -> {:error, :invalid_response}
    end
  end

  # A lazy file stream can raise while Finch consumes it. The upload runs in
  # an unlinked task so that ordinary read failure becomes the client's error
  # tuple instead of crashing the one delivery worker after acceptance.
  defp isolated_put_request(request) do
    case Isolated.call(fn -> Req.request(request) end) do
      {:ok, result} -> result
      {:error, _reason} -> {:error, :request_failed}
    end
  end

  # Extra headers join the authenticated API headers: a wholesale keyword
  # merge would replace them and drop the bearer token.
  defp api_request(token, timeout_ms, request_options) do
    {extra_headers, request_options} = Keyword.pop(request_options, :headers, [])

    options =
      [
        base_url: @api_base_url,
        headers:
          [
            {"authorization", "Bearer " <> token},
            {"accept", "application/json"}
          ] ++ extra_headers,
        redirect: false,
        retry: false,
        raw: true,
        decode_body: false,
        receive_timeout: timeout_ms,
        request_timeout: timeout_ms,
        finch: [pool_timeout: timeout_ms]
      ]
      |> Keyword.merge(request_options)
      |> merge_test_transport()

    options |> Req.new() |> Req.request()
  end

  # The transport seam exists only in test compilation. Production requests
  # always use the fixed host, verified TLS, redirect, authentication and retry
  # policy configured above.
  if Mix.env() == :test do
    defp merge_test_transport(options) do
      case SoundShelf.Yoto.TestTransport.fetch(__MODULE__) do
        test_options when is_list(test_options) ->
          Keyword.merge(options, Keyword.take(test_options, [:plug, :adapter, :finch_private]))

        _unregistered ->
          options
      end
    end
  else
    defp merge_test_transport(options), do: options
  end

  defp upload_response(body) do
    with {:ok, decoded} when is_map(decoded) <- Jason.decode(body),
         true <- is_nil(Map.get(decoded, "error")),
         %{"upload" => upload} when is_map(upload) <- decoded,
         {:ok, upload_id} <- upload_id(upload),
         {:ok, upload_url} <- upload_url(upload) do
      {:ok, %{upload_id: upload_id, upload_url: upload_url}}
    else
      {:error, :unsafe_upload_url} -> {:error, :unsafe_upload_url}
      _invalid_response -> {:error, :invalid_response}
    end
  end

  defp upload_id(upload) do
    case Map.fetch(upload, "uploadId") do
      {:ok, upload_id} when is_binary(upload_id) ->
        if valid_upload_id?(upload_id), do: {:ok, upload_id}, else: :error

      _missing_or_invalid ->
        :error
    end
  end

  defp upload_url(upload) do
    case Map.fetch(upload, "uploadUrl") do
      {:ok, nil} ->
        {:ok, nil}

      {:ok, url} when is_binary(url) ->
        with :ok <- validate_signed_url(url) do
          {:ok, url}
        end

      _missing_or_invalid ->
        :error
    end
  end

  defp valid_upload_id?(upload_id) do
    String.valid?(upload_id) and Regex.match?(@upload_id_pattern, upload_id)
  end

  defp validate_signed_url(url) do
    if byte_size(url) <= @max_url_bytes and String.valid?(url) and
         not Regex.match?(@control_or_space_pattern, url) do
      case URI.new(url) do
        {:ok, %{scheme: "https", host: host, port: 443, userinfo: nil, fragment: nil}}
        when is_binary(host) and host != "" ->
          :ok

        _invalid_url ->
          {:error, :unsafe_upload_url}
      end
    else
      {:error, :unsafe_upload_url}
    end
  end

  defp validate_master_size(size) when size > 0 and size <= @max_file_size, do: :ok
  defp validate_master_size(_size), do: {:error, :invalid_response}

  defp poll_transcode(token_fetch, upload_id, deadline, backoff) do
    with {:ok, _initial_remaining} <- positive_remaining(deadline),
         {:ok, token} <- token_fetch.(),
         {:ok, remaining} <- positive_remaining(deadline),
         {:ok, outcome} <- transcode_once(token, upload_id, min(remaining, @api_timeout_ms)) do
      poll_outcome(outcome, token_fetch, upload_id, deadline, backoff)
    end
  end

  defp positive_remaining(deadline) do
    remaining = deadline - monotonic_ms()

    if remaining > 0 do
      {:ok, remaining}
    else
      {:error, :transcode_timeout}
    end
  end

  defp poll_outcome({:ready, media}, _token_fetch, _upload_id, deadline, _backoff) do
    accept_ready(media, deadline)
  end

  defp poll_outcome(:pending, token_fetch, upload_id, deadline, backoff) do
    wait_and_poll(token_fetch, upload_id, deadline, backoff, 0)
  end

  defp poll_outcome({:retry, retry_after}, token_fetch, upload_id, deadline, backoff) do
    wait_and_poll(token_fetch, upload_id, deadline, backoff, retry_after)
  end

  defp accept_ready(media, deadline) do
    if monotonic_ms() < deadline do
      {:ok, media}
    else
      {:error, :transcode_timeout}
    end
  end

  defp wait_and_poll(token_fetch, upload_id, deadline, backoff, retry_after) do
    remaining = deadline - monotonic_ms()
    delay = max(backoff, retry_after)

    if remaining <= 0 or delay >= remaining do
      {:error, :transcode_timeout}
    else
      sleep(delay)
      poll_transcode(token_fetch, upload_id, deadline, min(backoff * 2, @max_backoff_ms))
    end
  end

  defp transcode_once(token, upload_id, timeout_ms) do
    options = [
      method: :get,
      url: "/media/upload/" <> upload_id <> "/transcoded",
      params: [loudnorm: "false"]
    ]

    result =
      token
      |> api_request(timeout_ms, options)
      |> transcode_status()

    case result do
      {:error, reason} -> {:error, reason}
      outcome -> {:ok, outcome}
    end
  end

  defp transcode_status({:ok, %{status: 200, body: body}}) when is_binary(body) do
    transcode_response(body)
  end

  defp transcode_status({:ok, %{status: 429, headers: headers}}) do
    {:retry, retry_after(headers) || 0}
  end

  defp transcode_status({:ok, %{status: status, headers: headers}})
       when status in 500..599 do
    {:retry, retry_after(headers) || 0}
  end

  # A missing transcode record is a not-yet state, not a rejection: the
  # provider creates it asynchronously after the signed upload completes,
  # so an immediate poll can precede it. The deadline bounds the wait.
  defp transcode_status({:ok, %{status: 404}}), do: :pending

  defp transcode_status({:ok, %{status: status}}) when status in 400..499 do
    {:error, :transcode_rejected}
  end

  defp transcode_status({:ok, _response}), do: {:error, :transcode_rejected}

  defp transcode_status({:error, _exception}), do: {:retry, 0}

  # The transcode route is not in the cached OpenAPI, and the guide's only
  # completion criterion is a present transcodedSha256. Anything without one
  # — whatever its shape — is simply not yet complete and stays pending until
  # the finite deadline, because an unrecognized in-progress body is not a
  # failure. Once the hash is present the result is complete and never
  # changes, so a malformed hash or invalid media values are permanent and
  # fail fast instead of occupying the serial queue until the deadline.
  defp transcode_response(body) do
    case Jason.decode(body) do
      {:ok, decoded} when is_map(decoded) ->
        if Map.get(decoded, "error") == nil do
          decoded_transcode(decoded)
        else
          {:error, :transcode_rejected}
        end

      _undecodable ->
        :pending
    end
  end

  defp decoded_transcode(decoded) do
    case decoded do
      %{"transcode" => transcode} when is_map(transcode) -> transcode_state(transcode)
      _missing_or_non_map -> :pending
    end
  end

  defp transcode_state(transcode) do
    if Map.get(transcode, "error") == nil do
      transcode_progress(transcode)
    else
      {:error, :transcode_rejected}
    end
  end

  defp transcode_progress(transcode) do
    case transcoded_hash_state(Map.get(transcode, "transcodedSha256")) do
      :pending -> :pending
      :invalid -> {:error, :invalid_response}
      {:ready, hash} -> transcode_info_progress(Map.get(transcode, "transcodedInfo"), hash)
    end
  end

  defp transcode_info_progress(info, hash) do
    case transcode_info_state(info) do
      :pending -> :pending
      :invalid -> {:error, :invalid_response}
      {:ready, media} -> {:ready, Map.put(media, :transcoded_sha256, hash)}
    end
  end

  defp transcoded_hash_state(nil), do: :pending

  defp transcoded_hash_state(""), do: :pending

  defp transcoded_hash_state(hash) when is_binary(hash) do
    if Regex.match?(@transcoded_hash_pattern, hash), do: {:ready, hash}, else: :invalid
  end

  defp transcoded_hash_state(_hash), do: :invalid

  # Unknown keys are ignored rather than fatal: only the four documented
  # fields are read, so an unrecognized but otherwise quiet information map
  # is an unpopulated one. A non-map value is malformed completion data.
  defp transcode_info_state(nil), do: :pending
  defp transcode_info_state(info) when is_map(info), do: transcode_media_progress(info)
  defp transcode_info_state(_info), do: :invalid

  defp transcode_media_progress(info) do
    duration = transcode_field_state(Map.get(info, "duration"), &transcode_duration/1)
    file_size = transcode_field_state(Map.get(info, "fileSize"), &transcode_file_size/1)
    channels = transcode_field_state(Map.get(info, "channels"), &transcode_channels/1)
    format = transcode_field_state(Map.get(info, "format"), &transcode_format/1)
    states = [duration, file_size, channels, format]

    summary =
      Enum.reduce(states, :ready, fn
        :invalid, _acc -> :invalid
        _state, :invalid -> :invalid
        :pending, :ready -> :pending
        :pending, acc -> acc
        {:ready, _value}, acc -> acc
      end)

    case summary do
      :invalid ->
        :invalid

      :pending ->
        :pending

      :ready ->
        {:ready,
         %{
           duration: elem(duration, 1),
           fileSize: elem(file_size, 1),
           channels: elem(channels, 1),
           format: elem(format, 1)
         }}
    end
  end

  defp transcode_field_state(nil, _validator), do: :pending

  defp transcode_field_state(value, validator) do
    case validator.(value) do
      {:ok, validated} -> {:ready, validated}
      :error -> :invalid
    end
  end

  # Any positive numeric duration is preserved as returned: byte, channel
  # and format checks bound the result, length alone does not.
  defp transcode_duration(duration) when is_number(duration) and duration > 0 do
    {:ok, duration}
  end

  defp transcode_duration(_duration), do: :error

  defp transcode_file_size(file_size)
       when is_integer(file_size) and file_size > 0 and file_size <= @max_file_size do
    {:ok, file_size}
  end

  defp transcode_file_size(_file_size), do: :error

  # The guide's numeric examples are mapped explicitly; the zod/reference
  # schema's string enum is accepted as-is. Verify live behavior in #177.
  defp transcode_channels(1), do: {:ok, "mono"}
  defp transcode_channels(2), do: {:ok, "stereo"}
  defp transcode_channels("mono"), do: {:ok, "mono"}
  defp transcode_channels("stereo"), do: {:ok, "stereo"}
  defp transcode_channels(_channels), do: :error

  defp transcode_format(""), do: {:ok, ""}

  defp transcode_format(format) when is_binary(format) do
    if format in @supported_formats, do: {:ok, format}, else: :error
  end

  defp transcode_format(_format), do: :error

  defp retry_after(headers) do
    headers
    |> Enum.find_value(fn
      {name, value} when is_binary(name) ->
        if String.downcase(name) == "retry-after", do: retry_after_value(value)

      _invalid_header ->
        nil
    end)
  end

  defp retry_after_value(values) when is_list(values) do
    Enum.find_value(values, &retry_after_value/1)
  end

  defp retry_after_value(value) when is_binary(value) do
    value = trim_http_ows(value)

    if Regex.match?(~r/\A\d+\z/, value) do
      String.to_integer(value) * 1_000
    else
      now_ms = system_time_ms()

      case http_date_ms(value) do
        {:ok, at} -> max(at - now_ms, 0)
        :error -> nil
      end
    end
  end

  defp retry_after_value(_value), do: nil

  defp trim_http_ows(value), do: Regex.replace(~r/\A[ \t]+|[ \t]+\z/, value, "")

  # HTTP dates are GMT. IMF-fixdate is the modern form; RFC 850 and asctime
  # are accepted because HTTP-date parsers must accept all three. Library
  # research found no small maintained drop-in with these exact shapes,
  # calendar validation and a non-raising fallback: Cowlib does not validate
  # civil dates, Hackney is a whole client stack, OTP's inets helper is
  # deprecated for this use, Req parses only IMF-fixdate, and Localize is a
  # lenient CLDR parser. `gleam_time` is closest, but still an extra
  # dependency for this small fixed grammar. Weekday agreement is tolerated;
  # shape, zone, calendar date and time are strict.
  defp http_date_ms(value) do
    with {:ok, date, time, adjustment_ms} <- parse_http_date(value) do
      timestamp =
        date
        |> DateTime.new!(time, "Etc/UTC")
        |> DateTime.to_unix(:millisecond)

      {:ok, timestamp + adjustment_ms}
    end
  end

  defp parse_http_date(value) do
    imf =
      ~r/^(?:Mon|Tue|Wed|Thu|Fri|Sat|Sun), (\d{2}) (Jan|Feb|Mar|Apr|May|Jun|Jul|Aug|Sep|Oct|Nov|Dec) (\d{4}) (\d{2}):(\d{2}):(\d{2}) GMT\z/

    rfc_850 =
      ~r/^(?:Monday|Tuesday|Wednesday|Thursday|Friday|Saturday|Sunday), (\d{2})-(Jan|Feb|Mar|Apr|May|Jun|Jul|Aug|Sep|Oct|Nov|Dec)-(\d{2}) (\d{2}):(\d{2}):(\d{2}) GMT\z/

    asctime =
      ~r/^(?:Mon|Tue|Wed|Thu|Fri|Sat|Sun) (Jan|Feb|Mar|Apr|May|Jun|Jul|Aug|Sep|Oct|Nov|Dec) (\d{2}| \d) (\d{2}):(\d{2}):(\d{2}) (\d{4})\z/

    cond do
      match = Regex.run(imf, value) ->
        [_full_match, day, month, year, hour, minute, second] = match
        build_http_date(year, month, day, hour, minute, second)

      match = Regex.run(rfc_850, value) ->
        [_full_match, day, month, short_year, hour, minute, second] = match
        year = rfc850_year(short_year)
        build_http_date(year, month, day, hour, minute, second)

      match = Regex.run(asctime, value) ->
        [_full_match, month, padded_day, hour, minute, second, year] = match
        day = String.trim_leading(padded_day, " ")
        build_http_date(year, month, day, hour, minute, second)

      true ->
        :error
    end
  end

  # shortcut: obsolete-format year resolution is naive; RFC 9110 50y window
  # intentionally skipped — hobby scope, delay is deadline-clamped anyway
  defp rfc850_year(short_year) do
    year_number = String.to_integer(short_year)
    if year_number < 50, do: 2_000 + year_number, else: 1_900 + year_number
  end

  defp build_http_date(year, month_name, day, hour, minute, second) do
    year_number = integer(year)
    day_number = integer(day)
    hour_number = integer(hour)
    minute_number = integer(minute)
    second_number = integer(second)

    with month when is_integer(month) <- Map.get(@http_months, month_name),
         {:ok, date} <- Date.new(year_number, month, day_number),
         {:ok, time, adjustment_ms} <- build_http_time(hour_number, minute_number, second_number) do
      {:ok, date, time, adjustment_ms}
    else
      _invalid_date -> :error
    end
  end

  # HTTP permits 23:59:60 for a leap second. Elixir's civil types cannot
  # represent it, so treat it as the following POSIX second without trying
  # to maintain a leap-second table.
  defp build_http_time(23, 59, 60), do: {:ok, ~T[23:59:59], 1_000}

  defp build_http_time(hour, minute, second) do
    case Time.new(hour, minute, second) do
      {:ok, time} -> {:ok, time, 0}
      {:error, _reason} -> :error
    end
  end

  defp integer(value) when is_binary(value), do: String.to_integer(value)
  defp integer(value) when is_integer(value), do: value

  # The documented 200 envelope. An explicit provider error envelope, a
  # missing cover image or an unusable media URL is one sanitized failure.
  defp cover_response(body) do
    with {:ok, decoded} when is_map(decoded) <- Jason.decode(body),
         true <- is_nil(Map.get(decoded, "error")),
         %{"coverImage" => cover_image} when is_map(cover_image) <- decoded,
         {:ok, media_url} <- cover_media_url(cover_image) do
      {:ok, media_url}
    else
      _invalid_response -> {:error, :invalid_response}
    end
  end

  defp cover_media_url(cover_image) do
    case Map.fetch(cover_image, "mediaUrl") do
      {:ok, url} when is_binary(url) ->
        if usable_cover_media_url?(url), do: {:ok, url}, else: :error

      _missing_or_invalid ->
        :error
    end
  end

  # The media URL is embedded in the one create payload rather than fetched,
  # so it needs no destination policy beyond a usable absolute HTTPS URL: no
  # credentials, no downgrade, no control characters.
  defp usable_cover_media_url?(url) do
    byte_size(url) <= @max_url_bytes and String.valid?(url) and
      not Regex.match?(@control_or_space_pattern, url) and
      match?(
        {:ok, %{scheme: "https", host: host, userinfo: nil}}
        when is_binary(host) and host != "",
        URI.new(url)
      )
  end

  defp card_response(body) do
    with {:ok, %{"card" => card}} when is_map(card) <- Jason.decode(body),
         card_id when is_binary(card_id) <- Map.get(card, "cardId"),
         true <- Regex.match?(@card_id_pattern, card_id) do
      {:ok, card_id}
    else
      _malformed_or_unproven -> {:error, :ambiguous}
    end
  end

  defp monotonic_ms do
    case Process.get({__MODULE__, :monotonic_ms}) do
      clock when is_function(clock, 0) -> clock.()
      _system -> System.monotonic_time(:millisecond)
    end
  end

  defp system_time_ms do
    case Process.get({__MODULE__, :system_time_ms}) do
      clock when is_function(clock, 0) -> clock.()
      _system -> System.system_time(:millisecond)
    end
  end

  defp sleep(milliseconds) do
    case Process.get({__MODULE__, :sleep}) do
      sleep when is_function(sleep, 1) -> sleep.(milliseconds)
      _system -> Process.sleep(milliseconds)
    end
  end
end
