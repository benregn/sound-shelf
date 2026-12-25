defmodule SoundShelf.Library.ImportProgressTest do
  @moduledoc """
  The live progress store of the executing import attempts.

  One latest snapshot per exact attempt identity, owned by the runner that
  sent it, best effort in every direction.
  """

  use ExUnit.Case, async: true

  alias SoundShelf.Library.ImportProgress

  # A unique exact attempt identity per keying need: different audiobook,
  # job, attempt or attempt time never shares a snapshot.
  defp key do
    {Ash.UUIDv7.generate(), System.unique_integer([:positive]), 1, DateTime.utc_now()}
  end

  # A live owner process with a controlled lifetime.
  defp owner do
    spawn(fn -> Process.sleep(30_000) end)
  end

  defp stop_owner(pid) do
    if Process.alive?(pid), do: Process.exit(pid, :kill)
  end

  defp advance(key, runner, worker, position \\ 1_000_000, pass \\ :encode) do
    ImportProgress.advance(key, pass, position, runner, worker)
    # Casts are fire-and-forget: the read below doubles as the barrier that
    # orders the write before it.
  end

  defp read(key) do
    # The bounded request itself orders after the casts of this test
    # process only, never after another owner's: the assertions therefore
    # use one owner per key unless the ordering is the subject.
    ImportProgress.read(key)
  end

  test "a first read before any sample has no position" do
    assert read(key()) == nil
  end

  test "an advancing sample projects its allowlisted pass and positive position" do
    key = key()
    runner = owner()
    worker = owner()

    advance(key, runner, worker, 1_234_000, :verify_candidate)

    assert %{pass: :verify_candidate, position_us: 1_234_000} = read(key)

    # no process identity, job reference or timestamp in the projection
    keys = key |> read() |> Map.keys() |> Enum.sort()
    assert keys == [:pass, :position_us]

    stop_owner(runner)
    stop_owner(worker)
  end

  test "a later sample of the same runner replaces the position" do
    key = key()
    runner = owner()
    worker = owner()

    advance(key, runner, worker, 1_000_000)
    advance(key, runner, worker, 2_000_000)

    assert %{position_us: 2_000_000} = read(key)

    stop_owner(runner)
    stop_owner(worker)
  end

  test "another book, job, attempt or attempt time never shares the snapshot" do
    key = key()
    runner = owner()
    worker = owner()

    advance(key, runner, worker)

    {audiobook_id, job_id, attempt, attempted_at} = key

    assert read({Ash.UUIDv7.generate(), job_id, attempt, attempted_at}) == nil
    assert read({audiobook_id, System.unique_integer([:positive]), attempt, attempted_at}) == nil
    assert read({audiobook_id, job_id, attempt + 1, attempted_at}) == nil
    assert read({audiobook_id, job_id, attempt, DateTime.utc_now()}) == nil
    assert %{position_us: 1_000_000} = read(key)

    stop_owner(runner)
    stop_owner(worker)
  end

  test "only the owning runner clears the snapshot" do
    key = key()
    runner = owner()
    other = owner()
    worker = owner()

    advance(key, runner, worker)

    ImportProgress.clear(key, other)
    assert %{position_us: 1_000_000} = read(key)

    ImportProgress.clear(key, runner)
    assert read(key) == nil

    stop_owner(runner)
    stop_owner(other)
    stop_owner(worker)
  end

  test "a replacement runner starts fresh and no late clear or death of the old owner removes it" do
    key = key()
    first = owner()
    second = owner()
    worker = owner()

    advance(key, first, worker, 1_000_000)
    advance(key, second, worker, 500_000)

    assert %{position_us: 500_000} = read(key)

    # a late clear of the replaced runner does nothing
    ImportProgress.clear(key, first)
    assert %{position_us: 500_000} = read(key)

    # the death of the replaced runner does nothing either
    stop_owner(first)

    eventually(fn ->
      match?(%{position_us: 500_000}, read(key))
    end)

    # the death of the owning runner ends the snapshot
    stop_owner(second)

    eventually(fn -> read(key) == nil end)

    stop_owner(worker)
  end

  test "a dead worker ends the projection even while the runner lives" do
    key = key()
    runner = owner()
    worker = owner()

    advance(key, runner, worker)

    assert %{position_us: 1_000_000} = read(key)

    stop_owner(worker)

    assert read(key) == nil
    assert Process.alive?(runner)

    stop_owner(runner)
  end

  test "a dead runner ends the projection even while the worker lives" do
    key = key()
    runner = owner()
    worker = owner()

    advance(key, runner, worker)

    stop_owner(runner)

    assert read(key) == nil

    stop_owner(worker)
  end

  test "samples of a dead owner are ignored" do
    key = key()
    runner = owner()
    worker = owner()

    stop_owner(runner)
    advance(key, runner, worker)

    assert read(key) == nil

    stop_owner(worker)
  end

  test "a sample older than twenty seconds is discarded by its supplied observation time" do
    key = key()
    runner = owner()
    worker = owner()

    stale = System.monotonic_time(:millisecond) - 21_000
    fresh = System.monotonic_time(:millisecond) - 19_000

    ImportProgress.advance_at(key, :encode, 1_000_000, runner, worker, stale)
    assert read(key) == nil

    ImportProgress.advance_at(key, :encode, 1_000_000, runner, worker, fresh)
    assert %{position_us: 1_000_000} = read(key)

    stop_owner(runner)
    stop_owner(worker)
  end

  test "positions and passes outside the allowlist are never stored" do
    key = key()
    runner = owner()
    worker = owner()

    for position <- [0, -5] do
      ImportProgress.advance(key, :encode, position, runner, worker)
    end

    for pass <- [:measurement, :verify, {:calibrate, 0}, {:calibrate, 4}, "encode"] do
      ImportProgress.advance(key, pass, 1_000_000, runner, worker)
    end

    assert read(key) == nil

    for pass <- [
          :measure_source,
          :encode,
          :verify_candidate,
          :measure_verification_source,
          :verify_published,
          {:calibrate, 1},
          {:calibrate, 3}
        ] do
      ImportProgress.advance(key, pass, 1_000_000, runner, worker)
      assert %{pass: ^pass} = read(key)
    end

    stop_owner(runner)
    stop_owner(worker)
  end

  test "an unavailable service never fails the reporter or the reader" do
    key = key()
    runner = owner()
    worker = owner()

    server = {:global, :definitely_not_a_progress_server}

    assert ImportProgress.read(key, server) == nil
    assert ImportProgress.clear(key, runner, server) == :ok
    assert ImportProgress.advance(key, :encode, 1_000_000, runner, worker, server) == :ok

    # the exact attempt identity is projected through the trusted callback
    assert ImportProgress.report(key, :encode, runner, worker, {:position, 1_000_000}) == :ok
    assert ImportProgress.report(key, :encode, runner, worker, :clear) == :ok
    assert ImportProgress.report(key, :encode, runner, worker, :garbage) == :ok

    stop_owner(runner)
    stop_owner(worker)
  end

  test "the trusted callback stores and clears through report" do
    key = key()
    runner = owner()
    worker = owner()

    assert ImportProgress.report(key, :encode, runner, worker, {:position, 4_000_000}) == :ok
    assert %{pass: :encode, position_us: 4_000_000} = read(key)

    assert ImportProgress.report(key, :encode, runner, worker, :clear) == :ok
    assert read(key) == nil

    stop_owner(runner)
    stop_owner(worker)
  end

  # Waits for a deterministic condition with a bounded deadline. The
  # monitor cleanup of the service is prompt, so this never takes the
  # deadline in practice.
  defp eventually(fun, deadline \\ System.monotonic_time(:millisecond) + 3_000) do
    if fun.() do
      true
    else
      if System.monotonic_time(:millisecond) > deadline do
        raise "condition never became true"
      else
        Process.sleep(5)
        eventually(fun, deadline)
      end
    end
  end
end
