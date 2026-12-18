defmodule SoundShelf.Yoto.ProviderTest do
  use ExUnit.Case, async: true

  @provider_path Path.expand("../../../lib/sound_shelf/yoto/provider.ex", __DIR__)
  @authorize_override "https://controlled.invalid/authorize"
  @token_override "https://controlled.invalid/oauth/token"

  test "production compilation ignores configured endpoint overrides" do
    assert_endpoint_output("prod", [
      "https://login.yotoplay.com/authorize",
      "https://login.yotoplay.com/oauth/token"
    ])
  end

  test "dev and test compilations honor configured endpoint overrides" do
    for env <- ["dev", "test"] do
      assert_endpoint_output(env, [@authorize_override, @token_override])
    end
  end

  defp assert_endpoint_output(env, expected_urls) do
    script = """
    Mix.start()

    unless Mix.env() == :#{env} do
      raise "expected MIX_ENV=#{env}, got \#{Mix.env()}"
    end

    Application.put_env(:sound_shelf, SoundShelf.Yoto.Provider,
      authorize_url: #{inspect(@authorize_override)},
      token_url: #{inspect(@token_override)}
    )

    Code.require_file(#{inspect(@provider_path)})

    IO.puts("ENDPOINTS_BEGIN")
    IO.puts(SoundShelf.Yoto.Provider.authorize_url())
    IO.puts(SoundShelf.Yoto.Provider.token_url())
    IO.puts("ENDPOINTS_END")
    """

    executable =
      System.find_executable("elixir") ||
        raise "elixir executable not found on PATH"

    {output, status} =
      System.cmd(executable, ["-e", script],
        env: [{"MIX_ENV", env}],
        stderr_to_stdout: true
      )

    assert status == 0, output

    case Regex.run(~r/ENDPOINTS_BEGIN\n(.*)\nENDPOINTS_END/s, output) do
      [_marked_output, endpoints] ->
        assert String.split(endpoints, "\n", trim: true) == expected_urls

      _missing_markers ->
        flunk("missing endpoint output markers in child output:\n#{output}")
    end
  end
end
