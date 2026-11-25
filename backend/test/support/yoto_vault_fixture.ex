defmodule SoundShelf.Yoto.VaultFixture do
  @moduledoc """
  Deterministic synthetic Yoto configuration for tests that need a working
  vault.

  The application vault reads `SoundShelf.Yoto.Credentials` once at boot, so
  the fixture installs the synthetic keyword configuration and restarts the
  supervised vault child to re-init with it. On exit it restores the exact
  previous environment (including an absent value) and restarts the vault
  back to that state. No operator environment is consulted; callers opt in
  with `setup :install_synthetic_vault` and must run `async: false` because
  the vault is a shared supervised process.
  """

  alias SoundShelf.Yoto.Credentials
  alias SoundShelf.Yoto.Vault

  # The synthetic callback names the real callback route of the browser
  # flow: the connect action refuses a configuration whose path does not
  # match the route, and the fixture stays usable for that whole journey.
  @synthetic_config [
    client_id: "synthetic-client-id",
    redirect_uri: "http://localhost:4000/settings/yoto/callback",
    token_key: <<170>> |> :binary.copy(32) |> Base.encode64()
  ]

  @doc "The deterministic synthetic credential configuration used by the fixture."
  def synthetic_config, do: @synthetic_config

  @doc false
  def install_synthetic_vault(_context) do
    original = Application.get_env(:sound_shelf, Credentials)

    # Restoration is registered before any mutation so a failure inside
    # install cannot leave synthetic environment behind.
    ExUnit.Callbacks.on_exit(fn -> install(original) end)

    install(@synthetic_config)
    :ok
  end

  defp install(nil) do
    # credo:disable-for-next-line Rbtz.CredoChecks.Warning.ApplicationPutEnvInTests
    Application.delete_env(:sound_shelf, Credentials)
    restart_vault()
  end

  defp install(config) do
    # credo:disable-for-next-line Rbtz.CredoChecks.Warning.ApplicationPutEnvInTests
    Application.put_env(:sound_shelf, Credentials, config)
    restart_vault()
  end

  defp restart_vault do
    # The vault is a permanent child of the application supervisor. It must
    # be terminated before it can be restarted; the restart re-runs init,
    # which reads the configuration that was just installed.
    :ok = Supervisor.terminate_child(SoundShelf.Supervisor, Vault)
    {:ok, _pid} = Supervisor.restart_child(SoundShelf.Supervisor, Vault)
    :ok
  end
end
