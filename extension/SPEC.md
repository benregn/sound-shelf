# Spec: helsbib.dk audiobook grabber

Status: Approved product contract; extraction and review behavior are implemented, with verification status summarized below.

The [extension submission spec](../SPEC-extension-import.md) owns the approved addition of metadata review and explicit backend submission, including source-page/cover-URL extraction, the primary Import action, and its minimal backend configuration/permission exception. This file remains the narrower extraction/player/result contract. The popup no longer shows a suggested filename or playlist URL; Copy URL remains available as a small secondary button. Player extraction safeguards remain unchanged, and playlist/media requests remain prohibited.

## Objective

Provide a personal browser extension that replaces manual console snippets on helsbib.dk. Opening the toolbar popup on an audiobook detail page should open the site's internal player, extract audiobook information, and offer a button to copy the stream URL.

Success means obtaining the URL and useful metadata without opening developer tools. The extension does not download audio.

## Scope

### Required

- Start extraction when the toolbar popup opens on the active helsbib.dk tab.
- Simulate the supplied player-button mouse-event sequence.
- Wait for the player modal and extract its UUID.
- Extract title, author, optional series, the source-page URL, and an optional cover URL for review in the popup.
- Keep the extracted stream URL hidden and do not generate or display a suggested filename.
- Provide a Copy URL button with success or failure feedback.
- Show clear errors when extraction cannot complete.

### Nice-to-have

Close the site's player after extraction if practical, using only a verified close control associated with a player opened by this request. Do not guess selectors, remove DOM nodes, or interfere with an already-open user player. Cleanup failure must not discard successfully extracted information. Closing the modal may not stop playback; verify actual behavior before claiming that it does.

### Out of scope

- Audio downloading, conversion, or playlist fetching.
- A button injected into the page.
- Other library sites, batch extraction, or automatic extraction on page visits.
- Login automation, access-control bypass, and stream-availability checks.
- Persistent history, general settings, and public distribution. Minimal local/build-time backend configuration is limited to the approved submission capability.

## Approved defaults

- Target Chrome first; Firefox verification is deferred.
- Support HTTPS pages on `helsbib.dk` and `www.helsbib.dk`, not arbitrary subdomains.
- Wait at most 10 seconds for the modal after dispatching the click sequence.
- Missing title or author does not block extraction or copying of a valid stream URL. Leave missing metadata blank for correction in the review form; the submission spec requires title and author before import approval.
- Closing the popup discards its result. Reopening it performs a fresh extraction; no background completion or persistence is promised.

## User flow

1. The user opens a material detail page on helsbib.dk, already signed in if the site requires it.
2. The user clicks the extension's toolbar icon.
3. The popup shows a loading state while checking the active tab and extracting data.
4. If the player button is absent, show “No audiobook player button found on this page.”
5. Census matching player modal elements before activation. If visible candidates identify exactly one UUID and there is no ownership conflict, read and revalidate that already-open player without dispatching events. This no-click path avoids toggling an already-open player.
6. Only when no visible candidate exists, dispatch `mousedown`, `mouseup`, and `click`, in that order, using `MouseEvent` with `bubbles: true`, `cancelable: true`, and the page's `window` as `view`; observe new candidates and wait for the matching player modal.
7. Display the extracted metadata using the submission spec's review form. Keep the playlist URL hidden. Enable Copy URL only when a valid result exists.
8. Copy URL copies only the stream URL, without labels, filename, or extra whitespace. Report “URL copied” only after the clipboard write succeeds. On failure, preserve the result, report the copy error, and allow another explicit copy attempt; do not reveal the playlist URL.

Extraction runs once per popup opening. There is no automatic retry loop. A visible error may direct the user to reopen the popup to try again.

## Extraction rules

### Player and URL

- Button: `[data-cy="material-header-buttons-online-internal-player"]`.
- Modal: `[id^="modal-player-modal-"]`.
- Extract and validate the UUID prefix from `modal-player-modal-<UUID>[-<suffix>]` as hexadecimal groups of lengths `8-4-4-4-12`.
- Treat any `modal-player-modal-<UUID>` ID with an optional `-<suffix>` as a candidate. Group visible candidates by case-normalized UUID; duplicate IDs or suffix variants with one UUID represent one stream, while distinct UUIDs are ambiguous. Malformed matches are logged and ignored.
- Reuse one distinct visible candidate UUID without clicking. On activation, exclude all candidate element references present before dispatch and accept only new visible candidates.
- Build the URL exactly as:

