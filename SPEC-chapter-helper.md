# Spec: Chapter helper

Status: Reviewed v0.2 scope; implementation not started. This is a local library capability; it depends on the ready master, not the Yoto connection. See the [phased plan](tasks/chapter-helper-plan.md).

## Objective

Help the SoundShelf user find and mark real chapter starts in a ready book that has no embedded chapters. The result is one audio file in the existing library folder, with chapters that a compatible player can read. No Yoto account is needed to do this.

## What the user can do

1. **Find and listen.** Open the chapter helper from an eligible book. SoundShelf suggests quiet gaps, not inferred chapter names or guaranteed boundaries. Play short audio around a suggestion without listening through the whole book. Use the same player to mark a start the scan missed, including the beginning. An empty or failed scan does not erase marks or prevent manual marking.
2. **Mark and resume.** Mark or unmark a start. Only marked starts receive sequential `Chapter 1`, `Chapter 2`, … labels, in playback order. Each acknowledged change is already stored by SoundShelf; a reload or restart restores the marks and numbering. A failed write is visible and never reported as saved. Marks are drafts until explicitly written to the file.
3. **Review and write chapters.** Review the marked starts before choosing **Save chapters to file**. Warn before writing that SoundShelf cannot correct chapters afterward in this release. Keep the existing library file's path, audio, supported non-chapter tags and artwork. Do not re-encode or drop the audio before the first mark. On MP3, preserve a first mark after 0:00. On AAC/M4A, chapter 1 starts at 0:00 even if the first mark is later; show that saved start before confirmation and preserve all later marks. Do not insert an extra chapter. After success, downloads and other apps see the same chaptered file, and SoundShelf shows the chapter starts written to the file as read-only. On failure before replacement, the original stays intact and the marks are still available. If interrupted after replacement, check the chapters in the actual file before reporting success or allowing another write.

## Acceptance checks

- **CH1 — Preview:** With a gap near the end of a representative long book, audition it without downloading the whole book. Check keyboard operation and a narrow browser viewport. A quiet gap only becomes a chapter if the user marks it.
- **CH2 — Draft:** Mark out of order, unmark, reload, and restart without publishing. Restore exactly the saved marks, numbered in playback order. Reject invalid positions. Two tabs marking different starts must not overwrite each other's changes.
- **CH3 — File:** On verified MP3 and AAC/M4A fixtures, the published file at the same path has the expected ordered chapter times and labels. Include a late first mark: MP3 keeps it; AAC/M4A writes chapter 1 at 0:00 without shifting later starts. Compare its audio stream and existing tags/artwork to the original and navigate a chapter in a compatible player. The file remains downloadable throughout. After success and after reopening, the chapter list is read-only. An unrelated book and a book with existing embedded chapters are not changed.
- **CH4 — Failure:** A failed write leaves a playable library file and saved marks. Test interruption around replacement and overlap with a Yoto delivery: no corrupt file, stale edit, or delivery that hashes one version and uploads another.

## Boundaries

- Keep one permanent master. Reuse Phoenix/LiveView, Ash/Postgres, Oban, and the pinned FFmpeg/FFprobe. Persist draft marks in SoundShelf; the finished chapter metadata belongs in the audio file. Use the existing owned-master access policy and never accept a browser-supplied path.
- No waveform editor, chapter title editor, automatic marking or publishing, editing any embedded chapters after writing, new public API, or extension change. Format support is for verified current master formats, not a promise about every player or input format.
- No wider Yoto eligibility, automatic length-based chunks, modifying existing playlists, or other Yoto account writes. Chapter-aware long-book delivery and adding to an existing playlist remain separate follow-ups. The confirmed chapter-first order takes precedence over the earlier future-milestone order in [the Yoto delivery spec](SPEC-yoto-delivery.md); v0.1 policy stays unchanged.
