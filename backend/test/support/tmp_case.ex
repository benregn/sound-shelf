defmodule SoundShelf.TmpCase do
  import ExUnit.Callbacks, only: [on_exit: 1]

  def setup_tmp_dir(_context) do
    test = self()

    {pid, ref} =
      spawn_monitor(fn ->
        caller = self()

        SoundShelf.TestTmp.with_dir(fn path ->
          send(test, {caller, self(), path})

          receive do
            :cleanup -> :ok
          end
        end)
      end)

    receive do
      {^pid, worker, path} ->
        Process.demonitor(ref, [:flush])

        on_exit(fn ->
          ref = Process.monitor(pid)
          send(worker, :cleanup)

          receive do
            {:DOWN, ^ref, :process, ^pid, _reason} -> :ok
          end
        end)

        {canonical_path, 0} = System.cmd("pwd", ["-P"], cd: path)
        %{tmp_dir: String.trim_trailing(canonical_path)}

      {:DOWN, ^ref, :process, ^pid, reason} ->
        exit(reason)
    end
  end

  def setup_tagged_tmp_dir(%{managed_tmp_dir: true} = context), do: setup_tmp_dir(context)
  def setup_tagged_tmp_dir(_context), do: :ok
end
