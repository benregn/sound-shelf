# Verification record

This record separates historical automated/code evidence from live site behavior. Requirements live in [SPEC.md](../SPEC.md); setup and checks live in [README.md](../README.md).

The evidence below was recorded in Git on 2026-10-13–14, with the live-browser update at `d57c565`, and moved into the monorepo at `0433ab7` on 2026-10-16. These are record dates, not a known exact test timestamp. The original notes do not identify the tested commit or Chrome version. Live checks used Chrome DevTools MCP against the production build installed in Chrome and an authorized signed-in helsbib.dk session. No new extension checks were run during the documentation refactor; these observations are not fresh verification.

The approved plan recorded a planning baseline of WXT 0.21.4, Svelte 5.57.2, TypeScript 5.9.3, Node 24.13.0, and pnpm 12.12.1. It did not establish the exact versions used for every result below. Current tool/dependency versions belong to [root Mise configuration](../../mise.toml), [package configuration](../package.json), and [the lockfile](../pnpm-lock.yaml).

## Automated evidence

For the historical working-tree snapshot described by the original record:

- `pnpm exec vitest run`: **142 tests passed across 5 files**.
- `pnpm check`: **0 errors and 0 warnings**.
- `pnpm build`: **passed**.
- The generated Chrome MV3 manifest was inspected: `activeTab` is the only permission; the content script matches only HTTPS `helsbib.dk` and `www.helsbib.dk`, with `all_frames: false` (top frame only).
- The implementation checklist also reported a final scope/security diff review passing without suppressions or test removal. It supplied no separate dated review report; this is a historical checklist claim, not a review rerun.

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

A prior run-3 attempt on an unsettled page dispatched events but produced no candidates within 10 seconds; its cause is unknown. The recorded successful live check confirms activation on a settled page. Automated tests cover the extraction deadline and observer/timer cleanup; after a dispatched activation with no result, quarantine remains latched until document reload.

## Remaining work

The implementation plan and checklist have been consolidated into the spec and this record. Their completion boxes were not evidence that all acceptance criteria passed. Keep the following work discoverable:

- Live no-series material and representative metadata/series-number selectors beyond the Peter Plys example.
- Popup close/reopen and focus behavior, navigation, and quarantine clearing after a full document reload. Check a real missing-player-button page; the recorded live errors cover unsupported tabs and missing receivers, not every error.
- Live clipboard rejection, extreme long-content layout, and actual screen-reader announcements.
- Reconcile keyboard reporting: the retired checklist said “keyboard operation … remain unverified,” while this record contains the specific successful Tab/Enter/clipboard observation above. Both historical statements are retained here; no fresh keyboard check has resolved that reporting discrepancy.
- Refresh automated checks, inspect the production manifest, and review each of the spec's 11 acceptance criteria against automated or documented browser evidence. The retired checklist's test-harness subcriteria were unchecked despite its task-level completion mark; verify managed-tool execution, entrypoint-independent test loading, type checking, and build rather than relying on those boxes.
- Complete the final scope/security and sanitized-artifact review, without suppressions or test removal. README/setup and a sanitized record exist; that alone does not establish release readiness. Fix any discovered defects in the relevant behavior, not an unbounded feature bundle.

Firefox verification remains deferred by the approved spec. It is not an initial Chrome release gate. The historical checklist bundled it with unfinished browser checks; no Firefox result is claimed.

### Optional player cleanup

**Explicitly deferred, not a release gate.** No verified close-control selector is available. The spec forbids guessed selectors, removing modal DOM nodes, or interfering with a pre-existing user player. The extension does not attempt cleanup. If implemented later, separately verify modal closure, whether playback stops, and that cleanup failure leaves the result and Copy URL usable. No playback-stopping behavior is claimed.

No credentials, session tokens, private page content, or authenticated captures are included in this record.
