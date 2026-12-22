defmodule SoundShelf.Yoto.SqlLogPrivacyTest do
  @moduledoc """
  Characterizes native Ecto query logging in the test environment for one
  synthetic successful `save_connection`: with no `log` override on
  `SoundShelf.Repo`, Ecto's default debug level emits `QUERY` lines that
  render supplied parameter values — on that save the token pair is
  encrypted before the write, so its stored parameter is the ciphertext
  envelope.

  This is not a general plaintext-exclusion guarantee: a raw
  `Repo.query/2` can pass plaintext params, and error/changeset/stacktrace
  objects can retain supplied values regardless of any log switch (see
  `credential_boundary_test.exs` and `docs/yoto.md` F5). Dev/test logs are
  not a credential-safe channel — this suite exercises them with synthetic
  canaries only. Production keeps `log: false` in `config/runtime.exs`,
  which disables the default automatic query-log lines; it does not silence
  Repo telemetry, per-query log options, or other logging.
  `[:sound_shelf, :repo, :query]` telemetry still carries raw params and
  results to any attached handler; the timing-only metrics emit no payload
  and no raw exporter is enabled today — that residual is recorded in
  `backend/docs/yoto.md`.
  """
  use SoundShelf.DataCase, async: false

  import ExUnit.CaptureLog

  import SoundShelf.Yoto.VaultFixture, only: [install_synthetic_vault: 1]

  alias SoundShelf.Repo
  alias SoundShelf.Yoto.Connection

  require Logger

  setup :install_synthetic_vault

  @pair %{access_token: "sql-log-access-canary", refresh_token: "sql-log-refresh-canary"}
  @scopes ["user:content:manage", "user:content:view", "offline_access"]

  test "the save logs ciphertext instead of plaintext tokens when SQL logging is enabled" do
    log =
      capture_debug_log(fn ->
        Logger.debug("i167-log-level-control")

        assert {:ok, _record} =
                 Connection
                 |> Ash.Changeset.for_create(:save_connection, %{
                   expires_at: ~U[2030-01-01 00:00:00Z],
                   scopes: @scopes,
                   tokens: @pair
                 })
                 |> Ash.create()
      end)

    assert log =~ "i167-log-level-control"
    assert log =~ "QUERY"
    assert log =~ "yoto_connection"

    # On the save above, the stored envelope is the bound param; the pair
    # members are absent from these params because AshCloak encrypts the
    # argument before the write. Scoped to this path only — raw queries
    # and error objects can still carry supplied values.
    %{rows: [[ciphertext]]} =
      Repo.query!("SELECT encrypted_tokens FROM yoto_connection")

    assert log =~ ciphertext
    refute log =~ "sql-log-access-canary"
    refute log =~ "sql-log-refresh-canary"
  end

  # `capture_log` never overrides `Logger.level/0`, and test.exs pins the
  # primary level to :warning — debug events must be let through for the
  # duration of the capture so the emitted lines are the real output.
  defp capture_debug_log(fun) do
    level = Logger.level()
    Logger.configure(level: :debug)

    try do
      capture_log([level: :debug], fun)
    after
      Logger.configure(level: level)
    end
  end
end
