defmodule SoundShelf.TestTmpTest do
  use ExUnit.Case, async: false

  setup do
    original = System.get_env("SOUND_SHELF_TEST_TMP")

    on_exit(fn ->
      if original do
        System.put_env("SOUND_SHELF_TEST_TMP", original)
      else
        System.delete_env("SOUND_SHELF_TEST_TMP")
      end
    end)
  end

  test "defaults to the system temporary directory" do
    System.delete_env("SOUND_SHELF_TEST_TMP")
    assert SoundShelf.TestTmp.base_dir() == System.tmp_dir()
  end

  test "uses the configured base directory at runtime" do
    System.delete_env("SOUND_SHELF_TEST_TMP")

    SoundShelf.TestTmp.with_dir(fn parent ->
      base = Path.join(parent, "configured")
      System.put_env("SOUND_SHELF_TEST_TMP", base)

      assert SoundShelf.TestTmp.base_dir() == base
      SoundShelf.TestTmp.with_dir(fn path -> assert Path.dirname(path) == base end)
    end)
  end

  test "removes directories after the callback completes" do
    path =
      SoundShelf.TestTmp.with_dir(fn path ->
        File.write!(Path.join(path, "fixture"), "fixture")
        assert File.exists?(Path.join(path, "fixture"))
        path
      end)

    assert_removed(path)
  end

  test "provides a directory to existing test setup callbacks" do
    {:ok, agent} = Agent.start(fn -> nil end)

    on_exit(fn ->
      assert_removed(Agent.get(agent, & &1))
      Agent.stop(agent)
    end)

    assert %{tmp_dir: path} = SoundShelf.TmpCase.setup_tmp_dir(%{})
    Agent.update(agent, fn _old_path -> path end)
    assert File.dir?(path)
    path |> Path.join("fixture") |> File.write!("fixture")
  end

  test "starts the temporary directory supervisor in the application tree" do
    assert {SoundShelf.TestTmp, pid, :supervisor, _modules} =
             SoundShelf.Supervisor
             |> Supervisor.which_children()
             |> Enum.find(fn {id, _pid, _type, _modules} ->
               id == SoundShelf.TestTmp
             end)

    assert Process.alive?(pid)
  end

  defp assert_removed(path, attempts \\ 100)

  defp assert_removed(path, 0), do: refute(File.exists?(path))

  defp assert_removed(path, attempts) do
    if File.exists?(path) do
      Process.sleep(10)
      assert_removed(path, attempts - 1)
    end
  end
end
