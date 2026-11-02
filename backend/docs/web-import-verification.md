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
