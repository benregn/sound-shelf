# Design: Storage owns every private-tree mutation

Status: final — all four owner decisions confirmed in the Inbox thread "Architecture grilling: private-tree mutations". Implementation has NOT started.

Deepening candidate chosen by the owner from the architecture review (deepseek-modules candidate 3;
general-sol/general-deepseek candidate 1 adjacent). Base: main @ 3054d50, worktree
`scratch/refactor-private-mutations` (branch `refactor/storage-private-mutations`).

## Owner decisions (Inbox thread "Architecture grilling: private-tree mutations")

1. **View shape: bracket** — `Storage.with_stable_view(reference, fun)`. No public release operation exists.
2. **Candidate replacement: arity-2 callback** — `replace_candidate(attempt, produce)` where `produce.(candidate_path, temp_path)`. No public `resolve_candidate`.
3. **Scope: minimal** — only the two mutations move behind Storage. `%CandidateAttempt{}` reconstruction stays as-is; reference typing remains candidate 5's scope.
4. **Naming: stable view everywhere** — confirmed. Concept **stable view**; disk grammar `.stable-view-<timestamp>-<uuid>` replacing `.send-view-*` outright (single grammar, no dual-regex transition — "there are no files, no users"); operation `with_stable_view`.

## 1. What the grilling verified

### The inventory is complete

Every mutation outside `storage.ex` in `lib/`:

| Site | Verdict |
|---|---|
| `yoto/delivery_orchestrator.ex:111,117,124` — `.send-view-*` link/rm | **Leak A — in scope** |
| `media.ex:385,389` + `candidate_remux_paths`/`remux_cover` | **Leak B — in scope** |
| `media.ex:848,853` — `.ffmeta` sibling write/rm | Inside the `replace_master` produce-callback contract; sweep grammar already covers `(\.ffmeta)?`. Not a leak. |
| `media.ex:1148,1737` — chmods | Inside production contract. Not a leak. |
| `hls.ex:137,151,277` — scratch inside Storage-allocated source-attempt dirs | Inside the attempt-production contract. Not a leak. |
| `upload_temp_dir.ex` | A different tree (`PLUG_TMPDIR`), never the storage root. Out of scope. |

### Leak A — the stable view has two owners

`DeliveryOrchestrator.stable_master_view/1` builds `.send-view-<yyyymmddTHHMMSSZ>-<uuidv4>` in the book directory, hard-links with raw `File.ln` (no owner-marker validation, no private-mode validation, no directory fsync), releases with raw `File.rm` in a try/`after` (no strict-name guard), while Storage owns the matching `@send_view_name` regex and the aging sweep (`remove_stale_view`). One artifact, two owners — drift is invisible until a leak jams or a sweep eats a live view.

### Leak B — the cover remux bypasses every rule

`Media.embed_cover` via `candidate_remux_paths` re-reads the storage root straight from application config, rebuilds the candidate path from the raw `prepared.candidate_reference` string with ad-hoc prefix/basename checks, validates only lstat-regular (no owner marker, no private-mode chain, no fsync anywhere), writes a `.cover-remux-<uuid>` temp no sweep grammar knows (a hard kill leaks it forever AND bricks `discard_candidate_attempt`, which only removes otherwise-empty attempt directories), then raw-renames it over the candidate.

### Verified facts that shape the design

- `ReadyMaster.resolve/2` already builds the typed `%Storage.Master{}`; `MasterDownload` drops it. Carrying it through is additive for the other consumers (download controller, LiveView chapters page, `validate_master`, `master_eligibility` — all trusted server code).
- Job args carry only the audiobook ID — `prepared` never crosses a serialization boundary.
- The stable view has exactly one consumer (Yoto delivery). Downloads don't need it: a download opens the master path once at request start, pinning the inode for the stream. The seam is artifact ownership, not reuse — the artifact's grammar and lifetime already cross module lines today, so this is not a hypothetical adapter.
- The view's inode is frozen once linked: masters are never mutated in place (replacement is atomic rename of a *different* inode), so checksum and upload always read identical bytes regardless of replacement timing. If the master path is renamed between resolution and link, the link captures the newer inode — still consistent.
- `File.ln` is naturally exclusive (EEXIST); uuid collision is a non-case.
- embed_cover error atoms collapse into one generic warning at import level (`import_worker.ex:518`) — atom shifts inside are externally invisible.
- Zero tests assert bypass-specific atoms or `.cover-remux` names (grep-verified); the artwork tests are happy-path behavior tests through real ffmpeg.

## 2. Constraints

