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

  alias SoundShelf.Storage.CandidateAttempt
  alias SoundShelf.Storage.Cover
  alias SoundShelf.Storage.Master
  alias SoundShelf.Storage.Source
  alias SoundShelf.Storage.SourceAttempt

  @doc "Reserves a private audiobook directory before a source format is known."
  defdelegate reserve_audiobook(metadata, opts \\ []), to: SoundShelf.Storage.Sources

  @doc "Discards only an owned, otherwise-empty reservation."
  defdelegate discard_reservation(reservation, opts \\ []), to: SoundShelf.Storage.Sources

  @doc "Allocates a private source-attempt directory beneath an owned reservation."
  @spec allocate_source_attempt(map(), keyword()) ::
          {:ok, SourceAttempt.t()} | {:error, atom()}
  defdelegate allocate_source_attempt(reservation, opts \\ []), to: SoundShelf.Storage.Sources

  @doc "Validates and completes a fixed-name MP3 or M4A source attempt."
  @spec finish_source_attempt(SourceAttempt.t(), atom(), keyword()) ::
          {:ok, Source.t()} | {:error, atom()}
  defdelegate finish_source_attempt(attempt, format, opts \\ []), to: SoundShelf.Storage.Sources

  @doc "Resolves and revalidates an owned local source under the supplied root."
  @spec resolve_source(Source.t(), keyword()) :: {:ok, String.t()} | {:error, atom()}
  defdelegate resolve_source(reference, opts \\ []), to: SoundShelf.Storage.Sources

  @doc """
  Removes only the declared source and its now-empty attempt directory.

  The target is either a finished source reference (`Source.t()`) or an
  unfinished allocation (`SourceAttempt.t()`). Both are revalidated against
  the owned reservation before anything is removed.
  """
  @spec discard_source_attempt(Source.t() | SourceAttempt.t(), atom(), keyword()) ::
          :ok | {:error, atom()}
  defdelegate discard_source_attempt(attempt, format, opts \\ []), to: SoundShelf.Storage.Sources

  defdelegate stage_upload(upload, metadata, opts \\ []), to: SoundShelf.Storage.Sources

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
  defdelegate allocate_candidate_attempt(reference, opts \\ []),
    to: SoundShelf.Storage.Publication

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
  defdelegate discard_candidate_attempt(attempt, opts \\ []), to: SoundShelf.Storage.Publication

  @doc """
  Returns the book's deterministic master path for its title and source codec.

  The path is relative to the storage root and stays inside the already
  reserved directory. It does not depend on the master existing, so a rerun
  can look for the expected master before anything was published.
  """
  @spec expected_master_path(Source.t(), String.t()) ::
          {:ok, String.t()} | {:error, atom()}
  defdelegate expected_master_path(reference, title), to: SoundShelf.Storage.Publication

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
  defdelegate publish_master(reference, title, opts \\ []), to: SoundShelf.Storage.Publication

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
  defdelegate store_cover(reference, bytes, content_type, opts \\ []),
    to: SoundShelf.Storage.Sources

  @doc """
  Resolves the book's owned master file.

  The reference carries the owned identity, the reserved directory and the
  stored relative master path. The master must be a private, owned regular
  file inside the reserved directory. A missing master, a foreign directory
  and a symlink are refused with distinct safe reasons.
  """
  @spec resolve_master(Master.t(), keyword()) :: {:ok, String.t()} | {:error, atom()}
  defdelegate resolve_master(reference, opts \\ []), to: SoundShelf.Storage.Publication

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

  @doc """
  Hands out one exclusively reserved replacement-grammar temporary beside an
  owned master.

  The temporary starts as an empty private regular file. `produce` may overwrite
  exactly that file; storage validates it again before `consume` may read or
  upload it. The operation never renames, publishes or backs it up, and removes
  exactly that file on every ordinary or exceptional return.
  """
  @spec with_part_temporary(
          Master.t(),
          (String.t() -> {:ok, produced} | {:error, atom()}),
          (String.t(), produced -> result),
          keyword()
        ) :: result | {:error, atom()}
        when produced: var, result: var
  defdelegate with_part_temporary(reference, produce, consume, opts \\ []),
    to: SoundShelf.Storage.Replacement

  @doc "Resolves a book's known private supplied cover without following symlinks."
  @spec resolve_cover(Cover.t(), keyword()) :: {:ok, String.t()} | {:error, atom()}
  defdelegate resolve_cover(reference, opts \\ []), to: SoundShelf.Storage.Sources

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
end
