defmodule SoundShelf.Storage do
  @moduledoc """
  Owns durable local recording reservations beneath a private storage root.

  References contain only server-generated identity and relative paths. Resolve
  them against the current root and revalidate the private owner marker before
  accessing the source.

  Candidate preparation happens in a private, exclusively created attempt
  directory beneath the same owned reservation. The attempt holds one fixed
  candidate path — candidate.mp3 for an MP3 source, candidate.m4a for M4A —
  that starts absent, so an encoder can refuse to overwrite. Ordinary cleanup
  removes only that candidate and its empty attempt directory; the source is
  never removed here.

  Publication turns one verified candidate into the book's master. The master
  name is derived from the book's immutable title and the source codec, and it
  stays inside the already reserved directory, so a rerun always looks for the
  same name. The master is published with an exclusive hard link: an existing
  master is never overwritten, and the published master and the candidate share
  one inode.
  """

  alias SoundShelf.Audio
  alias SoundShelf.Storage.CandidateAttempt
  alias SoundShelf.Storage.Cover
  alias SoundShelf.Storage.Master
  alias SoundShelf.Storage.Source
  alias SoundShelf.Storage.SourceAttempt

  require Logger

  @owner_file ".sound-shelf-owner"
  @max_component_bytes 180
  @max_relative_bytes 1024
  @default_limit 1_073_741_824
  @copy_chunk_bytes 65_536
  @attempt_prefix ".attempt-"
  @source_prefix ".source-"
  @max_name_bytes 255
  @attempt_attempts 5
  @attempt_name ~r/^\.attempt-[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/
  @source_name ~r/^\.source-[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/
  @backup_file_name ~r/^.+\.pre-chapters-(\d{4})(\d{2})(\d{2})T(\d{2})(\d{2})(\d{2})Z-\d{6}\.(?:mp3|m4a)$/
  @restore_claim_name ~r/^\.restore-(\d{8}T\d{6}Z)(?:-\d{6})?-(\d{8}T\d{6}Z-\d{6})\.(mp3|m4a)$/
  @stable_view_name ~r/^\.stable-view-(\d{4})(\d{2})(\d{2})T(\d{2})(\d{2})(\d{2})Z-[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/
  @replacement_temp_name ~r/^\.replace-[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}\.(mp3|m4a)(\.ffmeta)?$/
  @backup_directory ".pre-chapters"
  @backup_max_age_seconds 30 * 86_400
  @temp_max_age_seconds 86_400
  @replacement_in_progress ".replace-in-progress"

  @doc "Reserves a private audiobook directory before a source format is known."
  def reserve_audiobook(metadata, opts \\ [])

  def reserve_audiobook(%{author: author, title: title}, opts) do
    stat_fun = stat_fun(opts)

    with {:ok, root, _limit} <- options(opts),
         {:ok, author, title} <- labels(author, title, ""),
         :ok <- ensure_root(root, stat_fun),
         {:ok, reserved} <- reserve(root, author, title, stat_fun) do
      {:ok, reserved.reference}
    else
      {:error, reason} -> {:error, safe_reason(reason)}
      _unexpected_result -> {:error, :staging_failed}
    end
  end

  def reserve_audiobook(_metadata, _opts), do: {:error, :invalid_metadata_labels}

  @doc "Discards only an owned, otherwise-empty reservation."
  def discard_reservation(reservation, opts \\ []) do
    stat_fun = stat_fun(opts)

    with {:ok, root} <- storage_root(opts),
         {:ok, identity, directory} <- reservation_parts(reservation),
         :ok <- validate_root(root, stat_fun) do
      book_path = Path.join(root, directory)
      discard_empty_book(book_path, identity, directory, stat_fun)
    else
      _invalid_result -> {:error, :not_owned}
    end
  end

  @doc "Allocates a private source-attempt directory beneath an owned reservation."
  @spec allocate_source_attempt(map(), keyword()) ::
          {:ok, SourceAttempt.t()} | {:error, atom()}
  def allocate_source_attempt(reservation, opts \\ []) do
    stat_fun = stat_fun(opts)
    chmod_fun = Keyword.get(opts, :source_chmod_fun, &File.chmod/2)

    with {:ok, root} <- storage_root(opts),
         {:ok, identity, directory} <- reservation_parts(reservation),
         :ok <- validate_root(root, stat_fun),
         book_path = Path.join(root, directory),
         :ok <- validate_owned_book(book_path, identity, directory, stat_fun),
         {:ok, name, attempt_path} <- create_source_directory(book_path, 0, chmod_fun),
         :ok <- sync_source_allocation(attempt_path, book_path) do
      {:ok,
       %SourceAttempt{
         audiobook_id: identity,
         storage_directory: directory,
         source_directory: directory <> "/" <> name,
         absolute_directory: attempt_path
       }}
    end
  end

  @doc "Validates and completes a fixed-name MP3 or M4A source attempt."
  @spec finish_source_attempt(SourceAttempt.t(), atom(), keyword()) ::
          {:ok, Source.t()} | {:error, atom()}
  def finish_source_attempt(attempt, format, opts \\ []) do
    stat_fun = stat_fun(opts)
    sync_fun = Keyword.get(opts, :sync_directory_fun, &sync_directory/1)

    with {:ok, extension} <- source_extension(format),
         {:ok, root} <- storage_root(opts),
         {:ok, identity, directory, name} <- source_attempt_parts(attempt),
         :ok <- validate_root(root, stat_fun),
         book_path = Path.join(root, directory),
         :ok <- validate_owned_book(book_path, identity, directory, stat_fun),
         attempt_path = Path.join(root, directory <> "/" <> name),
         :ok <- verify_private_directory(attempt_path, stat_fun),
         source = Path.join(attempt_path, "source." <> extension),
         :ok <- trusted_regular_file(source, stat_fun),
         :ok <- File.chmod(source, 0o600),
         :ok <- regular_private_file(source, stat_fun),
         {:ok, media} <- Audio.probe(source, Keyword.get(opts, :probe, [])),
         :ok <- validate_source_media(media, format),
         :ok <- sync_file(source),
         :ok <- sync_directory_check(sync_fun, attempt_path) do
      {:ok,
       %Source{
         audiobook_id: identity,
         storage_directory: directory,
         source_path: directory <> "/" <> name <> "/source." <> extension
       }}
    end
  end

  @doc "Resolves and revalidates an owned local source under the supplied root."
  @spec resolve_source(Source.t(), keyword()) :: {:ok, String.t()} | {:error, atom()}
  def resolve_source(reference, opts \\ []) do
    stat_fun = stat_fun(opts)

    with {:ok, root} <- storage_root(opts),
         {:ok, identity, directory, name, extension} <- source_reference_parts(reference),
         :ok <- validate_root(root, stat_fun),
         book_path = Path.join(root, directory),
         :ok <- validate_owned_book(book_path, identity, directory, stat_fun),
         attempt_path = Path.join(root, directory <> "/" <> name),
         :ok <- verify_private_directory(attempt_path, stat_fun),
         source = Path.join(attempt_path, "source." <> extension),
         :ok <- regular_private_file(source, stat_fun) do
      {:ok, source}
    else
      _invalid_result -> {:error, :invalid_reference}
    end
  end

  @doc """
  Removes only the declared source and its now-empty attempt directory.

  The target is either a finished source reference (`Source.t()`) or an
  unfinished allocation (`SourceAttempt.t()`). Both are revalidated against
  the owned reservation before anything is removed.
  """
  @spec discard_source_attempt(Source.t() | SourceAttempt.t(), atom(), keyword()) ::
          :ok | {:error, atom()}
  def discard_source_attempt(attempt, format, opts \\ []) do
    stat_fun = stat_fun(opts)

    with {:ok, extension} <- source_extension(format),
         {:ok, root} <- storage_root(opts),
         {:ok, identity, directory, name} <- source_cleanup_parts(attempt, extension),
         :ok <- validate_root(root, stat_fun),
         book_path = Path.join(root, directory),
         :ok <- validate_owned_book(book_path, identity, directory, stat_fun),
         attempt_path = Path.join(root, directory <> "/" <> name),
         :ok <- verify_attempt_directory(attempt_path, stat_fun),
         :ok <- remove_known_file(Path.join(attempt_path, "source." <> extension), stat_fun) do
      remove_attempt_directory(attempt_path, book_path)
    end
  end

  def stage_upload(upload, metadata, opts \\ [])

  def stage_upload(%{path: input, filename: filename}, %{author: author, title: title}, opts) do
    stat_fun = stat_fun(opts)

    with {:ok, root, limit} <- options(opts),
         {:ok, format} <- submitted_format(filename),
         {:ok, input} <- validate_input(input, stat_fun),
         {:ok, author, title} <- labels(author, title, format.extension),
         :ok <- ensure_root(root, stat_fun),
         {:ok, reservation} <- reserve(root, author, title, stat_fun) do
      stage_reserved(input, reservation, format, limit, opts, stat_fun)
    else
      {:error, reason} -> {:error, safe_reason(reason)}
      _unexpected_result -> {:error, :staging_failed}
    end
  end

  def stage_upload(_upload, _metadata, _opts), do: {:error, :invalid_upload}

  @doc """
  Allocates a private, exclusively created attempt directory beneath the owned
  reservation and returns its fixed, absent candidate path.

  The returned `CandidateAttempt` carries the validated source reference
  under `:source`, the relative attempt directory and candidate reference,
  and the absolute candidate path for the encoder. The fixed candidate name
  keeps the source's format: candidate.mp3 or candidate.m4a. No
  caller-supplied output path or flag is accepted.
  """
  @spec allocate_candidate_attempt(Source.t(), keyword()) ::
          {:ok, CandidateAttempt.t()} | {:error, atom()}
  def allocate_candidate_attempt(reference, opts \\ []) do
    stat_fun = stat_fun(opts)

    with {:ok, root} <- storage_root(opts),
         {:ok, identity, directory, _name, extension} <- source_reference_parts(reference),
         :ok <- validate_root(root, stat_fun),
         book_path = Path.join(root, directory),
         :ok <- validate_owned_book(book_path, identity, directory, stat_fun),
         basename = candidate_basename(extension),
         {:ok, name, attempt_path} <- open_attempt(book_path, basename, stat_fun) do
      {:ok,
       %CandidateAttempt{
         source: reference,
         attempt_directory: directory <> "/" <> name,
         candidate_path: Path.join(attempt_path, basename),
         candidate_reference: directory <> "/" <> name <> "/" <> basename
       }}
    end
  end

  @doc """
  Removes only this attempt's known candidate and its empty attempt directory.

  The `CandidateAttempt` carries the validated source under `:source` and the
  relative attempt directory under `:attempt_directory`. Unexpected files are
  left alone and keep the attempt directory in place. The source and every
  other reservation are never touched. The result is a safe reason, so a
  caller can keep its primary error when cleanup fails.
  """
  @spec discard_candidate_attempt(CandidateAttempt.t(), keyword()) ::
          :ok | {:error, atom()}
  def discard_candidate_attempt(attempt, opts \\ []) do
    stat_fun = stat_fun(opts)

    with {:ok, root} <- storage_root(opts),
         {:ok, identity, directory, _source_name, extension} <-
           candidate_source(attempt),
         {:ok, name} <- attempt_name(directory, attempt),
         :ok <- validate_root(root, stat_fun),
         book_path = Path.join(root, directory),
         :ok <- validate_owned_book(book_path, identity, directory, stat_fun),
         attempt_path = Path.join(root, directory <> "/" <> name),
         :ok <- verify_attempt_directory(attempt_path, stat_fun),
         :ok <-
           remove_known_file(Path.join(attempt_path, candidate_basename(extension)), stat_fun) do
      remove_attempt_directory(attempt_path, book_path)
    end
  end

  @doc """
  Returns the book's deterministic master path for its title and source codec.

  The path is relative to the storage root and stays inside the already
  reserved directory. It does not depend on the master existing, so a rerun
  can look for the expected master before anything was published.
  """
  @spec expected_master_path(Source.t(), String.t()) ::
          {:ok, String.t()} | {:error, atom()}
  def expected_master_path(reference, title) do
    with {:ok, _identity, directory, _name, extension} <- source_reference_parts(reference),
         {:ok, master} <- master_basename(title, extension) do
      {:ok, directory <> "/" <> master}
    else
      _invalid_result -> {:error, :invalid_reference}
    end
  end

  @doc """
  Publishes a verified candidate as the book's owned master.

  The `CandidateAttempt` carries the validated source under `:source` and the
  relative candidate reference under `:candidate_reference`. The absolute
  candidate path is never taken from the caller.

  The candidate is validated as an owned, private regular file in a generated
  attempt directory before it is linked, and the published file and its
  directory are synced afterwards. The master name comes from the book's
  immutable title and the source codec, so the same name is derived on every
  attempt.

  The publication is an exclusive hard link, so an existing master is never
  overwritten and the master and the candidate share one inode. An existing
  master returns `{:error, :master_exists}`, which the caller verifies and
  reuses instead of publishing again. A failed sync keeps the linked master,
  so a later attempt can verify it.

  The candidate link is removed by the ordinary targeted cleanup, never here.
  """
  @spec publish_master(CandidateAttempt.t(), String.t(), keyword()) ::
          {:ok, map()} | {:error, atom()}
  def publish_master(reference, title, opts \\ []) do
    stat_fun = stat_fun(opts)
    sync_fun = Keyword.get(opts, :sync_directory_fun, &sync_directory/1)

    with {:ok, root} <- storage_root(opts),
         {:ok, identity, directory, extension} <- publication_parts(reference),
         {:ok, name} <- candidate_attempt_name(directory, extension, reference),
         :ok <- validate_root(root, stat_fun) do
      link_master(root, identity, directory, extension, name, title, stat_fun, sync_fun)
    else
      {:error, reason} -> {:error, publication_reason(reason)}
    end
  end

  @doc """
  Replaces the book's owned master with a caller-produced replacement, keeping
  the untouched original as a private backup inside the book's `.pre-chapters`
  directory.

  The reference is the book's owned master reference, revalidated against the
  owned marker before anything is written. The replacement itself is produced
  by the trusted per-call callback: the operation allocates one private,
  absent sibling temporary path inside the reserved directory and passes it to
  the callback, which produces and verifies its candidate there and returns
  `:ok` or `{:error, reason}`. The callback is application code supplied per
  call; it is never a client value.

  A callback error or an invalid callback result removes the temporary and
  leaves the master byte-identical. After a successful callback the
  replacement is validated as an owned private regular file, synced, and only
  then does the replace begin: the master is hard-linked to a private backup
  named `<stem>.pre-chapters-<timestamp><ext>` inside the book's own
  `.pre-chapters` directory — an unambiguous namespace no book title can
  collide with — the backup's directory and the book directory are synced so
  the backup name is durable, and only then is the temporary atomically
  renamed over the master path, so the master path is never missing. The
  backup shares the original master's inode, so it keeps the untouched
  original bytes no matter what happens to the master path afterwards.

  A failure before the rename removes the backup link again, so a
  never-replaced master keeps no orphan backup. The book directory is synced
  once more after the rename; a failure of that final sync is the distinct
  `:post_replace_sync_failed` error, because the replacement already
  happened — the caller must probe the master instead of treating the book
  as unchanged.

  The result carries the backup's owned relative path under `:backup_path`.
  """
  @spec replace_master(Master.t(), (String.t() -> :ok | {:error, atom()}), keyword()) ::
          {:ok, map()} | {:error, atom()}
  def replace_master(reference, produce, opts \\ [])

  def replace_master(reference, produce, opts) when is_function(produce, 1) do
    stat_fun = stat_fun(opts)
    sync_fun = Keyword.get(opts, :sync_directory_fun, &sync_directory/1)

    with {:ok, root} <- storage_root(opts),
         {:ok, identity, directory} <- reservation_parts(reference),
         {:ok, master} <- master_reference_parts(reference, directory),
         :ok <- validate_root(root, stat_fun),
         book_path = Path.join(root, directory),
         :ok <- validate_owned_book(book_path, identity, directory, stat_fun),
         master_path = Path.join(book_path, master),
         {:ok, ^master_path} <- resolve_master_file(master_path, stat_fun),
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

  @doc """
  Replaces the candidate of one owned candidate attempt with a
  caller-produced replacement.

  The attempt reference is revalidated before anything is written: the
  storage root, the owner marker, the attempt directory as a strict
  generated attempt directory inside the reserved directory, and the
  candidate as a private owned regular file with the strict candidate
  basename for the source codec — candidate.mp3 or candidate.m4a. Nothing
  the caller supplies is a path.

  The replacement itself is produced by the trusted per-call callback. The
  operation writes the book's `.replace-in-progress` liveness marker — the
  same marker a master replacement writes, and a concurrent same-book
  candidate and master replacement is impossible because the candidate is
  pre-publication — then allocates one private, absent temporary inside
  the book directory. The temporary keeps the candidate's
  extension and the same strict replacement grammar a master replacement
  uses, so the sweep covers it with no rule of its own. The callback
  receives the validated absolute candidate path and the temporary path
  inside the protected window, produces its replacement at the temporary
  and verifies it there, and returns `:ok` or `{:error, reason}`. The
  callback is application code supplied per call; it is never a client
  value.

  There is no backup: the candidate is pre-publication, a corrupt outcome
  fails the publish verification and the job prepares again from the
  source, so nothing is worth preserving. A callback error or an invalid
  callback result removes the temporary and leaves the candidate
  byte-identical. After a successful callback the replacement is validated
  as an owned private regular file, synced, and atomically renamed over the
  candidate path — one filesystem, so the candidate path is never missing.
  The attempt directory and the book directory are synced after the rename;
  a failure of either is the distinct `:post_replace_sync_failed` error,
  because the replacement already happened — the caller must treat the
  candidate as changed.

  The temporary and the marker are removed on every ordinary return. The
  result is plain `:ok`: the candidate identity is unchanged by
  construction.
  """
  @spec replace_candidate(
          CandidateAttempt.t(),
          (String.t(), String.t() -> :ok | {:error, atom()}),
          keyword()
        ) :: :ok | {:error, atom()}
  def replace_candidate(attempt, produce, opts \\ [])

  def replace_candidate(attempt, produce, opts) when is_function(produce, 2) do
    stat_fun = stat_fun(opts)
    sync_fun = Keyword.get(opts, :sync_directory_fun, &sync_directory/1)

    with {:ok, root} <- storage_root(opts),
         {:ok, identity, directory, extension} <- publication_parts(attempt),
         {:ok, name} <- candidate_attempt_name(directory, extension, attempt),
         :ok <- validate_root(root, stat_fun),
         book_path = Path.join(root, directory),
         :ok <- validate_owned_book(book_path, identity, directory, stat_fun),
         attempt_path = Path.join(root, directory <> "/" <> name),
         :ok <- verify_private_directory(attempt_path, stat_fun),
         basename = candidate_basename(extension),
         candidate = Path.join(attempt_path, basename),
         :ok <- regular_private_file(candidate, stat_fun),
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

  @doc """
  Claims the newest chapter backup of one owned master for an accepted restore.

  The claim is a fresh private hard link inside the book's `.pre-chapters`
  namespace. It shares the original inode, so once this call succeeds the
  monthly sweep can remove an expired backup name without destroying the
  original the accepted restore is using. The claim is created before the
  restore job is reported as started; no path, backup or claim of the caller
  is accepted.

  The result carries the absolute claim path for trusted internal callers.
  It is not a durable reference: the worker makes its own fresh claim for
  every restore attempt and the sweep removes abandoned claims once their
  own creation is a full day old.
  """
  @spec claim_chapter_backup(Master.t(), keyword()) :: {:ok, map()} | {:error, atom()}
  def claim_chapter_backup(reference, opts \\ []) do
    stat_fun = stat_fun(opts)

    case fresh_restore_claim(reference, opts, stat_fun) do
      {:ok, _parts, claim_path} -> {:ok, %{claim_path: claim_path}}
      {:error, reason} -> {:error, restore_reason(reason)}
    end
  end

  @doc """
  Restores the newest chapter backup of one owned master.

  The backup is chosen inside the book's `.pre-chapters` namespace by the
  strict backup name of the master itself. It must be a private owned regular
  file, and the caller's verification callback must accept it before anything
  is replaced. The backup is then atomically renamed over the master path:
  before the rename the chaptered master stays intact, after it the restored
  master is in place and the backup name is consumed. No backup of the
  chaptered file is kept; its chapters can always be written again from the
  marks that produced them.

  Before verification the restore links its own freshly dated private hard
  link in the same namespace. That fresh claim is what verification and the
  rename use, so an expired backup name can be swept during the longest
  verification without destroying the original the accepted restore is
  using. An older claim is never reused as the live claim; it is only a
  source for the fresh link. A crashed attempt leaves its private hard link
  behind, a retry links a fresh claim through it, and the sweep removes an
  abandoned claim once its own creation is a full day old.

  The replacement uses the same ownership validation, file sync, directory
  sync and atomic rename discipline as `replace_master/3`. A failure before
  the rename leaves the chaptered master untouched. A failed sync after the
  rename is the distinct `:post_replace_sync_failed` error, because the
  restore already happened and the caller must probe the master instead of
  treating the book as unchanged.

  The result carries the consumed backup's owned relative path under
  `:restored_backup_path`.
  """
  @spec restore_master_backup(Master.t(), (String.t() -> :ok | {:error, atom()}), keyword()) ::
          {:ok, map()} | {:error, atom()}
  def restore_master_backup(reference, verify, opts \\ [])

  def restore_master_backup(reference, verify, opts) when is_function(verify, 1) do
    stat_fun = stat_fun(opts)

    case fresh_restore_claim(reference, opts, stat_fun) do
      {:ok, parts, claim_path} ->
        restore_verified(
          parts,
          claim_path,
          verify,
          stat_fun,
          Keyword.get(opts, :sync_directory_fun, &sync_directory/1)
        )

      {:error, reason} ->
        {:error, restore_reason(reason)}
    end
  end

  def restore_master_backup(_reference, _verify, _opts), do: {:error, :invalid_reference}

  @doc """
  Resolves the newest chapter-backup source of one owned master without changing it.

  The source is the strict backup when one remains, or the newest valid
  restore claim preserving that backup's inode. The resolution applies the
  same ownership, strict-name and private-file checks as the restore. It is
  the availability signal of the restore action,
  never proof that a later restore will still find the backup: the sweep or a
  concurrent restore can remove it between the two calls.
  """
  @spec resolve_chapter_backup(Master.t(), keyword()) :: {:ok, String.t()} | {:error, atom()}
  def resolve_chapter_backup(reference, opts \\ []) do
    case restore_parts(reference, opts, stat_fun(opts)) do
      {:ok, %{source_path: source_path}} when is_binary(source_path) -> {:ok, source_path}
      {:error, reason} -> {:error, restore_reason(reason)}
    end
  end

  @doc "Stores a validated supplied cover as an exclusive private file beside the book."
  @spec store_cover(map(), binary(), binary(), keyword()) ::
          {:ok, Cover.t()} | {:error, atom()}
  def store_cover(reference, bytes, content_type, opts \\ [])

  def store_cover(reference, bytes, content_type, opts)
      when is_binary(bytes) and content_type in ["image/jpeg", "image/png"] do
    stat_fun = stat_fun(opts)

    with {:ok, root} <- storage_root(opts),
         {:ok, identity, directory} <- reservation_parts(reference),
         :ok <- validate_root(root, stat_fun),
         book_path = Path.join(root, directory),
         :ok <- validate_owned_book(book_path, identity, directory, stat_fun),
         extension = if(content_type == "image/jpeg", do: "jpg", else: "png"),
         relative = directory <> "/cover." <> extension,
         path = Path.join(root, relative),
         :ok <- publish_cover_exclusive(book_path, path, bytes),
         :ok <- regular_private_file(path, stat_fun),
         :ok <- sync_directory(book_path) do
      {:ok, %Cover{audiobook_id: identity, storage_directory: directory, cover_path: relative}}
    else
      _storage_error -> {:error, :cover_store_failed}
    end
  end

  def store_cover(_reference, _bytes, _content_type, _opts), do: {:error, :cover_store_failed}

  @doc """
  Resolves the book's owned master file.

  The reference carries the owned identity, the reserved directory and the
  stored relative master path. The master must be a private, owned regular
  file inside the reserved directory. A missing master, a foreign directory
  and a symlink are refused with distinct safe reasons.
  """
  @spec resolve_master(Master.t(), keyword()) :: {:ok, String.t()} | {:error, atom()}
  def resolve_master(reference, opts \\ []) do
    stat_fun = stat_fun(opts)

    result =
      with {:ok, root} <- storage_root(opts),
           {:ok, identity, directory} <- reservation_parts(reference),
           {:ok, master} <- master_reference_parts(reference, directory),
           :ok <- validate_root(root, stat_fun),
           book_path = Path.join(root, directory),
           :ok <- validate_owned_book(book_path, identity, directory, stat_fun) do
        resolve_master_file(Path.join(book_path, master), stat_fun)
      end

    case result do
      {:error, reason} -> {:error, master_reason(reason)}
      _resolved -> result
    end
  end

  @doc """
  Hands out one private stable view of the book's owned master for the
  duration of the caller's callback.

  The reference is the book's owned master reference, revalidated on every
  use: the storage root, the owner marker, the reserved directory and the
  master itself as a private owned regular file — exactly the
  `resolve_master/2` validation chain. Nothing the caller supplies is a
  path.

  On success the operation links one private hard link of the master inside
  the master's own book directory under the strict stable-view name
  `.stable-view-<timestamp>-<uuid>`. The grammar is owned by this module
  alone: created here, released here and interpreted here. The name
  carries its creation time because the link shares the master's inode and
  can never carry its own age. The book directory is synced before the
  view is handed out, so the name is durable before anything reads it.

  The link shares the master's inode, so the version it names stays
  readable and byte-stable even when the master path is atomically
  replaced mid-use. Which version the link captures is unspecified under a
  racing replacement; it is always exactly one consistent version.

  The callback's result is returned unchanged, success or error. The
  release is not optional and not the caller's: after the callback returns
  or raises, the operation removes exactly the one name it created.
  Release is best-effort — a vanished name is not an error, and a release
  failure never changes the callback's result. A name leaked by a hard
  kill is one extra private name for the master's inode; the sweep removes
  it once the creation time in its strict name is a full day old.
  """
  @spec with_stable_view(Master.t(), (String.t() -> result), keyword()) ::
          result | {:error, atom()}
        when result: var
  def with_stable_view(reference, view_use, opts \\ [])

  def with_stable_view(reference, view_use, opts) when is_function(view_use, 1) do
    stat_fun = stat_fun(opts)
    sync_fun = Keyword.get(opts, :sync_directory_fun, &sync_directory/1)

    with {:ok, root} <- storage_root(opts),
         {:ok, identity, directory} <- reservation_parts(reference),
         {:ok, master} <- master_reference_parts(reference, directory),
         :ok <- validate_root(root, stat_fun),
         book_path = Path.join(root, directory),
         :ok <- validate_owned_book(book_path, identity, directory, stat_fun),
         master_path = Path.join(book_path, master),
         {:ok, ^master_path} <- resolve_master_file(master_path, stat_fun) do
      acquire_stable_view(master_path, book_path, view_use, sync_fun)
    else
      {:error, reason} -> {:error, view_reason(reason)}
    end
  end

  def with_stable_view(_reference, _view_use, _opts), do: {:error, :invalid_reference}

  @doc "Resolves a book's known private supplied cover without following symlinks."
  @spec resolve_cover(Cover.t(), keyword()) :: {:ok, String.t()} | {:error, atom()}
  def resolve_cover(reference, opts \\ []) do
    stat_fun = stat_fun(opts)

    with {:ok, root} <- storage_root(opts),
         {:ok, identity, directory} <- reservation_parts(reference),
         {:ok, cover_path} <- cover_reference_parts(reference, directory),
         :ok <- validate_root(root, stat_fun),
         book_path = Path.join(root, directory),
         :ok <- validate_owned_book(book_path, identity, directory, stat_fun),
         path = Path.join(root, cover_path),
         :ok <- regular_private_file(path, stat_fun) do
      {:ok, path}
    else
      _invalid -> {:error, :cover_unavailable}
    end
  end

  @doc """
  Removes aged chapter-write artifacts inside owned book directories.

  The sweep walks the storage root exactly two levels deep: author
  directories hold book directories, and anything else — deeper nesting,
  foreign files, symlinks — is never descended into. A book directory is
  swept only when its private owner marker validates against the directory
  itself; every other directory and file stays untouched.

  Inside a swept directory three kinds of artifacts are removed. Chapter
  backups inside the book's `.pre-chapters` namespace — an unambiguous
  location no book title can collide with, so a master is never even a
  candidate — are removed once the creation time in their strict backup
  name is older than thirty days: the age comes from the filename, never
  from the inode, because a hard link shares the original master's inode
  and carries its modification time. Restore claims in the same namespace
  are removed once their own creation time is a full day old; until then
  they are the stable hard links that let an in-flight or retrying restore
  survive the backup name's expiry. Every live attempt refreshes its claim
  first, so a claim old enough for this sweep is cleanup rather than active
  protection. Abandoned replacement temporaries and
  stable views are removed once they are a full day old — temporaries by
  their own modification time, stable views by the creation time in their
  name, since they are hard links too.

  Temporaries are additionally protected by the replacement attempt's own
  liveness: while a fresh `.replace-in-progress` marker exists in the book
  directory, no temporary is touched no matter how aged it looks, because
  the attempt may be suspended rather than dead. A stale marker is removed
  itself — its attempt is long dead — so a leak can never jam the sweep.
  Masters, recent artifacts, foreign files and everything outside an owned
  book directory stay exactly as they are. The result is the number of
  removed files.
  """
  @spec sweep_chapter_backups(keyword()) :: {:ok, non_neg_integer()} | {:error, atom()}
  def sweep_chapter_backups(opts \\ []) do
    stat_fun = stat_fun(opts)
    now_fun = Keyword.get(opts, :now_fun, fn -> System.system_time(:second) end)

    with {:ok, root} <- storage_root(opts) do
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
        case validate_root(root, stat_fun) do
          :ok -> {:ok, sweep_root(root, stat_fun, now_fun)}
          {:error, _reason} -> {:error, :unsafe_storage_root}
        end
    end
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
         :ok <- regular_private_file(temporary, stat_fun),
         :ok <- sync_file(temporary) do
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
      _present_stat -> trusted_regular_file(temporary, stat_fun)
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
        with :ok <- sync_directory_check(sync_fun, attempt_path),
             :ok <- sync_directory_check(sync_fun, book_path) do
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

    with :ok <- sync_directory_check(sync_fun, backup_directory),
         :ok <- sync_directory_check(sync_fun, book_path),
         :ok <- rename_replacement(temporary, master_path) do
      case sync_directory_check(sync_fun, book_path) do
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
        if uid == current_uid() and private_mode?(mode) do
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
    with {:ok, root} <- storage_root(opts),
         {:ok, identity, directory} <- reservation_parts(reference),
         {:ok, master} <- master_reference_parts(reference, directory),
         :ok <- validate_root(root, stat_fun),
         book_path = Path.join(root, directory),
         :ok <- validate_owned_book(book_path, identity, directory, stat_fun),
         master_path = Path.join(book_path, master),
         {:ok, ^master_path} <- resolve_master_file(master_path, stat_fun),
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

    case regular_private_file(backup_path, stat_fun) do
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

        case regular_private_file(claim_path, stat_fun) do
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
         :ok <- regular_private_file(claim_path, stat_fun),
         :ok <- sync_file(claim_path),
         :ok <- sync_directory_check(sync_fun, backup_directory),
         :ok <- sync_directory_check(sync_fun, parts.book_path) do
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
    with :ok <- sync_directory_check(sync_fun, book_path),
         :ok <- sync_directory_check(sync_fun, backup_directory) do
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

  defp cover_reference_parts(%Cover{cover_path: path}, directory)
       when path == directory <> "/cover.jpg" or path == directory <> "/cover.png",
       do: {:ok, path}

  defp cover_reference_parts(_reference, _directory), do: {:error, :invalid_reference}

  defp publish_cover_exclusive(directory, path, bytes) do
    temporary = Path.join(directory, ".cover-" <> Ecto.UUID.generate())

    case File.open(temporary, [:write, :binary, :exclusive]) do
      {:ok, file} ->
        try do
          with :ok <- IO.binwrite(file, bytes),
               :ok <- File.chmod(temporary, 0o600),
               :ok <- :file.sync(file),
               :ok <- File.close(file) do
            File.ln(temporary, path)
          end
        after
          File.close(file)
          File.rm(temporary)
        end

      {:error, _open_error} ->
        {:error, :cover_store_failed}
    end
  end

  # The per-call stat function is an internal test seam; production always uses lstat.
  defp stat_fun(opts), do: Keyword.get(opts, :stat_fun, &File.lstat/1)

  defp options(opts) do
    config = Application.get_env(:sound_shelf, __MODULE__, [])

    limit =
      Keyword.get(opts, :max_upload_bytes, Keyword.get(config, :max_upload_bytes, @default_limit))

    if not is_integer(limit) or limit <= 0 do
      {:error, :invalid_limit}
    else
      case storage_root(opts) do
        {:ok, root} -> {:ok, root, limit}
        error -> error
      end
    end
  end

  defp storage_root(opts) do
    config = Application.get_env(:sound_shelf, __MODULE__, [])
    root = Keyword.get(opts, :root, Keyword.get(config, :root))

    if is_binary(root) and Path.type(root) == :absolute do
      {:ok, Path.expand(root)}
    else
      {:error, :storage_not_configured}
    end
  end

  defp submitted_format(filename) when is_binary(filename) do
    if valid_submitted_filename?(filename) do
      Audio.format_for_path(filename)
    else
      {:error, :invalid_filename}
    end
  end

  defp submitted_format(_filename), do: {:error, :invalid_filename}

  defp valid_submitted_filename?(filename) do
    String.valid?(filename) and filename != "" and
      not String.contains?(filename, ["/", "\\", <<0>>]) and
      not Regex.match?(~r/[\x00-\x1F\x7F]/u, filename) and
      Path.basename(filename) == filename
  end

  defp validate_input(path, stat_fun) when is_binary(path) do
    with true <- Path.type(path) == :absolute,
         :ok <- path |> Path.expand() |> Path.dirname() |> safe_path_components(stat_fun),
         {:ok, %File.Stat{type: :regular, uid: uid}} <- stat_fun.(path),
         true <- uid == current_uid() do
      {:ok, Path.expand(path)}
    else
      _invalid_result -> {:error, :invalid_upload}
    end
  end

  defp validate_input(_path, _stat_fun), do: {:error, :invalid_upload}

  defp labels(author, title, extension) do
    with {:ok, author} <- sanitize_component(author),
         {:ok, title} <- sanitize_component(title),
         true <-
           byte_size(author) + byte_size(title) + byte_size(extension) + 64 <= @max_relative_bytes do
      {:ok, author, title}
    else
      _invalid_result -> {:error, :invalid_metadata_labels}
    end
  end

  defp sanitize_component(value) when is_binary(value) do
    with true <- String.valid?(value),
         normalized when is_binary(normalized) <-
           :unicode.characters_to_nfc_binary(value),
         cleaned <-
           normalized
           |> String.replace(~r/[\\\/\x00-\x1F\x7F]/u, " ")
           |> String.replace(~r/\s+/u, " ")
           |> String.trim()
           |> String.trim_trailing(".")
           |> String.trim_trailing(" "),
         cleaned <- String.replace(cleaned, ~r/^[\s.]+/u, ""),
         true <- cleaned not in ["", ".", "..", @owner_file, ".upload.mp3", ".upload.m4a"],
         clipped <- truncate_utf8(cleaned, @max_component_bytes),
         clipped <- clipped |> String.trim() |> String.trim_trailing("."),
         true <- clipped not in ["", ".", ".."] do
      {:ok, clipped}
    else
      _invalid_result -> {:error, :invalid_metadata_labels}
    end
  end

  defp sanitize_component(_value), do: {:error, :invalid_metadata_labels}

  defp truncate_utf8(value, max_bytes) when byte_size(value) <= max_bytes, do: value

  defp truncate_utf8(value, max_bytes) do
    kept =
      value
      |> String.graphemes()
      |> Enum.reduce_while(0, fn grapheme, size ->
        next = size + byte_size(grapheme)
        if next <= max_bytes, do: {:cont, next}, else: {:halt, size}
      end)

    binary_part(value, 0, kept)
  end

  defp ensure_root(root, stat_fun) do
    case stat_fun.(root) do
      {:ok, %File.Stat{type: :directory}} ->
        validate_root(root, stat_fun)

      {:error, :enoent} ->
        with :ok <- safe_path_components(Path.dirname(root), stat_fun),
             :ok <- File.mkdir_p(root),
             :ok <- File.chmod(root, 0o700),
             :ok <- validate_root(root, stat_fun) do
          sync_directory(Path.dirname(root))
        end

      _invalid_stat ->
        {:error, :unsafe_storage_root}
    end
  end

  defp validate_root(root, stat_fun) do
    with true <- Path.type(root) == :absolute,
         false <- under_static?(root),
         :ok <- safe_path_components(root, stat_fun),
         {:ok, %File.Stat{type: :directory, mode: mode, uid: uid}} <- stat_fun.(root),
         true <- private_mode?(mode),
         true <- uid == current_uid() do
      :ok
    else
      _invalid_result -> {:error, :unsafe_storage_root}
    end
  end

  defp under_static?(root) do
    static = Application.app_dir(:sound_shelf, "priv/static")
    relative = Path.relative_to(root, static)
    relative == "." or (relative != root and not String.starts_with?(relative, "../"))
  end

  # Sticky ancestors are trusted only when root-owned; other ancestors must be
  # app/root-owned and writable only by their owner.
  defp safe_path_components(path, stat_fun) do
    application_uid = current_uid()

    result =
      path
      |> Path.expand()
      |> Path.split()
      |> Enum.reduce_while("", fn component, parent ->
        current = if parent == "", do: component, else: Path.join(parent, component)

        case inspect_directory(current, stat_fun, application_uid) do
          :ok -> {:cont, current}
          error -> {:halt, error}
        end
      end)

    case result do
      {:error, _reason} -> {:error, :unsafe_path}
      _path -> :ok
    end
  end

  defp inspect_directory(path, stat_fun, application_uid) do
    with {:ok, %File.Stat{type: :directory, mode: mode, uid: uid}} <- stat_fun.(path),
         true <- trusted_directory?(mode, uid, application_uid) do
      :ok
    else
      _invalid_result -> {:error, :unsafe_path}
    end
  end

  defp trusted_directory?(mode, uid, application_uid) do
    owner_writable = Bitwise.band(mode, 0o200) != 0
    group_or_other_write = Bitwise.band(mode, 0o022) != 0
    sticky = Bitwise.band(mode, 0o1000) != 0
    root_owned_sticky = uid == 0 and sticky
    trusted_owner = uid == application_uid or uid == 0

    (trusted_owner and not sticky and not group_or_other_write and owner_writable) or
      root_owned_sticky
  end

  defp private_mode?(mode), do: Bitwise.band(mode, 0o077) == 0

  # The UID the application runs under is fixed for the life of the VM — no
  # code switches privileges — so a parsed success is memoized for every
  # later check. A failed lookup stays fail-closed and is never cached.
  defp current_uid do
    case :persistent_term.get({__MODULE__, :application_uid}, :unresolved) do
      :unresolved -> resolve_uid()
      uid -> uid
    end
  end

  defp resolve_uid do
    case System.cmd("/usr/bin/id", ["-u"], stderr_to_stdout: true) do
      {uid, 0} ->
        parsed = uid |> String.trim() |> String.to_integer()
        :persistent_term.put({__MODULE__, :application_uid}, parsed)
        parsed

      _failed_command ->
        -1
    end
  end

  defp reserve(root, author, title, stat_fun) do
    author_path = Path.join(root, author)

    with :ok <- ensure_author_directory(author_path, stat_fun) do
      reserve_book(root, author_path, author, title, 0, stat_fun)
    end
  end

  defp ensure_author_directory(path, stat_fun) do
    case File.mkdir(path) do
      :ok ->
        case File.chmod(path, 0o700) do
          :ok -> sync_directory(Path.dirname(path))
          error -> error
        end

      {:error, :eexist} ->
        verify_private_directory(path, stat_fun)

      error ->
        error
    end
  end

  defp reserve_book(_root, _author_path, _author, _title, 100, _stat_fun),
    do: {:error, :reservation_exhausted}

  defp reserve_book(root, author_path, author, title, attempt, stat_fun) do
    suffix = if attempt == 0, do: "", else: " (#{attempt})"
    available = @max_component_bytes - byte_size(suffix)
    book = truncate_utf8(title, available) <> suffix
    directory = author <> "/" <> book
    book_path = Path.join(root, directory)

    case File.mkdir(book_path) do
      :ok ->
        id = Ash.UUIDv7.generate()
        reference = %{audiobook_id: id, storage_directory: directory}

        with :ok <- File.chmod(book_path, 0o700),
             :ok <- sync_directory(author_path),
             :ok <- write_marker(book_path, id, directory),
             :ok <- sync_directory(book_path) do
          {:ok, %{author_path: author_path, book_path: book_path, reference: reference}}
        else
          error ->
            _cleanup_result = discard_empty_book(book_path, id, directory, stat_fun)
            error
        end

      {:error, :eexist} ->
        reserve_book(root, author_path, author, title, attempt + 1, stat_fun)

      error ->
        error
    end
  end

  defp stage_reserved(input, reserved, format, limit, opts, stat_fun) do
    reservation = reserved.reference

    case allocate_source_attempt(reservation, opts) do
      {:ok, attempt} ->
        stage_source_attempt(input, reserved, attempt, format, limit, opts, stat_fun)

      {:error, reason} ->
        cleanup_failed_stage(reservation, nil, nil, reason, opts)
    end
  end

  defp stage_source_attempt(input, reserved, attempt, format, limit, opts, stat_fun) do
    source_format = upload_source_format(format)
    source = Path.join(attempt.absolute_directory, "source" <> format.extension)
    sync_fun = Keyword.get(opts, :sync_directory_fun, &sync_directory/1)

    result =
      with :ok <- copy_upload(input, source, limit, stat_fun, opts),
           {:ok, reference} <- finish_source_attempt(attempt, source_format, opts),
           :ok <- sync_directory_check(sync_fun, reserved.book_path),
           :ok <- sync_directory_check(sync_fun, reserved.author_path),
           :ok <- sync_directory_check(sync_fun, Path.dirname(reserved.author_path)) do
        {:ok, reference}
      end

    case result do
      {:ok, _reference} = success ->
        success

      {:error, reason} ->
        cleanup_failed_stage(reserved.reference, attempt, source_format, reason, opts)
    end
  end

  defp upload_source_format(%{extension: ".mp3"}), do: :mp3
  defp upload_source_format(%{extension: ".m4a"}), do: :m4a

  defp cleanup_failed_stage(reservation, attempt, format, reason, opts) do
    source_cleanup =
      if attempt do
        discard_source_attempt(attempt, format, opts)
      else
        :ok
      end

    reservation_cleanup = discard_reservation(reservation, opts)

    if source_cleanup != :ok or reservation_cleanup != :ok do
      Logger.warning(
        "upload_staging_cleanup_failed event=upload_staging_cleanup_failed id=#{reservation.audiobook_id} operation=discard reason=#{safe_reason(reason)}"
      )
    end

    {:error, safe_reason(reason)}
  end

  defp copy_upload(input, destination, limit, stat_fun, opts) do
    with :ok <- trusted_regular_file(input, stat_fun),
         {:ok, source} <- File.open(input, [:read, :binary]) do
      result =
        case File.open(destination, [:write, :binary, :exclusive]) do
          {:ok, target} ->
            copy_to_open_file(source, target, destination, limit, stat_fun, opts)

          _open_error ->
            {:error, :copy_failed}
        end

      source_close_fun = Keyword.get(opts, :copy_source_close_fun, &File.close/1)
      source_close_result = source_close_fun.(source)

      case {result, source_close_result} do
        {{:error, reason}, _close_result} -> {:error, reason}
        {:ok, :ok} -> :ok
        {:ok, _close_result} -> {:error, :copy_failed}
      end
    else
      _invalid_result -> {:error, :copy_failed}
    end
  end

  defp copy_to_open_file(source, target, destination, limit, stat_fun, opts) do
    read_fun = Keyword.get(opts, :copy_read_fun, &IO.binread/2)
    write_fun = Keyword.get(opts, :copy_write_fun, &IO.binwrite/2)
    sync_fun = Keyword.get(opts, :copy_sync_fun, &:file.sync/1)
    target_close_fun = Keyword.get(opts, :copy_target_close_fun, &File.close/1)

    copy_result =
      with :ok <- File.chmod(destination, 0o600),
           :ok <- stream_copy(source, target, limit, 0, read_fun, write_fun) do
        copy_sync(sync_fun, target)
      end

    target_close_result = target_close_fun.(target)

    case {copy_result, target_close_result} do
      {{:error, :upload_too_large}, _close_result} ->
        {:error, :upload_too_large}

      {{:error, :empty_upload}, _close_result} ->
        {:error, :empty_upload}

      {{:error, :sync_failed}, _close_result} ->
        {:error, :sync_failed}

      {{:error, _reason}, _close_result} ->
        {:error, :copy_failed}

      {:ok, :ok} ->
        with :ok <- sync_file(destination),
             :ok <- regular_private_file(destination, stat_fun) do
          :ok
        else
          {:error, :sync_failed} -> {:error, :sync_failed}
          _invalid_result -> {:error, :copy_failed}
        end

      {:ok, _close_result} ->
        {:error, :copy_failed}
    end
  end

  defp copy_sync(sync_fun, target) do
    case sync_fun.(target) do
      :ok -> :ok
      _sync_error -> {:error, :sync_failed}
    end
  end

  defp sync_directory_check(sync_fun, path) do
    case sync_fun.(path) do
      :ok -> :ok
      _sync_error -> {:error, :sync_failed}
    end
  end

  defp stream_copy(source, target, limit, copied, read_fun, write_fun) do
    case read_fun.(source, min(@copy_chunk_bytes, limit - copied + 1)) do
      bytes when is_binary(bytes) and copied + byte_size(bytes) <= limit ->
        case write_fun.(target, bytes) do
          :ok ->
            stream_copy(source, target, limit, copied + byte_size(bytes), read_fun, write_fun)

          _write_error ->
            {:error, :copy_failed}
        end

      bytes when is_binary(bytes) ->
        {:error, :upload_too_large}

      :eof ->
        if copied > 0, do: :ok, else: {:error, :empty_upload}

      _read_error ->
        {:error, :copy_failed}
    end
  end

  defp trusted_regular_file(path, stat_fun) do
    with :ok <- safe_path_components(Path.dirname(path), stat_fun),
         {:ok, %File.Stat{type: :regular, uid: uid}} <- stat_fun.(path),
         true <- uid == current_uid() do
      :ok
    else
      _invalid_result -> {:error, :unsafe_file}
    end
  end

  defp regular_private_file(path, stat_fun) do
    with :ok <- safe_path_components(Path.dirname(path), stat_fun),
         {:ok, %File.Stat{type: :regular, mode: mode, uid: uid}} <- stat_fun.(path),
         true <- uid == current_uid(),
         true <- private_mode?(mode) do
      :ok
    else
      _invalid_result -> {:error, :unsafe_file}
    end
  end

  defp sync_file(path) do
    case File.open(path, [:read, :binary]) do
      {:ok, file} ->
        sync_result = :file.sync(file)
        close_result = File.close(file)

        case {sync_result, close_result} do
          {:ok, :ok} -> :ok
          _failed_result -> {:error, :sync_failed}
        end

      _open_error ->
        {:error, :sync_failed}
    end
  end

  defp verify_private_directory(path, stat_fun) do
    with {:ok, %File.Stat{type: :directory, mode: mode, uid: uid}} <- stat_fun.(path),
         true <- uid == current_uid(),
         true <- private_mode?(mode) do
      :ok
    else
      _invalid_result -> {:error, :unsafe_directory}
    end
  end

  defp write_marker(book_path, identity, directory) do
    marker = Path.join(book_path, @owner_file)

    contents =
      Jason.encode!(%{
        version: 2,
        audiobook_id: identity,
        storage_directory: directory
      })

    case File.open(marker, [:write, :binary, :exclusive]) do
      {:ok, file} ->
        write_result = with :ok <- IO.binwrite(file, contents), do: :file.sync(file)
        close_result = File.close(file)

        with :ok <- write_result,
             :ok <- close_result,
             :ok <- File.chmod(marker, 0o600),
             :ok <- sync_file(marker) do
          :ok
        else
          _failed_result -> {:error, :marker_failed}
        end

      _open_error ->
        {:error, :marker_failed}
    end
  end

  defp reservation_parts(%{audiobook_id: identity, storage_directory: directory})
       when is_binary(identity) and is_binary(directory) do
    with true <- uuid_v7?(identity),
         [author, book] <- String.split(directory, "/"),
         true <- author not in ["", ".", ".."] and book not in ["", ".", ".."],
         true <- byte_size(directory) <= @max_relative_bytes do
      {:ok, identity, directory}
    else
      _invalid_result -> {:error, :invalid_reference}
    end
  end

  defp reservation_parts(_reference), do: {:error, :invalid_reference}

  defp source_attempt_parts(%SourceAttempt{source_directory: source_directory} = attempt)
       when is_binary(source_directory) do
    with {:ok, identity, directory} <- reservation_parts(attempt),
         {:ok, name} <- generated_source_name(directory, source_directory) do
      {:ok, identity, directory, name}
    end
  end

  defp source_attempt_parts(_attempt), do: {:error, :invalid_reference}

  defp source_reference_parts(%Source{source_path: source_path} = reference)
       when is_binary(source_path) do
    with {:ok, identity, directory} <- reservation_parts(reference),
         [relative_directory, basename] <-
           source_path
           |> String.replace_prefix(directory <> "/", "")
           |> String.split("/"),
         true <- String.starts_with?(source_path, directory <> "/"),
         {:ok, name} <- generated_source_name(directory, directory <> "/" <> relative_directory),
         extension when extension in ["mp3", "m4a"] <- source_basename_extension(basename) do
      {:ok, identity, directory, name, extension}
    else
      _invalid_result -> {:error, :invalid_reference}
    end
  end

  defp source_reference_parts(_reference), do: {:error, :invalid_reference}

  # Candidate descriptors carry the validated reference under :source. A
  # descriptor that is not a `CandidateAttempt` carrying a `Source` is refused
  # before its fields are read.
  defp candidate_source(%CandidateAttempt{source: source}),
    do: source_reference_parts(source)

  defp candidate_source(_descriptor), do: {:error, :invalid_reference}

  defp generated_source_name(directory, source_directory) do
    with name when is_binary(name) <-
           String.replace_prefix(source_directory, directory <> "/", ""),
         true <- name != source_directory,
         true <- Regex.match?(@source_name, name) do
      {:ok, name}
    else
      _invalid_result -> {:error, :invalid_reference}
    end
  end

  # The finished source and the unfinished allocation are the only two source
  # lifecycle descriptors, and both are typed structs.
  defp source_cleanup_parts(%Source{} = reference, extension) do
    case source_reference_parts(reference) do
      {:ok, identity, directory, name, ^extension} -> {:ok, identity, directory, name}
      _invalid_result -> {:error, :invalid_reference}
    end
  end

  defp source_cleanup_parts(%SourceAttempt{} = attempt, _extension),
    do: source_attempt_parts(attempt)

  defp source_cleanup_parts(_attempt, _extension), do: {:error, :invalid_reference}

  defp source_extension(:mp3), do: {:ok, "mp3"}
  defp source_extension(:m4a), do: {:ok, "m4a"}
  defp source_extension(_format), do: {:error, :invalid_format}

  defp source_basename_extension("source.mp3"), do: "mp3"
  defp source_basename_extension("source.m4a"), do: "m4a"
  defp source_basename_extension(_basename), do: nil

  defp validate_source_media(%{codec: "mp3", container: "mp3"}, :mp3), do: :ok
  defp validate_source_media(%{codec: "aac", container: "mov"}, :m4a), do: :ok
  defp validate_source_media(_media, _format), do: {:error, :invalid_media}

  defp uuid_v7?(identity),
    do: match?({:ok, _uuid}, Ecto.UUID.dump(identity)) and String.at(identity, 14) == "7"

  defp validate_owned_book(book_path, identity, directory, stat_fun) do
    marker_path = Path.join(book_path, @owner_file)

    with :ok <- safe_path_components(book_path, stat_fun),
         :ok <- verify_private_directory(book_path, stat_fun),
         {:ok, %File.Stat{type: :regular, mode: mode, uid: uid}} <-
           stat_fun.(marker_path),
         true <- uid == current_uid() and private_mode?(mode),
         {:ok, contents} <- File.read(marker_path),
         {:ok, marker} <- Jason.decode(contents),
         true <-
           marker == %{
             "version" => 2,
             "audiobook_id" => identity,
             "storage_directory" => directory
           } do
      :ok
    else
      _invalid_result -> {:error, :not_owned}
    end
  end

  defp only_owner_marker?(book_path) do
    case File.ls(book_path) do
      {:ok, [@owner_file]} -> :ok
      _unexpected_result -> {:error, :unexpected_files}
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
    marker_path = Path.join(book_path, @replacement_in_progress)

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
    marker_path = Path.join(book_path, @owner_file)

    with {:ok, contents} <- File.read(marker_path),
         {:ok, marker} <- Jason.decode(contents),
         %{"version" => 2, "audiobook_id" => identity, "storage_directory" => ^directory} <-
           marker,
         :ok <- validate_owned_book(book_path, identity, directory, stat_fun) do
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
    backup_directory = Path.join(book_path, @backup_directory)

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
      Regex.match?(@backup_file_name, entry) -> remove_old_backup(path, backup_cutoff)
      Regex.match?(@restore_claim_name, entry) -> remove_stale_claim(path, entry, temp_cutoff)
      true -> false
    end
  end

  # A claim is stable while its restore lives, including when the sweep has
  # already removed the expired backup name. Once the claim itself is a full
  # day old its restore is long dead — retries are minutes, not days — so the
  # private hard link is cleanup rather than a permanent leak.
  defp remove_stale_claim(path, entry, cutoff) do
    with created when is_integer(created) <- claim_creation_posix(entry),
         true <- created < cutoff,
         {:ok, %File.Stat{type: :regular}} <- File.lstat(path),
         :ok <- File.rm(path) do
      true
    else
      _kept_result -> false
    end
  end

  defp remove_old_backup(path, cutoff) do
    with created when is_integer(created) <- backup_creation_posix(Path.basename(path)),
         true <- created < cutoff,
         {:ok, %File.Stat{type: :regular}} <- File.lstat(path),
         :ok <- File.rm(path) do
      true
    else
      _kept_result -> false
    end
  end

  # The backup name carries its creation time in UTC; an unparseable or
  # invalid date is never a removal candidate.
  defp backup_creation_posix(name), do: creation_posix(@backup_file_name, name)

  # A claim carries its own creation time because the hard link shares the
  # original file's modification time. The backup timestamp inside the claim
  # says which backup it preserves, never how long the claim has protected it.
  defp claim_creation_posix(name) do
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

  defp view_creation_posix(name), do: creation_posix(@stable_view_name, name)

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
      Regex.match?(@replacement_temp_name, name) ->
        remove_stale_file(path, cutoff)

      Regex.match?(@stable_view_name, name) ->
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
    with created when is_integer(created) <- view_creation_posix(name),
         true <- created < cutoff,
         {:ok, %File.Stat{type: :regular}} <- File.lstat(path),
         :ok <- File.rm(path) do
      true
    else
      _kept_result -> false
    end
  end

  defp remove_marker(book_path, identity, directory, stat_fun) do
    case validate_owned_book(book_path, identity, directory, stat_fun) do
      :ok -> book_path |> Path.join(@owner_file) |> File.rm()
      error -> error
    end
  end

  defp discard_empty_book(book_path, identity, directory, stat_fun) do
    with :ok <- validate_owned_book(book_path, identity, directory, stat_fun),
         :ok <- only_owner_marker?(book_path),
         :ok <- remove_marker(book_path, identity, directory, stat_fun),
         :ok <- File.rmdir(book_path),
         :ok <- sync_directory(Path.dirname(book_path)) do
      :ok
    else
      {:error, :enoent} -> :ok
      _invalid_result -> {:error, :not_owned}
    end
  end

  defp create_source_directory(_book_path, attempt, _chmod_fun)
       when attempt >= @attempt_attempts,
       do: {:error, :source_allocation_failed}

  defp create_source_directory(book_path, attempt, chmod_fun) do
    name = @source_prefix <> Ash.UUIDv7.generate()
    path = Path.join(book_path, name)

    case File.mkdir(path) do
      :ok ->
        case chmod_fun.(path, 0o700) do
          :ok ->
            {:ok, name, path}

          _chmod_error ->
            _cleanup_result = File.rmdir(path)
            {:error, :source_allocation_failed}
        end

      {:error, :eexist} ->
        create_source_directory(book_path, attempt + 1, chmod_fun)

      _mkdir_error ->
        {:error, :source_allocation_failed}
    end
  end

  defp sync_source_allocation(attempt_path, book_path) do
    case sync_directory(book_path) do
      :ok ->
        :ok

      _sync_error ->
        _cleanup_result = File.rmdir(attempt_path)
        {:error, :source_allocation_failed}
    end
  end

  defp open_attempt(book_path, basename, stat_fun) do
    case create_attempt_directory(book_path, 0) do
      {:ok, name, attempt_path} ->
        ready_attempt(name, attempt_path, book_path, basename, stat_fun)

      error ->
        error
    end
  end

  defp ready_attempt(name, attempt_path, book_path, basename, stat_fun) do
    with :ok <- sync_directory(book_path),
         true <- absent_candidate?(attempt_path, basename, stat_fun) do
      {:ok, name, attempt_path}
    else
      _allocation_error ->
        _cleanup_result = File.rmdir(attempt_path)
        {:error, :candidate_allocation_failed}
    end
  end

  # The fixed candidate name always follows the validated source extension.
  defp candidate_basename(extension), do: "candidate." <> extension

  defp create_attempt_directory(_book_path, attempt) when attempt >= @attempt_attempts,
    do: {:error, :candidate_allocation_failed}

  defp create_attempt_directory(book_path, attempt) do
    name = @attempt_prefix <> Ash.UUIDv7.generate()
    path = Path.join(book_path, name)

    case File.mkdir(path) do
      :ok ->
        case File.chmod(path, 0o700) do
          :ok -> {:ok, name, path}
          _chmod_error -> {:error, :candidate_allocation_failed}
        end

      {:error, :eexist} ->
        create_attempt_directory(book_path, attempt + 1)

      _mkdir_error ->
        {:error, :candidate_allocation_failed}
    end
  end

  defp absent_candidate?(attempt_path, basename, stat_fun) do
    candidate_path = Path.join(attempt_path, basename)

    match?({:error, :enoent}, stat_fun.(candidate_path))
  end

  defp attempt_name(directory, attempt) do
    with %CandidateAttempt{attempt_directory: relative} <- attempt,
         true <- is_binary(relative),
         name when is_binary(name) <- String.replace_prefix(relative, directory <> "/", ""),
         true <- name != relative,
         true <- Regex.match?(@attempt_name, name) do
      {:ok, name}
    else
      _invalid_result -> {:error, :invalid_reference}
    end
  end

  # The publication needs the owned identity, the reserved directory and the
  # source codec, which decides the master extension.
  defp publication_parts(reference) do
    case candidate_source(reference) do
      {:ok, identity, directory, _name, extension} -> {:ok, identity, directory, extension}
      _invalid_result -> {:error, :invalid_reference}
    end
  end

  # Only the generated candidate shape inside the reserved directory is
  # published. The absolute candidate path is never taken from the caller.
  # The descriptor's two relative values must agree: the attempt directory
  # is exactly the strict generated directory the candidate reference
  # implies, so one descriptor can never name one directory for a
  # replacement and another for a discard.
  defp candidate_attempt_name(directory, extension, reference) do
    with %CandidateAttempt{
           candidate_reference: candidate_reference,
           attempt_directory: attempt_directory
         } <- reference,
         true <- is_binary(candidate_reference),
         true <- String.starts_with?(candidate_reference, directory <> "/"),
         [name, basename] <-
           candidate_reference
           |> String.replace_prefix(directory <> "/", "")
           |> String.split("/"),
         true <- Regex.match?(@attempt_name, name),
         true <- basename == candidate_basename(extension),
         true <- attempt_directory == directory <> "/" <> name do
      {:ok, name}
    else
      _invalid_result -> {:error, :invalid_reference}
    end
  end

  # The master name is the sanitized title and the source codec extension, so
  # the same title always names the same master.
  defp master_basename(title, extension) do
    with {:ok, sanitized} <- sanitize_component(title),
         name = sanitized <> "." <> extension,
         true <- byte_size(name) <= @max_name_bytes do
      {:ok, name}
    else
      _invalid_result -> {:error, :invalid_metadata_labels}
    end
  end

  defp link_master(root, identity, directory, extension, name, title, stat_fun, sync_fun) do
    book_path = Path.join(root, directory)
    attempt_path = Path.join(root, directory <> "/" <> name)
    candidate = Path.join(attempt_path, candidate_basename(extension))

    with :ok <- validate_owned_book(book_path, identity, directory, stat_fun),
         :ok <- verify_private_directory(attempt_path, stat_fun),
         :ok <- trusted_regular_file(candidate, stat_fun),
         :ok <- File.chmod(candidate, 0o600),
         :ok <- regular_private_file(candidate, stat_fun),
         :ok <- sync_file(candidate),
         {:ok, master} <- master_basename(title, extension),
         master_path = Path.join(book_path, master),
         :ok <- publish_link(candidate, master_path),
         :ok <- File.chmod(master_path, 0o600),
         :ok <- sync_file(master_path),
         :ok <- sync_directory_check(sync_fun, book_path) do
      {:ok, %{master_path: directory <> "/" <> master}}
    else
      {:error, reason} -> {:error, publication_reason(reason)}
      _unexpected_result -> {:error, :publication_failed}
    end
  end

  # The hard link is the only publication primitive: it creates the master
  # name atomically and refuses an existing destination.
  defp publish_link(candidate, master_path) do
    case File.ln(candidate, master_path) do
      :ok ->
        :ok

      {:error, :eexist} ->
        {:error, :master_exists}

      {:error, reason} when reason in [:exdev, :eperm, :emlink] ->
        {:error, :publication_unsupported}

      {:error, _reason} ->
        {:error, :publication_failed}
    end
  end

  defp publication_reason(reason)
       when reason in [
              :invalid_reference,
              :not_owned,
              :unsafe_directory,
              :unsafe_file,
              :unsafe_storage_root,
              :invalid_metadata_labels,
              :sync_failed,
              :master_exists,
              :publication_unsupported
            ],
       do: reason

  defp publication_reason(_reason), do: :publication_failed

  # The stored master path is only used inside the reserved directory, and its
  # name has to look like a generated master name.
  defp master_reference_parts(reference, directory) do
    with %Master{master_path: master_path} <- reference,
         true <- is_binary(master_path),
         true <- String.starts_with?(master_path, directory <> "/"),
         basename <- String.replace_prefix(master_path, directory <> "/", ""),
         true <- basename != master_path,
         true <- master_basename?(basename) do
      {:ok, basename}
    else
      _invalid_result -> {:error, :invalid_reference}
    end
  end

  defp master_basename?(basename) do
    with true <- String.valid?(basename),
         true <- byte_size(basename) <= @max_name_bytes,
         extension when extension in [".mp3", ".m4a"] <- Path.extname(basename),
         stem = String.replace_suffix(basename, extension, ""),
         {:ok, sanitized} <- sanitize_component(stem),
         true <- sanitized == stem do
      true
    else
      _invalid_result -> false
    end
  end

  defp resolve_master_file(path, stat_fun) do
    case stat_fun.(path) do
      {:error, :enoent} ->
        {:error, :master_missing}

      {:ok, %File.Stat{type: :regular}} ->
        case regular_private_file(path, stat_fun) do
          :ok -> {:ok, path}
          {:error, _reason} -> {:error, :unsafe_file}
        end

      _invalid_stat ->
        {:error, :unsafe_file}
    end
  end

  defp master_reason(:not_owned), do: :not_owned
  defp master_reason(:unsafe_storage_root), do: :unsafe_storage_root
  defp master_reason(:master_missing), do: :master_missing
  defp master_reason(:unsafe_file), do: :unsafe_file
  defp master_reason(_reason), do: :invalid_reference

  # The view exists only inside the bracket: the link is created, the book
  # directory is synced so the name is durable before anything reads it,
  # and the callback consumes it. A link or sync failure never hands out a
  # view, and a link created before the failed sync is removed again —
  # acquisition failed, so nothing may leak outside the bracket.
  defp acquire_stable_view(master_path, book_path, view_use, sync_fun) do
    case link_stable_view(master_path, book_path, 0) do
      {:ok, view_path} ->
        case sync_directory_check(sync_fun, book_path) do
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

  defp verify_attempt_directory(attempt_path, stat_fun) do
    case stat_fun.(attempt_path) do
      {:error, :enoent} -> :ok
      {:ok, %File.Stat{type: :directory}} -> verify_private_directory(attempt_path, stat_fun)
      _invalid_stat -> {:error, :unsafe_directory}
    end
  end

  # The private attempt directory protects the candidate, so removal needs an
  # owned regular file rather than a private mode of its own.
  defp remove_known_file(path, stat_fun) do
    case stat_fun.(path) do
      {:error, :enoent} -> :ok
      {:ok, %File.Stat{type: :regular}} -> remove_owned_file(path, stat_fun)
      _invalid_stat -> {:error, :cleanup_failed}
    end
  end

  defp remove_owned_file(path, stat_fun) do
    case trusted_regular_file(path, stat_fun) do
      :ok ->
        case File.rm(path) do
          :ok -> :ok
          _remove_error -> {:error, :cleanup_failed}
        end

      _unsafe_file ->
        {:error, :cleanup_failed}
    end
  end

  defp remove_attempt_directory(attempt_path, book_path) do
    case File.rmdir(attempt_path) do
      :ok ->
        case sync_directory(book_path) do
          :ok -> :ok
          _sync_error -> {:error, :cleanup_failed}
        end

      {:error, :enoent} ->
        :ok

      {:error, reason} when reason in [:eexist, :enotempty] ->
        {:error, :unexpected_files}

      _remove_error ->
        {:error, :cleanup_failed}
    end
  end

  defp sync_directory(path) do
    # OTP's :directory open mode exposes a directory descriptor for fsync;
    # Elixir's File API has no equivalent directory-handle operation.
    case path |> String.to_charlist() |> :file.open([:read, :directory]) do
      {:ok, descriptor} ->
        sync_result = :file.sync(descriptor)
        close_result = :file.close(descriptor)

        case {sync_result, close_result} do
          {:ok, :ok} -> :ok
          _failed_result -> {:error, :sync_failed}
        end

      _open_error ->
        {:error, :sync_failed}
    end
  end

  defp safe_reason(reason)
       when reason in [
              :invalid_limit,
              :storage_not_configured,
              :unsafe_storage_root,
              :unsupported_format,
              :invalid_filename,
              :invalid_upload,
              :invalid_metadata_labels,
              :upload_too_large,
              :empty_upload,
              :invalid_media,
              :sync_failed,
              :copy_failed,
              :reservation_exhausted
            ],
       do: reason

  defp safe_reason(_reason), do: :staging_failed
end
