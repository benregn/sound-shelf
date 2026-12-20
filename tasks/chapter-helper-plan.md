# Plan: Chapter helper

Proposed implementation of the [chapter-helper spec](../SPEC-chapter-helper.md). The first release stops at verified chapter tags in the library file. Each phase has a check before the next one starts.

**Approach:** Suggest quiet gaps, let the user decide, and write the chosen starts only on request. Manual-only marking would leave the search to the user; automatic splitting would produce listening boundaries they don't want. A tagged export would preserve the original bytes but wouldn't update the file other apps already read. Keep the helper on the book page and the audio processing in the existing backend.

## 1. Prove scan, playback and tagging on fixtures

- [ ] Run the pinned FFmpeg's [`silencedetect`](https://ffmpeg.org/ffmpeg-filters.html#silencedetect) on known gaps and a representative long, chapterless book. Check runtime, output size and whether ordinary pauses drown out useful spots. Use the end of a gap as a starting suggestion. Set one useful threshold and finite time/output bounds, not a settings panel.
- [ ] On disposable MP3 and AAC/M4A files, use FFmpeg's [chapter metadata format](https://ffmpeg.org/ffmpeg-formats.html#metadata) and stream-copy. Probe chapter times and compare compressed audio, tags and artwork with the original. Try a compatible player, including a file with its first mark after 0:00. Verify MP3 keeps the late start and AAC/M4A starts chapter 1 at 0:00 while retaining later starts. Suggest 0:00 as a selectable start; never turn a suggestion into an extra chapter. If players can't reliably reach the opening audio, revisit this before settling the UI. Also prove late-book seeking through the owned-master access path; the current [download controller](../backend/lib/sound_shelf_web/controllers/audiobook_download_controller.ex) only serves an attachment.

**Checkpoint:** See the [spike results](chapter-helper-spike.md#checkpoint-a): GO with the accepted AAC/M4A caveat that chapter 1 starts at 0:00. Verify all other chapter times against the fixture tolerance. No library files are changed by this phase.

## 2. Make chapter review resumable

- [ ] Start with an on-demand scan through the existing media runner in a LiveView background task. Keep suggestions in page state and rerun on request; marks survive either way. Show scanning, no gaps and failure. Move the scan to Oban and store its bounded results only if the Phase 1 timing makes a page-bound scan impractical. Reuse one seekable inline player for previews and manual marks; keep the attachment route unchanged.
- [ ] Store individual marks in Postgres through Library actions. Mark/unmark adds or removes one validated book/timestamp, never replaces the whole list from a browser tab. Acknowledge changes after persistence and derive numbers from the saved order. No master-version column or draft revision history.

**Checkpoint:** ExUnit and PhoenixTest prove mark/unmark, invalid input, independent changes in two tabs, and reload with real persistence. In a real browser, review a late gap and resume the same book after a restart. No code in this phase replaces the master.

## 3. Publish verified chapters to the existing file

- [ ] Before enabling replacement, give the existing [Yoto sender](../backend/lib/sound_shelf/yoto/delivery_orchestrator.ex) a stable view of the owned file for both checksum and upload (for example, a short-lived private hard link on the same filesystem). Check size on that same file and release it after upload. Test replacement between the two reads. This is an internal safeguard; no cross-feature lock or change to Send/Retry behavior.
- [ ] Show the starts that will be written, including chapter 1 at 0:00 for AAC/M4A, and warn that changes after writing require restoring the backed-up original while it remains. **Save chapters to file** starts one durable job for the book. Hold marks steady until the job finishes, so an interrupted job can retry the same set. Use one narrow [Storage](../backend/lib/sound_shelf/storage.ex) operation for owned paths, a private sibling temporary file, file/directory sync and atomic replacement. Compare the candidate with the current master: compressed audio must be identical and supported tags, artwork and ordered chapter times/labels must match the format-specific starts shown for review. Reuse the [media](../backend/lib/sound_shelf/media.ex) checks where applicable, not the import verifier that needs the already-cleaned-up source.
- [ ] On retry, probe the master. If it has no chapters, write the reviewed starts; if its chapters match the same format-specific starts and labels, finish without rewriting; otherwise refuse. Keep the saved marks editable after a definite pre-replacement failure and read-only after success while the chapters are in the file, including after reload. No generic recovery machinery or direct post-save editing path; restoring the backup is the supported correction path.

**Checkpoint:** Cover a bad remux, a stale draft, duplicate save, restart around the replacement, and overlap with a send. No failed pre-replacement attempt changes the original; no crash or overlap leaves partial audio or loses marks. Keep the ordinary Yoto regression tests passing without sending to a live account.

## 4. Verify the whole journey

- [ ] On a representative long book, find a gap, confirm and renumber marks, reload before publishing, then write tags. Open the same file in a compatible player and check the new chapters. Check that the AAC/M4A review and saved views both show chapter 1 at 0:00 when the first draft mark was later. Check desktop, narrow layouts, and keyboard navigation. Document verified formats and any limits rather than promising every player will read the tags.
- [ ] Run the backend checks from `backend/` inside `devenv shell`, with project Postgres started via `devenv up` as in the [backend README](../backend/README.md#checks-and-media-prerequisites):

  ```sh
  mix test test/sound_shelf/storage_test.exs test/sound_shelf/yoto/delivery_worker_test.exs
  mix test test/sound_shelf_web/controllers/audiobook_download_controller_test.exs test/sound_shelf_web/live/audiobook_live/show_test.exs
  mix compile --warnings-as-errors
  mix assets.build
  mix ci
  ```

**Checkpoint:** All spec checks pass, including the new focused tests and player/browser evidence. Once approved, link the new spec from the initiative spec and align the future Yoto roadmap there without changing v0.1 behavior.

## Later Yoto phases

- **Longer books:** Consume confirmed chapter boundaries from the master and verify a multi-chapter playlist end to end. Establish track and playlist limits, and what to do when a single chapter or the full book exceeds them, before changing eligibility. Do not silently split by clock time.
- **Existing playlists:** Specify it as a separate user action. Verify that appending preserves the playlist's existing chapters, metadata and concurrent changes before any live update. It need not wait for longer books if it only appends books that already qualify.

No dependency upgrade, Yoto API boundary investigation, deletion flow, or unrelated CI cleanup is required to start the chapter helper.
