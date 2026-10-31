defmodule SoundShelf.UploadTempDirTest do
  @moduledoc """
  The private directory of the temporary upload files.

  Plug writes an uploaded file into this directory before the application
  reads it, so the directory holds private media and has to be private.
  """

  use ExUnit.Case, async: false

  alias SoundShelf.UploadTempDir

  @moduletag :tmp_dir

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

  defp current_uid do
    {uid, 0} = System.cmd("/usr/bin/id", ["-u"], stderr_to_stdout: true)
    uid |> String.trim() |> String.to_integer()
  end
end
