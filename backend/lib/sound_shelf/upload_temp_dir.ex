defmodule SoundShelf.UploadTempDir do
  @moduledoc """
  The private directory of the temporary upload files.

  Plug writes an uploaded file into this directory before the application
  reads it, so the directory holds private media. It is created with
  private permissions, it is a canonical path without symbolic links, and
  it never lives inside the code or the static files of the application.
  The private directory also keeps the files that Plug creates inside it
  private, because Plug creates those files with the permissions of the
  machine.

  The operator names the directory with the `PLUG_TMPDIR` environment
  variable. The runtime configuration sets it before Plug starts, and
  production requires it. Development and test use a private directory
  below the temporary directory of the system.

  The application provisions and checks the directory when it starts. A
  directory that cannot be used safely stops the application, so an upload
  never falls back to a directory that other users of the machine can
  read.
  """

  @env "PLUG_TMPDIR"
  @name "sound_shelf-uploads"
  @private_mode 0o700
  @max_links 32

  @doc """
  The private directory of the uploads below the temporary directory of the system.

  The temporary directory of the system is resolved, so the directory never
  runs through a symbolic link. The storage module refuses such a path, and
  an upload would never be staged.
  """
  @spec default_path() :: String.t()
  def default_path do
    base = canonical(System.tmp_dir!())
    Path.join(base, "#{@name}-#{uid()}")
  end

  @doc """
  Provisions the directory of the temporary upload files.

  The directory is created when it is missing, and it is checked before the
  application accepts a request. The check fails when the directory is not
  canonical, not private, not owned by this user, not writable, or when it
  lives inside the application.
  """
  @spec provision!() :: :ok
  def provision! do
    case System.get_env(@env) do
      nil ->
        raise ArgumentError,
              "#{@env} is required, it names the directory of the temporary upload files"

      path ->
        provision_path!(path)
    end
  end

  @doc """
  Provisions the named directory of the temporary upload files.
  """
  @spec provision_path!(String.t()) :: :ok
  def provision_path!(path) when is_binary(path) do
    unless Path.type(path) == :absolute do
      raise ArgumentError, "#{@env} must be an absolute path, got: #{inspect(path)}"
    end

    expanded = Path.expand(path)

    if inside_application?(expanded) do
      raise ArgumentError, "#{@env} must live outside the application, got: #{inspect(expanded)}"
    end

    if inside_static?(expanded) do
      raise ArgumentError,
            "#{@env} must live outside the static files of the application, got: #{inspect(expanded)}"
    end

    create!(expanded)
    check!(expanded)
    :ok
  end

  # The directory is created with the permissions of the machine, so they
  # are narrowed before the directory is used.
  defp create!(path) do
    case File.mkdir(path) do
      :ok ->
        case File.chmod(path, @private_mode) do
          :ok ->
            :ok

          {:error, reason} ->
            raise ArgumentError,
                  "#{@env} could not be made private: #{inspect(path)} (#{inspect(reason)})"
        end

      {:error, :eexist} ->
        :ok

      {:error, :enoent} ->
        raise ArgumentError, "#{@env} needs an existing parent directory: #{inspect(path)}"

      {:error, reason} ->
        raise ArgumentError,
              "#{@env} could not be created: #{inspect(path)} (#{inspect(reason)})"
    end
  end

  defp check!(path) do
    stat = File.lstat!(path)

    unless stat.type == :directory do
      raise ArgumentError, "#{@env} is not a directory: #{inspect(path)}"
    end

    unless private?(stat.mode) do
      raise ArgumentError,
            "#{@env} must be private (0700) so that other users cannot read an upload: " <>
              inspect(path)
    end

    unless stat.uid == uid() do
      raise ArgumentError, "#{@env} must be owned by this user: #{inspect(path)}"
    end

    unless canonical(path) == path do
      raise ArgumentError,
            "#{@env} must be a canonical path without symbolic links: #{inspect(path)}"
    end

    unless writable?(path) do
      raise ArgumentError, "#{@env} is not writable: #{inspect(path)}"
    end

    :ok
  end

  # The canonical path resolves every symbolic link of the path, so a path
  # that runs through one is refused.
  defp canonical(path, depth \\ 0)

  defp canonical(path, depth) when depth > @max_links do
    raise ArgumentError, "#{@env} has too many symbolic links: #{inspect(path)}"
  end

  defp canonical(path, depth) do
    expanded = Path.expand(path)
    parent = Path.dirname(expanded)

    if parent == expanded do
      expanded
    else
      base = canonical(parent, depth + 1)
      name = Path.basename(expanded)
      current = Path.join(base, name)

      case File.lstat(current) do
        {:ok, %File.Stat{type: :symlink}} ->
          target = File.read_link!(current)
          canonical(Path.expand(target, Path.dirname(current)), depth + 1)

        _other ->
          current
      end
    end
  end

  # The directory of the uploads may not live inside the code or the static
  # files of the application, because those are read by everybody who can
  # reach the machine.
  defp inside_application?(path) do
    inside?(path, Application.app_dir(:sound_shelf))
  end

  # The static files of the build directory are a link to the static files of
  # the source tree, so the static root is resolved before the directory of
  # the uploads is compared with it. The comparison uses the resolved
  # directory as well, so the real static tree is refused and not only the
  # link that leads to it.
  defp inside_static?(path) do
    static = canonical(Application.app_dir(:sound_shelf, "priv/static"))

    inside?(canonical(path), static)
  end

  # The containment is component safe: the root itself and everything below
  # it are inside it, a sibling of the root is not.
  defp inside?(path, root) do
    relative = Path.relative_to(path, root)

    relative == "." or
      (relative != path and relative != ".." and not String.starts_with?(relative, "../"))
  end

  defp private?(mode), do: Bitwise.band(mode, 0o077) == 0

  # The directory is writable when a file can be created in it. The probe
  # has a unique name and is created exclusively, so a file of the operator
  # is never truncated and never removed.
  defp writable?(path, attempts \\ 3)

  defp writable?(_path, 0), do: false

  defp writable?(path, attempts) do
    probe = Path.join(path, probe_name())

    case File.open(probe, [:write, :exclusive, :binary]) do
      {:ok, file} ->
        written = IO.binwrite(file, "0")
        closed = File.close(file)
        _removed = File.rm(probe)

        written == :ok and closed == :ok

      {:error, :eexist} ->
        writable?(path, attempts - 1)

      {:error, _reason} ->
        false
    end
  end

  defp probe_name do
    random = :crypto.strong_rand_bytes(12)
    encoded = Base.url_encode64(random, padding: false)

    ".sound-shelf-write-probe-" <> encoded
  end

  defp uid do
    case System.cmd("/usr/bin/id", ["-u"], stderr_to_stdout: true) do
      {uid, 0} -> uid |> String.trim() |> String.to_integer()
      _failed_command -> -1
    end
  end
end
