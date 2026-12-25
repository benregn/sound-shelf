# Chapter helper verification evidence

This is the small, tracked reproducibility record for [chapter-helper verification](chapter-helper-verification.md). It keeps the key inputs and outputs needed to review the claims without depending on the verification machine. Bulky screenshots, complete browser JSON and full command logs are local-only artifacts; they are listed at the end and are not required to reproduce the checks.

## Implementation under verification

The first browser pass ran when the stacked implementation base was `5fa08f4`. Review correctly rejected that as insufficient after the base moved. The branch was first rebased onto `ae4b64a` and re-verified; while that result was being prepared, the base moved again. The final integrated re-verification below ran after rebasing `feat/218-chapter-verify` onto the current `feat/217-chapter-write` head:

```text
e950012b fix(chapters): consume restore claims only after success
```

That head includes the terminal-write and restore-claim fixes from `ae4b64a`. The #218 commits above the base are documentation/test-only; they do not change the runtime write or restore implementation. The browser re-verification used the real local Phoenix application compiled from the final rebased worktree.

Environment: FFmpeg/FFprobe 8.1.3, Elixir 1.20.4/OTP 29, Chrome 159.0.0.0 on macOS, and IINA's bundled libmpv `mpv 0.35.0-419-gf79458476b-dirty` with null audio output.

## Regenerating the media fixtures

The long fixture is a bounded synthetic sine source, not a real book. Four-second digital-silence gaps end at 20:00, 40:00 and 1:04:30:

```sh
ffmpeg -nostdin -hide_banner -loglevel error \
  -f lavfi -i "sine=frequency=220:sample_rate=44100:duration=3900" \
  -af "volume=0:enable='between(t,1196,1200)+between(t,2396,2400)+between(t,3866,3870)'" \
  -ac 2 -c:a libmp3lame -q:a 4 \
  -metadata title="Chapterless 65 Minute Journey Book" \
  -metadata artist="SoundShelf Verification" \
  -metadata album="Chapter helper verification" \
  chapterless-65min.mp3
```

The AAC source used for the first-chapter caveat is also bounded and synthetic:

```sh
ffmpeg -nostdin -hide_banner -loglevel error \
  -f lavfi -i "sine=frequency=440:sample_rate=44100:duration=24" \
  -c:a aac -profile:a aac_low \
  -metadata title="AAC Late First Chapter Fixture" \
  -metadata artist="SoundShelf Verification" \
  aac-player-source.m4a
```

To repeat the application journey, start the project with `devenv up` and the Phoenix server, upload the generated file through the local import form, open the book's chapter helper, scan, preview, mark, save and restore through the browser. The exact expectations are the acceptance checks in [SPEC-chapter-helper.md](../SPEC-chapter-helper.md) and the outputs below. The automation used Ardia only as a browser driver; no application behavior was mocked.

## Browser byte-range result

The quiet-gap scan of the 65-minute MP3 completed in 5.077 s and offered exactly `0:00`, `20:00`, `40:00` and `1:04:30`. This is the exact late-preview media request/response recorded in Chrome:

```json
{
  "previewAudio": {
    "currentTime": 3869.175414,
    "duration": 3900,
    "played": [[3868, 3869.175414]],
    "src": "http://127.0.0.1:4000/audiobooks/01a29419-609d-78a2-9add-14d228d62497/preview"
  },
  "previewMediaRequests": [
    {
      "method": "GET",
      "resourceType": "Media",
      "status": 206,
      "range": "bytes=15335424-",
      "contentRange": "bytes 15335424-15530380/15530381",
      "contentLength": "194957",
      "acceptRanges": "bytes",
      "mimeType": "audio/mpeg"
    }
  ]
}
```

The played range is near the end of the 3,900-second file, while the response was one 194,957-byte partial response rather than the 15,530,381-byte master.

## Race/failure tests on the integrated base

After rebasing onto `e950012b`, the relevant failure/race suites ran with:

```sh
cd backend
MIX_TEST_PARTITION=pi218fix2 ELIXIR_ERL_OPTIONS='+S 4' mix test \
  test/sound_shelf/library/chapter_save_test.exs \
  test/sound_shelf/library/chapter_restore_test.exs \
  test/sound_shelf/storage/replace_master_test.exs \
  test/sound_shelf/storage/chapter_backup_sweep_test.exs \
  test/sound_shelf_web/live/audiobook_live/chapters_test.exs
```

Result: exit 0, **90 passed**, seed 855736. These include terminal-write re-probing for mark and unmark, pre-replacement editability, restore claim protection across the sweep, stale-claim rejection, save/restore exclusion and stale-page refusals.

The PNG artwork chapter-write fixture added in this PR ran with:

```sh
MIX_TEST_PARTITION=pi218png ELIXIR_ERL_OPTIONS='+S 4' \
  mix test test/sound_shelf/media/chapter_write_test.exs
```

Result: exit 0, **12 passed**, seed 877335. It compares the PNG attached-picture payload digest before and after chapter writing for both MP3 and AAC/M4A masters.

