defmodule SoundShelf.Yoto.FinchRewriteAdapter do
  @moduledoc """
  Test-only adapter wrapper that delegates to Req's real Finch adapter after
  pointing a fixed production-style URL at the local TLS transport server.
  """

  def install(port, cacertfile, host \\ "localhost") do
    key = System.unique_integer([:positive])

    key
    |> key()
    |> :persistent_term.put(%{port: port, cacertfile: cacertfile, host: host})

    key
  end

  def remove(key) do
    key
    |> key()
    |> :persistent_term.erase()

    :ok
  end

  def run(request) do
    target_key = request.options[:finch_private].yoto_transport_target
    persistent_key = key(target_key)
    target = :persistent_term.get(persistent_key)
    cacertfile = String.to_charlist(target.cacertfile)

    finch_options =
      request.options[:finch]
      |> List.wrap()
      |> Keyword.put(:conn_opts, transport_opts: [cacertfile: cacertfile])

    request = %{
      request
      | url: %{request.url | host: target.host, port: target.port},
        options: Map.put(request.options, :finch, finch_options)
    }

    Req.Finch.run(request)
  end

  defp key(key), do: {__MODULE__, key}
end