1. **Behavior preservation** — same delivery failure atoms (persisted, UI-mapped), same import outcomes, same disk layout apart from the view rename, same sweep behavior.
2. **Layering** — Media verifies content; Storage owns the filesystem commit. Yoto policy (100MB size check, checksum) stays in the orchestrator.
3. **Produce contract** — the callback produces *and verifies* at the temp path (the `write_chapters`/`remux_chapters` pattern).
4. **Liveness** — minutes-long ffmpeg inside Oban workers; temps need sweep protection for suspended attempts.
5. **No concurrent same-book candidate+master replacement** — pre- vs post-publication lifecycle, so sharing the per-book `.replace-in-progress` marker is safe.
6. **The interface is the test surface** — the new operations are proven with `stat_fun`/`sync_directory_fun` fault injection; no ffmpeg, no Yoto, no network.

## 3. The deepened interface

Both operations live in `SoundShelf.Storage` — the references, error mappers, test seams and grammars already live there. Storage's public surface goes from 19 to 21 operations.

### `with_stable_view/3`

```elixir
@spec with_stable_view(Master.t(), (String.t() -> result), keyword()) ::
        result | {:error, atom()}
        when result: var
```

Contract (prose direction, written in the codebase's exhaustive invariant-first voice):

- The reference is the book's owned master reference, revalidated on every use: storage root, owner marker, reserved directory, the master itself as a private owned regular file — exactly the `resolve_master` validation chain. Nothing the caller supplies is a path.
- On success the operation links one private hard link of the master inside the master's own book directory under the strict stable-view name `.stable-view-<yyyymmddTHHMMSSZ>-<uuid>` (grammar owned by Storage alone, created with `Ash.UUIDv7` or `Ecto.UUID` — either matches the regex), syncs the book directory, and invokes the caller's callback with the view's absolute path.
- The link shares the master's inode, so the version it names stays readable and byte-stable even when the master path is atomically replaced mid-use. Which version the link captures is unspecified under racing replacement; it is always exactly one consistent version.
- The callback's result is returned unchanged, success or error. The release is not optional and not the caller's: after the callback returns or raises, the operation removes exactly the one name it created. Release is best-effort — a vanished name is not an error, and a release failure never changes the callback's result. A name leaked by a hard kill is one extra private name for the master's inode; the sweep removes it once the creation time in its strict name is a full day old.
- Acquisition failure returns safe atoms mirroring the master-resolution vocabulary: `:master_missing`, `:not_owned`, `:unsafe_file`, `:unsafe_storage_root`, `:invalid_reference`; link-existence/link-failure collapse to `:view_failed` (a new safe atom in the master-style mapper).
- Retry on EEXIST with a fresh uuid, bounded (3), mirroring `link_backup`.

### `replace_candidate/3`

```elixir
@spec replace_candidate(
        CandidateAttempt.t(),
        (String.t(), String.t() -> :ok | {:error, atom()}),
        keyword()
      ) :: :ok | {:error, atom()}
```

Contract:

- Replaces the candidate of one owned candidate attempt with a caller-produced replacement. No backup: the candidate is pre-publication, a corrupt outcome fails publish verification and the job re-prepares from the source — nothing worth preserving.
- The attempt reference is revalidated: storage root, owner marker, the attempt directory as a strict `@attempt_name` private directory inside the reserved directory, the candidate as a private owned regular file with the strict candidate basename for the source codec (`candidate.mp3`/`candidate.m4a`).
- The operation writes the book's `.replace-in-progress` liveness marker (shared with master replacement — concurrent same-book candidate+master replacement is impossible), then allocates one private, absent sibling temporary `.replace-<uuidv7><ext>` **in the book directory** (same grammar as master replacement, so the existing sweep covers it with no new sweep logic), keeping the candidate's extension.
- The callback receives `(candidate_path, temporary_path)` — both validated absolute paths inside the protected window — produces the replacement at the temporary and verifies it, returning `:ok` or `{:error, reason}`. All probing, remuxing and verifying happen inside this callback. A callback error or invalid result removes the temporary and leaves the candidate byte-identical.
- After a successful callback the temporary is revalidated as a private owned regular file, chmod 0600, synced, and atomically renamed over the candidate path (cross-directory within one filesystem — atomic). The attempt directory and the book directory are synced after the rename; a failure of either is the distinct `:post_replace_sync_failed`, because the replacement already happened — the caller must treat the candidate as changed.
- The temporary and the marker are removed on every ordinary return.
- Error atoms reuse the `replacement_reason` mapper: `:invalid_reference`, `:not_owned`, `:unsafe_directory`, `:unsafe_file`, `:unsafe_storage_root`, `:storage_not_configured`, `:sync_failed`, `:replace_failed`, plus `:post_replace_sync_failed`; everything else collapses to `:replacement_failed`. Callback atoms pass through (same as `replace_master`).
- Returns plain `:ok` — the candidate identity is unchanged by construction.

### Internals

- Extract the shared replacement machinery so `replace_master` and `replace_candidate` are thin policies over one private implementation: validation preamble, marker write/remove, absent-temp allocation, produce invocation, temp revalidation/hardening/sync, rename, post-rename sync, cleanup. The master-only parts (`.pre-chapters` backup link/consume, backup-dir sync) stay in the master path. This consolidation is internal — the public `replace_master` contract is untouched.
- View internals: small — validation chain shared with `resolve_master`, strict-name generation, bounded-retry link, bracket with best-effort release.
- `Media.embed_cover` and the orchestrator keep their test-injection forwarding: `Media.storage_options/1` (`:root`, `:sync_directory_fun`, `:before_claim_link`) already exists and now also serves embed_cover's storage call.

## 4. Caller shapes after

### DeliveryOrchestrator

```elixir
defp prepare_delivery(delivery) do
  with {:ok, master} <- master(delivery.audiobook_id) do
    Storage.with_stable_view(master.reference, fn view_path ->
      prepare_stable_delivery(delivery, %{master | path: view_path})
    end)
  end
end
```

- `master/1` is unchanged except the master map gains `:reference` (below).
- `prepare_stable_delivery` first runs the existing `master_size` check on the view path — failure returns before any network I/O, the bracket releases the view, externally identical to today. The checksum, upload and everything downstream read the view path exactly as today.
- `stable_master_view`, `link_master_view`, `release_stable_view` — deleted. No `File` mutations remain in the orchestrator.
- Acquisition failure atoms map to the same delivery failure codes as today (`:master_unavailable`); nothing externally visible changes.

### MasterDownload / reference flow

- `MasterDownload`'s result struct gains a `reference` field carrying the `%Storage.Master{}` that `ReadyMaster.resolve` already builds. Typing per Ash's struct support (`:struct` with `instance_of` constraint if the Ash version accepts it; otherwise the least-typed variant that construction permits — an implementation detail, since the struct is literal-constructed internally and consumed only by trusted server code). Other consumers ignore the field.
- The orchestrator never constructs references.

### Media.embed_cover

```elixir
def embed_cover(reference, %Prepared{} = prepared, cover_path, opts) do
  with {:ok, source} <- resolve(reference, opts),
       {:ok, source_media} <- Audio.probe(source, probe_options(opts)),
       {:ok, format} <- supported_format(source_media),
       {:ok, cover_art} <- supplied_artwork(cover_path, opts),
       {:ok, attempt} <- candidate_attempt(reference, prepared) do
    case Storage.replace_candidate(
           attempt,
           fn candidate, temporary ->
             with {:ok, candidate_media} <- probe_candidate(candidate, opts),
                  :ok <- remux_cover(candidate, temporary, format, cover_path, opts),
                  context =
                    verification_context(
                      format,
                      prepared.duration,
                      candidate_media.tags,
                      supported_chapters(candidate_media.chapters),
                      cover_art
                    ),
                  {:ok, _observations} <- verify_media(temporary, context, opts) do
               :ok
             end
           end,
           storage_options(opts)
         ) do
      :ok -> {:ok, %{prepared | artwork_warning: nil}}
      {:error, reason} -> {:error, reason}
    end
  end
end
```

- `candidate_attempt/2` reconstructs `%CandidateAttempt{source: reference, attempt_directory: Path.dirname(prepared.candidate_reference), candidate_reference: prepared.candidate_reference}` — the same reconstruction ImportWorker already performs (per scope decision: minimal). Storage strictly revalidates it; malformed references fail as safe errors, replacing today's weaker prefix checks.
- `candidate_remux_paths/3` deleted entirely, along with Media's root re-resolution, `File.rename` and `File.rm`. Media keeps zero private-tree mutations.
- Behavior preserved: identical verification context construction (including the known `prepared.duration`-in-source-slot drift — deliberately out of scope, see non-goals), identical success shape `{:ok, %{prepared | artwork_warning: nil}}`, failures collapse to the same generic import warning.

## 5. What tests survive, what is new, what is updated

**Survive unchanged:** all 15 `replace_master` tests, all 10 sweep tests (fixture names updated only for the rename, see below), the full delivery suite (behavior-level — proves mid-upload replacement still uploads the checksummed bytes and no view name remains), the media artwork/chapter suites (real ffmpeg), import worker tests.

**New interface tests (no ffmpeg, no Yoto):**

- `test/sound_shelf/storage/replace_candidate_test.exs`:
  - success replaces the candidate bytes, mode 0600, both directories synced (ordering proven with `sync_fun` injection);
  - callback error / invalid callback result: candidate byte-identical, temp gone, marker gone;
  - callback `:ok` but temp absent: `:replacement_failed`, candidate untouched;
  - foreign book directory / missing owner marker refused without writes;
  - symlinked candidate refused;
  - malformed attempt reference (non-strict names) refused as `:invalid_reference`;
  - post-rename sync failure is the distinct atom AND the candidate already carries the replacement;
  - marker present during the callback, absent after.
- `test/sound_shelf/storage/stable_view_test.exs`:
  - the view reads the master's exact bytes (same inode);
  - the generated name matches the sweep's `@send_view_name`-successor regex — **the drift-killer test**: one module generates, the same module interprets;
  - foreign/symlinked master refused;
  - release happens on success, on error return, and on raise;
  - release is best-effort when the name is already gone (result unaffected);
  - the operation round-trips into the sweep: a view created through the operation is recognized but not removed while fresh.

**Updated for the rename only:** sweep tests' fixture names `.send-view-` → `.stable-view-`; the delivery test's leftover-name assertion prefix; regex `@send_view_name` → `@stable_view_name` (and `view_creation_posix`); comment vocabulary. No transition machinery: single grammar everywhere (owner: "there are no files, no users").

## 6. Glossary

`GLOSSARY.md` is created at the repo root as a side effect of this grilling (it did not exist). Initial terms, all already established in Storage's documentation voice plus the one new concept:

- **reservation**, **source**, **source attempt**, **candidate attempt**, **candidate**, **master**, **cover** — as the existing Storage moduledoc/struct docs define them;
- **chapter backup**, **restore claim**, **replacement temporary**, **owner marker**, **private tree** — the chapter-arc vocabulary;
- **stable view** — the private hard link of a master inside the book's own directory that keeps one master version readable and byte-stable under an extra name while the master path may be atomically replaced. Created, released and interpreted only by Storage; its strict name carries its creation time because the link shares the master's inode and can never carry its own age.

No ADR conflicts: `docs/decisions/` has only 0001 (Yoto auth). No ADR needed — the candidate was accepted, not rejected.

## 7. Non-goals (explicitly out of scope)

- The typed-reference cleanup (`Prepared.candidate_reference` raw string, `%CandidateAttempt{}` reconstruction in worker/tests) — owner chose minimal; remains the arch report's candidate 5.
- The embed_cover verification-contract drift (`prepared.duration` in the source-duration slot — the baseline means "matches previous candidate", not "matches source") — the verification-contracts candidate's scope; this refactor is behavior-preserving.
- `.ffmeta` sibling lifecycle — inside the produce contract, sweep-aware.
- The private-tree substrate extraction (arch candidate 4) and the chapter-artifact module (arch candidate 1) — separate candidates.
- Any new consumer of stable views (downloads, snapshots) — speculative; the seam exists because ownership was already split, not for reuse.

## 8. File-by-file change list

- `backend/lib/sound_shelf/storage.ex` — add `with_stable_view/3`, `replace_candidate/3`; extract shared replacement internals; rename `@send_view_name` → `@stable_view_name` + `.stable-view-` grammar generation; sweep interpretation updated.
- `backend/lib/sound_shelf/media.ex` — embed_cover rewired (§4); `candidate_remux_paths` and the rename/rm dance deleted; `remux_cover` keeps only the ffmpeg invocation.
- `backend/lib/sound_shelf/yoto/delivery_orchestrator.ex` — view lifecycle deleted, bracket adopted (§4).
- `backend/lib/sound_shelf/library/audiobook/actions/master_download.ex` — result gains `:reference`.
- `backend/test/sound_shelf/storage/replace_candidate_test.exs` — new.
- `backend/test/sound_shelf/storage/stable_view_test.exs` — new.
- `backend/test/sound_shelf/storage/chapter_backup_sweep_test.exs` — fixture names updated for the rename.
- `backend/test/sound_shelf/yoto/delivery_worker_test.exs` — leftover-name assertion prefix updated.
- `GLOSSARY.md` — created.

## 9. Process note

The skill's design-it-twice parallel sub-agent passes were attempted in three lanes: swe-2-1 provider timed out (×2), minimax rate-limited (×2), claude-code OAuth invalid. The interface variants were instead designed and adversarially compared by the coordinating session itself and the genuinely owner-level tradeoffs were put to the owner — same rigor, less independence.