The final integrated `mix ci` on `e950012b` passed: exit 0, **1,152 ExUnit tests**, seed 202771, plus 13 JavaScript hook tests, with strict Credo, duplication and architecture checks clean.

## Fresh browser restore/write/playback on `e950012b`

The long book began in its saved chaptered state:

```text
master SHA-256: e47c815fa36ee2ad0585a52f7b1f166d2f4a9ed1ce1bae1bf04df474f24b5349
embedded chapters: 4
pre-chapters backups: 1
```

Restore was triggered through Chrome 159 with the real **Restore original file** button. The page returned to the editable draft with the same four marks. After restore:

```text
master SHA-256: b503c24678e0e39c10d27461518296f8f7b4fbf9f0ac97044ca2009edf89c1a6
embedded chapters: 0
files in .pre-chapters: 0
```

The zero count means both the strict backup name and any `.restore-` claim names were gone after the successful restore. This is the user-visible end of the `e950012b` claim-consumption path.

The same four stored marks were then saved again through the native **Save chapters to file** button. The saved view showed:

```text
Chapter 1 0:00
Chapter 2 20:00
Chapter 3 40:00
Chapter 4 1:04:30
```

FFprobe on the actual application-written MP3 reported:

| Chapter | Start | End | Title |
| --- | ---: | ---: | --- |
| 0 | 0.000000 | 1200.007000 | Chapter 1 |
| 1 | 1200.007000 | 2400.014000 | Chapter 2 |
| 2 | 2400.014000 | 3870.000000 | Chapter 3 |
| 3 | 3870.000000 | 3900.000000 | Chapter 4 |

The application-written MP3 SHA-256 was again `e47c815fa36ee2ad0585a52f7b1f166d2f4a9ed1ce1bae1bf04df474f24b5349`, and one `.pre-chapters` backup existed. The file was left in place for independent review.

The exact libmpv player result for that final application-written file was:

```json
{
  "chapters": [
    { "time": -0.025057, "title": "Chapter 1" },
    { "time": 1199.981943, "title": "Chapter 2" },
    { "time": 2399.988943, "title": "Chapter 3" },
    { "time": 3869.974943, "title": "Chapter 4" }
  ],
  "last_chapter_seek": 3869.974943,
  "mpv_version": "mpv 0.35.0-419-gf79458476b-dirty",
  "opening_time": 0.050121
}
```

The negative/early MP3 times are the documented encoder-delay timeline shift; FFprobe's container times are the authoritative written times.

## AAC/M4A first-chapter output

The browser-created AAC/M4A fixture had one manual late first mark at 13.456 s. The review before writing showed `Chapter 1 starts at 0:00`. After writing, FFprobe reported exactly one chapter:

```json
{
  "id": 0,
  "start_time": "0.000000",
  "end_time": "24.009000",
  "tags": { "title": "Chapter 1" }
}
```

libmpv read it as:

```json
{
  "chapters": [{ "time": 0.0, "title": "Chapter 1" }],
  "last_chapter_seek": 0.050584,
  "mpv_version": "mpv 0.35.0-419-gf79458476b-dirty",
  "opening_time": 0.050584
}
```

An independent ffmetadata probe requesting chapter 1 at 5.123 s and chapter 2 at 13.456 s produced probed starts of 0.000 s and 13.456 s in AAC/M4A. This is the container behavior behind the user-facing caveat.

## Issue #245 chapter-helper UX browser pass

The #245 browser pass used the same FFmpeg/FFprobe 8.1.3 and Elixir 1.20.4/OTP 29 worktree environment, Chrome 159.0.0.0 on macOS, the real Phoenix application at `http://127.0.0.1:4001`, and disposable books staged through the real storage/library paths. No application behavior was mocked. The exact disposable book IDs are local-only because the database and media library are disposable.

### Long scan, cache reopening and byte-range preview

A fresh copy of the 65-minute MP3 fixture was opened in the chapter helper. Its real quiet-gap scan completed with `Scan complete: 3 quiet-gap suggestions.`; the list had four rows because the explicit `0:00 — the start of the book` candidate accompanies the three quiet-gap positions. While the scan ran, the indeterminate elapsed text advanced in whole seconds (observed samples included `4 s elapsed` through `9 s elapsed` under concurrent CI load); there was no percentage or invented phase. Reloading the page then showed:

```text
Reopened the last completed scan: 3 quiet-gap suggestions.
```

The late `1:04:30` preview produced local playback feedback `Playback started for the boundary at 1:04:30.` The audio element reported duration 3,900 s, current time about 3,872.49 s, and played range `[3868, 3872.491442]`. Its media request remained byte-ranged:

```text
GET /audiobooks/<id>/preview                                             206
Range: bytes=15335424-
Content-Range: bytes 15335424-15529765/15529766
Content-Length: 194342
Content-Type: audio/mpeg
```

The response was therefore a 194,342-byte suffix chunk of the 15,529,766-byte master, not a full-file download.

### Many real candidates and close marks

The many-candidate fixture was generated locally as a 1,285-second mono MP3: 330 Hz audio for five seconds followed by three seconds of digital silence, repeated so 160 quiet gaps end before a final tone:

