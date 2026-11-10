defmodule SoundShelf.Media.Cover do
  @moduledoc """
  Supplied-cover resolution, recovery and fetch boundary for the import
  worker.

  `obtain/3` reuses a recorded cover, recovers an eligible adjacent
  `cover.jpg`/`cover.png` or runs the bounded HTTPS fetch, in that order.
  `verification_path/2` resolves the supplied cover a published master is
  verified against without fetching. `SoundShelf.Storage` owns the
  ownership, privacy and symlink checks; the worker owns every persistent
  cover transition. The fetch is not connected to HTTP/UI input.
  """

  alias SoundShelf.Storage

  @max_bytes 10 * 1_024 * 1_024
  @timeout 30_000
  @max_redirects 3
  @safe_errors [:invalid_url, :blocked_address, :fetch_failed, :too_large, :invalid_image]

  @doc "The byte bound a supplied cover is accepted and served under."
  def max_bytes, do: @max_bytes

  @doc "Fetches an HTTPS JPEG/PNG and stores it in the audiobook's owned directory."
  def fetch(url, reservation, opts \\ []) do
    opts = Keyword.put(opts, :cover_deadline, System.monotonic_time(:millisecond) + @timeout)

    with {:ok, url} <- validate_url(url),
         {:ok, body, type} <- request_redirects(url, @max_redirects, opts),
         :ok <- validate_image(body, type),
         {:ok, cover} <- Storage.store_cover(reservation, body, type, opts) do
      {:ok, cover}
    else
      {:error, reason} when reason in @safe_errors -> {:error, reason}
      _unexpected -> {:error, :fetch_failed}
    end
  catch
    :throw, :cover_too_large -> {:error, :too_large}
    # The one total boundary of the fetch: raises, exits and throws all become
    # the safe fetch failure, so a supplied cover never fails the import.
    _kind, _reason -> {:error, :fetch_failed}
  end

  # Req.Test is supplied only by tests; no caller-controlled Req options reach
  # the production entry point.
  @doc false
  def fetch_test(url, reservation, plug, opts \\ []) do
    fetch(url, reservation, Keyword.put(opts, :cover_test_plug, plug))
  end

  @doc """
  Obtains the supplied cover for a new candidate: the recorded cover, an
  eligible adjacent JPEG/PNG or the bounded fetch, in that order.
  """
  def obtain(record, reservation, opts \\ [])

  def obtain(%{cover_path: path} = record, _reservation, _opts) when is_binary(path) do
    {:ok, cover_reference(record, path)}
  end

  def obtain(%{cover_image_url: url} = record, reservation, opts) when is_binary(url) do
    case recover_adjacent(record, opts) do
      {:ok, cover} ->
        {:ok, cover}

      :missing ->
        cover_options = storage_options(opts)

        case Keyword.get(opts, :cover_test_plug) do
          nil -> fetch(url, reservation, cover_options)
          plug -> fetch_test(url, reservation, plug, cover_options)
        end
    end
  end

  def obtain(_record, _reservation, _opts), do: {:ok, nil}

  @doc """
  Resolves the supplied cover a master verification expects, without
  fetching: the absolute path, `nil` when nothing is expected, or
  `{:error, :cover_unavailable}` when a recorded cover cannot be resolved.
  """
  def verification_path(record, opts \\ [])

  def verification_path(%{cover_path: path, cover_error: nil} = record, opts)
      when is_binary(path) do
    case saved_cover_path(record, opts) do
      nil -> {:error, :cover_unavailable}
      path -> path
    end
  end

  def verification_path(record, opts) do
    case Keyword.get(opts, :cover_reference) do
      %{audiobook_id: id} = cover when id == record.id -> resolve_path(cover, opts)
      _none -> saved_cover_path(record, opts)
    end
  end

  defp saved_cover_path(%{cover_path: path, cover_error: nil} = record, opts)
       when is_binary(path) do
    resolve_path(cover_reference(record, path), opts)
  end

  defp saved_cover_path(%{cover_image_url: url, cover_error: nil} = record, opts)
       when is_binary(url) do
    case recover_adjacent(record, opts) do
      {:ok, cover} -> resolve_path(cover, opts)
      :missing -> nil
    end
  end

  defp saved_cover_path(_record, _opts), do: nil

  defp recover_adjacent(
         %{cover_path: nil, cover_image_url: url, cover_error: nil} = record,
         opts
       )
       when is_binary(url) do
    Enum.find_value(["jpg", "png"], :missing, fn extension ->
      cover = cover_reference(record, record.storage_directory <> "/cover." <> extension)

      case Storage.resolve_cover(cover, storage_options(opts)) do
        {:ok, _absolute} -> {:ok, cover}
        {:error, _reason} -> nil
      end
    end)
  end

  defp recover_adjacent(_record, _opts), do: :missing

  defp resolve_path(%{cover_path: _path} = cover, opts) do
    case Storage.resolve_cover(cover, storage_options(opts)) do
      {:ok, absolute} -> absolute
      {:error, _reason} -> nil
    end
  end

  defp cover_reference(record, path) do
    %Storage.Cover{
      audiobook_id: record.id,
      storage_directory: record.storage_directory,
      cover_path: path
    }
  end

  defp storage_options(opts) do
    case Keyword.get(opts, :root) do
      root when is_binary(root) -> [root: root]
      _root -> []
    end
  end

  defp request_redirects(url, remaining, opts) do
    timeout = remaining_timeout(opts)

    with true <- timeout > 0,
         {:ok, response} <- request(url, timeout, Keyword.get(opts, :cover_test_plug)) do
      handle_response(response, url, remaining, opts)
    else
      _failure -> {:error, :fetch_failed}
    end
  end

  defp handle_response(%{status: status} = response, url, remaining, opts)
       when status in 300..399 and remaining > 0 do
    with [location] <- Req.Response.get_header(response, "location"),
         true <- byte_size(location) <= 2048,
         merged_url = URI.merge(url, location),
         target_url = URI.to_string(merged_url),
         {:ok, target} <- validate_url(target_url) do
      request_redirects(target, remaining - 1, opts)
    else
      {:error, reason} when reason in [:blocked_address, :invalid_url] -> {:error, reason}
      _failure -> {:error, :fetch_failed}
    end
  end

  defp handle_response(%{status: 200, body: :too_large}, _request_url, _remaining, _opts),
    do: {:error, :too_large}

  defp handle_response(%{status: 200} = response, _request_url, _remaining, _opts) do
    with [type | _other_content_types] <- Req.Response.get_header(response, "content-type"),
         encoding <- Req.Response.get_header(response, "content-encoding"),
         true <- encoding == [] or Enum.all?(encoding, &(String.downcase(&1) == "identity")),
         body when is_binary(body) <- response.body do
      {:ok, body, type |> String.split(";", parts: 2) |> hd() |> String.downcase()}
    else
      _failure -> {:error, :fetch_failed}
    end
  end

  defp handle_response(_response, _request_url, _remaining, _opts), do: {:error, :fetch_failed}

  defp request(url, timeout, plug) do
    collect = fn {:data, chunk}, {req, resp} ->
      body = resp.body || <<>>

      if byte_size(body) + byte_size(chunk) > @max_bytes do
        throw(:cover_too_large)
      else
        {:cont, {req, %{resp | body: body <> chunk}}}
      end
    end

    Req.get(url,
      redirect: false,
      retry: false,
      raw: true,
      into: collect,
      headers: [{"accept", "image/jpeg, image/png"}, {"accept-encoding", "identity"}],
      finch: [
        conn_opts: [transport_opts: [timeout: timeout]],
        pool_timeout: timeout,
        request_timeout: timeout,
        receive_timeout: min(timeout, 5_000)
      ],
      plug: plug
    )
  end

  defp remaining_timeout(opts),
    do: Keyword.get(opts, :cover_deadline, 0) - System.monotonic_time(:millisecond)

  defp validate_url(url) when is_binary(url) and byte_size(url) <= 2048 do
    uri = URI.parse(url)

    cond do
      not supported_url?(uri) -> {:error, :invalid_url}
      private_host?(uri.host) -> {:error, :blocked_address}
      true -> {:ok, URI.to_string(uri)}
    end
  rescue
    # URI.parse accepts invalid-UTF-8 hosts, which String.to_charlist/1
    # rejects; the rest of the chain is ordinary String/URI argument errors.
    _exception in [UnicodeConversionError, ArgumentError] -> {:error, :invalid_url}
  end

  defp validate_url(_invalid_url), do: {:error, :invalid_url}

  defp supported_url?(uri) do
    uri.scheme == "https" and is_binary(uri.host) and uri.host != "" and
      uri.userinfo == nil and uri.port in [nil, 443] and
      not String.contains?(uri.host, ["%", "\\"])
  end

  defp private_host?(host) do
    host = String.trim(host, "[]")
    lowered = String.downcase(host)

    lowered == "localhost" or String.ends_with?(lowered, ".localhost") or
      String.ends_with?(lowered, ".local") or private_literal?(host)
  end

  defp private_literal?(host) do
    case host |> String.to_charlist() |> :inet.parse_address() do
      {:ok, {a, b, c, d}} ->
        private_ipv4?(a, b, c, d)

      {:ok, address} when tuple_size(address) == 8 ->
        private_ipv6?(address)

      _unparsed ->
        false
    end
  end

  defp private_ipv6?({first, _b, _c, _d, _e, _f, _g, _h}),
    do: first == 0 or first >= 0xFC00

  defp private_ipv4?(a, b, _c, _d) do
    a in [0, 10, 127] or (a == 169 and b == 254) or
      (a == 172 and b in 16..31) or (a == 192 and b == 168) or a >= 224
  end

  defp validate_image(body, "image/png") when byte_size(body) <= @max_bytes do
    case body do
      <<137, 80, 78, 71, 13, 10, 26, 10, 0, 0, 0, 13, "IHDR", width::unsigned-big-32, height::unsigned-big-32,
        _chunks::binary>>
      when width > 0 and width <= 10_000 and height > 0 and height <= 10_000 ->
        if String.contains?(body, "IEND"), do: :ok, else: {:error, :invalid_image}

      _invalid_png ->
        {:error, :invalid_image}
    end
  end

  defp validate_image(<<255, 216, rest::binary>>, "image/jpeg")
       when byte_size(rest) <= @max_bytes do
    if byte_size(rest) >= 2 and binary_part(rest, byte_size(rest) - 2, 2) == <<255, 217>>,
      do: :ok,
      else: {:error, :invalid_image}
  end

  defp validate_image(body, _type) when byte_size(body) > @max_bytes, do: {:error, :too_large}

  defp validate_image(_body, _type), do: {:error, :invalid_image}
end
