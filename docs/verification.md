# Verification record

This record separates automated/code evidence from site behavior. The duplicate-modal and suffixed-ID findings below were reported from live helsbib.dk observations; I did not independently replay them. Other browser-dependent acceptance checks remain unverified. No credentials, authenticated URLs, or session data are included.

## Automated evidence

For this working-tree snapshot:

- `pnpm exec vitest run`: **105 tests passed across 4 files** using Vitest and jsdom.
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

## Live-site findings: duplicate roots, auxiliaries, and activation reliability

### Run findings

Run 1: the user reported that clicking the player button inserts **two visible authoritative modal roots with the exact same `id`** (therefore the same UUID). The sanitized console evidence was `player modal candidates rejected { candidateCount: 2, reason: 'ambiguous' }`, followed by extraction failure. Same-UUID roots represent one logical stream and are now grouped together.

Run 2: a suffixed child ID such as `modal-player-modal-<UUID>-description` caused an invalid-identifier failure. The child is an auxiliary, not an authoritative root; UUID-prefix parsing remains useful for associating it, but it cannot independently resolve extraction.

**Corrected run 3 evidence:** the player was **not open** when the user clicked. The extension dispatched the three-event sequence, but no modal appeared during the 10-second wait; raw/eligible candidate counts were zero. The cause is unknown. Hydration/listener readiness is suspected but unverified. The earlier claim that this run involved a hidden pre-existing modal and a hidden-to-visible transition was incorrect and is withdrawn.

The amended policy reads an unambiguous visible authoritative root without clicking. If none exists, it snapshots existing root references, installs an observer, and dispatches the sequence once; only newly inserted visible roots can qualify. Same-UUID roots are grouped, distinct UUIDs are ambiguous, and the UUID is always parsed from the current DOM and revalidated before result delivery. Existing hidden roots never become activation candidates. A dispatched activation that does not deliver a result latches quarantine until document reload.

Run-3 diagnostics now include per-request correlation IDs, page readiness/focus, all matching buttons and selected-button state, each dispatch result, full raw/eligible candidate censuses, prefix-match insertion/removal summaries, and timeout classification. Console evidence and full candidate IDs/UUIDs may be present in local logs; protect them accordingly. Regression tests cover zero-event already-open reads, duplicate/same-UUID handling, distinct UUID ambiguity, auxiliary exclusion, activation-only root correlation, current-ID revalidation, no-click cancellation, reload-latched quarantine, and bounded timeout cleanup.

## Adversarial review

An independent adversarial review across four rounds reproduced and drove regression fixes for stale and ambiguous modal attribution, cancelled-activation ownership and quarantine (including delayed and hidden-precursor cases), material-replacement detection, content-context invalidation races, and logging fault isolation. The final code review approved the implementation. That is code-level approval, not live-site verification.

## Task 5 — player cleanup

**Explicitly deferred.** Safe cleanup requires inspection of the real player's close control. No verified selector is available, and `tasks/plan.md` forbids guessing selectors or removing DOM nodes. The extension does not attempt modal cleanup. Whether closing the modal stops audio is unverified; no such behavior is claimed.

## Open browser verification — blocked on an authorized signed-in live session

The following remain unverified and must stay open in `tasks/todo.md`:

- Synthetic events opening the real player while the toolbar popup remains usable.
- Other real modal identity/correlation cases, including reused/open players and repeated activation attempts; the amended behavior has not been replayed through the extension in Chrome.
- Live metadata selectors and series-number extraction on normal and no-series materials.
- Clipboard success, rejection, and feedback in real Chrome.
- Popup close/reopen, focus behavior, and quarantine clearing after a full document reload.
- Keyboard and screen-reader operation, including announcements.
- Long-content popup layout and wrapping.
- Rendered unsupported-tab, missing-receiver, and extraction-error states.

No credentials, session tokens, private page content, or authenticated captures were used in this record.
