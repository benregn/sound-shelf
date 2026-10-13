# Implementation Plan: helsbib.dk audiobook grabber

Status: Approved by the user. Source requirements: `SPEC.md` (approved).
Task checklist: `tasks/todo.md`. No extension code changes are part of this planning step.

## Overview

Build a Chrome toolbar popup that asks a narrowly scoped content script to open the site's audiobook player, obtain its UUID, and return metadata plus a derived stream URL. The popup displays the result and copies the URL on a user click. Extraction has a 10-second limit and stops waiting when the popup closes.

Verified project baseline: WXT `0.21.4`, Svelte `5.57.2`, and TypeScript `5.9.3` in `pnpm-lock.yaml`; Node `24.13.0` and pnpm `12.12.1` in `mise.toml`. The repository is a starter template without tests or an existing audiobook workflow. No existing `tasks/` plan was found.

## Proposed Architecture

### Popup

- Keep the current Svelte popup entrypoint; replace the starter view and styles.
- On mount, query the active tab and validate its parsed URL against the exact approved HTTPS hosts.
- Connect to the top frame's content script using a named `browser.tabs.connect` port (`frameId: 0`). Send one extraction request per popup opening.
- Hold a single loading/result/error state. Clipboard status is separate so copying cannot destroy the result.
- Disconnect on unmount. Handle missing receivers, tab navigation, and unexpected disconnects as page-access errors while the popup is still open.
- Use `navigator.clipboard.writeText` directly from the Copy URL click handler; do not add clipboard permission unless real Chrome testing demonstrates a need and the user approves it.

### Content Script

- Change the existing Google match pattern to `https://helsbib.dk/*` and `https://www.helsbib.dk/*`, restricted to the top frame.
- Register the extraction connection handler at document idle. Do not click, read metadata, inject UI, or extract automatically on page visits.
- Keep execution in the default isolated world: the required DOM and event APIs are available without accessing page JavaScript globals.
- Give each extraction an `AbortController`. Abort on port disconnect, content-script invalidation, or replacement by a newer request. Prevent overlapping requests from dispatching duplicate event sequences.
- Clear timers, observers, and request listeners in all completion paths. Stop result delivery after disconnect or cancellation.
- The extension background starter is not needed for this flow; defer removing it unless it causes a concrete issue. Do not add a service-worker orchestration layer.

### Extraction Helper

- Put the DOM workflow and its result types in `src/lib/audiobook.ts` so tests can exercise it without WXT runtime globals.
- Accept a document and cancellation signal; use that document's window for mouse events. Keep the 10-second deadline explicit and testable.
- Locate the button first. Capture existing modal candidates, then install observation before dispatching events so synchronous modal creation is not missed.
- Dispatch the three specified mouse events once. Check immediately afterward and watch relevant DOM changes until a valid current modal is found or the deadline expires.
- Distinguish a new or newly activated player from stale hidden modals. An already-open player is acceptable only if it is unambiguously the current material's player. Do not invent visibility/correlation rules before inspecting the live site; ambiguous candidates fail rather than silently selecting the first UUID.
- Parse and validate the UUID, build the fixed PubHub URL, then extract and normalize metadata and sanitize the suggested filename.
- Check cancellation before each side effect. Use cleanup in `finally`; an abort must not leave an observer or timer active.

### Small Internal Contract

Keep this internal and unversioned; no messaging library or schema dependency is needed.

- Request: `{ type: 'extract' }`; one accepted request per named port.
- Success: `{ type: 'result', data: { title, author, series, filename, url } }`.
- Missing metadata is `null` over the wire; `filename` and `url` are strings.
- Failure: `{ type: 'error', code, message }` with consistent error codes for missing button, timeout, invalid/ambiguous identifier, and page access.
- Cancellation comes from port lifetime, not a separate background protocol.
- Check incoming message shape and the result URL's fixed origin/path before rendering or copying. Render metadata as text only.

### Permissions and Dependencies

- Declare `activeTab` to read the active tab URL following toolbar invocation; avoid broad `tabs`, `scripting`, storage, downloads, and audio-host permissions.
- Let WXT emit the two content-script match patterns. Inspect the built manifest to ensure no Google or broad wildcard access remains. Site access restrictions must produce a readable error.
- Add only the already-approved Vitest and one DOM environment, proposed as jsdom. Use plain typed fakes for extension ports and clipboard behavior; no additional mocking/UI-testing packages are planned.

