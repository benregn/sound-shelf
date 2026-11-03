# Web import form verification

Evidence for the `/imports/new` form checks of the HLS import work, recorded on
2026-11-02 against the local development server on `localhost:4000` with Chrome
driven through DevTools. No credentials, session data, or private media are
recorded here; the upload fixture was a generated MP3 with a deliberately long
name, and the playlist values below are synthetic.

## Automated checks

Run from `backend/` with Postgres and FFmpeg/FFprobe 8.1.1 (mise):

- `mix test test/sound_shelf_web/live/import_live/new_test.exs test/sound_shelf/library/hls_acceptance_test.exs` — 55 passed.
- `mix compile --warnings-as-errors` — clean.
- `mix assets.build` — clean.
- `mix ci` — 577 tests passed, format check, `credo --strict` (no issues),
  `ex_dna --max-clones 0` and `reach.check --arch --smells` all passed.

## Browser evidence (verified in this environment)

Form and mode-switch behavior, observed in two sessions on the unmodified page:

- Upload mode renders labeled controls with required Title and Author, a
  disabled Playlist URL, and the file input described by its guidance.
- Switching to HLS playlist enables and requires the playlist, disables the
  file input, keeps every entered value, and shows "Selected files are ignored
  for HLS" next to the retained entry. Switching back disables the playlist
  while retaining its (invalid) value and re-enables the file input.
- An upload submission with an invalid inactive playlist reached the server —
  the disabled control did not block native validation — and was refused with
  "The upload was not accepted. / A title is required." The refused field
  exposes `aria-invalid="true"` and a description that resolves to its own
  error element in the accessibility tree.
- An HLS submission with a syntactically valid non-HTTPS playlist passed native
  URL validation, reached the server, and was refused with "The import was not
  accepted." Mode-specific wording is used for both outcomes.
- No horizontal overflow: document scroll width equals the viewport at 1200 px
  and at 390 px emulated width with a 76-character title and a 70-character
  file name, and at 320 px in the earlier session with a 113-character title
  and a long file name.
- Focus traversal follows the DOM order (source, title, author, series, source
  details, cover, playlist, file, submit). Zero console errors or warnings; all
  observed network requests returned 200.
- An earlier session on the same page uploaded a real generated MP3
  successfully: the acceptance committed and the page navigated to the
  audiobook.

## Explicitly unverified

