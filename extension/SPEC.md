# Spec: helsbib.dk audiobook grabber

Status: Approved by the user. Extraction has an existing implementation; [verification evidence](docs/verification.md) distinguishes observed behavior from remaining limits. Requirements approval is not proof that every live case passed.

## Relationship to approved submission

This spec owns extraction, DOM/UUID validation, cancellation/staleness, suggested filenames, and Copy URL. The [submission spec](../SPEC-extension-import.md#tech-stack-and-existing-contract) owns the narrow exception permitting explicit approved backend submission and minimum backend-origin configuration/permissions. It does not permit extension-side playlist/media fetching, stream checks, downloading, source-session forwarding, or persistent history. Nullable extraction metadata is not necessarily valid [approved backend input](../SPEC-audiobook-backend.md#ash-domain).

## Objective

Provide a personal Chrome extension replacing manual console snippets on helsbib.dk: opening the toolbar popup obtains the stream URL and useful metadata without developer tools, then offers Copy URL. It does not download audio. Shared personal-use conventions are in the [initiative objective](../SPEC.md#objective).

## Scope

Required behavior is the [popup user flow](#user-flow), [extraction rules](#extraction-rules), and [error/accessible feedback](#errors-and-ui-requirements) below.

### Nice-to-have

Close the site's player after extraction only if a safe, small implementation is practical. Cleanup is optional, not a release gate, and failure must not discard a successful result or Copy URL. Use verified site controls, never guessed selectors or removing DOM nodes. Associate cleanup with the player opened by this request without broadening permissions or interfering with an already-open user player. Modal closure does not prove audio stopped; verify those separately before claiming either. [Current cleanup evidence](docs/verification.md#task-5--player-cleanup) records its limits.

### Out of scope

- Audio downloading, conversion, playlist fetching, or stream-availability checks.
- Injected in-page buttons, batch extraction, or automatic extraction on page visits.
- Other sites/domains beyond the defaults below.
- Login automation or access-control bypass.
- Persistent history/settings, except the [limited submission configuration](../SPEC-extension-import.md#configuration-permissions-and-request-safety).

## Approved Defaults

- Target Chrome first; Firefox verification is deferred.
- Support HTTPS pages on `helsbib.dk` and `www.helsbib.dk`, not arbitrary subdomains.
- Wait at most 10 seconds for the modal after dispatching the click sequence.
- Missing title or author does not block extraction of a valid stream URL. Display missing fields as “Not available” and construct the filename from available fields, falling back to `Audiobook.ts`.
- Closing the popup discards its extraction result. Reopening performs fresh extraction; no background extraction completion or persistence is promised. Accepted backend imports follow the separate submission lifetime contract.

## User Flow

1. The user opens a material detail page on helsbib.dk, already signed in if the site requires it.
2. The user clicks the extension's toolbar icon.
3. The popup shows a loading state while checking the active tab and extracting data.
4. If the player button is absent, show “No audiobook player button found on this page.”
5. Census matching player modal elements before activation. If visible candidates identify exactly one UUID and there is no ownership conflict, read and revalidate that already-open player without dispatching events. This no-click path avoids toggling an already-open player.
6. Only when no visible candidate exists, dispatch `mousedown`, `mouseup`, and `click`, in that order, using `MouseEvent` with `bubbles: true`, `cancelable: true`, and the page's `window` as `view`; observe new candidates and wait for the matching player modal.
7. Display the extracted information. Enable Copy URL only when a valid result exists.
8. Copy URL copies only the stream URL, without labels, filename, or extra whitespace. Report “URL copied” only after the clipboard write succeeds. On failure, keep the URL visible and selectable and report the copy error.

Run once per popup opening, without an automatic retry loop. A visible error may suggest reopening to try again, subject to the reload latch below.

## Extraction Rules

[Live evidence and its limits](docs/verification.md#acceptance-criteria-evidence-and-remaining-limits) qualify site behavior; fixtures alone do not prove selectors work on every representative material.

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

The URL is DOM-derived; extraction success does not establish playability or downloadability. Opening the site's player may cause the site itself to request audio; that is not an extension-originated media request.

### Metadata

- Title: `[data-cy="material-header-content"] h1`.
- Author: `[data-cy="material-header-content"] a` (first matching link).
- Series container: `[data-cy^="material-description-series"]`.
- Series name: the container's first link text.
- Series number: the first numeric match in the container's visible text.
- Trim text and collapse excess whitespace.
- Missing elements/numeric matches must not throw. Retain a series name when available and omit an unavailable number. Series is optional.

Verify representative series text; report selector mismatches before broadening numeric parsing.

### Suggested Filename

```text
Author - Series Name Number - Title.ts
Author - Title.ts                       (no series)
```

Omit unavailable parts rather than inserting `undefined`, `null`, or empty separators. Replace path separators, control characters, and filename-invalid characters (`<>:"/\\|?*`) with safe separators; remove trailing spaces/periods before adding `.ts`. This is a suggestion for an external tool, not a storage instruction or promise to convert/download HLS as a transport-stream file.

## Extraction architecture and internal contract

### Popup and content ownership

Keep the Svelte popup and a narrowly scoped top-frame content script. The popup validates the active tab against the [approved hosts](#approved-defaults), connects using a named `browser.tabs.connect` port with `frameId: 0`, and sends one extraction request. Loading/result/error state is distinct from clipboard feedback so copying cannot destroy a result.

Disconnect on popup unmount. While open, treat missing receivers, tab navigation, and unexpected disconnects as page-access errors. Use `navigator.clipboard.writeText` directly from the Copy URL click; additional clipboard permission requires demonstrated browser need and approval.

Register the content handler at document idle, in the default isolated world; DOM/event APIs do not require page JavaScript globals. Do not read/click/extract or inject UI merely on page visits. No background/service-worker orchestration layer is needed for extraction; this does not constrain the separately approved trusted-context backend client.

### Extraction helper

Keep DOM workflow/types in `src/lib/audiobook.ts`, testable without WXT globals. Accept a document and cancellation signal; use that document's window for events. Capture existing candidates and install observation before dispatch so synchronous modal creation cannot be missed. Follow the [user-flow activation gate](#user-flow), check immediately, then observe relevant changes until success/deadline.

Bind each request to the starting page/material. Abort or fail on identity changes; never combine another material's metadata and UUID. Require explicit current-player evidence, not guessed correlation or first-candidate selection.

Use an `AbortController` per extraction. Abort on port disconnect, content-script invalidation, or replacement by a newer request. Prevent overlapping event sequences; stop delivery after cancellation. Check cancellation before side effects and clean timers, observers, and request listeners in all completion paths, including `finally` cleanup.

### Small internal contract

Keep this internal and unversioned; no messaging library, schema dependency, or multi-site framework is needed.

- Request: `{ type: 'extract' }`; one accepted request per named port.
- Success: `{ type: 'result', data: { title, author, series, filename, url } }`.
- Missing metadata is `null` over the wire; `filename` and `url` are strings.
- Failure: `{ type: 'error', code, message }` with consistent error codes for missing button, timeout, invalid/ambiguous identifier, and page access.
- Cancellation comes from port lifetime, not a separate background protocol.
- Validate incoming shapes and the result URL against [URL construction](#player-and-url) before rendering/copying. Render metadata as text.

### Extraction permissions

Use `activeTab` for the active-tab URL after toolbar invocation. Avoid broad `tabs`, `scripting`, storage, downloads, and audio-host permissions. WXT emits content-script matches only for the [approved hosts](#approved-defaults), top frame only. Inspect the built manifest for unintended broad access and show readable site-access errors. Submission adds only its [approved host permission](../SPEC-extension-import.md#configuration-permissions-and-request-safety).

## Errors and UI Requirements

Distinguish:

- Unsupported tab: ask the user to open a supported material page.
- Missing player button: report that no audiobook player button was found.
- Modal deadline exceeded: report timeout and suggest checking player opening or sign-in.
- Invalid/ambiguous UUID: report that the stream identifier could not be extracted.
- Page/script access failure, including a missing receiver: report unreadable page and reload guidance. If activation was dispatched without delivering a result, latch extraction until the helsbib.dk document reloads.
- Clipboard failure: preserve the visible/selectable result and report the copy error.

Use loading/result/error states without showing a previous tab's result. Long titles, filenames, and URLs must remain accessible without horizontal overflow. Buttons must be keyboard accessible; loading/error/copy feedback must be exposed to assistive technology.

If synthetic events fail or require another execution world, report the blocker rather than adding debugger APIs, bypasses, or permissions. If player opening consistently closes the popup, report the lifetime conflict rather than adding persistence silently. Reload the source page after installation/update so the content script is present.

## Tech Stack and Project Structure

Use the [approved stack](../docs/architecture.md#application-ownership) and authoritative [package](package.json), [lockfile](pnpm-lock.yaml), [WXT](wxt.config.ts), and [Vitest](vitest.config.ts) configuration. Shared/generated repository ownership is in the [root structure](../SPEC.md#project-structure).

Extraction UI lives in `src/entrypoints/popup/`; entrypoints implement the content/port boundary. Helpers/types and colocated `*.test.ts` tests live under `src/lib/`. Installation/use/debugging instructions belong in the [extension README](README.md).

## Code Style

Follow [shared conventions](../SPEC.md#code-style) and the extension formatter/linter. Keep parsing separate from rendering; prefer small functions and explicit absence handling rather than non-null assertions on page content.

```ts
function normalizeText(value: string | null | undefined): string | undefined {
  const text = value?.replace(/\s+/g, " ").trim();
  return text || undefined;
}
```

## Testing Strategy

Use the [shared commands/prerequisites](../SPEC.md#commands) and [testing policy](../SPEC.md#testing-strategy). Each extraction acceptance case needs automated or documented browser evidence; this exception does not weaken automated coverage of all 24 import-module cases under the shared policy.

- Unit/DOM fixtures: metadata/UUID/URL/optional series/missing fields/sanitization/malformed DOM, with a real DOM/event test under the managed Node version. Keep the harness independent of WXT entrypoint loading/runtime globals.
- Interactions: exact event order/options, synchronous/delayed modal creation, already-open/stale/ambiguous modals, deadline, navigation/material changes, cancellation/replacement/overlapping requests, observer/listener cleanup, and clipboard success/failure. Use fake timers and small typed port/clipboard fakes; no extra mocking/UI-testing framework is needed.
- Browser: popup loading/result/error/unsupported-page behavior, real synthetic activation/current-modal identity, exact clipboard contents and permissions, keyboard/focus, long content, and cleanup limits. Test installed toolbar/popup behavior, close/reopen, navigation and fresh-page reload. Use a dedicated Chrome profile with the production manifest inspected; Chrome DevTools MCP or documented user-assisted checks are suitable.
- Use an authorized representative material and a no-series example when available, with a dedicated signed-in session only if needed and permitted. These are test inputs, not added source scope. Do not inspect unrelated tabs/credentials/tokens or save authenticated captures, private sessions, or signed URLs.
- Check types, automated tests, production build, dependency/lockfile changes, and scope/security before declaring completion. A build or jsdom fixtures cannot establish live behavior. Record remaining limits and optional-cleanup deferral, and keep installation instructions usable.

### Reference material

- [WXT isolated versus main world](https://wxt.dev/guide/essentials/content-scripts.html#isolated-world-vs-main-world).
- [Chrome long-lived messaging](https://developer.chrome.com/docs/extensions/develop/concepts/messaging#long-lived-connections) and [port lifetime](https://developer.chrome.com/docs/extensions/develop/concepts/messaging#port-lifetime).
- [Chrome activeTab](https://developer.chrome.com/docs/extensions/develop/concepts/activeTab#what-activetab-allows) and [static content scripts](https://developer.chrome.com/docs/extensions/develop/concepts/content-scripts).
- [Clipboard write promises](https://developer.mozilla.org/en-US/docs/Web/API/Clipboard/writeText).
- [Vitest DOM environments](https://vitest.dev/guide/environment.html).

## Boundaries

- **Always:** Follow [initiative boundaries](../SPEC.md#boundaries), validate DOM identifiers, preserve request ownership/cancellation, and show actionable accessible errors.
- **Ask first:** Add dependencies, domains, scraping, persistence, permissions, or network/download behavior outside the approved submission exception.
- **Never:** Bypass access controls, issue media/playlist requests, silently expand scope, or replace failed checks with suppressions.

## Acceptance Criteria

1. Opening the popup on a supported audiobook page reads and displays an unambiguous already-open player without clicking, or—when no visible player candidate exists—triggers the supplied mouse events once and displays a result after new matching candidates become available.
2. The displayed URL ends in `/playlist.m3u8` and contains the validated UUID from that player modal.
3. Title, author, series when available, and suggested filename are displayed from the current page.
4. A book without series succeeds and uses `Author - Title.ts` when both fields exist.
5. Missing metadata and malformed DOM do not cause an uncaught exception or block an otherwise valid URL.
6. Copy URL copies the exact URL and reports success only when the clipboard write succeeds; failure preserves a selectable URL.
7. Unsupported pages, missing buttons, timeouts, invalid identifiers, and page-access failures produce readable errors with Copy URL unavailable.
8. Waiting is bounded to 10 seconds and temporary observers/timers are cleaned up after success, failure, or cancellation.
9. The extension does not download audio, issue stream/playlist requests, or inject an in-page button. Opening the site's player may trigger the site's own audio requests.
10. Player cleanup, if implemented, is best-effort and never changes a successful extraction into a failure.
11. Type checking, automated tests, production build, and documented real-browser verification pass.

## Verification status

The [verification record](docs/verification.md#acceptance-criteria-evidence-and-remaining-limits) owns observed results and remaining live limits. It is evidence, not a replacement for requirements or a fresh verification claim. Defaults and existing Vitest/jsdom tooling are approved; additional dependencies still require approval.