```sh
ffmpeg -nostdin -hide_banner -loglevel error \
  -f lavfi -i "sine=frequency=330:sample_rate=44100:duration=1285" \
  -af "volume=0:enable='between(mod(t,8),5,8)'" \
  -ac 1 -c:a libmp3lame -q:a 5 \
  -metadata title="Many Boundary Candidates Book" \
  -metadata artist="SoundShelf Verification" \
  many-candidates.mp3
```

Its real browser scan showed `Scan complete: showing 150 of 160 quiet-gap suggestions.` and the separate truncation line `Showing 150 of 160 quiet-gap suggestions.` The list had 151 rows: 150 quiet-gap rows plus the explicit book-start row. Thirty scan rows were marked through the page, and two further close positions were marked through `Mark start here`, producing 32 stored marks. The first close rows rendered distinctly as:

```text
Chapter 1 Starts at 0:00    Draft spacing: 0:08.011 to the next start
Chapter 2 Starts at 0:08.011 Draft spacing: 1 ms to the next start
Chapter 3 Starts at 0:08.012 Draft spacing: 454 ms to the next start
Chapter 4 Starts at 0:08.466 Draft spacing: 0:07.556 to the next start
```

Reloading restored both the 32 database-backed marks and the browser-local scan as `Reopened the last completed scan: showing 150 of 160 quiet-gap suggestions.`

### Save, navigation, restore, and unavailable restore

The long-book save/restore pass used a copy of the 65-minute MP3 with 154 stored marks. The scale marks were inserted directly in the disposable database for the stress case; the save, restore, file probes and page interactions themselves ran through the real application. The planned review before saving showed the exact close ranges, including `1:01 → 1:01.001` (`1 ms`) and `1:01.001 → 1:01.456` (`455 ms`). Saving continued across navigation away from the page and back. FFprobe on the written file reported 154 chapters; the close pair and final range included:

```text
Chapter 4:   start 61.000000 end 61.001000
Chapter 154: start 3870.758000 end 3900.000000
```

Dismissing the restore confirmation left the saved page unchanged and started no operation. Accepting it showed the queued restore and then `The original file was restored; the saved marks are editable again.` FFprobe then reported no embedded chapters and the `.pre-chapters` directory was empty. Because restoration reuses the original inode, reloading after restore reopened the previously stored scan for the same master identity. The book was saved again, its backup was removed in the disposable library, and a reload showed `No original backup is available for this audiobook, so these chapters cannot be changed here.` with no restore button while the 154 file-probed chapters remained read-only.

### Keyboard, focus, layout and disabled storage

Keyboard Enter activation of `Mark start here` stored a mark. The focused control had a visible 2 px solid outline in Chrome. Keyboard activation of an unmark button removed that row and moved focus to the next row's Unmark button; removing the final row moved focus back to `Mark start here`. Activating the `Quiet-gap suggestions` jump link moved focus to the labelled `chapter-scan-section` target itself.

At 320, 390, 768, 1024 and 1440 CSS px there was no horizontal overflow. The two-column grid was active at 1024 px and above; measured desktop player-column width was 320 px, with the scan column at 616 px at 1024 px viewport width and 808 px at 1440 px. Rows wrapped and the close millisecond times remained visible.

With `localStorage` and `sessionStorage` methods forced to throw `SecurityError`, the Phoenix LiveSocket still connected and the chapter helper remained usable: a preview could start, `Mark start here` stored `0:13.456` in the AAC fixture, and the page showed the AAC first-start explanation. The only console error in that run came from the development-only external Tidewave toolbar making its own unguarded storage call; the application and theme scripts did not fail.

The AAC review for that stored late first mark showed:

```text
The first marked start is 0:13.456, but AAC/M4A chapter 1 starts at 0:00.
Chapter 1 starts at 0:00 → 0:24
```

### Issue #245 local-only artifacts

The disposable evidence files are under `scratch/browser-245/` in the issue worktree. They include `desktop-reopened-final-scan.png`, `desktop-many-actual-close-marks.png`, `desktop-restored-reopened-scan.png`, `desktop-restore-gone.png`, `disabled-storage-aac.png`, the earlier responsive screenshots, `focused-checks.log`, `assets-build.log`, and `mix-ci-final.log`. The generated media fixtures are in `scratch/browser-245/media/`; they are disposable test files and are not part of the commit.

## Local-only artifacts

The complete artifacts remain only on the verification machine under `/Users/tomas/projects/sound-shelf/scratch/notes-218/` because `scratch/` is git-ignored and includes bulky screenshots and logs. Notable local-only files are:

- `evidence/browser-draft-save-full.json` and `desktop-*.png` / `narrow-*.png` — full original browser journey and layout screenshots;
- `evidence/browser-e950012-*.json` and `e950012-*.png` — the final integrated browser restore/save records;
- `evidence/e950012b-race-tests.log`, `evidence/e950012b-png-artwork-test.log` and `evidence/e950012b-mix-ci.log` — complete command output;
- `evidence/backend-checks.log` — original full backend-check output;
- `media/` — generated local media fixtures.

The tracked outputs above are the reviewable record; the local artifacts are supporting detail, not the source of the verification claims.
