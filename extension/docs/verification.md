# Extraction verification record

Historical evidence for the [extraction spec](../SPEC.md), initially recorded on 2026-10-14 (`d57c565`); the dated sections below extend it through 2026-11-06.

Live verification used Chrome DevTools MCP against the production build installed in Chrome, on a real signed-in helsbib.dk session. Exact execution times and Chrome/OS versions were not recorded.

## Historical automated evidence

The recorded snapshot reported:

- `pnpm exec vitest run`: **142 tests passed across 5 files**.
- `pnpm check`: **0 errors and 0 warnings**.
- `pnpm build`: **passed**.
- The generated Chrome MV3 manifest was inspected: `activeTab` is the only permission; the content script matches only HTTPS `helsbib.dk` and `www.helsbib.dk`, with `all_frames: false` (top frame only).

## Live verification in Chrome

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
- **Firefox:** not tested; deferred.
- **Extension scope:** source and manifest inspection found no extension-originated audio/playlist fetch, download, persistence, or injected page button. Opening the player may cause the site itself to make audio requests.

An attempt on an unsettled page dispatched events but produced no candidates within 10 seconds; its cause is unknown. The recorded live verification confirms activation works when the page is settled. Automated tests cover the extraction deadline and observer/timer cleanup; after a dispatched activation with no result, quarantine remains latched until document reload.

## Optional player cleanup

