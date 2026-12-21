defmodule SoundShelf.Storage.Sweeper do
  @moduledoc """
  Internal aging pass over replacement artifacts in the private storage tree.

  The sweep walks only owned author and book directories, removing expired
  backups, restore claims, replacement temporaries, stable views and stale
  in-progress markers. It is not part of the public storage facade.
  """

  alias SoundShelf.Storage.PrivateTree
  alias SoundShelf.Storage.Replacement

  @backup_max_age_seconds 30 * 86_400
  @temp_max_age_seconds 86_400

  def sweep_chapter_backups(opts \\ []) do
    stat_fun = PrivateTree.stat_fun(opts)
    now_fun = Keyword.get(opts, :now_fun, fn -> System.system_time(:second) end)

    with {:ok, root} <- PrivateTree.storage_root(opts) do
      sweep_existing_root(root, stat_fun, now_fun)
    end
  end

  # A missing root means nothing was ever staged, so there is nothing to
  # sweep; an existing root must still be the private owned storage root.
  defp sweep_existing_root(root, stat_fun, now_fun) do
    case stat_fun.(root) do
      {:error, :enoent} ->
        {:ok, 0}

      _present_stat ->
        case PrivateTree.validate_root(root, stat_fun) do
          :ok -> {:ok, sweep_root(root, stat_fun, now_fun)}
          {:error, _reason} -> {:error, :unsafe_storage_root}
        end
    end
  end

  # The sweep descends exactly two levels: author directories hold book
  # directories. A symlink or a foreign file is never a directory by lstat,
  # so it is never descended into.
  defp sweep_root(root, stat_fun, now_fun) do
    now = now_fun.()
    backup_cutoff = now - @backup_max_age_seconds
    temp_cutoff = now - @temp_max_age_seconds

    root
    |> child_directories(stat_fun)
    |> Enum.flat_map(fn {author_path, author} ->
      author_path
      |> child_directories(stat_fun)
      |> Enum.map(fn {book_path, book} -> {book_path, Path.join(author, book)} end)
    end)
    |> Enum.reduce(0, fn {book_path, directory}, removed ->
      removed + sweep_owned_book(book_path, directory, backup_cutoff, temp_cutoff, stat_fun)
    end)
  end

  defp child_directories(path, stat_fun) do
    case File.ls(path) do
      {:ok, entries} ->
        entries
        |> Enum.filter(&directory_entry?(path, &1, stat_fun))
        |> Enum.map(fn entry -> {Path.join(path, entry), entry} end)

      {:error, _reason} ->
        []
    end
  end

  defp directory_entry?(path, entry, stat_fun) do
    full_path = Path.join(path, entry)
    match?({:ok, %File.Stat{type: :directory}}, stat_fun.(full_path))
  end

  # A book directory is swept only when its owner marker is a valid version
  # two marker whose storage directory is the directory's own relative path
  # and the owned validation passes. Anything else stays untouched.
  defp sweep_owned_book(book_path, directory, backup_cutoff, temp_cutoff, stat_fun) do
    case sweep_ownership(book_path, directory, stat_fun) do
      :ok ->
        sweep_backups(book_path, backup_cutoff, temp_cutoff) +
          sweep_guarded_temps(book_path, temp_cutoff)

      {:error, _reason} ->
        0
    end
  end

  # An in-progress marker is the replacement attempt's liveness. A fresh one
  # means an attempt is running or only just died — possibly suspended, not
  # gone — so no temporary of the book is a removal candidate, no matter how
  # aged it looks. A stale one means the attempt is long dead: the marker
  # itself is removed so sweeping can never jam on a leak, and the
  # temporaries are aged normally. An attempt unlucky enough to be suspended
  # past a full day can still lose its temporary, but the write then fails
  # and its job retries with a fresh one. The lstat never follows a symlink,
  # so only the regular marker the replacement itself writes counts.
  defp sweep_guarded_temps(book_path, temp_cutoff) do
    marker_path = Path.join(book_path, Replacement.replacement_in_progress())

    case File.lstat(marker_path, time: :posix) do
      {:ok, %File.Stat{type: :regular, mtime: mtime}} when mtime < temp_cutoff ->
        remove_stale_marker(marker_path) + sweep_stale_temps(book_path, temp_cutoff)

      {:ok, %File.Stat{type: :regular}} ->
        0

      _absent_or_foreign ->
        sweep_stale_temps(book_path, temp_cutoff)
    end
  end

  defp remove_stale_marker(marker_path) do
    case File.rm(marker_path) do
      :ok -> 1
      {:error, _reason} -> 0
    end
  end

  defp sweep_ownership(book_path, directory, stat_fun) do
    marker_path = Path.join(book_path, PrivateTree.owner_file())

    with {:ok, contents} <- File.read(marker_path),
         {:ok, marker} <- Jason.decode(contents),
         %{"version" => 2, "audiobook_id" => identity, "storage_directory" => ^directory} <-
           marker,
         :ok <- PrivateTree.validate_owned_book(book_path, identity, directory, stat_fun) do
      :ok
    else
      _invalid_result -> {:error, :not_owned}
    end
  end

  # Backups live only inside the book's own `.pre-chapters` directory — an
  # unambiguous namespace no title can collide with — so a master at the
  # book root is never even a candidate. The directory itself is validated
  # by lstat first, so a symlinked name is never followed into foreign
  # files. Inside, only regular files whose strict backup name carries a
  # creation timestamp older than the cutoff are removed. The age comes
  # from the filename, never the inode: a hard link shares the original
  # master's inode, so its modification time is the master's own age, not
  # the backup's.
  defp sweep_backups(book_path, backup_cutoff, temp_cutoff) do
    backup_directory = Path.join(book_path, Replacement.backup_directory())

    case File.lstat(backup_directory) do
      {:ok, %File.Stat{type: :directory}} ->
        sweep_backup_directory(backup_directory, backup_cutoff, temp_cutoff)

      _other_stat ->
        0
    end
  end

  defp sweep_backup_directory(backup_directory, backup_cutoff, temp_cutoff) do
    case File.ls(backup_directory) do
      {:ok, entries} ->
        Enum.count(entries, fn entry ->
          path = Path.join(backup_directory, entry)
          sweep_backup_entry(path, entry, backup_cutoff, temp_cutoff)
        end)

      {:error, _reason} ->
        0
    end
  end

  defp sweep_backup_entry(path, entry, backup_cutoff, temp_cutoff) do
    cond do
      Regex.match?(Replacement.backup_file_name(), entry) ->
        remove_old_backup(path, backup_cutoff)

      Regex.match?(Replacement.restore_claim_name(), entry) ->
        remove_stale_claim(path, entry, temp_cutoff)

      true ->
        false
    end
  end

  # A claim is stable while its restore lives, including when the sweep has
  # already removed the expired backup name. Once the claim itself is a full
  # day old its restore is long dead — retries are minutes, not days — so the
  # private hard link is cleanup rather than a permanent leak.
  defp remove_stale_claim(path, entry, cutoff) do
    with created when is_integer(created) <- Replacement.claim_creation_posix(entry),
         true <- created < cutoff,
         {:ok, %File.Stat{type: :regular}} <- File.lstat(path),
         :ok <- File.rm(path) do
      true
    else
      _kept_result -> false
    end
  end

  defp remove_old_backup(path, cutoff) do
    with created when is_integer(created) <-
           path |> Path.basename() |> Replacement.backup_creation_posix(),
         true <- created < cutoff,
         {:ok, %File.Stat{type: :regular}} <- File.lstat(path),
         :ok <- File.rm(path) do
      true
    else
      _kept_result -> false
    end
  end

  # Abandoned replacement temporaries are freshly created files, so their
  # modification time is their age; an abandoned stable view is a hard link
  # and carries its creation time in its name for the same reason the
  # backup does. Only files older than a full day are removed: no
  # legitimate remux or upload runs that long, so an active attempt is
  # never touched. The lstat never follows a symlink.
  defp sweep_stale_temps(book_path, temp_cutoff) do
    case File.ls(book_path) do
      {:ok, entries} ->
        Enum.count(entries, &remove_stale_temp(Path.join(book_path, &1), temp_cutoff))

      {:error, _reason} ->
        0
    end
  end

  defp remove_stale_temp(path, cutoff) do
    name = Path.basename(path)

    cond do
      Regex.match?(Replacement.replacement_temp_name(), name) ->
        remove_stale_file(path, cutoff)

      Regex.match?(Replacement.stable_view_pattern(), name) ->
        remove_stale_view(path, name, cutoff)

      true ->
        false
    end
  end

  defp remove_stale_file(path, cutoff) do
    with {:ok, %File.Stat{type: :regular, mtime: mtime}} <- File.lstat(path, time: :posix),
         true <- mtime < cutoff,
         :ok <- File.rm(path) do
      true
    else
      _kept_result -> false
    end
  end

  defp remove_stale_view(path, name, cutoff) do
    with created when is_integer(created) <- Replacement.view_creation_posix(name),
         true <- created < cutoff,
         {:ok, %File.Stat{type: :regular}} <- File.lstat(path),
         :ok <- File.rm(path) do
      true
    else
      _kept_result -> false
    end
  end
end
