# Tasks: helsbib.dk audiobook grabber

Status: Approved for implementation with `tasks/plan.md`. Requirements: `SPEC.md`. Execute sequentially. Do not mark browser-dependent criteria complete using fixture tests alone.

## Task 1: Establish the DOM test harness

- [x] Complete

**Description:** Add the approved Vitest and jsdom tooling, keeping configuration independent of WXT entrypoint loading. Include a small real DOM/event test to prove the harness works.

**Acceptance criteria:**

- [ ] Vitest executes a DOM test successfully under the project's managed Node version.
- [ ] Test configuration does not evaluate browser entrypoints or require WXT runtime globals.
- [ ] Existing type checking and production build still pass.

**Verification:** `pnpm exec vitest run`, `pnpm check`, `pnpm build`; review the dependency and lockfile diff.

**Dependencies:** None.

**Files likely touched:** `package.json`, `pnpm-lock.yaml`, `vitest.config.ts`, `src/lib/dom.test.ts`.

**Estimated scope:** Medium, four files.

## Task 2: Extract a URL through the toolbar popup

- [x] Complete

**Description:** Deliver a minimal working popup-to-content-script flow. Check the active tab, trigger the exact event sequence, wait for the current player, and display its URL. Include loading/error states, the 10-second deadline, and disconnect cancellation from the outset.

**Acceptance criteria:**

- [x] A popup opening sends one extraction request to the supported tab's top frame and dispatches the specified mouse events once; live toolbar activation opened the player and returned the URL.
- [x] A delayed, valid player modal produces the exact PubHub URL; missing buttons, missing receivers, invalid hosts, and timeouts show basic readable errors (automated coverage plus live unsupported-tab and missing-receiver errors).
- [x] Closing the popup cancels waiting and releases timers/observers; content scripts perform no extraction merely because a page loads (automated coverage).

**Verification:** Write failing extraction/event/timeout tests first; run `pnpm exec vitest run src/lib/audiobook.test.ts`, `pnpm check`, and `pnpm build`. Inspect the built manifest. On a real material page, confirm the synthetic sequence opens the player and the popup remains usable; if verification needs sign-in, pause for the user's test session.

**Dependencies:** Task 1.

**Files likely touched:** `wxt.config.ts`, `src/entrypoints/content.ts`, `src/entrypoints/popup/App.svelte`, `src/lib/audiobook.ts`, `src/lib/audiobook.test.ts`.

**Estimated scope:** Medium, five files.

## Checkpoint: Core integration proven

- [x] Tests, type checking, and production build pass.
- [x] Built permissions/match patterns are limited to the intended access; Google access is gone.
- [x] Real-browser evidence confirms click handling, already-open result reuse, and correct modal identity; popup-close behavior remains unverified and is recorded below.

## Task 3: Display metadata and copy the URL

- [ ] Complete

**Description:** Extend the working URL slice with normalized title/author/optional series, a sanitized suggested filename, and the Copy URL interaction. Replace starter styling with a compact, accessible popup.

**Acceptance criteria:**

- [x] Complete and missing-metadata fixtures produce the specified fields and filename, including no-series and `Audiobook.ts` fallbacks; live title, author, series, and filename rendering verified on the Peter Plys page. A no-series page itself was not tested.
- [x] Copy URL copies only the exact URL; live clipboard content matched exactly and success feedback rendered after resolution. Failure behavior is covered by code/tests, not live-tested.
- [ ] Normal wrapping and status feedback are shown in the screenshot/accessibility tree; extreme long-content layout and keyboard operation remain unverified.

**Verification:** Write failing metadata/filename tests first; run `pnpm exec vitest run`, `pnpm check`, and `pnpm build`. In Chrome, test copying and pasting the URL, keyboard operation, and long titles/URLs. Inspect screenshot and accessibility output when DevTools tooling is available.

**Dependencies:** Task 2.

**Files likely touched:** `src/lib/audiobook.ts`, `src/lib/audiobook.test.ts`, `src/entrypoints/popup/App.svelte`, `src/entrypoints/popup/app.css`.

**Estimated scope:** Medium, four files.

## Task 4: Harden failures and extraction lifetime

- [x] Complete

**Description:** Extend tests and implementation for stale/ambiguous modal candidates, already-open players, page navigation, overlapping requests, and disconnected ports. Make each specified error distinguishable and ensure no late result is rendered.

**Acceptance criteria:**