```text
https://audio.api.streaming.pubhub.dk/v1/stream/hls/<UUID>/playlist.m3u8
```

This URL is derived from the DOM. Extraction success does not establish that the URL is playable or downloadable.

### Metadata

- Title: `[data-cy="material-header-content"] h1`.
- Author: `[data-cy="material-header-content"] a` (first matching link, per the supplied snippet).
- Series container: `[data-cy^="material-description-series"]`.
- Series name: the container's first link text.
- Series number: the first numeric match in the container's visible text, per the supplied snippet.
- Trim text and collapse excess whitespace.
- Series is optional. Missing elements or a missing numeric match must not throw; retain a series name if available and omit the number if unavailable.
- Verify representative materials, including a no-series page. If unrelated numbers or selector mismatches appear, report them before broadening the approved parsing rule.
- Source-page URL: retain the current book-details URL with the transient `modal` parameter removed and query parameters sorted, and keep it distinct from the generated playlist URL.
- Cover URL: extract the current book's cover when unambiguously identifiable in the page. Resolve relative image references against the source page. Missing, malformed, or ambiguous cover data leaves the optional field blank and must not fail extraction. Do not fetch images or introduce broader page crawling. Verify the selector against a representative authorized material page during implementation.
- Source-page and cover metadata share the existing material-binding, cancellation, and final revalidation safeguards. Do not combine a prior book's cover or source URL with a new player's UUID.

## Errors and UI requirements

Distinguish at least these cases:

- Unsupported active tab: tell the user to open a helsbib.dk material page.
- Missing player button: report that no audiobook player button was found.
- Modal not available within 10 seconds: report a timeout and suggest checking whether the player opened or sign-in is required.
- Invalid or ambiguous modal UUID: report that the stream identifier could not be extracted.
- Page access or script execution failure: report that the page could not be read. If an activation was dispatched without delivering a result, latch extraction until the user reloads the helsbib.dk document.
- Clipboard failure: report a copy error without discarding the result.

The popup has loading, result, and error states. It must not display a previous tab's result while extracting a new one. Long metadata and editable URLs must wrap or remain accessible without horizontal layout overflow. Buttons must be keyboard accessible and loading/error/copy feedback must be exposed to assistive technology. The submission spec defines the review fields, primary Import action, secondary Copy URL button, and acceptance feedback.

## Execution constraints

Retain WXT, Svelte 5, TypeScript, and pnpm.

The approved extraction design uses a popup connection to the top-frame content script, in the default isolated world. It does not require page-JavaScript globals or a background/service-worker orchestration layer. Register at document idle; page visits alone must not click, read metadata, inject UI, or extract. Accept one extraction request per named port and one per popup opening.

- Keep loading/result/error state separate from clipboard feedback. Use the clipboard API directly from the user's Copy URL action.
- Bind each request to its starting page/material. Abort on port disconnect, context invalidation, replacement, or navigation/material changes. Prevent overlapping activations and stop late result delivery; never combine a prior UUID with a new material's metadata.
- Observe before event dispatch so synchronous modal creation is not missed; check immediately after dispatch and wait only within the deadline. Check cancellation before side effects. Release timers, observers, and listeners on every exit, including abort.
- Revalidate current-player identity before delivery. Do not invent broader correlation rules or choose an arbitrary candidate when evidence is ambiguous.
- Validate incoming message shapes and the result URL's fixed origin/path before rendering/copying. Missing metadata is explicit absence, never a reason to invent values.
- Keep permissions minimal: `activeTab` and the two approved top-frame content-script patterns; no broad `tabs`, `scripting`, storage, downloads, or audio-host access for extraction. Add clipboard permission only after demonstrated need and approval. The backend-origin permission exception belongs to the submission spec.
- If synthetic clicks or the execution world cannot support the workflow, report the blocker rather than silently expanding permissions or adding debugger/access-control workarounds. If opening the player closes the popup or conflicts with its lifetime, report that conflict instead of adding persistence.

## Testing strategy