Player cleanup remains [optional](../SPEC.md#nice-to-have). No verified close-control selector is available, and the extension does not attempt modal cleanup. Whether closing the modal stops audio is unverified.

## 2026-11-05: review popup contract (issue #144)

The result contract replaced `filename` with `sourcePageUrl` (material page URL minus transient `modal` state) and `coverUrl` (nullable), and the popup became a five-field editable review form with a disabled Import action.

Automated evidence at this change: `pnpm exec vitest run` **175 tests passed across 6 files**, `pnpm check` **0 errors**, `pnpm build` **passed**, manifest unchanged (`activeTab` only, exact HTTPS `helsbib.dk` matches, `all_frames: false`).

Live verification used Chrome DevTools MCP with the production build installed on the signed-in representative material page (`work-of:870970-basis:04910567`, "Peter Plys"). Two real extractions ran (both via dispatched activation):

- The cover selector `.material-header__cover img.cover__img` matched exactly one element — the current material's cover — with the URL in a plain `src` attribute (HTTPS host `fbiinfo-present.dbc.dk`, no credentials, no `srcset`/`picture`/lazy attributes). 15 other `cover__img` images on the page (editions, recommendations) were correctly out of scope.
- All five fields rendered labeled and editable with extracted values; Source-page URL preserved path/query and excluded `modal` even though `?modal=player-modal-…` was present in the page URL before the second extraction.
- Copy URL placed exactly the hidden `…/playlist.m3u8` URL on the system clipboard (verified via `pbpaste` pattern match, UUID `2d084d9b-…`); editing the title draft first did not change the copied value. "URL copied" appeared in the `role=status` region after fulfillment.
- Import rendered as a filled full-width button, `disabled`, with the visible "Import is not available yet." note wired via `aria-describedby`.
- Tab order walked title → author → series → source-page URL → cover URL → Copy URL; the disabled Import was skipped. A clear focus ring rendered on Copy URL.
- At 320px emulated width there was no horizontal overflow; at 1440px the layout stayed compact (`main` 308px). Light and dark emulation both rendered with readable contrast.
- Popup network activity was exactly three `chrome-extension://` self-requests — no image, playlist, media, or backend requests.
- A standalone popup opened with an invalid `tabId` rendered the `role=alert` unsupported-tab message.
- Console output contained only safe log facts (counts, booleans, identifiers, elapsed time); no page URLs, playlist URLs, cover URLs, or metadata payloads.
- A second popup mount re-extracted fresh values with no retained draft from the first.

Not verified live: a no-series material page (authorization was scoped to the representative page; automated fixtures cover missing metadata), clipboard-write rejection (cannot be forced; automated tests cover), cancellation/quarantine timing (automated tests cover), and screen-reader announcements. No signed URLs, payloads, or session data were saved.

## 2026-11-06: reviewed import submission (issue #145)

The popup gained an explicit Import approval flow against a build-time configured backend origin (`WXT_SOUND_SHELF_BACKEND_ORIGIN`). Recorded here for the next live gate; no installed-extension submission was authorized this round.

Automated evidence at this change: `pnpm exec vitest run` **323 tests passed across 8 files**, `pnpm check` **0 errors**, `pnpm exec ultracite check` **clean**, `pnpm build` **passed** in these configurations:

- Unconfigured: `host_permissions: []`, `activeTab` only — extraction-only behavior.
- `WXT_SOUND_SHELF_BACKEND_ORIGIN=http://localhost:4000`: `host_permissions: ["http://localhost/*"]`.
- `WXT_SOUND_SHELF_BACKEND_ORIGIN=https://sound.example.test:8443`: `host_permissions: ["https://sound.example.test/*"]` — no hardcoded localhost.
- `WXT_SOUND_SHELF_BACKEND_ORIGIN=http://127.0.0.1:4000`: `host_permissions: ["http://127.0.0.1/*"]` — canonical IPv4 loopback stays a valid development origin.
- Malformed origins fail the build: path suffixes, non-loopback http, DNS names that merely begin with `127.` (e.g. `http://127.example.test:4000`), and hostnames with empty DNS labels or invalid label characters (e.g. `http://.localhost:4000`, `https://example.com.`).

In all builds the content script still matches only HTTPS `helsbib.dk` and `www.helsbib.dk` with `all_frames: false`; no storage, downloads, or broad host permission exists.

Non-mutating probes against the running development backend (`http://localhost:4000`):

- `POST /api/audiobooks` with an empty-attributes envelope returned **400** JSON:API `errors` with native `source.pointer` values (`/data/attributes/author`, `/data/attributes/playlist_url`, `/data/attributes/title`) — the exact pointer shape the popup maps to fields. No record was created.
- `OPTIONS` preflight returned **404** `NoRouteFound` with no `Access-Control-*` headers. Not a blocker by itself: Chrome does not apply CORS to extension-page fetches for origins granted in `host_permissions`. No backend change was made; if a real installed-extension failure proves otherwise, report before touching the backend.
- `GET /api/audiobooks` returned **404** (POST-only route).

Remaining live gates, all unexercised at that point: a real 201 acceptance end-to-end, installed-popup behavior against an authorized helsbib.dk page, Chrome's actual CORS behavior with the granted host permission, keyboard walk including the enabled Import button, and popup-close lifetime against a real accepted import. A real import still requires explicit operator authorization and an authorized test profile/page; neither was available this round. No signed URLs, payloads, or session data were saved.

### Installed-extension end-to-end (same day, authorized run)

A partial live check was then performed with operator authorization. The configured build (`http://localhost:4000`) was loaded into a dedicated throwaway Chrome profile via CDP `Extensions.loadUnpacked` — Chrome 156 silently ignored `--load-extension`, noted for future sessions. The operator opened an authorized `helsbib.dk` work page ("Anna og Elsa får en ny ven"); the installed popup was driven as a real extension page using its `?tabUrl=` selector, so tab selection used the url-prefix path while URL validation, the content-script port, extraction, submission, and UI were all production code.

Verified live:

- **Extraction and gate:** title, series, source URL, and cover URL populated from the real page; `author` was empty (the work lists only reader/company contributors), so Import was correctly disabled until a reviewer typed an author — the edit-and-approve flow working as designed.
- **Explicit approval:** one click on Import sent exactly one `POST {origin}/api/audiobooks` from the extension page to `localhost:4000` — the `http://localhost/*` host permission permitted the request with **no CORS failure**, settling the earlier open question; no backend change is needed.
- **Acceptance:** the backend returned a validated 201; the popup showed "Import accepted … the audio is not ready yet", rendered the validated same-origin item link `/audiobooks/<uuidv7>`, locked all fields, and disabled Import. `GET` on the item link returned **200** with the correct title — durable acceptance confirmed.
- **Lifetime:** closing and reopening the popup produced a fresh extraction with no replayed submission, no stale accepted state, and Import gated again (author empty) — per-session lockout only, nothing persisted.

Additional action-popup checks were then performed (same day, operator-assisted). A real import was not submitted through the toolbar popup.

### Toolbar action popup + keyboard + Copy URL (operator-assisted)

The operator clicked the Bib Grabber toolbar action on the still-open authorized page — no programmatic path exists to the action button (CDP has no action-trigger API; the chrome-devtools MCP `trigger_extension_action` is bound to the MCP's own browser whose `--workspace` root is a stale earlier project directory, and GUI automation was out of scope). The opened popup ran the true production path: `popup.html` with **no selector params**, active-tab query, full URL validation. No second import was submitted.

Verified in the real action popup via CDP:

- **Extraction/gate:** identical state to the tab-driven run — title/series/source/cover populated, `author` empty, Import disabled.
- **Focus order:** Tab walked `title → author → series → source-page → cover → Copy URL`; the disabled Import button was skipped and order wrapped cleanly — all review fields reachable by keyboard before either action.
- **Keyboard activation:** a trusted Enter on the focused Copy URL button produced "URL copied" in the `role="status"` live region; the clipboard received a `https://` URL (length verified, contents not logged or displayed). Exact clipboard equality was not verified in this run. Import stayed disabled throughout; no second submission was made.
- First Enter attempt with `rawKeyDown` produced no activation; `keyDown` (which emits keypress) worked — expected synthesis nuance, not a defect.

No playlist URL, signed URL, raw payload, or session data was logged or saved.