## Build Order and Checkpoints

1. Establish a working Vitest/jsdom harness without changing runtime behavior.
2. Deliver the first vertical slice: opening the popup activates the player and displays its derived URL, with bounded waiting and basic cancellation.
3. Display metadata and the suggested filename; add Copy URL and accessible result styling.
4. Harden modal selection, disconnection, timeout, malformed DOM, and clipboard failures.
5. Optionally close the player, only if live behavior makes a safe, small implementation practical.
6. Perform final Chrome verification and document usage plus observed limits.

Dependency direction: test harness → URL slice → metadata/copy → hardening → final verification. Optional cleanup depends on hardening and is not a release gate.

After tasks 1–2: run tests, type checking, and build; prove the event sequence and current-modal selection on a real material page before extending the feature. A failure of synthetic clicks or a need for a different execution world is a blocker to report, not a reason to silently expand permissions.

After tasks 3–4: repeat all checks and verify the complete popup flow plus errors and cancellation. After optional cleanup and task 6: review against every acceptance criterion in `SPEC.md`.

## Verification Approach

- Write failing fixture tests before each DOM/formatting behavior, then implement the smallest change that passes.
- Use fake timers for delayed modal creation and the 10-second timeout; test actual `MouseEvent` order/options in jsdom.
- Test extension port handling with small fakes, including disconnection and requests that arrive while another extraction is active.
- Verify popup rendering, keyboard access, long-content layout, copy feedback, and clipboard permissions in real Chrome rather than adding a component-test framework.
- Commands after tooling exists: `pnpm exec vitest run`, `pnpm check`, and `pnpm build`.
- Inspect `.output/chrome-mv3/manifest.json` after building; load the unpacked output in a dedicated Chrome testing profile. Use Chrome DevTools MCP if available, otherwise document user-assisted checks.
- Real-site verification requires a material-page URL and, if needed, a dedicated signed-in test session supplied with permission. Do not inspect unrelated tabs, credentials, or tokens.
- Keep only sanitized fixtures and verification notes in the repository; do not commit authenticated network captures.

## Risks and Mitigations

- **Synthetic events may be ignored:** validate the first slice early. Do not add debugger APIs or access-control workarounds.
- **Modal IDs may be stale or reused:** inspect real DOM transitions; prefer explicit current-player evidence and fail on ambiguity.
- **Opening the player may move focus and close the popup:** test this early. If it happens consistently, report the conflict with the approved popup lifetime instead of adding persistence silently.
- **A newly installed content script is missing from an already-open page:** provide a reload-page instruction on connection failure; verify after a fresh page load.
- **SPA navigation can change material during extraction:** bind the request to the starting page/material; abort or fail if that identity changes. Never return mixed metadata and UUIDs.
- **Series text may contain unrelated numbers:** follow the supplied extraction rule initially and verify real examples; report a selector mismatch before broadening parsing.
- **jsdom cannot prove site integration:** require real-browser evidence for synthetic clicks, modal identity, and clipboard behavior.
- **Player closure might not stop audio:** keep it optional and claim only behavior actually observed.

## Clarification and Remaining Inputs

The extension itself will not fetch streams or playlists. Clicking the site's player can cause the site to request audio; the plan does not promise to prevent the site's own network activity. This distinction is reflected in `SPEC.md` acceptance criterion 9.

For real-site verification, request one representative audiobook page and a no-series example if available. These are verification inputs, not additional feature scope.

## Sources Consulted

- WXT content scripts and isolated-world behavior: https://wxt.dev/guide/essentials/content-scripts.html#isolated-world-vs-main-world
- Chrome ports, top-frame connections, serialization, and disconnect lifetime: https://developer.chrome.com/docs/extensions/develop/concepts/messaging#long-lived-connections and https://developer.chrome.com/docs/extensions/develop/concepts/messaging#port-lifetime
- Chrome `activeTab` access: https://developer.chrome.com/docs/extensions/develop/concepts/activeTab#what-activetab-allows
- Chrome static content scripts: https://developer.chrome.com/docs/extensions/develop/concepts/content-scripts
- Clipboard promise and failure semantics: https://developer.mozilla.org/en-US/docs/Web/API/Clipboard/writeText
- Vitest DOM environments: https://vitest.dev/guide/environment.html
