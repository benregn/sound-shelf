defmodule SoundShelf.UploadTempDirTest do
  @moduledoc """
  The private directory of the temporary upload files.

  Plug writes an uploaded file into this directory before the application
  reads it, so the directory holds private media and has to be private.
  """

  use ExUnit.Case, async: false

  alias SoundShelf.UploadTempDir

  setup {SoundShelf.TmpCase, :setup_tmp_dir}

  describe "a provisioned directory" do
    test "is private, owned by this user and writable", %{tmp_dir: tmp_dir} do
      path = Path.join(tmp_dir, "uploads")

      assert :ok = UploadTempDir.provision_path!(path)

      stat = File.stat!(path)
      assert stat.type == :directory
      assert Bitwise.band(stat.mode, 0o077) == 0
      assert stat.uid == current_uid()
    end

    test "is created when it is missing", %{tmp_dir: tmp_dir} do
      path = Path.join(tmp_dir, "uploads")

      refute File.exists?(path)

      assert :ok = UploadTempDir.provision_path!(path)
      assert File.dir?(path)
    end

    test "keeps the files that are already in the directory", %{tmp_dir: tmp_dir} do
      path = Path.join(tmp_dir, "uploads")
      File.mkdir!(path)
      File.chmod!(path, 0o700)

      fixed = Path.join(path, ".sound-shelf-write-probe")
      unique = Path.join(path, ".sound-shelf-write-probe-abcdefghijkl")
      File.write!(fixed, "a file of the operator")
      File.write!(unique, "another file of the operator")

      assert :ok = UploadTempDir.provision_path!(path)

      assert File.read!(fixed) == "a file of the operator"
      assert File.read!(unique) == "another file of the operator"
    end
  end

  describe "a refused directory" do
    test "is refused when other users can read it", %{tmp_dir: tmp_dir} do
      path = Path.join(tmp_dir, "uploads")
      File.mkdir!(path)
      File.chmod!(path, 0o755)

      assert_raise ArgumentError, ~r/private/, fn ->
        UploadTempDir.provision_path!(path)
      end
    end

    test "is refused when it runs through a symbolic link", %{tmp_dir: tmp_dir} do
      real = Path.join(tmp_dir, "real")
      File.mkdir!(real)
      link = Path.join(tmp_dir, "link")
      File.ln_s!(real, link)

      uploads = Path.join(link, "uploads")

      assert_raise ArgumentError, ~r/canonical/, fn ->
        UploadTempDir.provision_path!(uploads)
      end
    end

    test "is refused when it lives inside the application" do
      application = Application.app_dir(:sound_shelf)
      path = Path.join(application, "uploads")

      assert_raise ArgumentError, ~r/outside the application/, fn ->
        UploadTempDir.provision_path!(path)
      end

      refute File.exists?(path)
    end

    test "is refused before it creates a directory inside the real static files" do
      static = real_static_root()
      path = Path.join(static, "assets/u12-static-" <> unique_name())

      # The directory of this test is removed when the guard did not refuse
      # it, and only this directory.
      on_exit(fn -> remove_own_directory(path) end)

      assert_raise ArgumentError, ~r/outside the static files/, fn ->
        UploadTempDir.provision_path!(path)
      end

      refute File.exists?(path)
    end

    test "is refused when it is the real static root itself" do
      static = real_static_root()
      mode = mode_of(static)

      # The guard refuses the directory before it changes anything, so the
      # mode of the real static tree is restored when it does not.
      on_exit(fn -> restore_mode(static, mode) end)

      assert_raise ArgumentError, ~r/outside the static files/, fn ->
        UploadTempDir.provision_path!(static)
      end
    end

    test "is refused when the path is not absolute" do
      assert_raise ArgumentError, ~r/absolute/, fn ->
        UploadTempDir.provision_path!("uploads")
      end
    end

    test "is refused when the parent directory does not exist", %{tmp_dir: tmp_dir} do
      path = Path.join(tmp_dir, "missing/uploads")

      assert_raise ArgumentError, ~r/parent directory/, fn ->
        UploadTempDir.provision_path!(path)
      end
    end
  end

  describe "the directory of the application" do
    test "is the private default of the system" do
      path = UploadTempDir.default_path()

      assert Path.type(path) == :absolute
      assert Path.basename(path) =~ ~r/^sound_shelf-uploads-\d+$/

      # The runtime configuration named the directory before Plug started,
      # and the application provisioned it when it started.
      assert System.get_env("PLUG_TMPDIR") == path
      assert :ok = UploadTempDir.provision_path!(path)

      stat = File.stat!(path)
      assert stat.type == :directory
      assert Bitwise.band(stat.mode, 0o077) == 0
    end

    test "is required to be named" do
      previous = System.get_env("PLUG_TMPDIR")
      System.delete_env("PLUG_TMPDIR")

      on_exit(fn ->
        if previous, do: System.put_env("PLUG_TMPDIR", previous)
      end)

      assert_raise ArgumentError, ~r/PLUG_TMPDIR is required/, fn ->
        UploadTempDir.provision!()
      end
    end
  end

  # The static files of the build directory are a link to the static files of
  # the source tree, so the real static tree is resolved here.
  defp real_static_root do
    application = Application.app_dir(:sound_shelf)
    priv = Path.join(application, "priv")

    case File.read_link(priv) do
      {:ok, target} ->
        resolved = Path.expand(target, Path.dirname(priv))
        Path.join(resolved, "static")

      {:error, _reason} ->
        Path.join(application, "priv/static")
    end
  end

  defp unique_name do
    random = :crypto.strong_rand_bytes(8)
    Base.url_encode64(random, padding: false)
  end

  # Removes the directory of this test only, and only when it is empty.
  defp remove_own_directory(path) do
    case File.ls(path) do
      {:ok, []} -> File.rmdir(path)
      {:ok, _files} -> :ok
      {:error, _reason} -> :ok
    end
  end

  defp mode_of(path) do
    path
    |> File.stat!()
    |> Map.fetch!(:mode)
    |> Bitwise.band(0o7777)
  end

  defp restore_mode(path, mode) do
    case File.stat(path) do
      {:ok, %File.Stat{mode: current}} ->
        if Bitwise.band(current, 0o7777) == mode, do: :ok, else: File.chmod(path, mode)

      {:error, _reason} ->
        :ok
    end
  end

  defp current_uid do
    {uid, 0} = System.cmd("/usr/bin/id", ["-u"], stderr_to_stdout: true)
    uid |> String.trim() |> String.to_integer()
  end
end
