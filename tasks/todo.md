# Tasks: Read-only audiobook library

Status: L1–L5 complete and independently approved; final planning-document cleanup is in progress. Operator handoff review remains pending. Scope/decisions/overlaps: [plan.md](plan.md).

## Before implementation

- [x] Operator approves the small read-only slice and proposed defaults: 20-item pages, domain maximum 50, offset navigation, saved-state-only presentation and safe diagnostic fallback.
- [x] Operator approves Cinder `~> 0.18.0`, necessary dependency/assets/theme integration, and Cinder executing the existing `Audiobook.:list` action internally instead of `Library.list_audiobooks`. [Decision and sources](plan.md#follow-up-investigation-cinder-0180) recorded; L2/L3 revised. No installation or implementation has occurred.
- [x] Inspect the implementation worktree and refresh the committed baseline. Keep active media changes, `tasks/plan.md` and `tasks/todo.md` untouched; do not copy uncommitted media work.
- [x] Read applicable AGENTS/skills, particularly backend Ash/Phoenix/PhoenixTest guidance. Inspect installed Ash `3.37.2` and PhoenixTest `0.13.1` APIs rather than assuming signatures from older examples. When implementation is authorized, add only the approved Cinder dependency in L2; retain other locked dependencies without unrelated upgrades.
- [x] Establish a backend baseline using the commands below and record failures as baseline/environment issues, not reasons to skip checks. Confirm Postgres and FFmpeg/FFprobe for full CI. Baseline passed: compile, asset build and `mix ci` (125 tests) with `MIX_TEST_PARTITION=library12clvd`; initial dependency fetch required migrating the local Quokka dependency repository to Git reftable because of case-colliding remote refs. `mix deps.get` retained locked versions and reported the pre-existing Bandit advisory.

## L1 — Bound and stably order the existing list action

**Description:** Make the shared read contract safe for a small web page before adding UI. Keep rules on the existing resource action, exercised through `SoundShelf.Library` in domain tests; Cinder's approved direct use of that same action is the sole index-read exception. No alternate Repo query or service wrapper.

**Acceptance criteria:**

- [x] `:list` uses required Ash offset pagination with default 20/max 50, no count query, and `inserted_at DESC, id DESC`. Default reads are bounded; requested oversize pages never exceed the maximum and pagination cannot be disabled. The existing single-record read still works.
- [x] Domain tests demonstrate newest-first results, deterministic equal-timestamp ordering, nonoverlapping adjacent pages over unchanged fixtures, first/last/empty pages and page-size enforcement. Create fixtures through real actions; a narrow sandbox-only timestamp adjustment may establish exact ties without sleeps or a new production action.
- [x] Existing bare-list assertions in `audiobook_test.exs` and `generator_test.exs` consume page results correctly. No lifecycle actions, state constraints, resource fields, migrations or media code change.

**Likely files (3):**

- `backend/lib/sound_shelf/library/audiobook.ex` — only `read :list`
- `backend/test/sound_shelf/library/audiobook_test.exs` — read-contract cases
- `backend/test/sound_shelf/library/generator_test.exs` — page return shape

**Dependencies:** Approval/baseline only; independent of media T2/T3.

**Scope:** Small. This is a deliberate internal return-shape change; update the known callers together.

**Verification:**

- [x] New ordering/bounds regression tests fail against the old action, then pass after the minimal change. Independent review also mutation-checked timestamp order, ID tie-breaking and the maximum page size.
- [x] `mix test test/sound_shelf/library/audiobook_test.exs test/sound_shelf/library/generator_test.exs test/sound_shelf/library/audiobook_database_test.exs` (59 passed).
- [x] `mix compile --warnings-as-errors` and inspect the diff for changes outside the list action/read tests.

## L2 — Integrate Cinder minimally

**Description:** Add the approved package and its documented asset/theme integration before using the collection. No sample routes, wrapper framework or changes to media processing.

**Acceptance criteria:**

- [x] Add Cinder `~> 0.18.0` and resolve the lockfile without unrelated upgrades. Compare the resolved package with the reviewed 0.18.0 requirements/source; report unexpected resolution changes instead of broad dependency churn. Resolved exactly Cinder 0.18.0; all other locked versions unchanged.
- [x] Add documented Cinder/daisyUI CSS imports, merge Cinder's colocated hooks with existing hooks, and configure the `daisy_ui` theme. Preserve the project's Tailwind source declarations, theme toggle, CSRF-backed LiveSocket and existing assets; add no npm packages or custom JS behavior.
- [x] Existing backend tests and asset builds work with the package present. Do not run broad Igniter installation, generate example UI, add migrations or enable filter/search/action features.

**Likely files (5):**

- `backend/mix.exs`
- `backend/mix.lock`
- `backend/assets/css/app.css`
- `backend/assets/js/app.js`
- `backend/config/config.exs`

**Dependencies:** Cinder design approval and baseline; implementation authorization still required. Independent of L1's files; L3 requires both L1 and L2.

**Scope:** Small integration only. Dependency build evidence belongs here; actual collection/async/browser behavior is verified in L3/L5, not claimed from installation alone.

**Verification:**

- [x] During authorized implementation: `mix deps.get`, then inspect the dependency/lockfile diff for only Cinder and necessary resolution changes.
- [x] `mix compile --warnings-as-errors && mix assets.build && mix ci` (133 tests; strict Credo, zero-clone and architecture checks passed).
- [x] Inspect CSS/hook integration against the [installation guide](https://cinder.hexdocs.pm/getting-started.md); no package/gate/configuration changes outside the five files. Independent review approved the integration and dependency evidence.

## L3 — Browse the saved-state library with Cinder

**Description:** First visible slice: Cinder displays real persisted records without needing a worker, staged audio or import form.

**Acceptance criteria:**

- [x] `/audiobooks` uses Cinder with `resource={SoundShelf.Library.Audiobook}`, explicitly `action={:list}`, list layout, fixed 20-item pages, offset/count-false pagination and synchronous initial loading. It shows title, author and saved-state labels in the action's stable order. Cinder owns collection state/async pagination; there is no second domain read, stream, pager or custom-fetch adapter.
- [x] `Cinder.UrlSync` preserves page/back/reload behavior. PhoenixTest covers 21+ books, equal-timestamp order, asynchronous page changes, invalid/oversized page input and forged page-size/sort/filter inputs; no sortable/filter/search columns or bulk/selection actions are declared. Truly empty data says “No audiobooks yet”; an out-of-range page says no books are on that page with a first-page link. Use small custom empty/error slots, distinguish a read failure from empty data, and never render raw read errors. Use existing validation plus only a small parent URL guard if necessary, not a second pager. Review-driven regression coverage also discards structured sort maps/lists before Cinder decoding.
- [x] Processing explicitly says execution status is unavailable, even with persisted acquiring/preparing/verifying activity; Ready and Failed reflect saved state only. No queued/running/retry-wait/stranded claim, percentage, timer, mutation, import/download/retry control or media call appears. Item markup is semantic, escaped and wrapping; only index-needed fields are selected for display.

**Likely files (4):**

- `backend/lib/sound_shelf_web/live/audiobook_live/index.ex` — ordinary LiveView, Cinder collection/item slots and URL sync
- `backend/lib/sound_shelf_web/components/audiobook_components.ex` — shared saved-state function component only
- `backend/lib/sound_shelf_web/router.ex` — add the library route in `:browser`
- `backend/test/sound_shelf_web/live/audiobook_live/index_test.exs` — PhoenixTest journeys with appropriate async assertions

**Dependencies:** L1 and L2. Titles remain readable text until L4 adds real detail links; no broken links or placeholder screens are needed.

**Scope:** Medium. Use Cinder's own LiveComponent, not an application-specific collection abstraction. Keep `PhoenixTest.put_endpoint`/imports local to the new tests and preserve ConnCase sandbox behavior. Do not add FeatureCase, sleeps or a global test configuration layer.

**Verification:**

- [x] Write failing PhoenixTest cases, then `mix test test/sound_shelf_web/live/audiobook_live/index_test.exs`. Verify actual async completion rather than relying on initial synchronous loading to cover pagination. Final focused result: 15 passed.
- [x] Use existing generators and real lifecycle actions for persisted-state fixtures; these do not establish verified files or runnable jobs. Confirm Cinder still uses bounded `:list`, not primary `:read`.
- [x] `mix compile --warnings-as-errors && mix assets.build`; inspect collection markup/controls, first-response rows, safe empty/error states and absence of privileged features.

## Checkpoint A — Useful browse slice

- [x] L1–L3 focused suites pass; `mix compile --warnings-as-errors`, `mix assets.build`, `mix ci` pass in the library test partition. Checkpoint A full CI: 148 passed, with format, strict Credo, zero-clone and architecture checks green.
- [x] Self-review confirms bounded domain/Cinder reads, only the approved dependency/read exception, accurate saved-state language and unchanged media/lifecycle behavior. Check that removing the page bound/tie-breaker would fail the relevant test rather than relying only on a green suite. Independent L1 mutations and L3 structured-input probes confirmed regression coverage.
- [ ] Record results and any baseline failures here; review the small slice before proceeding. Do not interpret this checkpoint as full web-library acceptance.

## L4 — Inspect metadata, safe errors and missing items

**Description:** Add the detail page and ordinary list/detail navigation; reuse the existing HTTP 404 response. Keep safe diagnostic formatting private to the detail view.

**Acceptance criteria:**

- [x] `/audiobooks/:id` uses `Library.get_audiobook` for title/author, optional series/source-details URL and saved state. Omit absent optional values, wrap long text, render the source URL as escaped plain text, and never expose upload/storage/master references. A Library link returns to the list. Reload/reopen reflects state changed through a real action; no live progress is promised.
- [x] A recognized safe error maps to fixed user-facing text; an arbitrary nonblank error uses the documented generic fallback without leaking its value, and failed-without-error explains that no diagnostic exists. PhoenixTest covers HTML-like metadata, raw errors containing a credential-bearing URL/private path, stale activity and errors independent of saved state. Missing cover fields are not fabricated; there are no mutation/file actions.
- [x] Malformed IDs and unknown valid UUIDs produce HTTP 404 with the existing clear “Not Found” response, both on direct and ordinary-link requests. Normalize only these expected lookup failures; unrelated read failures retain normal error handling. Keep 500 rendering unchanged and retain the existing home-page regression.

**Likely files (5):**

- `backend/lib/sound_shelf_web/live/audiobook_live/show.ex` — new LiveView; tiny local 404 exception only if required by installed Ash behavior
- `backend/lib/sound_shelf_web/router.ex` — add detail route in `:browser`
- `backend/lib/sound_shelf_web/live/audiobook_live/index.ex` — turn titles into ordinary detail links
- `backend/test/sound_shelf_web/live/audiobook_live/show_test.exs` — new PhoenixTest journeys plus ConnTest HTTP-status checks
- `backend/test/sound_shelf_web/live/audiobook_live/index_test.exs` — exercise list/detail navigation; existing ErrorHTML tests stay unchanged

**Dependencies:** L3's state component/list navigation, L1's read contract and Checkpoint A. Safe generic diagnostics require no new backend error schema. No dependency on publication, jobs or files.

**Scope:** Medium. No blanket rescue, unknown-error-to-404 conversion, regex-redaction framework or new error-handling subsystem.

**Verification:**

- [x] Failing metadata/state/error/not-found cases first, then `mix test test/sound_shelf_web/live/audiobook_live/show_test.exs test/sound_shelf_web/live/audiobook_live/index_test.exs test/sound_shelf_web/controllers/error_html_test.exs test/sound_shelf_web/controllers/page_controller_test.exs` (38 passed).
- [x] Use PhoenixTest for journeys and parsed DOM assertions; use ConnTest's error/status assertions as the small supplement for real HTTP 404 behavior.
- [x] `mix compile --warnings-as-errors && mix assets.build`; inspect output for exposed private fields/raw diagnostics and assert no unsafe external link or remote cover/media request is introduced. Independent review approved the five-file change with no required findings.

## L5 — Finish accessible shared chrome and verify the slice

**Description:** Replace only the shared starter chrome needed by these pages, then record real browser evidence and remaining limitations.

**Acceptance criteria:**

- [x] Compact SoundShelf/Library navigation, skip-to-main link, sensible page titles, logo alternative text and named theme buttons work by keyboard. List/detail content has clear headings and textual states; pagination has an accessible navigation label. Retain the existing readable plain 404 response without requiring shared chrome on error pages. Preserve existing light/dark/system theme behavior and browser protections; no accounts or home-page redesign. No logo remains in the compact text-brand header.
- [x] At 320/768/1024/1440 px and 200% zoom, long approved titles/authors/source text wrap without horizontal page overflow. Check focus visibility/order, readable contrast, actual pagination and list/detail links, reload/reconnect and no console/network failures. No fake worker activity appears on reconnect. PhoenixTest markup assertions supplement, not replace, the browser check. Chrome evidence: LiveSocket page/back/forward/reload worked; skip-link keyboard focus and all theme modes worked; long list/detail had no overflow at all widths or the 720-CSS-pixel/DPR2 200%-zoom equivalent; light/dark screenshots were readable; a real server-stop/start reconnect retained truthful saved state.
- [x] README explains the two read routes, pagination and snapshot/diagnostic limitations. Record secret-free check/browser outcomes and remaining gaps here. All repository gates pass with no dependencies beyond approved Cinder integration, migrations, skipped tests or media/storage changes; media T4's possible README edit is coordinated before touching that shared file. Empty/out-of-range/plain-404/safe-diagnostic views were also checked in Chrome; final current-page console had no errors/warnings and all seven requests were successful local/data URLs. Both test servers were stopped. Live execution, file verification, covers/HLS, downloads and imports remain intentionally deferred; operator handoff review is the remaining non-implementation gap.

**Likely files (up to 5):**

- `backend/lib/sound_shelf_web/components/layouts.ex`
- `backend/lib/sound_shelf_web/components/layouts/root.html.heex`
- `backend/test/sound_shelf_web/live/audiobook_live/index_test.exs`
- `backend/test/sound_shelf_web/live/audiobook_live/show_test.exs`
- `backend/README.md` — one narrow usage/limitations section only

**Dependencies:** L4 and Checkpoint A; coordinate README with media T4. Use utility classes in existing templates; if real browser evidence requires another file, split that small fix rather than expanding the task into a redesign.

**Verification:**

- [x] `mix test test/sound_shelf/library test/sound_shelf_web` (102 passed).
- [x] `mix compile --warnings-as-errors && mix assets.build && mix ci` (171 passed; format, strict Credo, zero-clone and architecture checks green).
- [x] Run the browser procedure below; document actual outcomes, not planned screenshots or assumed success. Inspect the final diff for scope, secrets and simplicity. Independent final review approved commit `14f3960` and the overall read-only slice with no required findings.

## Repository commands and parallel-safe runtime

All commands below are for later implementation, from this worktree's `backend/`. They have **not** been run during planning.

```sh
# Avoid the other worktree's default test database.
export MIX_TEST_PARTITION=library12clvd
ffmpeg -version
ffprobe -version
mix compile --warnings-as-errors
mix assets.build
mix ci

# Focused checks as tasks become available:
mix test test/sound_shelf/library
mix test test/sound_shelf_web/live/audiobook_live
mix test test/sound_shelf_web/controllers
mix phx.routes
```

`mix ci` includes warnings-as-errors, format checking, tests, strict Credo, zero-clone ex_dna and reach architecture/smell checks. `mix test` runs existing `ash.setup`; use only the partitioned test database. Do not run database reset/drop, change gates or use `mix precommit` as a read-only verification command. Missing tools/dependencies or pre-existing failures should be reported, not hidden.

For a later browser demo, prefer a **separate test-only browser partition** so demo fixtures do not contaminate tests or the shared development collection:

```sh
MIX_ENV=test MIX_TEST_PARTITION=librarybrowser12clvd mix ash.setup
# Seed only synthetic records through Library actions in this browser partition.
# No shared dev DB, real media paths, storage root or import jobs are required.
MIX_ENV=test MIX_TEST_PARTITION=librarybrowser12clvd PORT=4003 PHX_SERVER=true mix run --no-halt
```

Confirm port 4003 is unused before starting (choose another if needed). Use the existing asset build. Verify HTTP and LiveSocket connections without relaxing origin/CSRF checks. Inspect empty/list/detail/404 views, page two, all saved states and a processing record with stale activity. Change a synthetic record through a domain action and verify reload/reconnect reads it; do not describe that as a running import or live progress. Stop the demo server when finished; do not alter another session's server, database, files or environment.

## Final checkpoint and stop

- [x] L1–L5 acceptance criteria and relevant gates pass, with concrete browser evidence or an explicitly reported blocker.
- [x] Review confirms no staging/media implementation, lifecycle fixes, migrations, dependencies beyond approved Cinder integration, raw diagnostic leakage or speculative job UI. The only present media overlap was the coordinated README hunk; future resource/router overlap is documented in the plan.
- [ ] Operator reviews the read-only slice. Full queued/running/retry/cover/HLS/download/import acceptance cases remain deferred. Do not mark complete web-spec W3/W4/W6 or initiative completion.
- [x] Stop before imports, live job progress, retry/download actions or any next feature. Implementation authorization and any later commit/merge permission must come separately.

## Planning self-check

- [x] Dedicated worktree/branch created from committed HEAD; scope-specific targets were unused before drafting.
- [x] Existing media plan/tasks and original uncommitted media changes left intact; no implementation, dependency installation, runtime startup, test/database changes, commit, merge or delegation performed.
- [x] Each ordered task has testable criteria, likely files (at most five primary files), explicit dependencies and repository verification commands.
- [x] Saved state is distinguished from job execution and file verification; missing backend contracts and concrete parallel overlaps are named.
- [x] Both planning documents reviewed for scope, consistency, local links and basic file hygiene. Implementation approval and all implementation verification remain pending.
