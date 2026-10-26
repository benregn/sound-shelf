# Extraction verification record

Historical evidence for the [extraction spec](../SPEC.md), not verification of the planned backend-submission capability or the current worktree. The original notes were committed on 2026-10-13 (`f381c79`) and updated through 2026-10-14 (`d57c565`), before the extension moved into `extension/` on 2026-10-16 (`0433ab7`). Exact execution times and Chrome/OS versions were not recorded.

The approved plan recorded a baseline of WXT 0.21.4, Svelte 5.57.2, TypeScript 5.9.3, Node 24.13.0, and pnpm 12.12.1. This is a planning snapshot, not proof of the tool versions used in every later check; current versions belong to lockfiles and `mise.toml`.

Live verification used Chrome DevTools MCP against the production build installed in Chrome, on a real signed-in helsbib.dk session. No credentials or session data are included. Commands below were run from the then-extension project root (now `extension/`). None was rerun as part of documentation consolidation.

## Historical automated evidence

The recorded snapshot reported:

- `pnpm exec vitest run`: **142 tests passed across 5 files**.
- `pnpm check`: **0 errors and 0 warnings**.
- `pnpm build`: **passed**.
- The generated Chrome MV3 manifest was inspected: `activeTab` is the only permission; the content script matches only HTTPS `helsbib.dk` and `www.helsbib.dk`, with `all_frames: false` (top frame only).

## Live verification — Chrome

### Toolbar activation and extraction

Using the real toolbar action on the signed-in Peter Plys material page, the extension dispatched its synthetic click sequence and opened the player. Extraction returned:

- URL: `https://audio.api.streaming.pubhub.dk/v1/stream/hls/2d084d9b-6665-432c-bce8-06dc65688d44/playlist.m3u8`
- Title: `Peter Plys : den komplette samling af fortællinger og digte`
- Author: `A.A. Milne`
- Series: `{name: "Peter Plys", number: "1"}`
- Suggested filename: `A.A. Milne - Peter Plys 1 - Peter Plys den komplette samling af fortællinger og digte.ts`

The popup rendered the extracted result. The real already-open-player path was also exercised: because the site reopens the player on reload when `modal=player-modal-<UUID>` is in the URL, the popup read the existing result with **zero dispatched events**.

### Copying, feedback, and errors

- The system clipboard (`pbpaste`) contained exactly the extracted URL after Copy URL was used.
- “URL copied” feedback rendered in the `role=status` live region.
- Unsupported-tab and no-receiver errors (including the “reload the page” guidance) rendered correctly with `role=alert`.
- Screenshot: [`assets/popup-verified.png`](assets/popup-verified.png). It shows the rendered result, normal text wrapping, and copy feedback.

### Verified site behavior and modal identity

- The only elements with modal-player IDs were duplicate same-ID `-description` elements; there was no exact-ID root element.
- Opening the player appends `?modal=player-modal-<UUID>` to the SPA URL and re-encodes existing query parameters.
- The site reopens the player on reload when that modal parameter is present.
- When not signed in, the site opens `modal=online-internal-modal-<id>` instead, showing its sign-in prompt.

These observations agree with the extractor's candidate handling: visible elements with a valid UUID prefix and optional suffix are candidates; same-UUID duplicates represent one stream, while distinct UUIDs are ambiguous. The URL identity check ignores only the `modal` query parameter. The live already-open path confirms result reuse without activation; the live toolbar path confirms activation and extraction on a settled page.

## Acceptance-criteria evidence and remaining limits

- **Activation, metadata, filename, and current result:** verified live as described above. Automated tests also cover the event sequence, port behavior, metadata parsing/normalization, series extraction, and filename construction.
- **No-series page:** not live-tested. The no-series filename behavior is covered by automated fixtures only.
- **Copy URL:** successful real Chrome copy and status feedback verified. Clipboard rejection behavior is covered by code/tests, not live-tested.
- **Errors:** unsupported-tab and missing-receiver errors verified live; other extraction/error cases have automated coverage.
- **Popup lifetime and cleanup:** already-open reuse required no dispatched events. Closing/reopening the popup, focus behavior, and quarantine clearing after a full reload were not separately tested live. Automated tests cover cancellation, cleanup, replacement, navigation/material changes, and invalidation.
- **Layout:** normal wrapping is visible in the saved screenshot. Extreme long-title/URL cases were not tested.
- **Accessibility:** `role=status` and `role=alert` were verified in the accessibility tree. Keyboard operation was verified live: Tab focused Copy URL, Enter activated it, the clipboard received the exact URL, and "URL copied" appeared in the live region. Actual screen-reader announcements were not tested.
- **Firefox:** not tested.
- **Extension scope:** source and manifest inspection found no extension-originated audio/playlist fetch, download, persistence, or injected page button. Opening the player may cause the site itself to make audio requests.

A prior run-3 attempt on an unsettled page dispatched events but produced no candidates within 10 seconds; its cause is unknown. The recorded live verification confirms activation works when the page is settled. Automated tests cover the extraction deadline and observer/timer cleanup; after a dispatched activation with no result, quarantine remains latched until document reload.

## Optional player cleanup

**Explicitly deferred.** No verified close-control selector is available. The [extraction spec](../SPEC.md#nice-to-have) requires a verified control associated with a player opened by this request, forbids guessed selectors/DOM removal, and protects an already-open user player. The extension does not attempt modal cleanup. Whether closing the modal stops audio is unverified; no such behavior is claimed.

## Outstanding work

The remaining limits above are still open verification work, not completed tasks. Use the [README procedure](../README.md) to build/load a fresh extension and rerun checks before a new completion claim. Finish representative/no-series page coverage, remaining live error/copy-failure cases, popup close/reopen/focus and full-reload quarantine behavior, extreme long-content layout, and actual screen-reader announcements. Review all 11 extraction acceptance cases against the resulting evidence and perform a final scope/security review without suppressions or test removal. Optional cleanup and Firefox remain deferred, not required release gates.

The live Tab/Enter observation does not establish screen-reader behavior. Automated coverage and previously observed core behavior do not close the remaining live cases.

Keep evidence sanitized: no credentials, session tokens, private page content, or authenticated captures. If verification exposes a defect, fix and recheck the relevant behavior rather than treating prior completion checkmarks as proof.
