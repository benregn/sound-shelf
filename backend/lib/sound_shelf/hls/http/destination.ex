defmodule SoundShelf.HLS.HTTP.Destination do
  @moduledoc """
  URL and network destination policy for the bounded HLS transport.

  The transport only ever connects to a public, globally routable address that it
  resolved itself, and it keeps the original hostname for TLS verification. This
  module owns the two decisions that make that possible:

    * `parse_url/1` accepts only plain HTTPS URLs without credentials and
      without IP literals. An IP literal cannot carry a hostname to verify, so
      it is refused instead of being trusted blindly. The port comes from the
      URL; the destination policy is what limits where a request may go.
    * `public_address?/1` classifies a resolved address. Every answer of a DNS
      lookup has to be public; a mixed answer set is refused so that a name
      cannot answer with a public address and later be re-resolved to a private
      one.
  """

  import Bitwise, only: [>>>: 2]

  @max_url_length 2_048
  @hex_characters ~c"0123456789abcdefABCDEF"

  @type address :: :inet.ip_address()

  @type url_error ::
          :invalid_url
          | :url_too_long
          | :unsupported_scheme
          | :url_credentials
          | :ip_literal_host

  # IANA special-purpose address registry: everything here is not globally
  # routable and must never be fetched.
  @ipv4_non_public [
    {0x00000000, 8},
    {0x0A000000, 8},
    {0x64400000, 10},
    {0x7F000000, 8},
    {0xA9FE0000, 16},
    {0xAC100000, 12},
    {0xC0000000, 24},
    {0xC0000200, 24},
    {0xC0586300, 24},
    {0xC0A80000, 16},
    {0xC6120000, 15},
    {0xC6336400, 24},
    {0xCB007100, 24},
    {0xE0000000, 4},
    {0xF0000000, 4}
  ]

  # Only the global unicast space (2000::/3) can hold a publicly routable
  # IPv6 address. Everything else is reserved, private or special use.
  @ipv6_global_unicast [{0x20000000000000000000000000000000, 3}]

  # Special-use ranges inside the global unicast space: IETF protocol
  # assignments (which hold Teredo, documentation and benchmark addresses),
  # 6to4, the AS112 anycast prefix and the documentation range.
  @ipv6_special_use [
    {0x20010000000000000000000000000000, 23},
    {0x20010DB8000000000000000000000000, 32},
    {0x20020000000000000000000000000000, 16},
    {0x2620004F800000000000000000000000, 48},
    {0x3FFF0000000000000000000000000000, 20}
  ]

  @doc """
  Parses and checks a source URL.

  Only `https` URLs without credentials and with a DNS hostname are accepted,
  and the request target has to be a valid URI path and query.
  """
  @spec parse_url(String.t()) :: {:ok, URI.t()} | {:error, url_error()}
  def parse_url(url) when is_binary(url) do
    if byte_size(url) > @max_url_length do
      {:error, :url_too_long}
    else
      check_url(URI.parse(url))
    end
  end

  def parse_url(_url), do: {:error, :invalid_url}

  defp check_url(uri) do
    cond do
      uri.scheme != "https" -> {:error, :unsupported_scheme}
      uri.userinfo != nil -> {:error, :url_credentials}
      uri.host == nil or uri.host == "" -> {:error, :invalid_url}
      not valid_port?(uri.port) -> {:error, :invalid_url}
      ip_literal?(uri.host) -> {:error, :ip_literal_host}
      not valid_request_target?(request_target(uri)) -> {:error, :invalid_url}
      true -> {:ok, uri}
    end
  end

  @doc """
  The request target of a parsed URL: the path and, when present, the query.

  The fragment is never sent to the server.
  """
  @spec request_target(URI.t()) :: String.t()
  def request_target(uri) do
    path = if uri.path in [nil, ""], do: "/", else: uri.path

    if uri.query in [nil, ""], do: path, else: path <> "?" <> uri.query
  end

  @doc """
  Returns true when the request target only holds unescaped characters and
  valid percent escapes.

  Control characters and spaces are refused, so a target can never smuggle a
  second request into the connection.
  """
  @spec valid_request_target?(String.t()) :: boolean()
  def valid_request_target?(target), do: valid_target?(target, target)

  defp valid_target?(<<>>, _original), do: true

  defp valid_target?(<<?%, hex_1, hex_2, rest::binary>>, original)
       when hex_1 in @hex_characters and hex_2 in @hex_characters do
    valid_target?(rest, original)
  end

  defp valid_target?(<<char, rest::binary>>, original) do
    if URI.char_unescaped?(char) do
      valid_target?(rest, original)
    else
      false
    end
  end

  @doc """
  Returns true when the address is globally routable.

  IPv4 addresses have to be outside the special-use ranges of the IANA
  registry. IPv6 addresses have to be in the global unicast space and outside
  the special-use ranges inside it, so loopback, unspecified, unique local,
  link-local, multicast, site-local, documentation, benchmark and every
  address that embeds an IPv4 address are refused.
  """
  @spec public_address?(address()) :: boolean()
  def public_address?(address)

  def public_address?({a, b, c, d})
      when is_integer(a) and is_integer(b) and is_integer(c) and is_integer(d) do
    if Enum.all?([a, b, c, d], &byte?/1) do
      not in_cidr?(ipv4_value(a, b, c, d), 32, @ipv4_non_public)
    else
      false
    end
  end

  def public_address?({a, b, c, d, e, f, g, h})
      when is_integer(a) and is_integer(b) and is_integer(c) and is_integer(d) and
             is_integer(e) and is_integer(f) and is_integer(g) and is_integer(h) do
    if Enum.all?([a, b, c, d, e, f, g, h], &word?/1) do
      public_ipv6?(ipv6_value(a, b, c, d, e, f, g, h))
    else
      false
    end
  end

  def public_address?(_address), do: false

  defp public_ipv6?(value) do
    in_cidr?(value, 128, @ipv6_global_unicast) and
      not in_cidr?(value, 128, @ipv6_special_use)
  end

  defp byte?(value), do: is_integer(value) && value >= 0 && value <= 0xFF
  defp word?(value), do: is_integer(value) && value >= 0 && value <= 0xFFFF

  @doc """
  Resolves a hostname with the system resolver.

  Both address families are looked up independently, so a name that only has
  IPv6 answers is resolved as well. A family without any record is not an
  error, but a family whose lookup failed makes the whole resolution
  incomplete: it is refused, because the answers of that family could hold a
  forbidden address.
  """
  @spec system_resolver(String.t(), non_neg_integer()) :: {:ok, [address()]} | {:error, atom()}
  def system_resolver(host, timeout_ms) when is_binary(host) do
    charlist = String.to_charlist(host)

    combine(
      family_addresses(charlist, :inet, timeout_ms),
      family_addresses(charlist, :inet6, timeout_ms)
    )
  end

  def system_resolver(_host, _timeout_ms), do: {:error, :dns_failure}

  @doc """
  Combines the answers of both address families.

  A family without records is skipped, a family whose lookup failed makes the
  result incomplete and is refused.
  """
  @spec combine({:ok, [address()]} | {:error, atom()}, {:ok, [address()]} | {:error, atom()}) ::
          {:ok, [address()]} | {:error, atom()}
  def combine({:ok, ipv4_addresses}, {:ok, ipv6_addresses}),
    do: {:ok, ipv4_addresses ++ ipv6_addresses}

  def combine({:ok, addresses}, {:error, :no_records}), do: {:ok, addresses}

  def combine({:error, :no_records}, {:ok, addresses}), do: {:ok, addresses}

  def combine({:error, :no_records}, {:error, :no_records}), do: {:error, :dns_failure}

  def combine({:error, :resolution_failed}, _other), do: {:error, :resolution_failed}

  def combine(_other, {:error, :resolution_failed}), do: {:error, :resolution_failed}

  defp family_addresses(charlist, family, timeout_ms) do
    case :inet.getaddrs(charlist, family, timeout_ms) do
      {:ok, addresses} -> {:ok, addresses}
      {:error, :nxdomain} -> {:error, :no_records}
      {:error, _reason} -> {:error, :resolution_failed}
    end
  end

  defp ip_literal?(host) do
    charlist = String.to_charlist(host)

    case :inet.parse_ipv4strict_address(charlist) do
      {:ok, _address} ->
        true

      {:error, _reason} ->
        ipv6_literal?(charlist)
    end
  end

  defp ipv6_literal?(charlist) do
    match?({:ok, _address}, :inet.parse_ipv6strict_address(charlist))
  end

  defp valid_port?(nil), do: true
  defp valid_port?(port) when is_integer(port), do: port in 1..65_535
  defp valid_port?(_port), do: false

  @spec ipv4_value(integer(), integer(), integer(), integer()) :: integer()
  defp ipv4_value(a, b, c, d), do: a * 16_777_216 + b * 65_536 + c * 256 + d

  @spec ipv6_value(
          integer(),
          integer(),
          integer(),
          integer(),
          integer(),
          integer(),
          integer(),
          integer()
        ) ::
          integer()
  defp ipv6_value(a, b, c, d, e, f, g, h) do
    a * 2 ** 112 + b * 2 ** 96 + c * 2 ** 80 + d * 2 ** 64 + e * 2 ** 48 + f * 2 ** 32 +
      g * 2 ** 16 + h
  end

  defp in_cidr?(value, bits, ranges) do
    Enum.any?(ranges, fn {prefix, length} ->
      shift = bits - length
      value >>> shift == prefix >>> shift
    end)
  end
end
