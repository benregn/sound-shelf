defmodule SoundShelf.HLS.HTTP.Budget do
  @moduledoc """
  Shared acquisition budget for `SoundShelf.HLS.HTTP`.

  One budget is threaded through a whole acquisition (playlist, key and every
  segment) so that requests and received bytes are counted across the run
  instead of per request. Redirect hops are charged to the same budget.

  The defaults are the finite settings of the acquisition plan: 20,000
  requests, 1 GiB of received bodies and a four hour overall deadline. Build a
  budget with `SoundShelf.HLS.HTTP.new_budget/1`.
  """

  defstruct started_at: nil,
            requests: 0,
            bytes: 0,
            max_requests: 20_000,
            max_bytes: 1_073_741_824,
            overall_timeout_ms: 14_400_000
end

defmodule SoundShelf.HLS.HTTP do
  @moduledoc """
  Bounded synchronous transport for public HTTPS sources.

  The transport opens one connection per request and never reuses a pooled
  connection, so every request is checked again:

    * the URL must be a plain HTTPS URL without credentials and with a DNS
      hostname (`SoundShelf.HLS.HTTP.Destination`);
    * the hostname is resolved once and *every* answer must be a public address;
      a mixed answer set is refused;
    * the connection is made to one of those already-validated addresses while
      TLS still verifies the certificate chain and the original hostname, and
      the address of the actual peer is compared with the address we pinned;
    * the name is never resolved again, so a later DNS answer cannot move the
      connection to a forbidden address.

  Name resolution, connection establishment and reading the response all run
  inside the request deadline and the overall acquisition deadline. Work that
  would start after a deadline has passed is refused.

  Redirects are followed explicitly: the target is validated like any other
  URL, the hop is charged to the shared budget and the chain is limited.

  ## Results and diagnostics

  A successful result carries the response body, the response headers and the
  effective URL of the fetched snapshot. All three can carry secrets, such as
  a signed token in a URL, so they are internal transport data and must never
  be logged, returned to a client or shown in a user visible message. Only the
  error reasons are safe to record: they are plain atoms and never contain a
  URL, a host, a token, a key or a filesystem path.
  """

  alias SoundShelf.HLS.HTTP.Budget
  alias SoundShelf.HLS.HTTP.Destination

  @default_max_redirects 3
  @default_idle_timeout_ms 15_000
  @default_request_timeout_ms 60_000
  @https_port 443
  @redirect_statuses [301, 302, 303, 307, 308]
  @user_agent "sound-shelf-hls"

  @type reason ::
          :invalid_url
          | :url_too_long
          | :unsupported_scheme
          | :url_credentials
          | :ip_literal_host
          | :dns_failure
          | :dns_resolution_failed
          | :non_public_address
          | :mixed_dns_answers
          | :connection_failed
          | :tls_verification_failed
          | :trust_store_unavailable
          | :peer_mismatch
          | :response_too_large
          | :unsupported_content_encoding
          | :byte_budget_exhausted
          | :request_budget_exhausted
          | :idle_timeout
          | :request_timeout
          | :acquisition_timeout
          | :too_many_redirects
          | :invalid_redirect
          | {:http_status, non_neg_integer()}

  @type response :: %{
          status: non_neg_integer(),
          headers: [{String.t(), String.t()}],
          body: binary(),
          effective_url: URI.t()
        }

  @type result :: {:ok, response(), Budget.t()} | {:error, reason(), Budget.t()}

  @doc """
  Builds a budget for one acquisition.

  The defaults are the finite settings of the acquisition plan: 20,000
  requests, 1 GiB of received bodies and a four hour overall deadline.
  """
  @spec new_budget(keyword()) :: Budget.t()
  def new_budget(opts \\ []) do
    budget = %Budget{started_at: now_ms()}

    %Budget{
      budget
      | max_requests:
          positive_integer!(
            Keyword.get(opts, :max_requests, budget.max_requests),
            :max_requests
          ),
        max_bytes: positive_integer!(Keyword.get(opts, :max_bytes, budget.max_bytes), :max_bytes),
        overall_timeout_ms:
          positive_integer!(
            Keyword.get(opts, :overall_timeout_ms, budget.overall_timeout_ms),
            :overall_timeout_ms
          )
    }
  end

  @doc """
  Fetches one URL over bounded public HTTPS.

  Redirect hops are followed explicitly and charged to the budget. The returned
  budget carries the requests and bytes used so far.

  The successful response carries the body, the headers and the effective URL
  of the fetched snapshot. They can hold secrets and are internal data.
  """
  @spec fetch(String.t(), keyword()) :: result()
  def fetch(url, opts) do
    context = build_context(opts)

    case hop(url, 0, context) do
      {:ok, response, context} -> {:ok, response, context.budget}
      {:error, reason, context} -> {:error, reason, context.budget}
    end
  end

  defp build_context(opts) do
    %{
      budget: Keyword.fetch!(opts, :budget),
      max_body_bytes: positive_integer!(Keyword.fetch!(opts, :max_body_bytes), :max_body_bytes),
      max_redirects:
        positive_integer!(
          Keyword.get(opts, :max_redirects, @default_max_redirects),
          :max_redirects
        ),
      idle_timeout_ms:
        positive_integer!(
          Keyword.get(opts, :idle_timeout_ms, @default_idle_timeout_ms),
          :idle_timeout_ms
        ),
      request_timeout_ms:
        positive_integer!(
          Keyword.get(opts, :request_timeout_ms, @default_request_timeout_ms),
          :request_timeout
        ),
      trusted_certificates: Keyword.get(opts, :trusted_certificates),
      allowed_addresses: Keyword.get(opts, :allowed_addresses, []),
      resolver: Keyword.get(opts, :dns_resolver, &Destination.system_resolver/2),
      request_deadline: 0,
      status: nil,
      headers: nil,
      body: [],
      size: 0
    }
  end

  defp hop(url, redirects_used, context) do
    context = %{context | request_deadline: now_ms() + context.request_timeout_ms}

    with :ok <- check_overall_deadline(context),
         {:ok, store} <- trust_store(context),
         {:ok, context} <- charge_request(context),
         {:ok, uri} <- parse_url(url, context),
         {:ok, address} <- resolve_destination(uri.host, context),
         {:ok, connection} <- connect(address, uri, context, store),
         {:ok, response, context} <- perform_request(connection, address, uri, context) do
      handle_response(response, uri, redirects_used, context)
    end
  end

  defp check_overall_deadline(context) do
    if now_ms() >= overall_deadline(context) do
      {:error, :acquisition_timeout, context}
    else
      :ok
    end
  end

  defp parse_url(url, context) do
    case Destination.parse_url(url) do
      {:ok, uri} -> {:ok, uri}
      {:error, reason} -> {:error, reason, context}
    end
  end

  defp resolve_destination(host, context) do
    case run_resolver(host, context) do
      {:ok, {:ok, addresses}} -> check_addresses(addresses, context)
      {:ok, {:error, {:crashed, _error}}} -> {:error, :dns_resolution_failed, context}
      {:ok, {:error, reason}} -> {:error, reason, context}
      {:error, :expired} -> {:error, deadline_reason(context), context}
      {:error, :crashed} -> {:error, :dns_resolution_failed, context}
    end
  end

  # The resolver runs in a worker that is killed when the deadline passes, so
  # a slow lookup can neither outlive the budget nor keep running afterwards.
  defp run_resolver(host, context) do
    timeout = remaining_ms(context)

    if timeout <= 0 do
      {:error, :expired}
    else
      parent = self()
      reference = make_ref()

      {pid, monitor} =
        spawn_monitor(fn ->
          result =
            try do
              context.resolver.(host, timeout)
            rescue
              error in [RuntimeError] -> {:error, {:crashed, error}}
            end

          send(parent, {reference, result})
        end)

      receive do
        {^reference, result} ->
          Process.demonitor(monitor, [:flush])
          {:ok, result}

        {:DOWN, ^monitor, :process, ^pid, _reason} ->
          {:error, :crashed}
      after
        timeout ->
          cancel_worker(pid, monitor, reference)
          {:error, :expired}
      end
    end
  end

  # A worker that is killed can still have sent its result. Wait for the exit
  # signal and drop the result, so that a cancelled lookup leaves nothing
  # behind in the mailbox of the caller.
  defp cancel_worker(pid, monitor, reference) do
    Process.exit(pid, :kill)

    receive do
      {^reference, _result} -> cancel_worker(pid, monitor, reference)
      {:DOWN, ^monitor, :process, ^pid, _reason} -> :ok
    after
      1_000 -> :ok
    end
  end

  defp check_addresses([], context), do: {:error, :dns_failure, context}

  defp check_addresses(addresses, context) do
    case deadline_error(context) do
      nil -> classify_addresses(addresses, context)
      reason -> {:error, reason, context}
    end
  end

  defp classify_addresses(addresses, context) do
    public = Enum.filter(addresses, &Destination.public_address?/1)
    others = addresses -- public

    cond do
      others == [] -> {:ok, select_address(public)}
      Enum.all?(others, &(&1 in context.allowed_addresses)) -> {:ok, select_address(addresses)}
      public == [] -> {:error, :non_public_address, context}
      true -> {:error, :mixed_dns_answers, context}
    end
  end

  defp select_address(addresses) do
    case Enum.find(addresses, &ipv4?/1) do
      nil -> List.first(addresses)
      address -> address
    end
  end

  defp ipv4?({a, _b, _c, _d}), do: is_integer(a) and a >= 0 and a <= 255
  defp ipv4?(_address), do: false

  defp charge_request(context) do
    budget = context.budget

    if budget.requests >= budget.max_requests do
      {:error, :request_budget_exhausted, context}
    else
      {:ok, %{context | budget: %{budget | requests: budget.requests + 1}}}
    end
  end

  defp connect(address, uri, context, store) do
    options = [
      hostname: uri.host,
      mode: :passive,
      protocols: [:http1, :http2],
      transport_opts: transport_options(address, context, store)
    ]

    case Mint.HTTP.connect(:https, address_to_string(address), uri.port || @https_port, options) do
      {:ok, connection} -> {:ok, connection}
      {:error, error} -> {:error, map_connect_error(error), context}
    end
  end

  defp trust_store(context) do
    case context.trusted_certificates do
      nil ->
        store = system_trust_store()

        if store == [] do
          {:error, :trust_store_unavailable, context}
        else
          {:ok, store}
        end

      certificates ->
        {:ok, certificates}
    end
  end

  defp system_trust_store do
    :public_key.cacerts_get()
  rescue
    _error -> []
  end

  defp transport_options(address, context, store) do
    timeout = max(remaining_ms(context), 1)

    [
      verify: :verify_peer,
      depth: 4,
      timeout: timeout,
      cacerts: store
    ] ++ family_options(address)
  end

  # The address family of the pinned address decides how the socket is opened,
  # so an IPv6 address is never dialled over IPv4 or the other way round.
  defp family_options({a, _b, _c, _d}) when is_integer(a), do: [inet6: false, inet4: true]
  defp family_options(_address), do: [inet6: true, inet4: false]

  defp address_to_string({a, b, c, d}) when a in 0..255, do: "#{a}.#{b}.#{c}.#{d}"

  defp address_to_string({a, b, c, d, e, f, g, h}) do
    Enum.map_join([a, b, c, d, e, f, g, h], ":", &Integer.to_string(&1, 16))
  end

  defp peer_address(%Mint.HTTP1{socket: socket}), do: ssl_peer(socket)
  defp peer_address(%Mint.HTTP2{socket: socket}), do: ssl_peer(socket)
  defp peer_address(_connection), do: {:error, :peer_mismatch}

  defp ssl_peer(socket) do
    case :ssl.peername(socket) do
      {:ok, {address, _port}} -> {:ok, address}
      {:error, _reason} -> {:error, :peer_mismatch}
    end
  end

  defp verify_peer(connection, address, context) do
    case peer_address(connection) do
      {:ok, peer} -> if peer == address, do: :ok, else: {:error, :peer_mismatch, context}
      {:error, reason} -> {:error, reason, context}
    end
  end

  # Every path after the connection was opened closes it again, including a
  # refused peer and an exception while the request is running.
  defp perform_request(connection, address, uri, context) do
    with :ok <- check_request_deadline(context),
         :ok <- verify_peer(connection, address, context) do
      send_request(connection, uri, context)
    end
  after
    close(connection)
  end

  defp send_request(connection, uri, context) do
    headers = request_headers(connection)

    case Mint.HTTP.request(connection, "GET", Destination.request_target(uri), headers, nil) do
      {:ok, connection, _ref} ->
        case read_response(connection, %{context | status: nil, headers: nil, body: [], size: 0}) do
          {:ok, _connection, context} -> {:ok, response(context, uri), context}
          {:error, reason, context} -> {:error, reason, context}
        end

      {:error, _connection, error} ->
        {:error, map_request_error(error), context}
    end
  end

  defp request_headers(connection) do
    headers = [
      {"accept", "*/*"},
      {"accept-encoding", "identity"},
      {"user-agent", @user_agent}
    ]

    if Mint.HTTP.protocol(connection) == :http1 do
      headers ++ [{"connection", "close"}]
    else
      headers
    end
  end

  defp close(connection) do
    {:ok, _closed} = Mint.HTTP.close(connection)
    :ok
  rescue
    _error -> :ok
  end

  defp read_response(connection, context) do
    case deadline_error(context) do
      nil ->
        receive_response(connection, context, recv_timeout(context))

      reason ->
        {:error, reason, context}
    end
  end

  defp receive_response(connection, context, timeout) do
    case Mint.HTTP.recv(connection, 0, timeout) do
      {:ok, connection, responses} ->
        apply_responses(connection, context, responses, :continue)

      {:error, connection, error, responses} ->
        apply_responses(connection, context, responses, {:failed, error})

      {:error, _connection, error} ->
        {:error, map_recv_error(error, context), context}
    end
  end

  defp apply_responses(connection, context, responses, outcome) do
    case reduce_responses(connection, context, responses) do
      {:done, connection, context} -> {:ok, connection, context}
      {:ok, connection, context} -> continue_response(connection, context, outcome)
      {:error, reason, context} -> {:error, reason, context}
    end
  end

  defp continue_response(connection, context, :continue), do: read_response(connection, context)

  defp continue_response(_connection, context, {:failed, error}),
    do: {:error, map_recv_error(error, context), context}

  defp reduce_responses(connection, context, responses) do
    Enum.reduce_while(responses, {:ok, connection, context}, fn message, {:ok, connection, context} ->
      case apply_response(message, context) do
        {:ok, context} -> {:cont, {:ok, connection, context}}
        {:done, context} -> {:halt, {:done, connection, context}}
        {:error, reason, context} -> {:halt, {:error, reason, context}}
      end
    end)
  end

  # A status event starts a new response. The headers of an earlier
  # informational response (1xx) must not survive it, and the headers of the
  # final response must not be replaced by its trailers.
  defp apply_response({:status, _ref, status}, context) do
    {:ok, %{context | status: status, headers: nil, body: [], size: 0}}
  end

  # Trailers arrive as a second header event and must not replace the headers
  # of the response itself.
  defp apply_response({:headers, _ref, headers}, context) do
    if context.headers == nil do
      {:ok, %{context | headers: headers}}
    else
      {:ok, context}
    end
  end

  defp apply_response({:data, _ref, chunk}, context), do: add_body(chunk, context)

  defp apply_response({:done, _ref}, context), do: {:done, context}

  defp apply_response({:error, _ref, _reason}, context), do: {:error, :invalid_response, context}

  defp apply_response(_message, context), do: {:ok, context}

  defp add_body(chunk, context) do
    size = context.size + byte_size(chunk)
    bytes = context.budget.bytes + byte_size(chunk)
    budget = %{context.budget | bytes: bytes}

    cond do
      bytes > budget.max_bytes -> {:error, :byte_budget_exhausted, %{context | budget: budget}}
      size > context.max_body_bytes -> {:error, :response_too_large, %{context | budget: budget}}
      true -> {:ok, %{context | size: size, body: [context.body, chunk], budget: budget}}
    end
  end

  defp handle_response(response, uri, redirects_used, context) do
    status = response.status

    cond do
      status in @redirect_statuses -> follow_redirect(response, uri, redirects_used, context)
      status in 200..299 -> check_content_encoding(response, context)
      true -> {:error, {:http_status, status}, context}
    end
  end

  defp check_content_encoding(response, context) do
    case header(response, "content-encoding") do
      nil -> {:ok, response, context}
      encoding -> classify_content_encoding(encoding, response, context)
    end
  end

  defp classify_content_encoding(encoding, response, context) do
    if String.downcase(encoding) == "identity" do
      {:ok, response, context}
    else
      {:error, :unsupported_content_encoding, context}
    end
  end

  # Header values are returned unchanged: a redirect target keeps its case.
  defp header(response, name) do
    case Enum.find(response.headers, fn {header_name, _value} -> header_name == name end) do
      {_name, value} -> value
      nil -> nil
    end
  end

  defp follow_redirect(response, uri, redirects_used, context) do
    with {:ok, location} <- redirect_location(response, context),
         :ok <- check_redirect_budget(redirects_used, context),
         {:ok, url} <- merge_redirect(uri, location, context) do
      hop(url, redirects_used + 1, context)
    end
  end

  defp redirect_location(response, context) do
    case header(response, "location") do
      nil -> {:error, :invalid_redirect, context}
      location -> {:ok, location}
    end
  end

  defp check_redirect_budget(redirects_used, context) do
    if redirects_used >= context.max_redirects do
      {:error, :too_many_redirects, context}
    else
      :ok
    end
  end

  defp merge_redirect(uri, location, context) do
    merged = uri |> URI.merge(location) |> URI.to_string()
    {:ok, merged}
  rescue
    ArgumentError -> {:error, :invalid_redirect, context}
  end

  defp response(context, uri) do
    %{
      status: context.status,
      headers: context.headers,
      body: IO.iodata_to_binary(context.body),
      effective_url: uri
    }
  end

  defp check_request_deadline(context) do
    case deadline_error(context) do
      nil -> :ok
      reason -> {:error, reason, context}
    end
  end

  defp deadline_error(context) do
    now = now_ms()

    cond do
      now >= overall_deadline(context) -> :acquisition_timeout
      now >= context.request_deadline -> :request_timeout
      true -> nil
    end
  end

  defp deadline_reason(context), do: deadline_error(context) || :request_timeout

  defp overall_deadline(context) do
    context.budget.started_at + context.budget.overall_timeout_ms
  end

  defp remaining_ms(context) do
    now = now_ms()

    max(min(context.request_deadline - now, overall_deadline(context) - now), 0)
  end

  defp recv_timeout(context) do
    now = now_ms()

    Enum.min([
      context.idle_timeout_ms,
      max(context.request_deadline - now, 0),
      max(overall_deadline(context) - now, 0)
    ])
  end

  defp map_connect_error(%Mint.TransportError{reason: {:tls_alert, _alert}}),
    do: :tls_verification_failed

  defp map_connect_error(%Mint.TransportError{reason: {:tls_error, _error}}),
    do: :tls_verification_failed

  defp map_connect_error(%Mint.TransportError{reason: :timeout}), do: :request_timeout

  defp map_connect_error(%Mint.TransportError{}), do: :connection_failed

  defp map_connect_error(%Mint.HTTPError{}), do: :connection_failed

  defp map_request_error(%Mint.HTTPError{reason: {:invalid_request_target, _target}}),
    do: :invalid_url

  defp map_request_error(_error), do: :connection_failed

  defp map_recv_error(%Mint.TransportError{reason: :timeout}, context) do
    now = now_ms()
    request_remaining = context.request_deadline - now
    overall_remaining = overall_deadline(context) - now

    cond do
      request_remaining <= 0 -> :request_timeout
      overall_remaining <= 0 -> :acquisition_timeout
      request_remaining <= context.idle_timeout_ms -> :request_timeout
      overall_remaining <= context.idle_timeout_ms -> :acquisition_timeout
      true -> :idle_timeout
    end
  end

  defp map_recv_error(_error, _context), do: :connection_failed

  defp positive_integer!(value, _name) when is_integer(value) and value > 0, do: value

  defp positive_integer!(value, name) do
    raise ArgumentError, "#{name} must be a positive integer, got: #{inspect(value)}"
  end

  defp now_ms, do: System.monotonic_time(:millisecond)
end