These items are historical: they describe the session above, which ran on a
development server without `SOUND_SHELF_STORAGE_ROOT`. The section
[Issue #108 — real HLS completion](#issue-108--real-hls-completion) supersedes
the first two of them for its own run only.

- A real HLS import could not be approved end to end: no authorized supported
  HLS source is available, and this development server runs without
  `SOUND_SHELF_STORAGE_ROOT`, so the reservation is refused before any media
  work. Media acquisition, preparation, and completion are UNVERIFIED. No
  public media was fetched.
- Backend execution continuing independently of the browser was not exercised
  in a live run; the single-consumer queue behavior is covered by the test
  suite only.
- The pending/"being accepted" status was not observed live — every reachable
  outcome in this environment is a refusal. It is covered by the suite's
  pending-state tests.
- Screen reader announcements are inferred from roles and ARIA attributes in
  the DOM only; no assistive technology was run.

## Issue #108 — real HLS completion

A live end-to-end run of the authorized HLS import in
[issue #108](https://github.com/benregn/sound-shelf/issues/108): one browser
approval on `/imports/new`, ordinary Oban processing, and a verified published
master. Recorded on 2026-11-03 against the local development server on
`localhost:4000`.

- Tested commit: `eb82454f0a51593f77134605449c042c04aa873e` (branch
  `test/108-live-hls-verification`, created from `main`).
- Tools: Elixir 1.20.4, Erlang/OTP 29, PostgreSQL, FFmpeg and FFprobe 8.1.1,
  Chrome driven through the chrome-devtools MCP server.
- Source: the operator-supplied HLS playlist in issue #108. The URL, the
  playlist body, the key and the segment URLs are not copied here.

### Runtime configuration

- The development server was restarted with `SOUND_SHELF_STORAGE_ROOT` set to
  a dedicated private, application-owned root outside `priv/static`, so the
  running code, the built assets and the source tree all matched the tested
  commit (`mix compile --warnings-as-errors` was clean before the start; the
  development watchers built the assets at start). The path is machine
  specific and is not committed. The previous development server on the same
  port ran without a storage root.
- Exactly one `imports` consumer was active. The only other Phoenix process on
  the machine listens on port 4010 and runs with `MIX_ENV=test`, so it uses the
  separate `sound_shelf_test` database with Oban in manual mode and consumes no
  import job. `pg_stat_activity` showed a single group of connections to
  `sound_shelf_dev`, and the Oban registry of the tested node held the
  `imports` producer.

### The approval

The form was filled in the browser with the source selector on **HLS
playlist**, title `HLS verification 108`, author `Issue 108`, and the
optional series, source details and cover fields left empty. The form was
submitted exactly once.

- Audiobook: `01a1a07a-b1d8-7e1f-b580-2e7cc5320f02`
- Oban job: id `2`, worker `SoundShelf.Library.ImportWorker`, queue `imports`
- Job arguments: the audiobook ID and nothing else.

### What was observed

- The detail page showed `Working` / "The import is running." at submission
  and then updated itself to `Ready` / "The audio is prepared and can be
  downloaded." with a download link.
- The page was open while the queue worked: it showed `Working` and then
  updated itself to `Ready` without a reload. Afterwards the browser navigated
  to the library and back to the detail page, and both fresh page loads read
  the persisted ready state and the download link from the database. The
  completion was performed by the queue and persisted, not by the page.
- The persisted record: `state = ready`, `activity = nil`, `last_error = nil`,
  `cover_error = nil`, `master_path = "Issue 108/HLS verification 108/HLS
  verification 108.m4a"`, `upload_path = nil`. The acquired source was removed
  by the targeted cleanup after the ready commit; the book directory holds only
  the owner marker and the published master.
- The persisted job: `state = completed`, attempt `1` of `3`, no recorded
  errors. Timeline in UTC: inserted `08:15:57.97`, started `08:15:58.01`,
  verifying activity recorded `08:16:39`, master published and the record
  marked ready `08:16:48.02`, source reference cleared `08:16:48.03`, job
  completed `08:16:48.03`.

### The published master and the download

- Master: 3,762,528 bytes, AAC (LC) audio in an MPEG-4/M4A container
  (`major_brand` `M4A `), mono, 44,100 Hz, 56,212 bit/s audio stream,
  57,760 bit/s container, duration 521.118 s with the container and the stream
  duration in agreement. The container tags carry the entered title
  `HLS verification 108` and artist `Issue 108`.
- Download: `GET /audiobooks/01a1a07a-b1d8-7e1f-b580-2e7cc5320f02/download`
  returned `200` with `content-type: audio/mp4` and `content-length:
  3,762,528`. The downloaded bytes are the published master: identical size,
  identical SHA-256
  (`b4b7fb2d11c9e75e8c0082e5ba54adb36e1b86774eefaa9f37ef1584c790bea9`) and no
  byte difference.
- Independent checks on the downloaded master: a restricted full decode
  (`ffmpeg -xerror`, `protocol_whitelist file`) exited `0` with no diagnostics,
  and an `ebur128` measurement reported an integrated loudness of `-16.3 LUFS`
  (gate: within `-16 LUFS` ±1 LU) and a true peak of `-1.1 dBFS` (gate: at or
  below `-1 dBTP`). Both existing gates hold.
- Browser playback: an audio element on the same ID-based download URL played
  in Chrome — duration 521.118 s, playback time advanced (3.41 s after four
  seconds, 32.2 s when it was paused), `readyState` 4, no media error. This is
  a technical playback check, not a human listening test; the application
  itself offers only a download link and no player.
- Console and network: zero console errors and zero warnings over the whole
  preserved session. Every application request returned `200`; the only
  non-200 responses were the development debugger's own `GET /config` probes,
  which the application has no route for.

No code change was needed for this run, and no media or security gate was
changed, relaxed or bypassed.

### Limitations of this evidence

- The recording is not fixed. This run acquired the short variant of the
  authorized recording, 521.118 s, while the earlier standalone acquisition
  recorded in [local media](local-media.md#observed-result-on-the-authorized-recording)
  saw 8,035.301 s for the same playlist reference. The run proves the
  browser-to-published-master path end to end; it does not show that an entire
  audiobook was imported, and it says nothing about the content of the
  recording.
- The application records no loudness, peak or duration measurement for a run.
  The numbers above are an independent local re-measurement of the published
  master. The pipeline's own duration comparison was made against the
  retained source, which the cleanup removed after the ready commit, so it
  could not be repeated afterwards.
- The cover path was not exercised: no cover image URL was supplied, so no
  cover fetch, no cover embedding and no artwork warning happened.
- The title and the author are synthetic test labels, not the recording's own
  metadata. The master carries the entered values.
- The imported item is kept: the audiobook and its published master remain in
  the storage root and in the library. Nothing was deleted.
- One node and one job were observed. Multi-node queue behaviour, an automatic
  retry, the guarded retry action and the failure paths were not exercised
  live and remain covered by the test suite only.
- The import finished in about fifty seconds, while the detail page was still
  open, so no run here observed an import still processing after the page was
  closed. What is observed is that the queue performed the work, that the
  result was persisted, and that a reopened page read that persisted result.
