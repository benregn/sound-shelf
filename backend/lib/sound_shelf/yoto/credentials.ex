defmodule SoundShelf.Yoto.Credentials do
  @moduledoc """
  Validates Yoto-only runtime configuration for trusted backend callers.

  Configuration results contain key material and must never be exposed in public
  status, logs or telemetry. Configuration changes require a vault/application restart.
  """

  @config_keys [:client_id, :redirect_uri, :token_key]

  @type configuration :: %{client_id: String.t(), redirect_uri: String.t(), token_key: binary()}
  @type configuration_error :: {:error, :not_configured | :invalid_configuration}

  @doc "Validates the current credentials-owned application configuration."
  @spec configuration() :: {:ok, configuration()} | configuration_error()
  def configuration do
    configuration(Application.get_env(:sound_shelf, __MODULE__, []))
  end

  @doc "Validates raw operator configuration without exposing invalid values in errors."
  @spec configuration(term()) :: {:ok, configuration()} | configuration_error()
  def configuration(raw) do
    if Keyword.keyword?(raw) and valid_keys?(raw) do
      validate_configuration(raw)
    else
      {:error, :invalid_configuration}
    end
  end

  defp valid_keys?(raw) do
    keys = Keyword.keys(raw)
    Enum.all?(keys, &(&1 in @config_keys)) and Enum.uniq(keys) == keys
  end

  defp validate_configuration(raw) do
    client_id = raw[:client_id]
    redirect_uri = raw[:redirect_uri]
    token_key = raw[:token_key]

    cond do
      client_id == nil and redirect_uri == nil and token_key == nil ->
        {:error, :not_configured}

      valid_string?(client_id) and valid_redirect?(redirect_uri) ->
        case decode_key(token_key) do
          {:ok, key} ->
            {:ok, %{client_id: client_id, redirect_uri: redirect_uri, token_key: key}}

          :error ->
            {:error, :invalid_configuration}
        end

      true ->
        {:error, :invalid_configuration}
    end
  end

  defp valid_string?(value) do
    is_binary(value) and byte_size(value) > 0 and String.valid?(value) and
      not Regex.match?(~r/[\s\p{Z}\p{Cc}]/u, value)
  end

  defp valid_redirect?(value) do
    if valid_string?(value) and not String.contains?(value, ["*", "\\"]) do
      case URI.new(value) do
        {:ok, uri} ->
          valid_authority?(uri) and valid_path?(uri.path) and allowed_scheme?(uri)

        {:error, _reason} ->
          false
      end
    else
      false
    end
  end

  defp valid_authority?(%{host: host, port: port, userinfo: nil, query: nil, fragment: nil}) do
    is_binary(host) and host != "" and is_integer(port) and port in 1..65_535
  end

  defp valid_authority?(_uri), do: false

  defp valid_path?(path), do: path in [nil, ""] or String.starts_with?(path, "/")

  defp allowed_scheme?(uri) do
    uri.scheme == "https" or
      (uri.scheme == "http" and uri.host in ["127.0.0.1", "::1", "localhost"])
  end

  defp decode_key(encoded) when is_binary(encoded) and byte_size(encoded) == 44 do
    with {:ok, key} <- Base.decode64(encoded),
         true <- byte_size(key) == 32 and Base.encode64(key) == encoded do
      {:ok, key}
    else
      _invalid -> :error
    end
  end

  defp decode_key(_encoded), do: :error
end
