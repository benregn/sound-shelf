# Spec: Chapter helper

- Module id: `chapter-helper`
- Status: Approved product contract; phase-4 verification passed and the phase is complete, with the controlled verification and limits linked below
- Depends on: `audiobook-backend` and the web library's owned ready-master access
- Initiative: [SPEC.md](SPEC.md)

## Objective

Help the SoundShelf user find and mark real chapter starts in a ready book that has no embedded chapters. The result is one audio file in the existing library folder, with chapters that a compatible player can read. No Yoto account is needed to do this.

This is a local library capability. It depends on the owned ready master, not the Yoto connection. The dated verification record is [docs/chapter-helper-verification.md](docs/chapter-helper-verification.md).

## What the user can do

1. **Find and listen.** Open the chapter helper from an eligible book at `/audiobooks/:id/chapters`. SoundShelf suggests quiet gaps, not inferred chapter names or guaranteed boundaries. Play short audio around a suggestion or an already marked start without listening through the whole book. Use the same player to mark a start the scan missed, including the beginning. An empty or failed scan does not erase marks or prevent manual marking. A completed scan is remembered only in the same browser, only for the same master file identity, and only after completion; reopening the page can restore it, while live cross-tab sync, in-flight scans and malformed cache entries are outside its scope.
2. **Mark and resume.** Mark or unmark a start. Only marked starts receive sequential `Chapter 1`, `Chapter 2`, … labels, in playback order. Each acknowledged change is already stored by SoundShelf; a reload or restart restores the marks and numbering. A failed write is visible and never reported as saved. Scanning, preview, saving and restoration expose their real state through visible status and alert regions: scanning is bounded and has no fake percentage, preview failure is distinguished from playback that started, and a save or restore is successful only when the settled job and the freshly probed file agree. Marks are drafts until explicitly written to the file, and they become editable drafts again if the original file is restored.
3. **Review, write, and restore chapters.** Review the marked starts before choosing **Save chapters to file**. Warn before writing that the library file is replaced in place and that the untouched original master is kept as a private backup for at least 30 days. Keep the existing library file's path, audio, supported non-chapter tags and artwork. Do not re-encode or drop the audio before the first mark. On MP3, preserve a first mark after 0:00. On AAC/M4A, chapter 1 starts at 0:00 even if the first mark is later; show that saved start before confirmation and preserve all later marks. Do not insert an extra chapter. After success, downloads and other apps see the same chaptered file, and SoundShelf shows the chapter starts written to the file as read-only while those chapters are in the file. While the backup remains, offer **Restore original file**. Restoring verifies the backup as the preserved original, replaces the chaptered file with it, consumes that backup, and returns the stored marks to an editable draft. Once the backup has expired or been consumed, the written chapter list stays read-only here. On failure before replacement, the original stays intact and the marks are still available. If interrupted after replacement, check the chapters in the actual file before reporting success or allowing another write or restore.

## Implemented write/restore boundary

The shared preview/write derivation is [`Library.ChapterWrite`](backend/lib/sound_shelf/library/chapter_write.ex) and [`Media.chapter_plan`](backend/lib/sound_shelf/media/chapters.ex). The durable operation is [`ChapterWriteWorker`](backend/lib/sound_shelf/library/chapter_write_worker.ex), and the actual file operations are [`Media.write_chapters`](backend/lib/sound_shelf/media.ex) and [`Media.restore_original_master`](backend/lib/sound_shelf/media.ex).

The write uses a verified stream-copy remux, not a lossy re-encode. The compressed audio stream, supported non-chapter tags, and supported artwork are compared with the current input under Media's preservation contract; the intended chapter change is the only allowed difference. Storage then replaces the master at the same path through an atomic rename. Before that rename, the untouched original is hard-linked into the book's private `.pre-chapters` namespace as its chapter backup.

Restore verifies that the backup is the preserved original before replacing the chaptered file. An accepted restore makes a fresh hard-link claim before use, so backup expiry or the monthly sweep cannot destroy the in-flight original. A backup name is consumed only after successful replacement. An interrupted operation rechecks the actual file content: matching chapters finish an interrupted write without rewriting, foreign chapters are refused, and a chapterless master can finish an interrupted restore without renaming again.

The monthly owned-tree sweep removes chapter backups only after the 30-day minimum and reaps day-old abandoned restore claims, replacement temporaries, stable views, and stale in-progress markers under strict ownership/liveness rules. It is a narrow chapter-artifact sweep, not intake-wide reconciliation, general import cleanup, or collection backup. See [`Storage.sweep_chapter_backups`](backend/lib/sound_shelf/storage.ex) and [`ChapterBackupSweepWorker`](backend/lib/sound_shelf/library/chapter_backup_sweep_worker.ex).

