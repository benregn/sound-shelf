defmodule SoundShelf.Library.Audiobook.Validations.HTTPSURL do
  @moduledoc """
  The one URL-syntax rule of the approved URLs.

  An approved URL is an HTTPS URL with a nonempty host, no credentials and
  either no port or the default port 443. The host is whatever `URI.new/1`
  parses: a hostname, an IPv4 literal or a bracketed IPv6 literal. A value
  that does not parse, or that parses to anything else, is an ordinary
  field error, never a parsing exception.

  The check is on the URL alone: nothing is resolved, connected to or
  fetched, so it is not a network-safety control. The fetch-time checks of
  each consumer stay at their own network boundary.

  The field it checks is configured per use, so the optional cover URL and
  the required playlist URL share this implementation. The HLS client
  applies the same rule to every URL it requests, so the approved value and
  the fetched value can never disagree about the syntax.
  """

  use Ash.Resource.Validation

  @impl Ash.Resource.Validation
  def validate(changeset, opts, _context) do
    field = Keyword.fetch!(opts, :field)

    case Ash.Changeset.get_attribute(changeset, field) do
      url when is_binary(url) -> validate_url(url, field)
      _absent -> :ok
    end
  end

  defp validate_url(url, field) do
    if https_url?(url) do
      :ok
    else
      {:error, field: field, message: "must be an HTTPS URL without credentials"}
    end
  end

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