- [x] Current-player selection rejects stale/ambiguous UUIDs and handles an already-open player only when it can be correlated to the material; malformed DOM never causes an uncaught exception. Live verified duplicate same-id descriptions/no exact-id root and already-open reuse without dispatched events; regression cases are automated.
- [x] Timeout, cancellation, navigation/material change, and replacement requests clean up all pending work and cannot deliver mixed or stale results (automated regression coverage).
- [x] Unsupported tabs, page-access failures, missing buttons, invalid identifiers, and clipboard failures have the specified behavior, without automatic retry or misleading success feedback (live unsupported-tab/missing-receiver states; other cases automated).

**Verification:** Add regression tests before fixes. Run `pnpm exec vitest run`, `pnpm check`, and `pnpm build`. Use fake timers and port fakes for disconnection and replacement; in Chrome verify popup close/reopen, navigation, an unsupported page, and a page lacking the player button. Compare real modal behavior with fixtures.

**Dependencies:** Task 3.

**Files likely touched:** `src/lib/audiobook.ts`, `src/lib/audiobook.test.ts`, `src/entrypoints/content.ts`, `src/entrypoints/content.test.ts`, `src/entrypoints/popup/App.svelte`.

**Estimated scope:** Medium, five files.

## Checkpoint: Required feature complete

- [x] All automated checks pass.
- [x] Metadata/filename display and copying work in real Chrome.
- [x] Every required error/lifetime case is automated or has documented browser evidence.
- [x] No extension-originated audio/playlist fetch, download, persistent storage, or in-page UI was added.

## Task 5: Optional best-effort player cleanup — explicitly deferred

- [x] Complete or explicitly deferred

**Status:** Explicitly deferred. No verified close-control selector is available; the plan forbids guessed selectors. Whether closing the modal stops audio is unverified, and the extension makes no such claim.

**Description:** Inspect the actual player close control. Implement cleanup only if it can be reliably associated with the player opened by this request, without broadening permissions or interfering with an already-open user player.

**Acceptance criteria:**

- [ ] The close behavior is based on verified site controls rather than guessed selectors or removal of DOM nodes.
- [ ] Cleanup failure leaves the extracted result and Copy URL usable.
- [ ] Browser notes distinguish modal closure from audio stopping; if reliable cleanup is not practical, record deferral rather than blocking the required feature.

**Verification:** If implemented, add fixture tests and run `pnpm exec vitest run`, `pnpm check`, and `pnpm build`; verify closure and playback behavior separately in Chrome. If deferred, record the reason without claiming the behavior works.

**Dependencies:** Task 4 and live-site access.

**Files likely touched:** `src/lib/audiobook.ts`, `src/lib/audiobook.test.ts`, `docs/verification.md`.

**Estimated scope:** Medium, up to three files. Optional; deferral is not a release failure.

## Task 6: Final browser verification and usage documentation

- [ ] Complete

**Status:** README and sanitized verification record are documented. Core live verification is complete; the task remains open for the explicitly unverified browser cases listed below.

**Description:** Check the feature against every spec acceptance criterion in the production extension and replace the generic starter README with concise installation and usage instructions.

**Acceptance criteria:**

- [x] README explains managed tooling, checks/build, loading `.output/chrome-mv3` unpacked, page reload after installation, toolbar use, and the extension's limits.
- [x] A sanitized verification record covers normal/no-series behavior, errors, copying, popup lifetime, layout/accessibility, and optional cleanup status; unverified cases are reported explicitly.
- [x] Tests, type checking, build, and a final scope/security diff review pass without suppressions or test removal.
- [x] Authorized signed-in Chrome verification confirms synthetic player activation and real modal identity/correlation.
- [ ] Live no-series material, popup close/reopen/focus behavior, keyboard operation, actual screen-reader announcements, extreme long-content layout, and Firefox are verified.

**Verification:** `pnpm exec vitest run`, `pnpm check`, `pnpm build`; inspect the production manifest and test the unpacked build in a dedicated Chrome profile. Review the diff against `SPEC.md`. Live Chrome activation, existing-player reuse, successful copy, and selected error states are verified; remaining live cases are listed above.

**Dependencies:** Task 4; Task 5 either verified or explicitly deferred.

**Files likely touched:** `README.md`, `docs/verification.md`. If verification finds code defects, reopen the relevant earlier task instead of adding an unbounded fix bundle here.

**Estimated scope:** Small, two files.

## Checkpoint: Ready for user review

- [ ] All required `SPEC.md` acceptance criteria have evidence (no-series live page, keyboard/SR output, and extreme long-content cases remain unverified).
- [ ] Player cleanup is either verified or recorded as deferred.
- [ ] No credentials/session data or unsanitized captures are committed.
- [ ] Remaining limitations are clearly reported; user can load and try the extension.
