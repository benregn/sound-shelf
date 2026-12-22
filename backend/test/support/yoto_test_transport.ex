defmodule SoundShelf.Yoto.TestTransport do
  @moduledoc """
  The test-only HTTP transport seam of the Yoto provider clients.

  Tests register `req_test_options` in the process dictionary of the test
  process. Direct domain calls run there and read them process-locally.
  Page-driven flows run in the LiveView channel process instead, which
  Phoenix wires with `$callers` pointing back at the test process; the
  nearest caller's registration is the fallback, so acceptance-time
  provider reads hit the same controlled boundary. In production nothing
  registers the key and both lookups answer `nil`.
  """

  @doc """
  The registered `req_test_options` of the current process or its nearest
  caller, or `nil` when neither carries a registration.
  """
  @spec fetch(module()) :: keyword() | nil
  def fetch(module) when is_atom(module) do
    case Process.get({module, :req_test_options}) do
      options when is_list(options) -> options
      _unregistered -> caller_options(module)
    end
  end

  defp caller_options(module) do
    :"$callers"
    |> Process.get([])
    |> Enum.find_value(fn
      pid when is_pid(pid) ->
        case Process.info(pid, :dictionary) do
          {:dictionary, dictionary} -> registered(dictionary, module)
          _unreadable -> nil
        end

      _not_a_pid ->
        nil
    end)
  end

  defp registered(dictionary, module) do
    case List.keyfind(dictionary, {module, :req_test_options}, 0) do
      {_key, options} when is_list(options) -> options
      _unregistered -> nil
    end
  end
end
