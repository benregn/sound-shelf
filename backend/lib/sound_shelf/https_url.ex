defmodule SoundShelf.HTTPSURL do
  @moduledoc """
  The one URL-syntax rule shared by the library and the HLS client.

  An approved URL is an HTTPS URL with a nonempty host, no credentials and
  either no port or the default port 443. The host is whatever `URI.new/1`
  parses: a hostname, an IPv4 literal or a bracketed IPv6 literal. A value
  that does not parse, or that parses to anything else, is not approved.

  The check is on the URL alone: nothing is resolved, connected to or
  fetched, so it is not a network-safety control. The fetch-time checks of
  each consumer stay at their own network boundary.
  """

  @doc """
  Checks one value against the ordinary-HTTPS rule.

  Returns true for an HTTPS URL with a nonempty host, no credentials and
  either no port or the default port 443, and false for anything else,
  including a value that does not parse.
  """
  @spec https_url?(term()) :: boolean()
  def https_url?(url) when is_binary(url) do
    case URI.new(url) do
      {:ok, %URI{scheme: "https", host: host, port: port, userinfo: nil}}
      when is_binary(host) and host != "" and port in [nil, 443] ->
        true

      _other ->
        false
    end
  rescue
    # URI.new raises only on a value that is not UTF-8 text, which is not a URL.
    FunctionClauseError -> false
  end

  def https_url?(_url), do: false
end
