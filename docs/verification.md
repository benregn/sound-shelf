# Verification record

This record separates automated/code evidence from site behavior. The live DOM and activation findings below were verified by the user with Chrome DevTools MCP on the real helsbib.dk Peter Plys material page while signed in. Other browser-dependent acceptance checks remain unverified. No credentials, authenticated URLs, or session data are included.

## Automated evidence

For this working-tree snapshot:

- `pnpm exec vitest run`: **126 tests passed across 5 files** using Vitest and jsdom.
- `pnpm check`: **0 errors and 0 warnings**.
- `pnpm build`: **passed**.
- The generated Chrome MV3 manifest was inspected: `activeTab` is the only permission; the content script matches only HTTPS `helsbib.dk` and `www.helsbib.dk`, with `all_frames: false` (top frame only).

### SPEC.md acceptance criteria coverage

1. **Popup activation and current result — partial.** Tests cover the exact synthetic mouse-event sequence, one request per port, delayed modal observation, and content-port result handling. Opening the real toolbar popup and activating the real site player are unverified.
2. **Validated UUID and URL — automated fixtures plus a reported live finding.** Tests cover UUID validation, fixed URL construction, stale/hidden candidates, same-UUID duplicate selection, and different-UUID ambiguity. The helsbib.dk duplicate observation is documented below; other real-site modal identity/correlation cases remain unverified.
3. **Metadata and suggested filename — helper coverage.** DOM metadata parsing, normalization, series extraction, and filename construction are tested. Rendering those values in the actual popup is unverified.
4. **No-series filename — covered.** A no-series extraction returns the expected `Author - Title.ts` filename.
5. **Optional/malformed metadata — covered.** Missing metadata, malformed getters, and a throwing metadata getter during successful extraction are tested; a valid URL is not blocked by absent metadata.
6. **Clipboard behavior — unverified in Chrome.** The popup implementation awaits the clipboard write and preserves the result on failure, but real clipboard success, rejection, and feedback have not been tested in Chrome.
7. **Readable errors — partial.** Extraction error codes and content-port failures have automated coverage. Popup tab validation, rendered error text, and Copy URL availability for each error have not been verified in a browser.
8. **Deadline and cleanup — covered by automated tests.** Tests exercise the 10-second extraction deadline, observer/timer cleanup, abort/disconnect, replacement, navigation/material changes, and invalidation. Once an activation is actually dispatched but no result is delivered, quarantine is latched until document reload; no passive observer attempts to infer completion.
9. **No extension download/fetch/in-page UI — source and manifest inspection.** No extension-originated audio/playlist fetch, download, persistence, or injected page button was found. Opening the site player may cause the site itself to make audio requests.
10. **Optional player cleanup — explicitly deferred.** No verified close-control selector is available; closing a modal versus stopping audio is unverified. See Task 5 below.
11. **Checks and real-browser verification — partial.** Tests, type checking, and production build pass. Real-browser verification remains open, so this criterion is not complete.

Automated DOM fixtures establish the tested helper and port behavior; they do not establish the site's actual event, modal, popup, or clipboard behavior.

## Live-site findings: verified modal structure and URL behavior

**Verified by the user via Chrome DevTools MCP on the signed-in Peter Plys page:**

- Before activation, zero elements match `[id^="modal-player-modal-"]`; the player modal DOM does not exist while closed.
- Dispatching synthetic `mousedown`, `mouseup`, and `click` events on `[data-cy="material-header-buttons-online-internal-player"]` opens the player within about one second when the page is settled.
- The resulting modal has a `div.modal.modal-show.modal--center` wrapper that is a direct child of `BODY`. Its only matching ID elements are two visible, duplicate `<div class="modal__screen-reader-description">` descriptions with the same `modal-player-modal-<UUID>-description` ID. No element has the exact unsuffixed `modal-player-modal-<UUID>` ID.
- Opening the player changes the SPA URL by appending `modal=player-modal-<UUID>`; it does not navigate or reload the document.

The earlier exact-ID authoritative-root assumption was based on incomplete evidence and is withdrawn. Any matching element with a valid UUID prefix and optional `-<suffix>` is now a candidate. Visible candidates group by case-normalized UUID: duplicates represent one stream; distinct UUIDs are ambiguous. A single visible pre-existing UUID is read without clicking. For activation, pre-existing candidate references remain excluded; new visible candidates resolve extraction. Malformed IDs are logged and ignored, and zero candidates still time out.

A prior run-3 attempt on an unsettled page dispatched events but produced no candidates within 10 seconds. This remains a separate observed failure mode; its cause is unknown. The user’s current live verification confirms synthetic activation works when the page is settled.

The URL comparison ignores only the `modal` query parameter, both in the extractor’s identity anchors and the content script’s navigation check. Path changes, other query-parameter changes, and hash changes remain navigation changes. Current candidate UUIDs are revalidated before delivery. A dispatched activation that does not deliver a result latches quarantine until document reload.

Diagnostics include per-request correlation IDs, page readiness/focus, all matching buttons and selected-button state, dispatch results, complete raw/eligible candidate censuses with suffixes, prefix-match insertion/removal summaries, and timeout classification. Console evidence and full candidate IDs/UUIDs may appear in local logs; protect them accordingly. Regression fixtures reproduce the verified duplicate-description structure and cover no-click reuse, activation, UUID ambiguity, hidden pre-existing candidates, URL normalization, and zero-candidate timeout.

## Adversarial review

An independent adversarial review across four rounds reproduced and drove regression fixes for stale and ambiguous modal attribution, cancelled-activation ownership and quarantine (including delayed and hidden-precursor cases), material-replacement detection, content-context invalidation races, and logging fault isolation. The final code review approved the implementation. That is code-level approval, not live-site verification.

## Task 5 — player cleanup

**Explicitly deferred.** Safe cleanup requires inspection of the real player's close control. No verified selector is available, and `tasks/plan.md` forbids guessing selectors or removing DOM nodes. The extension does not attempt modal cleanup. Whether closing the modal stops audio is unverified; no such behavior is claimed.

## Open browser verification — blocked on an authorized signed-in live session

The following remain unverified and must stay open in `tasks/todo.md`:

- The user verified synthetic activation directly on the signed-in page; integration with the real toolbar popup and confirmation that it remains usable are still unverified.
- Replay of the amended extraction flow through the installed extension, including already-open reuse and repeated activation attempts.
- Live metadata selectors and series-number extraction on normal and no-series materials.
- Clipboard success, rejection, and feedback in real Chrome.
- Popup close/reopen, focus behavior, and quarantine clearing after a full document reload.
- Keyboard and screen-reader operation, including announcements.
- Long-content popup layout and wrapping.
- Rendered unsupported-tab, missing-receiver, and extraction-error states.

No credentials, session tokens, private page content, or authenticated captures were used in this record.
