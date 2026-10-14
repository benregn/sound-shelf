# Spec: helsbib.dk audiobook grabber

Status: Approved by the user. Implementation plan: `tasks/plan.md`; task checklist: `tasks/todo.md`.

## Objective

Provide a personal browser extension that replaces manual console snippets on helsbib.dk. Opening the toolbar popup on an audiobook detail page should open the site's internal player, extract audiobook information, and offer a button to copy the stream URL.

Success means obtaining the URL and useful metadata without opening developer tools. The extension does not download audio.

## Scope

### Required

- Start extraction when the toolbar popup opens on the active helsbib.dk tab.
- Simulate the supplied player-button mouse-event sequence.
- Wait for the player modal and extract its UUID.
- Display title, author, optional series, suggested `.ts` filename, and stream URL.
- Provide a Copy URL button with success or failure feedback.
- Show clear errors when extraction cannot complete.

### Nice-to-have

Close the site's player after extraction if practical. Cleanup failure must not discard successfully extracted information. Closing the modal may not stop playback; verify actual behavior before claiming that it does.

### Out of scope

- Audio downloading, conversion, or playlist fetching.
- A button injected into the page.
- Other library sites, batch extraction, or automatic extraction on page visits.
- Login automation, access-control bypass, and stream-availability checks.
- Persistent history, settings, and public distribution.

## Approved Defaults

- Target Chrome first; Firefox verification is deferred.
- Support HTTPS pages on `helsbib.dk` and `www.helsbib.dk`, not arbitrary subdomains.
- Wait at most 10 seconds for the modal after dispatching the click sequence.
- Missing title or author does not block extraction of a valid stream URL. Display missing fields as “Not available” and construct the filename from available fields, falling back to `Audiobook.ts`.
- Closing the popup discards its result. Reopening it performs a fresh extraction; no background completion or persistence is promised.

## User Flow

1. The user opens a material detail page on helsbib.dk, already signed in if the site requires it.
2. The user clicks the extension's toolbar icon.
3. The popup shows a loading state while checking the active tab and extracting data.
4. If the player button is absent, show “No audiobook player button found on this page.”
5. Census matching player modal elements before activation. If visible candidates identify exactly one UUID and there is no ownership conflict, read and revalidate that already-open player without dispatching events. This no-click path avoids toggling an already-open player.
6. Only when no visible candidate exists, dispatch `mousedown`, `mouseup`, and `click`, in that order, using `MouseEvent` with `bubbles: true`, `cancelable: true`, and the page's `window` as `view`; observe new candidates and wait for the matching player modal.
7. Display the extracted information. Enable Copy URL only when a valid result exists.
8. Copy URL copies only the stream URL, without labels, filename, or extra whitespace. Report “URL copied” only after the clipboard write succeeds. On failure, keep the URL visible and selectable and report the copy error.

Extraction runs once per popup opening. There is no automatic retry loop. A visible error may direct the user to reopen the popup to try again.

## Extraction Rules

The player button and modal selectors below have been verified on the live site. Metadata selectors remain based on the supplied snippets and require real-page verification.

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

### Suggested Filename

```text
Author - Series Name Number - Title.ts
Author - Title.ts                       (no series)
```

Omit unavailable parts rather than inserting `undefined`, `null`, or empty separators. Replace path separators, control characters, and filename-invalid characters (`<>:"/\\|?*`) with safe separators and remove trailing spaces or periods before adding `.ts`.

The filename is a suggestion for an external tool; it does not imply that the extension downloads or converts the HLS stream to a transport-stream file.

## Errors and UI Requirements

Distinguish at least these cases:

- Unsupported active tab: tell the user to open a helsbib.dk material page.
- Missing player button: report that no audiobook player button was found.
- Modal not available within 10 seconds: report a timeout and suggest checking whether the player opened or sign-in is required.
- Invalid or ambiguous modal UUID: report that the stream identifier could not be extracted.
- Page access or script execution failure: report that the page could not be read. If an activation was dispatched without delivering a result, latch extraction until the user reloads the helsbib.dk document.
- Clipboard failure: report a copy error without discarding the result.

The popup has loading, result, and error states. It must not display a previous tab's result while extracting a new one. Long titles, filenames, and URLs must wrap or remain accessible without horizontal layout overflow. Buttons must be keyboard accessible and loading/error/copy feedback must be exposed to assistive technology.

## Tech Stack and Project Structure

Use the existing WXT, Svelte 5, and TypeScript project with pnpm. Current dependency ranges include WXT `^0.21.3`, Svelte `^5.53.7`, and TypeScript `^5.9.3`.

- `wxt.config.ts`: WXT configuration and extension permissions.
- `src/entrypoints/popup/`: popup UI and interaction state.
- `src/entrypoints/`: existing extension entrypoints; page-execution approach is deferred to planning.
- `src/lib/`: extraction and filename helpers, if separation makes testing simpler.
- Tests: colocated `*.test.ts` files for extraction and formatting helpers.
- `SPEC.md`: this feature's requirements.

The inspected project is a starter template; the existing content script targets Google. No implemented bibliotek.dk workflow was found in the inspected entrypoints. This spec does not require supporting or replacing a bibliotek.dk feature.

## Commands

Existing commands:

```sh
pnpm install
pnpm dev
pnpm check
pnpm build
```

No test or lint script currently exists. Approved test tooling: Vitest with a suitable DOM environment. Once configured, the test command will be `pnpm exec vitest run`. This command is not operational until the tooling is added.

## Code Style

Follow the existing TypeScript/Svelte style, use descriptive names, and keep DOM parsing separate from popup rendering where useful. Prefer small functions and explicit absence handling rather than non-null assertions on page content. Do not introduce a general multi-site framework.

Example convention:

```ts
function normalizeText(value: string | null | undefined): string | undefined {
  const text = value?.replace(/\s+/g, " ").trim();
  return text || undefined;
}
```

## Testing Strategy

- Unit/DOM-fixture tests: metadata parsing, UUID validation, URL construction, optional series, missing fields, filename sanitization, and malformed DOM.
- Interaction tests: event order/options, delayed modal creation, already-open player, stale/ambiguous modals, timeout, and clipboard success/failure.
- Popup tests or browser checks: loading, result, error, unsupported-tab behavior, keyboard operation, and long content.
- Real Chrome verification on helsbib.dk: confirm synthetic events open the player, identify the correct modal, and copy the expected URL. Use the user's signed-in session only with permission; never save credentials or private session data in fixtures.
- Run `pnpm check`, automated tests once configured, and `pnpm build` before declaring implementation complete. A successful build alone does not verify site behavior.

No numerical coverage threshold is proposed for this small personal extension; each acceptance case must have automated or documented browser verification.

## Boundaries

- Always: validate DOM-derived identifiers, render page text as text rather than HTML, keep permissions minimal, clean up waiting timers/observers, and show actionable errors.
- Ask first: add dependencies, expand supported domains, store extracted data, add network requests, or introduce download functionality.
- Never: bypass authentication/access restrictions, commit secrets or private session data, fetch audio automatically, suppress checks to obtain a green build, or silently expand scope.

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
11. Type checking, automated tests once configured, production build, and documented real-browser verification pass.

## Remaining Verification Questions

The defaults and addition of Vitest with a suitable DOM environment are approved. Additional dependencies still require approval.

Remaining live-site questions: verify the installed extension and toolbar-popup integration against the confirmed modal structure; confirm metadata and series-number selectors on representative materials; and determine whether closing the player also stops audio.