- Unit/DOM-fixture tests: metadata parsing, source-page/cover-URL extraction, UUID validation, URL construction, optional series/cover, missing fields, and malformed DOM.
- Interaction tests: event order/options, delayed modal creation, already-open player, stale/ambiguous modals, timeout, and clipboard success/failure.
- Popup tests or browser checks: loading, result, error, unsupported-tab behavior, keyboard operation, and long content.
- Real Chrome verification on helsbib.dk: confirm synthetic events open the player, identify the correct modal, and copy the expected URL. Use the user's signed-in session only with permission; never save credentials or private session data in fixtures.
- Use the approved Vitest/jsdom harness, independent of WXT entrypoint/runtime loading, with fake timers and small typed port/clipboard fakes. Use these fakes rather than adding mocking/UI-testing packages without approval.
- Run the [README checks and production build](README.md#tooling-and-commands). Inspect the production manifest's exact source matches/top-frame scope and absence of Google/broad access. Load the production build in a dedicated Chrome testing profile and verify real-site behavior.
- Use only authorized material pages and signed-in test sessions; do not inspect unrelated tabs, credentials, or tokens or commit authenticated captures. Request representative/no-series materials when needed. Record each acceptance case as automated, browser-observed, or still unverified. If checks find defects, add regression evidence for that behavior rather than marking browser-dependent criteria complete from fixtures.
- Before declaring completion, review all 11 acceptance cases and perform a final scope/security review without suppressions or test removal.

No numerical coverage threshold is required for this small personal extension; each acceptance case must have automated or documented browser verification.

## Boundaries

- Always: validate DOM-derived identifiers, render page text as text rather than HTML, keep permissions minimal, clean up waiting timers/observers, and show actionable errors.
- Ask first: add dependencies, expand supported domains, store extracted data, add network requests beyond the approved backend-submission capability, or introduce download functionality.
- Never: bypass authentication/access restrictions, commit secrets or private session data, fetch audio automatically, suppress checks to obtain a green build, or silently expand scope.

## Verification status

The controlling record is [docs/verification.md](docs/verification.md). It separates historical automated evidence, real Chrome extraction checks, the 2026-11-05 review-popup run, the [2026-11-06 installed-extension submission run](docs/verification.md#installed-extension-end-to-end-same-day-authorized-run), and the separate [toolbar action/keyboard/copy record](docs/verification.md#toolbar-action-popup--keyboard--copy-url-operator-assisted). Representative-page extraction, editable fields, copy behavior, focus order, narrow layout, and one authorized backend acceptance have real browser evidence. A no-series page, exact clipboard equality in the latest run, screen-reader announcements, cancellation/quarantine timing in a real browser, Firefox, toolbar-popup submission, enabled-Import keyboard activation, and completion of a real HLS import remain limited or unverified exactly as that record states. Do not use this spec's implementation status to erase those limits.

## Acceptance criteria

1. Opening the popup on a supported audiobook page reads and displays an unambiguous already-open player without clicking, or—when no visible player candidate exists—triggers the supplied mouse events once and displays a result after new matching candidates become available.
2. The extracted URL ends in `/playlist.m3u8` and contains the validated UUID from that player modal; it is available through Copy URL without being displayed.
3. Title, author, series when available, source-page URL, and an identifiable optional cover URL are prefilled from the current page. No suggested filename is generated or displayed.
4. A book without series succeeds with the series field blank.
5. Missing metadata and malformed DOM do not cause an uncaught exception or block an otherwise valid URL.
6. Copy URL copies the exact URL and reports success only when the clipboard write succeeds; failure preserves the result and permits another explicit copy attempt while keeping the URL hidden.
7. Unsupported pages, missing buttons, timeouts, invalid identifiers, and page-access failures produce readable errors with Copy URL unavailable.
8. Waiting is bounded to 10 seconds and temporary observers/timers are cleaned up after success, failure, or cancellation.
9. The extension does not download audio, issue stream/playlist requests, or inject an in-page button. Opening the site's player may trigger the site's own audio requests.
10. Player cleanup, if implemented, is best-effort and never changes a successful extraction into a failure.
11. Type checking, automated tests, production build, and documented real-browser verification pass.

## Design references

Supporting references for the approved design: [WXT execution worlds](https://wxt.dev/guide/essentials/content-scripts.html#isolated-world-vs-main-world), [Chrome ports and lifetime](https://developer.chrome.com/docs/extensions/develop/concepts/messaging#long-lived-connections), [static content scripts](https://developer.chrome.com/docs/extensions/develop/concepts/content-scripts), [activeTab](https://developer.chrome.com/docs/extensions/develop/concepts/activeTab#what-activetab-allows), [clipboard promises](https://developer.mozilla.org/en-US/docs/Web/API/Clipboard/writeText), and [Vitest DOM environments](https://vitest.dev/guide/environment.html).