Yoto delivery and append use Storage's stable-view hard link when reading a master for upload, so a chapter replacement cannot make one operation hash one version and upload another. That stable view is an internal file-consistency mechanism, not a public path or a cross-feature lock.

## Verification status and evidence

The controlling evidence is [docs/chapter-helper-verification.md#integrated-race-fix-re-verification](docs/chapter-helper-verification.md#integrated-race-fix-re-verification) and its linked evidence record. It covers the MP3/AAC behavior, browser/player checks, restore/write cycle, race/failure tests, and backend gates on the cited earlier integrated stack. It did not involve a live Yoto provider and is not a fresh verification run of later refactors. The automated references named by the implementation are:

- [`backend/test/sound_shelf/media/chapter_plan_test.exs`](backend/test/sound_shelf/media/chapter_plan_test.exs)
- [`backend/test/sound_shelf/media/chapter_write_test.exs`](backend/test/sound_shelf/media/chapter_write_test.exs)
- [`backend/test/sound_shelf/storage/replace_master_test.exs`](backend/test/sound_shelf/storage/replace_master_test.exs)
- [`backend/test/sound_shelf/storage/replace_candidate_test.exs`](backend/test/sound_shelf/storage/replace_candidate_test.exs)
- [`backend/test/sound_shelf/storage/stable_view_test.exs`](backend/test/sound_shelf/storage/stable_view_test.exs)
- [`backend/test/sound_shelf/storage/chapter_backup_sweep_test.exs`](backend/test/sound_shelf/storage/chapter_backup_sweep_test.exs)
- [`backend/test/sound_shelf_web/controllers/audiobook_preview_test.exs`](backend/test/sound_shelf_web/controllers/audiobook_preview_test.exs)
- [`backend/test/sound_shelf_web/live/audiobook_live/chapters_test.exs`](backend/test/sound_shelf_web/live/audiobook_live/chapters_test.exs)

Use the verification record's narrow support statement: verified current master formats and observed players, not every player or input file.

## Acceptance checks

- **CH1 — Preview:** With a gap near the end of a representative long book, audition it without downloading the whole book. Check keyboard operation and a narrow browser viewport. A quiet gap only becomes a chapter if the user marks it. Preview feedback says when playback did not start; scan feedback distinguishes running, empty, truncated, failed and reopened results.
- **CH2 — Draft:** Mark out of order, unmark, reload, and restart without publishing. Restore exactly the saved marks, numbered in playback order. Reject invalid positions. Two tabs marking different starts must not overwrite each other's changes. A completed quiet-gap scan reopens in the same browser for the unchanged master, including after the original inode is restored; a changed master needs a new scan.
- **CH3 — File:** On verified MP3 and AAC/M4A fixtures, the published file at the same path has the expected ordered chapter times and labels. Include a late first mark: MP3 keeps it; AAC/M4A writes chapter 1 at 0:00 without shifting later starts. Compare its audio stream and existing tags/artwork to the original and navigate a chapter in a compatible player. The file remains downloadable throughout. After success and after reopening, the chapter list is read-only while those chapters are in the file. Restoring the available backup returns the original bytes and makes the same marks editable again; an expired, consumed or missing backup offers no restore. An unrelated book and a book with existing embedded chapters are not changed.
- **CH4 — Failure:** A failed write leaves a playable library file and saved marks. Test interruption around replacement and overlap with a Yoto delivery: no corrupt file, stale edit, or delivery that hashes one version and uploads another.

## Boundaries

- Keep one permanent master. Reuse Phoenix/LiveView, Ash/Postgres, Oban, and the pinned FFmpeg/FFprobe. Persist draft marks in SoundShelf; the finished chapter metadata belongs in the audio file. Use the existing owned-master access policy and never accept a browser-supplied path.
- No waveform editor, chapter title editor, automatic marking or publishing, direct editing of embedded chapters, new public API, or extension change. Changing written chapters means restoring the original first. Format support is for verified current master formats, not a promise about every player or input format.
- Delivery to existing playlists is the separate implemented append capability in [SPEC-yoto-append.md](SPEC-yoto-append.md), not part of this helper. Chapter-aware or marked-chapter delivery of longer books remains separate and unimplemented; the chapter helper performs no Yoto writes. The confirmed chapter-first order takes precedence over the earlier future-milestone order in [the Yoto delivery spec](SPEC-yoto-delivery.md); v0.1 policy stays unchanged. No wider Yoto eligibility, automatic length-based chunks, or other Yoto account writes are authorized here.
