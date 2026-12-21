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
  alias SoundShelf.Storage.PrivateTree
  alias SoundShelf.Storage.Publication
  alias SoundShelf.Storage.Source
  alias SoundShelf.Storage.SourceAttempt
  alias SoundShelf.Storage.Sources

  require Logger

  @default_limit 1_073_741_824
  @copy_chunk_bytes 65_536

  @doc "Reserves a private audiobook directory before a source format is known."
  def reserve_audiobook(metadata, opts \\ [])

  def reserve_audiobook(%{author: author, title: title}, opts) do
    stat_fun = PrivateTree.stat_fun(opts)

    with {:ok, root, _limit} <- options(opts),
         {:ok, author, title} <- PrivateTree.labels(author, title, ""),
         :ok <- PrivateTree.ensure_root(root, stat_fun),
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
    stat_fun = PrivateTree.stat_fun(opts)

    with {:ok, root} <- PrivateTree.storage_root(opts),
         {:ok, identity, directory} <- PrivateTree.reservation_parts(reservation),
         :ok <- PrivateTree.validate_root(root, stat_fun) do
      book_path = Path.join(root, directory)
      PrivateTree.discard_empty_book(book_path, identity, directory, stat_fun)
    else
      _invalid_result -> {:error, :not_owned}
    end
  end

  @doc "Allocates a private source-attempt directory beneath an owned reservation."
  @spec allocate_source_attempt(map(), keyword()) ::
          {:ok, SourceAttempt.t()} | {:error, atom()}
  def allocate_source_attempt(reservation, opts \\ []) do
    stat_fun = PrivateTree.stat_fun(opts)
    chmod_fun = Keyword.get(opts, :source_chmod_fun, &File.chmod/2)

    with {:ok, root} <- PrivateTree.storage_root(opts),
         {:ok, identity, directory} <- PrivateTree.reservation_parts(reservation),
         :ok <- PrivateTree.validate_root(root, stat_fun),
         book_path = Path.join(root, directory),
         :ok <- PrivateTree.validate_owned_book(book_path, identity, directory, stat_fun),
         {:ok, name, attempt_path} <- Sources.create_source_directory(book_path, 0, chmod_fun),
         :ok <- Sources.sync_source_allocation(attempt_path, book_path) do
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
    stat_fun = PrivateTree.stat_fun(opts)
    sync_fun = Keyword.get(opts, :sync_directory_fun, &PrivateTree.sync_directory/1)

    with {:ok, extension} <- Sources.source_extension(format),
         {:ok, root} <- PrivateTree.storage_root(opts),
         {:ok, identity, directory, name} <- Sources.source_attempt_parts(attempt),
         :ok <- PrivateTree.validate_root(root, stat_fun),
         book_path = Path.join(root, directory),
         :ok <- PrivateTree.validate_owned_book(book_path, identity, directory, stat_fun),
         attempt_path = Path.join(root, directory <> "/" <> name),
         :ok <- PrivateTree.verify_private_directory(attempt_path, stat_fun),
         source = Path.join(attempt_path, "source." <> extension),
         :ok <- PrivateTree.trusted_regular_file(source, stat_fun),
         :ok <- File.chmod(source, 0o600),
         :ok <- PrivateTree.regular_private_file(source, stat_fun),
         {:ok, media} <- Audio.probe(source, Keyword.get(opts, :probe, [])),
         :ok <- Sources.validate_source_media(media, format),
         :ok <- PrivateTree.sync_file(source),
         :ok <- PrivateTree.sync_directory_check(sync_fun, attempt_path) do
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
    stat_fun = PrivateTree.stat_fun(opts)

    with {:ok, root} <- PrivateTree.storage_root(opts),
         {:ok, identity, directory, name, extension} <- Sources.source_reference_parts(reference),
         :ok <- PrivateTree.validate_root(root, stat_fun),
         book_path = Path.join(root, directory),
         :ok <- PrivateTree.validate_owned_book(book_path, identity, directory, stat_fun),
         attempt_path = Path.join(root, directory <> "/" <> name),
         :ok <- PrivateTree.verify_private_directory(attempt_path, stat_fun),
         source = Path.join(attempt_path, "source." <> extension),
         :ok <- PrivateTree.regular_private_file(source, stat_fun) do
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
    stat_fun = PrivateTree.stat_fun(opts)

    with {:ok, extension} <- Sources.source_extension(format),
         {:ok, root} <- PrivateTree.storage_root(opts),
         {:ok, identity, directory, name} <- Sources.source_cleanup_parts(attempt, extension),
         :ok <- PrivateTree.validate_root(root, stat_fun),
         book_path = Path.join(root, directory),
         :ok <- PrivateTree.validate_owned_book(book_path, identity, directory, stat_fun),
         attempt_path = Path.join(root, directory <> "/" <> name),
         :ok <- PrivateTree.verify_attempt_directory(attempt_path, stat_fun),
         :ok <-
           attempt_path
           |> Path.join("source." <> extension)
           |> PrivateTree.remove_known_file(stat_fun) do
      PrivateTree.remove_attempt_directory(attempt_path, book_path)
    end
  end

  def stage_upload(upload, metadata, opts \\ [])

  def stage_upload(%{path: input, filename: filename}, %{author: author, title: title}, opts) do
    stat_fun = PrivateTree.stat_fun(opts)

    with {:ok, root, limit} <- options(opts),
         {:ok, format} <- submitted_format(filename),
         {:ok, input} <- validate_input(input, stat_fun),
         {:ok, author, title} <- PrivateTree.labels(author, title, format.extension),
         :ok <- PrivateTree.ensure_root(root, stat_fun),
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
    stat_fun = PrivateTree.stat_fun(opts)

    with {:ok, root} <- PrivateTree.storage_root(opts),
         {:ok, identity, directory, _name, extension} <- Sources.source_reference_parts(reference),
         :ok <- PrivateTree.validate_root(root, stat_fun),
         book_path = Path.join(root, directory),
         :ok <- PrivateTree.validate_owned_book(book_path, identity, directory, stat_fun),
         basename = Publication.candidate_basename(extension),
         {:ok, name, attempt_path} <- Publication.open_attempt(book_path, basename, stat_fun) do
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
    stat_fun = PrivateTree.stat_fun(opts)

    with {:ok, root} <- PrivateTree.storage_root(opts),
         {:ok, identity, directory, _source_name, extension} <-
           Publication.candidate_source(attempt),
         {:ok, name} <- Publication.attempt_name(directory, attempt),
         :ok <- PrivateTree.validate_root(root, stat_fun),
         book_path = Path.join(root, directory),
         :ok <- PrivateTree.validate_owned_book(book_path, identity, directory, stat_fun),
         attempt_path = Path.join(root, directory <> "/" <> name),
         :ok <- PrivateTree.verify_attempt_directory(attempt_path, stat_fun),
         :ok <-
           attempt_path
           |> Path.join(Publication.candidate_basename(extension))
           |> PrivateTree.remove_known_file(stat_fun) do
      PrivateTree.remove_attempt_directory(attempt_path, book_path)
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
    with {:ok, _identity, directory, _name, extension} <-
           Sources.source_reference_parts(reference),
         {:ok, master} <- Publication.master_basename(title, extension) do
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
    stat_fun = PrivateTree.stat_fun(opts)
    sync_fun = Keyword.get(opts, :sync_directory_fun, &PrivateTree.sync_directory/1)

    with {:ok, root} <- PrivateTree.storage_root(opts),
         {:ok, identity, directory, extension} <- Publication.publication_parts(reference),
         {:ok, name} <- Publication.candidate_attempt_name(directory, extension, reference),
         :ok <- PrivateTree.validate_root(root, stat_fun) do
      Publication.link_master(
        root,
        identity,
        directory,
        extension,
        name,
        title,
        stat_fun,
        sync_fun
      )
    else
      {:error, reason} -> {:error, Publication.publication_reason(reason)}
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
  defdelegate replace_master(reference, produce, opts \\ []), to: SoundShelf.Storage.Replacement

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
  defdelegate replace_candidate(attempt, produce, opts \\ []), to: SoundShelf.Storage.Replacement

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
  defdelegate claim_chapter_backup(reference, opts \\ []), to: SoundShelf.Storage.Replacement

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
  defdelegate restore_master_backup(reference, verify, opts \\ []),
    to: SoundShelf.Storage.Replacement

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
  defdelegate resolve_chapter_backup(reference, opts \\ []), to: SoundShelf.Storage.Replacement

  @doc "Stores a validated supplied cover as an exclusive private file beside the book."
  @spec store_cover(map(), binary(), binary(), keyword()) ::
          {:ok, Cover.t()} | {:error, atom()}
  def store_cover(reference, bytes, content_type, opts \\ [])

  def store_cover(reference, bytes, content_type, opts)
      when is_binary(bytes) and content_type in ["image/jpeg", "image/png"] do
    stat_fun = PrivateTree.stat_fun(opts)

    with {:ok, root} <- PrivateTree.storage_root(opts),
         {:ok, identity, directory} <- PrivateTree.reservation_parts(reference),
         :ok <- PrivateTree.validate_root(root, stat_fun),
         book_path = Path.join(root, directory),
         :ok <- PrivateTree.validate_owned_book(book_path, identity, directory, stat_fun),
         extension = if(content_type == "image/jpeg", do: "jpg", else: "png"),
         relative = directory <> "/cover." <> extension,
         path = Path.join(root, relative),
         :ok <- publish_cover_exclusive(book_path, path, bytes),
         :ok <- PrivateTree.regular_private_file(path, stat_fun),
         :ok <- PrivateTree.sync_directory(book_path) do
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
    stat_fun = PrivateTree.stat_fun(opts)

    result =
      with {:ok, root} <- PrivateTree.storage_root(opts),
           {:ok, identity, directory} <- PrivateTree.reservation_parts(reference),
           {:ok, master} <- Publication.master_reference_parts(reference, directory),
           :ok <- PrivateTree.validate_root(root, stat_fun),
           book_path = Path.join(root, directory),
           :ok <- PrivateTree.validate_owned_book(book_path, identity, directory, stat_fun) do
        book_path |> Path.join(master) |> Publication.resolve_master_file(stat_fun)
      end

    case result do
      {:error, reason} -> {:error, Publication.master_reason(reason)}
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
  defdelegate with_stable_view(reference, view_use, opts \\ []),
    to: SoundShelf.Storage.Replacement

  @doc "Resolves a book's known private supplied cover without following symlinks."
  @spec resolve_cover(Cover.t(), keyword()) :: {:ok, String.t()} | {:error, atom()}
  def resolve_cover(reference, opts \\ []) do
    stat_fun = PrivateTree.stat_fun(opts)

    with {:ok, root} <- PrivateTree.storage_root(opts),
         {:ok, identity, directory} <- PrivateTree.reservation_parts(reference),
         {:ok, cover_path} <- cover_reference_parts(reference, directory),
         :ok <- PrivateTree.validate_root(root, stat_fun),
         book_path = Path.join(root, directory),
         :ok <- PrivateTree.validate_owned_book(book_path, identity, directory, stat_fun),
         path = Path.join(root, cover_path),
         :ok <- PrivateTree.regular_private_file(path, stat_fun) do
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
  defdelegate sweep_chapter_backups(opts \\ []), to: SoundShelf.Storage.Sweeper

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

  defp options(opts) do
    config = Application.get_env(:sound_shelf, __MODULE__, [])

    limit =
      Keyword.get(opts, :max_upload_bytes, Keyword.get(config, :max_upload_bytes, @default_limit))

    if not is_integer(limit) or limit <= 0 do
      {:error, :invalid_limit}
    else
      case PrivateTree.storage_root(opts) do
        {:ok, root} -> {:ok, root, limit}
        error -> error
      end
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
         :ok <-
           path |> Path.expand() |> Path.dirname() |> PrivateTree.safe_path_components(stat_fun),
         {:ok, %File.Stat{type: :regular, uid: uid}} <- stat_fun.(path),
         true <- uid == PrivateTree.current_uid() do
      {:ok, Path.expand(path)}
    else
      _invalid_result -> {:error, :invalid_upload}
    end
  end

  defp validate_input(_path, _stat_fun), do: {:error, :invalid_upload}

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
          :ok -> path |> Path.dirname() |> PrivateTree.sync_directory()
          error -> error
        end

      {:error, :eexist} ->
        PrivateTree.verify_private_directory(path, stat_fun)

      error ->
        error
    end
  end

  defp reserve_book(_root, _author_path, _author, _title, 100, _stat_fun),
    do: {:error, :reservation_exhausted}

  defp reserve_book(root, author_path, author, title, attempt, stat_fun) do
    suffix = if attempt == 0, do: "", else: " (#{attempt})"
    available = PrivateTree.max_component_bytes() - byte_size(suffix)
    book = PrivateTree.truncate_utf8(title, available) <> suffix
    directory = author <> "/" <> book
    book_path = Path.join(root, directory)

    case File.mkdir(book_path) do
      :ok ->
        id = Ash.UUIDv7.generate()
        reference = %{audiobook_id: id, storage_directory: directory}

        with :ok <- File.chmod(book_path, 0o700),
             :ok <- PrivateTree.sync_directory(author_path),
             :ok <- PrivateTree.write_marker(book_path, id, directory),
             :ok <- PrivateTree.sync_directory(book_path) do
          {:ok, %{author_path: author_path, book_path: book_path, reference: reference}}
        else
          error ->
            _cleanup_result = PrivateTree.discard_empty_book(book_path, id, directory, stat_fun)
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
    sync_fun = Keyword.get(opts, :sync_directory_fun, &PrivateTree.sync_directory/1)

    result =
      with :ok <- copy_upload(input, source, limit, stat_fun, opts),
           {:ok, reference} <- finish_source_attempt(attempt, source_format, opts),
           :ok <- PrivateTree.sync_directory_check(sync_fun, reserved.book_path),
           :ok <- PrivateTree.sync_directory_check(sync_fun, reserved.author_path),
           :ok <- PrivateTree.sync_directory_check(sync_fun, Path.dirname(reserved.author_path)) do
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
    with :ok <- PrivateTree.trusted_regular_file(input, stat_fun),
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
        with :ok <- PrivateTree.sync_file(destination),
             :ok <- PrivateTree.regular_private_file(destination, stat_fun) do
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
