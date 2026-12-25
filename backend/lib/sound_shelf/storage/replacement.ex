defmodule SoundShelf.Storage.Replacement do
  @moduledoc """
  Internal replacement, backup, restore and stable-view machinery for the storage namespace.

  This module owns the atomic replacement protocol, chapter-backup creation
  and restore claims, stable views, and the strict artifact grammars consumed
  by the sweeper. It is not part of the public storage facade.
  """

  alias SoundShelf.Storage.PrivateTree
  alias SoundShelf.Storage.Publication

  @backup_file_name ~r/^.+\.pre-chapters-(\d{4})(\d{2})(\d{2})T(\d{2})(\d{2})(\d{2})Z-\d{6}\.(?:mp3|m4a)$/
  @restore_claim_name ~r/^\.restore-(\d{8}T\d{6}Z)(?:-\d{6})?-(\d{8}T\d{6}Z-\d{6})\.(mp3|m4a)$/
  @stable_view_name ~r/^\.stable-view-(\d{4})(\d{2})(\d{2})T(\d{2})(\d{2})(\d{2})Z-[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/
  @replacement_temp_name ~r/^\.replace-[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}\.(mp3|m4a)(\.ffmeta)?$/
  @backup_directory ".pre-chapters"
  @replacement_in_progress ".replace-in-progress"

  def backup_file_name, do: @backup_file_name
  def restore_claim_name, do: @restore_claim_name
  def stable_view_pattern, do: @stable_view_name
  def replacement_temp_name, do: @replacement_temp_name
  def backup_directory, do: @backup_directory
  def replacement_in_progress, do: @replacement_in_progress

  def replace_master(reference, produce, opts \\ [])

  def replace_master(reference, produce, opts) when is_function(produce, 1) do
    stat_fun = PrivateTree.stat_fun(opts)
    sync_fun = Keyword.get(opts, :sync_directory_fun, &PrivateTree.sync_directory/1)

    with {:ok, root} <- PrivateTree.storage_root(opts),
         {:ok, identity, directory} <- PrivateTree.reservation_parts(reference),
         {:ok, master} <- Publication.master_reference_parts(reference, directory),
         :ok <- PrivateTree.validate_root(root, stat_fun),
         book_path = Path.join(root, directory),
         :ok <- PrivateTree.validate_owned_book(book_path, identity, directory, stat_fun),
         master_path = Path.join(book_path, master),
         {:ok, ^master_path} <- Publication.resolve_master_file(master_path, stat_fun),
         {:ok, temporary} <- absent_replacement_path(book_path, master) do
      replace_produced(
        book_path,
        master_path,
        temporary,
        fn _target, path -> produce.(path) end,
        &commit_master_replacement(
          master_path,
          &1,
          directory,
          master,
          book_path,
          stat_fun,
          sync_fun
        ),
        stat_fun,
        :unsafe_file
      )
    else
      {:error, reason} -> {:error, replacement_reason(reason)}
      _unexpected_result -> {:error, :replacement_failed}
    end
  end

  def replace_master(_reference, _produce, _opts), do: {:error, :invalid_reference}

  def replace_candidate(attempt, produce, opts \\ [])

  def replace_candidate(attempt, produce, opts) when is_function(produce, 2) do
    stat_fun = PrivateTree.stat_fun(opts)
    sync_fun = Keyword.get(opts, :sync_directory_fun, &PrivateTree.sync_directory/1)

    with {:ok, root} <- PrivateTree.storage_root(opts),
         {:ok, identity, directory, extension} <- Publication.publication_parts(attempt),
         {:ok, name} <- Publication.candidate_attempt_name(directory, extension, attempt),
         :ok <- PrivateTree.validate_root(root, stat_fun),
         book_path = Path.join(root, directory),
         :ok <- PrivateTree.validate_owned_book(book_path, identity, directory, stat_fun),
         attempt_path = Path.join(root, directory <> "/" <> name),
         :ok <- PrivateTree.verify_private_directory(attempt_path, stat_fun),
         basename = Publication.candidate_basename(extension),
         candidate = Path.join(attempt_path, basename),
         :ok <- PrivateTree.regular_private_file(candidate, stat_fun),
         {:ok, temporary} <- absent_replacement_path(book_path, basename) do
      replace_produced(
        book_path,
        candidate,
        temporary,
        produce,
        &commit_candidate_replacement(&1, candidate, attempt_path, book_path, sync_fun),
        stat_fun,
        :replacement_failed
      )
    else
      {:error, reason} -> {:error, replacement_reason(reason)}
    end
  end

  def replace_candidate(_attempt, _produce, _opts), do: {:error, :invalid_reference}

  def claim_chapter_backup(reference, opts \\ []) do
    stat_fun = PrivateTree.stat_fun(opts)

    case fresh_restore_claim(reference, opts, stat_fun) do
      {:ok, _parts, claim_path} -> {:ok, %{claim_path: claim_path}}
      {:error, reason} -> {:error, restore_reason(reason)}
    end
  end

  def restore_master_backup(reference, verify, opts \\ [])

  def restore_master_backup(reference, verify, opts) when is_function(verify, 1) do
    stat_fun = PrivateTree.stat_fun(opts)

    case fresh_restore_claim(reference, opts, stat_fun) do
      {:ok, parts, claim_path} ->
        restore_verified(
          parts,
          claim_path,
          verify,
          stat_fun,
          Keyword.get(opts, :sync_directory_fun, &PrivateTree.sync_directory/1)
        )

      {:error, reason} ->
        {:error, restore_reason(reason)}
    end
  end

  def restore_master_backup(_reference, _verify, _opts), do: {:error, :invalid_reference}

  def resolve_chapter_backup(reference, opts \\ []) do
    case restore_parts(reference, opts, PrivateTree.stat_fun(opts)) do
      {:ok, %{source_path: source_path}} when is_binary(source_path) -> {:ok, source_path}
      {:error, reason} -> {:error, restore_reason(reason)}
    end
  end

  def with_stable_view(reference, view_use, opts \\ [])

  def with_stable_view(reference, view_use, opts) when is_function(view_use, 1) do
    stat_fun = PrivateTree.stat_fun(opts)
    sync_fun = Keyword.get(opts, :sync_directory_fun, &PrivateTree.sync_directory/1)

    with {:ok, root} <- PrivateTree.storage_root(opts),
         {:ok, identity, directory} <- PrivateTree.reservation_parts(reference),
         {:ok, master} <- Publication.master_reference_parts(reference, directory),
         :ok <- PrivateTree.validate_root(root, stat_fun),
         book_path = Path.join(root, directory),
         :ok <- PrivateTree.validate_owned_book(book_path, identity, directory, stat_fun),
         master_path = Path.join(book_path, master),
         {:ok, ^master_path} <- Publication.resolve_master_file(master_path, stat_fun) do
      acquire_stable_view(master_path, book_path, view_use, sync_fun)
    else
      {:error, reason} -> {:error, view_reason(reason)}
    end
  end

  def with_stable_view(_reference, _view_use, _opts), do: {:error, :invalid_reference}

  @doc false
  def with_part_temporary(reference, produce, consume, opts)
      when is_function(produce, 1) and is_function(consume, 2) do
    stat_fun = PrivateTree.stat_fun(opts)

    with {:ok, root} <- PrivateTree.storage_root(opts),
         {:ok, identity, directory} <- PrivateTree.reservation_parts(reference),
         {:ok, master} <- Publication.master_reference_parts(reference, directory),
         :ok <- PrivateTree.validate_root(root, stat_fun),
         book_path = Path.join(root, directory),
         :ok <- PrivateTree.validate_owned_book(book_path, identity, directory, stat_fun),
         {:ok, temporary} <- absent_replacement_path(book_path, master),
         :ok <- create_exclusive_temporary(temporary, stat_fun) do
      consume_part_temporary(temporary, produce, consume, stat_fun)
    else
      {:error, reason} -> {:error, view_reason(reason)}
    end
  end

  def with_part_temporary(_reference, _produce, _consume, _opts), do: {:error, :invalid_reference}

  # The part temporary follows the replacement grammar, but it is not a
  # replacement: no marker, backup, rename or publication. Its exclusive
  # empty reservation makes a racing foreign file impossible inside the
  # already private book directory, and FFmpeg may overwrite exactly this
  # reserved file. Production validates it again before any read or upload.
  defp create_exclusive_temporary(temporary, stat_fun) do
    case File.open(temporary, [:write, :exclusive]) do
      {:ok, file} ->
        with :ok <- File.close(file),
             :ok <- File.chmod(temporary, 0o600),
             :ok <- PrivateTree.regular_private_file(temporary, stat_fun) do
          :ok
        else
          {:error, _reason} ->
            File.rm(temporary)
            {:error, :view_failed}
        end

      {:error, _reason} ->
        {:error, :view_failed}
    end
  end

  defp consume_part_temporary(temporary, produce, consume, stat_fun) do
    result =
      case produce.(temporary) do
        {:ok, produced} ->
          with :ok <- File.chmod(temporary, 0o600),
               :ok <- PrivateTree.regular_private_file(temporary, stat_fun) do
            consume.(temporary, produced)
          else
            {:error, reason} when is_atom(reason) -> {:error, reason}
            _unexpected -> {:error, :unsafe_file}
          end

        {:error, reason} when is_atom(reason) ->
          {:error, reason}

        _invalid_result ->
          {:error, :view_failed}
      end

    # The ordinary return path removes exactly the one reserved name. A hard
    # process crash may leave that private `.replace-*` file behind; the
    # existing guarded storage sweep owns crash cleanup.
    File.rm(temporary)
    result
  end

  # The replacement temporary is one private name inside the reserved
  # directory. It starts absent so the callback's encoder can refuse to
  # overwrite, and the generated name keeps the replaced file's extension.
  defp absent_replacement_path(book_path, replaced) do
    extension = Path.extname(replaced)
    temporary = Path.join(book_path, ".replace-" <> Ash.UUIDv7.generate() <> extension)

    case File.lstat(temporary) do
      {:error, :enoent} -> {:ok, temporary}
      _unexpected_stat -> {:error, :replacement_failed}
    end
  end

  # The shared replacement pipeline both replacement operations run: the
  # in-progress marker protects the window, the callback produces and
  # verifies its replacement at the temporary, and the operation's own
  # commit decides what a verified temporary becomes. The temporary and
  # the marker are removed on every ordinary tuple return. Once the rename
  # consumed the temporary the removal is a harmless no-op; a temporary or
  # marker leaked by a hard kill is private filesystem state the guarded
  # sweep removes after the attempt is long dead.
  defp replace_produced(
         book_path,
         target_path,
         temporary,
         produce,
         commit,
         stat_fun,
         missing_reason
       ) do
    case write_in_progress_marker(book_path) do
      :ok ->
        result =
          produce_replacement(target_path, temporary, produce, commit, stat_fun, missing_reason)

        File.rm(temporary)
        remove_in_progress_marker(book_path)
        result

      {:error, _reason} ->
        {:error, :replacement_failed}
    end
  end

  defp produce_replacement(target_path, temporary, produce, commit, stat_fun, missing_reason) do
    case produce.(target_path, temporary) do
      :ok ->
        hardened_replacement(temporary, commit, stat_fun, missing_reason)

      {:error, reason} when is_atom(reason) ->
        {:error, reason}

      _invalid_result ->
        {:error, :replacement_failed}
    end
  end

  # The produced temporary is revalidated and hardened before the commit:
  # an owned regular file, private, synced.
  defp hardened_replacement(temporary, commit, stat_fun, missing_reason) do
    with :ok <- produced_temporary(temporary, stat_fun, missing_reason),
         :ok <- File.chmod(temporary, 0o600),
         :ok <- PrivateTree.regular_private_file(temporary, stat_fun),
         :ok <- PrivateTree.sync_file(temporary) do
      commit.(temporary)
    else
      {:error, reason} -> {:error, replacement_reason(reason)}
      _unexpected_result -> {:error, :replacement_failed}
    end
  end

  # A callback that reported success without leaving its temporary violated
  # the produce contract. What the violation means is the operation's own:
  # for the master it is the same unsafe file the validation chain has
  # always reported, for the candidate the replacement itself failed —
  # nothing is unsafe about an absent name.
  defp produced_temporary(temporary, stat_fun, missing_reason) do
    case stat_fun.(temporary) do
      {:error, :enoent} -> {:error, missing_reason}
      _present_stat -> PrivateTree.trusted_regular_file(temporary, stat_fun)
    end
  end

  # The in-progress marker is the attempt's liveness the monthly sweep
  # respects: it is written before the callback creates anything and removed
  # last, so a sweep that finds it fresh knows an attempt is running or only
  # just died and leaves every temporary of the book alone. A plain
  # overwrite is right: a marker leaked by a hard kill is refreshed by the
  # next attempt instead of failing it.
  defp write_in_progress_marker(book_path) do
    path = Path.join(book_path, @replacement_in_progress)

    with :ok <- File.write(path, "") do
      File.chmod(path, 0o600)
    end
  end

  defp remove_in_progress_marker(book_path) do
    book_path |> Path.join(@replacement_in_progress) |> File.rm()
  end

  # The master replacement's commit: the untouched original is linked into
  # the book's backup namespace before the verified temporary is renamed
  # over the master path.
  defp commit_master_replacement(
         master_path,
         temporary,
         directory,
         master,
         book_path,
         stat_fun,
         sync_fun
       ) do
    with :ok <- ensure_backup_directory(book_path, stat_fun),
         {:ok, backup} <- link_backup(master_path, master, book_path, 0) do
      replace_linked(master_path, temporary, directory, book_path, backup, sync_fun)
    else
      {:error, reason} -> {:error, replacement_reason(reason)}
      _unexpected_result -> {:error, :replacement_failed}
    end
  end

  # The candidate replacement's commit: no backup is linked — the candidate
  # is pre-publication, so a corrupt outcome fails the publish verification
  # and the job prepares again from the source. The verified temporary is
  # atomically renamed over the candidate path — cross-directory within one
  # filesystem, so the candidate path is never missing — and both changed
  # directories are synced after it. The attempt directory is synced first
  # because the candidate is the name that matters; the book directory
  # carries the consumed temporary's name. A failure of either is the
  # distinct post-replacement outcome: the candidate already carries the
  # replacement.
  defp commit_candidate_replacement(temporary, candidate, attempt_path, book_path, sync_fun) do
    case rename_replacement(temporary, candidate) do
      :ok ->
        with :ok <- PrivateTree.sync_directory_check(sync_fun, attempt_path),
             :ok <- PrivateTree.sync_directory_check(sync_fun, book_path) do
          :ok
        else
          {:error, _reason} -> {:error, :post_replace_sync_failed}
        end

      {:error, reason} ->
        {:error, replacement_reason(reason)}
    end
  end

  # Once the backup link exists, every failure before the rename removes it
  # again: the master path still names the same inode, so only the extra name
  # disappears and a never-replaced master keeps no orphan backup. The
  # backup's own directory and the book directory are both synced before the
  # rename, so the backup name is durable before the master is replaced. A
  # failed sync after the rename is a distinct outcome: the replacement
  # already happened, and the caller must probe the master instead of
  # treating it as a pre-replacement failure.
  defp replace_linked(master_path, temporary, directory, book_path, backup, sync_fun) do
    backup_directory = Path.join(book_path, @backup_directory)
    backup_path = Path.join(backup_directory, backup)

    with :ok <- PrivateTree.sync_directory_check(sync_fun, backup_directory),
         :ok <- PrivateTree.sync_directory_check(sync_fun, book_path),
         :ok <- rename_replacement(temporary, master_path) do
      case PrivateTree.sync_directory_check(sync_fun, book_path) do
        :ok -> {:ok, %{backup_path: directory <> "/" <> @backup_directory <> "/" <> backup}}
        {:error, _reason} -> {:error, :post_replace_sync_failed}
      end
    else
      {:error, reason} ->
        File.rm(backup_path)
        {:error, replacement_reason(reason)}
    end
  end

  # Backups live in their own private dot directory inside the book
  # directory, never beside the master: the namespace is unambiguous, so no
  # book title can ever make a master look like a backup.
  defp ensure_backup_directory(book_path, stat_fun) do
    path = Path.join(book_path, @backup_directory)

    case File.mkdir(path) do
      :ok ->
        with :ok <- File.chmod(path, 0o700), do: validate_backup_directory(path, stat_fun)

      {:error, :eexist} ->
        validate_backup_directory(path, stat_fun)

      {:error, _reason} ->
        {:error, :backup_failed}
    end
  end

  defp validate_backup_directory(path, stat_fun) do
    case stat_fun.(path) do
      {:ok, %File.Stat{type: :directory, mode: mode, uid: uid}} ->
        if uid == PrivateTree.current_uid() and PrivateTree.private_mode?(mode) do
          :ok
        else
          {:error, :backup_failed}
        end

      _invalid_stat ->
        {:error, :backup_failed}
    end
  end

  # The backup is an exclusive hard link of the master, so it can never
  # overwrite anything and it keeps the untouched original inode after the
  # rename. The microsecond suffix makes a repeated replace within one second
  # generate a fresh name.
  defp link_backup(_master_path, _master, _book_path, 3), do: {:error, :backup_failed}

  defp link_backup(master_path, master, book_path, attempt) do
    backup = backup_name(master)

    case File.ln(master_path, Path.join([book_path, @backup_directory, backup])) do
      :ok ->
        {:ok, backup}

      {:error, :eexist} ->
        link_backup(master_path, master, book_path, attempt + 1)

      {:error, _reason} ->
        {:error, :backup_failed}
    end
  end

  defp backup_name(master) do
    extension = Path.extname(master)
    stem = String.replace_suffix(master, extension, "")
    now = DateTime.utc_now()
    {microseconds, _precision} = now.microsecond
    timestamp = Calendar.strftime(now, "%Y%m%dT%H%M%SZ")
    suffix = microseconds |> Integer.to_string() |> String.pad_leading(6, "0")
    stem <> ".pre-chapters-" <> timestamp <> "-" <> suffix <> extension
  end

  # The owned master and its newest valid restore source, resolved together
  # for the restore and for the availability check. Both resolutions validate
  # the whole chain again: the storage root, the owner marker, the master and
  # the backup namespace. Nothing the caller supplies is a path.
  defp restore_parts(reference, opts, stat_fun) do
    with {:ok, root} <- PrivateTree.storage_root(opts),
         {:ok, identity, directory} <- PrivateTree.reservation_parts(reference),
         {:ok, master} <- Publication.master_reference_parts(reference, directory),
         :ok <- PrivateTree.validate_root(root, stat_fun),
         book_path = Path.join(root, directory),
         :ok <- PrivateTree.validate_owned_book(book_path, identity, directory, stat_fun),
         master_path = Path.join(book_path, master),
         {:ok, ^master_path} <- Publication.resolve_master_file(master_path, stat_fun),
         {:ok, source} <- newest_restore_source(book_path, master, stat_fun) do
      {:ok,
       %{
         directory: directory,
         book_path: book_path,
         master: master,
         master_path: master_path,
         backup_path: source.backup_path,
         backup_name: source.backup_name,
         source_path: source.source_path
       }}
    end
  end

  # A strict backup is the public restore source. A claim is the private
  # hard-link continuation of a backup whose name the sweep may already have
  # consumed while an earlier restore attempt was still verifying it. Both
  # are validated as private owned regular files before either is used.
  # Claims are never reused as the live claim of a new attempt: they are only
  # sources from which that attempt links its own freshly dated claim.
  defp newest_restore_source(book_path, master, stat_fun) do
    backup_directory = Path.join(book_path, @backup_directory)

    with :ok <- existing_backup_directory(backup_directory, stat_fun),
         {:ok, entries} <- backup_entries(backup_directory) do
      case backup_candidates(entries, master) do
        [backup | _newer_first] ->
          strict_restore_source(backup_directory, entries, master, backup, stat_fun)

        [] ->
          claim_restore_source(backup_directory, entries, master, stat_fun)
      end
    end
  end

  defp strict_restore_source(backup_directory, _entries, _master, backup, stat_fun) do
    backup_path = Path.join(backup_directory, backup)

    case PrivateTree.regular_private_file(backup_path, stat_fun) do
      :ok -> {:ok, %{backup_path: backup_path, backup_name: backup, source_path: backup_path}}
      {:error, _reason} -> {:error, :backup_failed}
    end
  end

  defp claim_restore_source(backup_directory, entries, master, stat_fun) do
    claims = restore_claims(entries, master)

    case claims do
      [] ->
        {:error, :backup_missing}

      [claim | _newer_first] ->
        claim_path = Path.join(backup_directory, claim.name)

        case PrivateTree.regular_private_file(claim_path, stat_fun) do
          :ok ->
            {:ok, %{backup_path: nil, backup_name: claim.backup_name, source_path: claim_path}}

          {:error, _reason} ->
            {:error, :backup_failed}
        end
    end
  end

  defp restore_claims(entries, master) do
    entries
    |> Enum.flat_map(fn entry ->
      case restore_claim_parts(entry, master) do
        nil -> []
        parts -> [%{name: entry, backup_name: parts.backup_name, sort_key: parts.sort_key}]
      end
    end)
    |> Enum.sort_by(& &1.sort_key, :desc)
  end

  defp existing_backup_directory(path, stat_fun) do
    case stat_fun.(path) do
      {:error, :enoent} ->
        {:error, :backup_missing}

      {:ok, %File.Stat{type: :directory}} ->
        validate_backup_directory(path, stat_fun)

      _invalid_stat ->
        {:error, :backup_failed}
    end
  end

  defp backup_entries(path) do
    case File.ls(path) do
      {:ok, entries} -> {:ok, entries}
      {:error, _reason} -> {:error, :backup_failed}
    end
  end

  defp backup_candidates(entries, master) do
    entries
    |> Enum.filter(&backup_candidate?(&1, master))
    |> Enum.sort(:desc)
  end

  # A candidate belongs to the exact master stem and extension, carries the
  # strict creation timestamp the sweeper understands and has a valid date.
  # Everything after the exact stem prefix must be one backup suffix: the
  # pattern itself is deliberately legal inside a book title, so a longer
  # overlapping stem is never this master's backup.
  defp backup_candidate?(name, master) do
    case backup_suffix(name, master) do
      nil ->
        false

      suffix ->
        is_integer(backup_creation_posix(name)) and backup_suffix?(suffix, Path.extname(master))
    end
  end

  defp backup_suffix(name, master) do
    extension = Path.extname(master)
    stem = String.replace_suffix(master, extension, "")
    prefix = stem <> ".pre-chapters-"

    if String.starts_with?(name, prefix) do
      suffix = String.replace_prefix(name, prefix, "")
      if backup_suffix?(suffix, extension), do: suffix, else: nil
    else
      nil
    end
  end

  # A claim names the creation time of the claim itself and the backup whose
  # inode it preserves. The strict backup timestamp inside it must belong to
  # this exact master's stem and extension; everything else is foreign noise.
  defp restore_claim_parts(name, master) do
    extension = Path.extname(master)
    stem = String.replace_suffix(master, extension, "")

    case Regex.run(@restore_claim_name, name) do
      [_match, claim_timestamp, backup_timestamp, claim_extension] ->
        suffix = backup_timestamp <> "." <> claim_extension
        backup_name = stem <> ".pre-chapters-" <> suffix

        if "." <> claim_extension == extension and backup_suffix?(suffix, extension) and
             is_integer(backup_creation_posix(backup_name)) and
             is_integer(claim_creation_posix(name)) do
          %{backup_name: backup_name, sort_key: claim_timestamp <> "-" <> backup_timestamp}
        else
          nil
        end

      _no_match ->
        nil
    end
  end

  defp backup_suffix?(suffix, extension) do
    Regex.match?(~r/^\d{8}T\d{6}Z-\d{6}\.(?:mp3|m4a)$/, suffix) and
      String.ends_with?(suffix, extension)
  end

  # Every live restore attempt links its own freshly dated claim before
  # verification begins. The link shares the original inode, so the monthly
  # sweep can unlink the expired backup name during even the longest probe
  # without destroying the original the accepted restore is using. An older
  # claim is only a source for this fresh link, never the live claim itself:
  # its creation time may already be old enough for the sweep. Verification
  # and the atomic rename both use the fresh claim; the backup name itself is
  # consumed after the rename. Claims of interrupted attempts are never
  # unlinked by another live restore — there is no filesystem coordination
  # that could prove one is not in use — so the sweep remains their safe
  # cleanup once their own creation time passes the temporary-file cutoff. No
  # copy and no backup of the chaptered file is made.
  defp fresh_restore_claim(reference, opts, stat_fun) do
    do_fresh_restore_claim(reference, opts, stat_fun, 2)
  end

  defp do_fresh_restore_claim(reference, opts, stat_fun, attempts_left) do
    with {:ok, parts} <- restore_parts(reference, opts, stat_fun) do
      claim_from_parts(reference, parts, opts, stat_fun, attempts_left)
    end
  end

  defp claim_from_parts(reference, parts, opts, stat_fun, attempts_left) do
    case link_fresh_claim(parts, opts, 0) do
      {:ok, claim_path} ->
        {:ok, parts, claim_path}

      {:error, :source_missing} when attempts_left > 0 ->
        do_fresh_restore_claim(reference, opts, stat_fun, attempts_left - 1)

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp link_fresh_claim(_parts, _opts, 3), do: {:error, :restore_failed}

  defp link_fresh_claim(%{source_path: source_path} = parts, opts, attempt)
       when is_binary(source_path) do
    claim_path = new_claim_path(parts)
    before_claim_link(opts, source_path, claim_path)

    case File.ln(source_path, claim_path) do
      :ok ->
        {:ok, claim_path}

      {:error, :eexist} ->
        link_fresh_claim(parts, opts, attempt + 1)

      {:error, :enoent} ->
        {:error, :source_missing}

      {:error, _reason} ->
        {:error, :restore_failed}
    end
  end

  defp link_fresh_claim(_parts, _opts, _attempt), do: {:error, :backup_missing}

  # The hook is an internal test seam for the unavoidable selection-to-link
  # filesystem race. Production never supplies it. When the sweep wins that
  # race the link answers `:enoent`, the source is resolved again, and only a
  # source that still exists can be claimed.
  defp before_claim_link(opts, source_path, claim_path) do
    case Keyword.get(opts, :before_claim_link) do
      fun when is_function(fun, 2) -> fun.(source_path, claim_path)
      _none -> :ok
    end
  end

  defp new_claim_path(parts) do
    suffix = backup_suffix(parts.backup_name, parts.master)

    [_match, backup_timestamp, claim_extension] =
      Regex.run(~r/^(\d{8}T\d{6}Z-\d{6})\.(mp3|m4a)$/, suffix)

    now = DateTime.utc_now()
    {microseconds, _precision} = now.microsecond
    microsecond = microseconds |> Integer.to_string() |> String.pad_leading(6, "0")
    claim_timestamp = Calendar.strftime(now, "%Y%m%dT%H%M%SZ")

    name =
      ".restore-" <>
        claim_timestamp <> "-" <> microsecond <> "-" <> backup_timestamp <> "." <> claim_extension

    Path.join([parts.book_path, @backup_directory, name])
  end

  # The claim passed here is already fresh. Verification and the rename use
  # exactly that link; no older claim is reused underneath it.
  defp restore_verified(parts, claim_path, verify, stat_fun, sync_fun) do
    backup_directory = Path.join(parts.book_path, @backup_directory)

    with :ok <- verify_backup(verify, claim_path),
         :ok <- PrivateTree.regular_private_file(claim_path, stat_fun),
         :ok <- PrivateTree.sync_file(claim_path),
         :ok <- PrivateTree.sync_directory_check(sync_fun, backup_directory),
         :ok <- PrivateTree.sync_directory_check(sync_fun, parts.book_path) do
      case rename_replacement(claim_path, parts.master_path) do
        :ok ->
          consume_backup(parts.backup_path)
          consume_restore_claims(parts, backup_directory)

          sync_restored_directories(
            sync_fun,
            parts.book_path,
            backup_directory,
            parts.directory,
            parts.backup_name
          )

        {:error, :replace_failed} ->
          restore_replace_failure(claim_path)
      end
    else
      {:error, reason} when is_atom(reason) -> {:error, reason}
    end
  end

  # Consumption is deliberately after the atomic rename. Only then are the
  # strict backup name and every claim of that backup inert duplicate names:
  # the queue permits one restore job for the book, and a racing acceptance
  # that linked a claim before seeing that job can never enqueue another one.
  # If removal itself fails the duplicate name is inert expiry state, not a
  # partially restored master; the sweep can remove it later.
  defp consume_backup(nil), do: :ok

  defp consume_backup(backup_path) when is_binary(backup_path) do
    File.rm(backup_path)
    :ok
  end

  defp consume_restore_claims(parts, backup_directory) do
    with {:ok, entries} <- File.ls(backup_directory) do
      entries
      |> restore_claims(parts.master)
      |> Enum.filter(&(&1.backup_name == parts.backup_name))
      |> Enum.each(fn claim ->
        backup_directory |> Path.join(claim.name) |> File.rm()
      end)
    end

    :ok
  end

  # A missing claim after the rename failure means the original is gone too:
  # the permanent no-backup truth. Any other failure is retriable.
  defp restore_replace_failure(claim_path) do
    case File.lstat(claim_path) do
      {:error, :enoent} -> {:error, :backup_missing}
      _present_or_other_error -> {:error, :replace_failed}
    end
  end

  defp verify_backup(verify, backup_path) do
    case verify.(backup_path) do
      :ok -> :ok
      {:error, reason} when is_atom(reason) -> {:error, reason}
      _invalid_result -> {:error, :restore_failed}
    end
  end

  # Either post-rename sync failure means the restore already happened. The
  # caller must probe the master instead of treating the book as unchanged,
  # exactly like the post-replacement failure of a chapter write.
  defp sync_restored_directories(sync_fun, book_path, backup_directory, directory, backup_name) do
    with :ok <- PrivateTree.sync_directory_check(sync_fun, book_path),
         :ok <- PrivateTree.sync_directory_check(sync_fun, backup_directory) do
      {:ok, %{restored_backup_path: directory <> "/" <> @backup_directory <> "/" <> backup_name}}
    else
      {:error, _reason} -> {:error, :post_replace_sync_failed}
    end
  end

  defp restore_reason(reason)
       when reason in [
              :invalid_reference,
              :not_owned,
              :unsafe_directory,
              :unsafe_file,
              :unsafe_storage_root,
              :master_missing,
              :storage_not_configured,
              :backup_missing,
              :backup_failed,
              :restore_failed
            ],
       do: reason

  defp restore_reason(_reason), do: :restore_failed

  # A rename within one filesystem atomically replaces the target path, so
  # the target path is never missing. The temporary and the target share
  # the book's filesystem by construction: a master replacement renames a
  # sibling over the master, a candidate replacement renames the book-level
  # temporary over the candidate inside its attempt directory.
  defp rename_replacement(temporary, target_path) do
    case File.rename(temporary, target_path) do
      :ok -> :ok
      {:error, _reason} -> {:error, :replace_failed}
    end
  end

  defp replacement_reason(reason)
       when reason in [
              :invalid_reference,
              :not_owned,
              :unsafe_directory,
              :unsafe_file,
              :unsafe_storage_root,
              :master_missing,
              :storage_not_configured,
              :sync_failed,
              :backup_failed,
              :replace_failed
            ],
       do: reason

  defp replacement_reason(_reason), do: :replacement_failed

  # The backup name carries its creation time in UTC; an unparseable or
  # invalid date is never a removal candidate.
  def backup_creation_posix(name), do: creation_posix(@backup_file_name, name)

  # A claim carries its own creation time because the hard link shares the
  # original file's modification time. The backup timestamp inside the claim
  # says which backup it preserves, never how long the claim has protected it.
  def claim_creation_posix(name) do
    case Regex.run(@restore_claim_name, name) do
      [_match, claim_timestamp | _rest] -> compact_timestamp_posix(claim_timestamp)
      _no_match -> nil
    end
  end

  defp compact_timestamp_posix(timestamp) do
    case Regex.run(~r/^(\d{4})(\d{2})(\d{2})T(\d{2})(\d{2})(\d{2})Z$/, timestamp) do
      [_match, year, month, day, hour, minute, second] ->
        [year, month, day, hour, minute, second]
        |> Enum.map(&String.to_integer/1)
        |> valid_backup_datetime()

      _no_match ->
        nil
    end
  end

  def view_creation_posix(name), do: creation_posix(@stable_view_name, name)

  defp creation_posix(pattern, name) do
    case Regex.run(pattern, name) do
      [_match, year, month, day, hour, minute, second] ->
        [year, month, day, hour, minute, second]
        |> Enum.map(&String.to_integer/1)
        |> valid_backup_datetime()

      _no_match ->
        nil
    end
  end

  defp valid_backup_datetime([year, month, day, hour, minute, second]) do
    with {:ok, date} <- Date.new(year, month, day),
         {:ok, time} <- Time.new(hour, minute, second),
         {:ok, naive} <- NaiveDateTime.new(date, time) do
      NaiveDateTime.diff(naive, ~N[1970-01-01 00:00:00])
    else
      _invalid_datetime -> nil
    end
  end

  # The view exists only inside the bracket: the link is created, the book
  # directory is synced so the name is durable before anything reads it,
  # and the callback consumes it. A link or sync failure never hands out a
  # view, and a link created before the failed sync is removed again —
  # acquisition failed, so nothing may leak outside the bracket.
  defp acquire_stable_view(master_path, book_path, view_use, sync_fun) do
    case link_stable_view(master_path, book_path, 0) do
      {:ok, view_path} ->
        case PrivateTree.sync_directory_check(sync_fun, book_path) do
          :ok ->
            consume_stable_view(view_path, view_use)

          {:error, _reason} ->
            release_stable_view(view_path)
            {:error, :view_failed}
        end

      {:error, reason} ->
        {:error, view_reason(reason)}
    end
  end

  # The view is one exclusive hard link of the master inside the master's
  # own book directory — the same filesystem by construction — so it can
  # never overwrite anything and a uuid collision is a bounded retry, never
  # a failure mode of its own.
  defp link_stable_view(_master_path, _book_path, 3), do: {:error, :view_failed}

  defp link_stable_view(master_path, book_path, attempt) do
    view_path = Path.join(book_path, stable_view_name())

    case File.ln(master_path, view_path) do
      :ok -> {:ok, view_path}
      {:error, :eexist} -> link_stable_view(master_path, book_path, attempt + 1)
      {:error, _reason} -> {:error, :view_failed}
    end
  end

  # The strict name carries its creation time because the link shares the
  # master's inode: the inode's modification time is the master's age,
  # never the view's, so the name is the only durable record of when the
  # view was created.
  defp stable_view_name do
    timestamp = Calendar.strftime(DateTime.utc_now(), "%Y%m%dT%H%M%SZ")
    ".stable-view-" <> timestamp <> "-" <> Ash.UUIDv7.generate()
  end

  # The release is not optional and not the caller's: exactly the one name
  # the operation created is removed after the callback returns or raises.
  defp consume_stable_view(view_path, view_use) do
    view_use.(view_path)
  after
    release_stable_view(view_path)
  end

  # Release is best-effort: a vanished name is not an error, and a release
  # failure never changes the callback's result. A name leaked by a hard
  # kill is one extra private name for the master's inode, and the sweep
  # removes it once the creation time in its strict name is a full day old.
  defp release_stable_view(view_path) do
    File.rm(view_path)
    :ok
  end

  defp view_reason(:not_owned), do: :not_owned
  defp view_reason(:unsafe_storage_root), do: :unsafe_storage_root
  defp view_reason(:master_missing), do: :master_missing
  defp view_reason(:unsafe_file), do: :unsafe_file
  defp view_reason(:view_failed), do: :view_failed
  defp view_reason(_reason), do: :invalid_reference
end
