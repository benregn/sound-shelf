# Plan: Read-only audiobook library

Status: Planning only. The operator approved Cinder for index display, its dependency and the narrow resource-action read exception below. Implementation, commits, merges and delegation remain unauthorized.

## Goal and boundary

Build a small, useful view of existing library records: `/audiobooks` with bounded newest-first pagination, and `/audiobooks/:id` with approved metadata, saved state and safe error feedback. Use ordinary LiveViews and HEEx, Cinder for the index collection, and the existing Tailwind/daisyUI styling. Prefer a readable list over a dashboard.

This is an explicitly limited slice of [SPEC-web-library.md](../../SPEC-web-library.md), under the [initiative](../../SPEC.md) and [backend contract](../../SPEC-audiobook-backend.md). The operator authorizes planning this slice before durable processing exists; it does **not** complete the full web-library specification. Tasks and acceptance criteria: [todo.md](todo.md).

Excluded: import forms, metadata editing, retry/download controls or routes, staging/media changes, publication, jobs, migrations, accounts, search/filtering, deletion, cover fetching, progress estimates, automatic status updates and recovery infrastructure. The sole approved new dependency is Cinder `~> 0.18.0`, with its necessary lockfile/asset/theme integration. No unrelated dependencies or upgrades.

## Isolated planning baseline

- Source committed HEAD: `ba11f3e0d79d6a481115d25efd42533ae0255a11` (`feat/mp3-t2-candidate`).
- New worktree: `/Users/tomas/projects/sound-shelf-read-only-library-plan`.
- New branch: `plan/read-only-library-12cLvD`.
- The original worktree had uncommitted changes in `backend/lib/sound_shelf/media.ex` and `backend/test/sound_shelf/media/master_test.exs` when inspected. They were not copied or modified. Findings below concern the committed baseline, not those active changes.
- Only this directory's `plan.md` and `todo.md` are planning outputs. Existing [media plan](../plan.md) and [media tasks](../todo.md) remain untouched and incomplete.

Read for this plan: applicable root/backend `AGENTS.md`, all four root `SPEC*.md` files, [system design](../../docs/system-design.md), [backend README](../../backend/README.md), the media plan/tasks, resource/domain actions, migrations, web router/endpoint/layouts/core components/assets, library/controller/error tests, generators and sandbox support. Relevant planning, Git, UI, Elixir-web, security, Ash, Phoenix and PhoenixTest skills were consulted.

## What exists, and what does not

- `SoundShelf.Library` already exposes `get_audiobook` and `list_audiobooks`. The `:list` action in `backend/lib/sound_shelf/library/audiobook.ex` currently returns an unpaginated list sorted only by `inserted_at DESC`.
- The resource stores title, author, optional series/source URL, acquisition kind, `processing`/`ready`/`failed`, activity, `last_error` and internal file references. Only uploads are currently supported. There are no cover fields or job-truth fields.
- `accept_upload` persists a processing record but does not enqueue a job. `record_activity` persists an activity; it is not evidence of execution. `mark_ready` checks lifecycle/path rules but does not inspect the filesystem. The UI must not imply otherwise.
- Oban is a dependency, but no Oban supervisor child, execution integration or execution-status read contract exists. PhoenixTest is already installed in the lockfile (`0.13.1`); current web tests use ConnCase/ConnTest, not PhoenixTest journeys.
- `SoundShelfWeb` already provides LiveView helpers, CSRF-backed LiveSocket JS, the browser pipeline and shared components. The only application page is the generated home page. `Layouts.app` still has Phoenix starter navigation and unlabeled theme buttons.
- The media milestone prepares private MP3 candidates only. Its pending verification/documentation work does not publish a master or change library execution semantics.

## Proposed implementation

### 1. Tighten the existing read action

Keep the domain interfaces. Configure `:list` itself for required, bounded Ash offset pagination: default 20 records, maximum 50, with `inserted_at DESC, id DESC` as the deterministic order. Cinder always requests 20; it must not expose user-selected size or sort. Disable count queries; let Cinder use the bounded Ash page for Previous/Next navigation. Explicit offset configuration is needed because the project-wide default page type is keyset.

Choose Cinder's offset pagination and `Cinder.UrlSync` for this small personal collection, retaining ordinary `?page=2` URL state without a handwritten pager. Verify the library's page validation; add only a small parent URL guard if needed so malformed/negative/oversized input cannot reach offset calculation. A valid page beyond the end shows “No audiobooks on this page” with a first-page link, not the global-empty message; its custom empty slot may use the normalized URL page for this distinction.

Stable ordering means deterministic ties and pagination over unchanged records, not snapshot isolation: new inserts can shift offset pages. That modest limitation is accepted here; no cursor infrastructure or new index/migration is proposed.

Required pagination changes the return shape to an Ash page. Update the two existing callers that assume a bare list: `audiobook_test.exs` and `generator_test.exs`. Confirm the installed Ash API, maximum-limit behavior and page fields during implementation; do not invent custom paging around an unbounded read. `get_audiobook` stays the single-record read contract.

### 2. Two LiveViews and one small presentation component

- `SoundShelfWeb.AudiobookLive.Index`: renders `Cinder.collection` with `resource={SoundShelf.Library.Audiobook}`, explicitly `action={:list}`, `layout={:list}`, `page_size={20}`, `pagination={[mode: :offset, count: false]}`, `initial_load={:sync}` and the `daisy_ui` theme. Use a custom item slot for title, author and saved state, and URL sync for page/back/reload behavior. Cinder owns reads, asynchronous pagination and collection state: do not also call `Library.list_audiobooks`, hold a second page/stream, or create an adapter. L3 has readable titles; L4 adds links once the real detail route exists.
- `SoundShelfWeb.AudiobookLive.Show`: reads through `Library.get_audiobook`; renders title/author, series/source-details URL when present, saved state and last-error feedback. Source URL is escaped, wrapping **plain text**, not a fetched resource or arbitrary clickable scheme. No file references are rendered.
- `SoundShelfWeb.AudiobookComponents`: only the shared saved-state markup/explanation used by these two pages. No application-specific LiveComponent, presenter hierarchy, service wrapper or frontend state library; Cinder's own LiveComponent is the approved collection mechanism. Detail-only diagnostic handling can remain a private helper in Show.
- Add both LiveView routes inside the existing `:browser` scope. Use ordinary `href` links between list/detail pages so missing detail requests get the normal HTTP error response; pagination uses Cinder's own keyboard-accessible controls and URL sync rather than a parallel set of native page links. Retain `/` and its existing test rather than replacing the home page. Reuse `Layouts.app`; replace its starter navigation with compact SoundShelf/library navigation and preserve the theme toggle with accessible names.

**Approved read-boundary exception:** Cinder executes the existing `Audiobook.:list` action via `Ash.read` internally instead of the generated `Library.list_audiobooks` function. The operator explicitly allows this index-only exception. Persistent rules, bounds and ordering remain on that action; detail reads and any future mutations still use `SoundShelf.Library`. Do not select the primary unpaginated `:read` action or duplicate persistence rules in the component.

Install manually during authorized implementation, not with a broad Igniter run. Add the package, documented CSS/theme imports, colocated hook registration and theme configuration in a separate five-file task. Declare no filter/search/sort columns, set search/selection off, and add no bulk-action slots. Hiding controls alone must not leave a URL-driven sort/filter enabled. Select only fields needed for the index; never render raw read errors in Cinder's error slot.

### 3. Truthful saved-state presentation now

Both pages explicitly say they show saved library state and refresh when reopened/reloaded. Reconnect/mount and pagination navigation reread domain data; there is no polling, PubSub status subscription or stage timer in this slice.

- **Processing**: “Processing (saved state)” plus “Execution status is unavailable. This state does not mean a worker is running.” Do not display persisted `activity` as current work, even if it says preparing/verifying. Do not guess “queued”, “retry scheduled”, “running”, “stranded” or “not running”.
- **Ready**: show the saved Ready state. Do not claim this view checked file availability or that a download is available. A short shared note explains that file access/actions are not included yet.
- **Failed**: show Failed separately from last-error feedback; offer no retry button or repair instructions that assume an execution contract.

Do not add a stale-age threshold. There is no reliable worker observation to go stale yet. Future queued/running/retry-wait/stranded presentation and automatic refresh depend on a backend-owned execution read contract; LiveViews must not query Oban or infer execution from timestamps themselves.

### 4. Metadata, errors and not-found

All metadata uses normal HEEx escaping; long text wraps without hiding the actual title/author. Show only approved metadata above, not upload/storage/master paths, raw resource dumps or acquisition URLs. Do not invent absent cover warnings or HLS-origin fixtures.

`last_error` currently accepts arbitrary text up to 4096 characters, with no display-safety contract. Escaping alone does not redact credentials or private paths. Use fixed safe copy for recognized diagnostics (for example, existing test value `ffmpeg failed` can map to “Audio preparation failed.”); any other nonblank error produces “An audio error was recorded. Safe diagnostic details are not available in this view.” A failed record without an error says no diagnostic was recorded. Do not echo the unknown value into the DOM, data attributes or logs. This is a tiny explicit mapping/fallback, not a sanitizer or new persistent error model. Show an existing last error independently of saved state if present; it must not change a ready label into failure.

Unknown UUIDs and malformed IDs get a real HTTP 404 on direct requests. Reuse the existing `ErrorHTML` “Not Found” response rather than adding custom error templates. Normalize only expected absent/invalid-ID results; database/framework failures must not become empty libraries or fake 404s. Use the installed Ash error behavior; if it lacks a suitable HTTP mapping, a tiny view-local 404 exception is sufficient. Verify the ordinary-link request path as well as direct visits; do not silently redirect missing items to a successful list page or add SPA-specific error infrastructure.

## Small design contract

- Compact header, visible Library link, one main landmark/heading, semantic book list and detail definition list; no hero, artwork grid, statistics or skeleton system.
- Cinder pagination uses named keyboard-operable controls with clear disabled states; verify focus and navigation labeling in its actual markup. Detail links remain ordinary hyperlinks. Do not require a custom pager merely to preserve the earlier native-link design.
- Reuse existing semantic theme tokens. State is conveyed by text, not color alone; label theme controls and provide a keyboard-visible skip link/focus styles.
- Use `min-w-0`/wrapping utilities where needed. Check 320, 768, 1024 and 1440 px plus 200% zoom. Only Cinder's documented hook registration/CSS imports are added; no application-specific JS or new CSS framework. Page titles identify Library/the audiobook rather than Phoenix starter content.
- Existing browser CSRF/session/security-header behavior remains. Development already sets `check_origin: false`; do not copy that exception into other environments or describe development as origin-protected. No endpoint/access-policy changes are required here.

## Ordered slices and dependencies

1. **L1 — Bound and order domain reads** (three files). Small provider contract change with action tests and updated existing callers.
2. **L2 — Integrate Cinder minimally** (five files). Approved dependency, CSS/hooks/theme configuration and existing build/test gates; no sample screens or framework wrappers.
3. **L3 — Browse the saved-state library with Cinder** (four files). First visible slice: real persisted rows → bounded list, URL-backed pagination, empty/error states and truthful labels.
4. **L4 — Inspect an audiobook and missing-item response** (five files). Approved metadata, safe errors, list/detail navigation and real not-found behavior.
5. **L5 — Finish shared layout and verify in a browser** (up to five files). Accessible responsive chrome, concise README/handoff and existing full gates.

L1 → L2 → L3 → L4 → L5 is the recommended order, with a checkpoint after L3. L1 and L2 touch disjoint files, but L3 needs both. No task requires finishing media preparation. Tests accompany each change, with failing regression/feature tests before behavior changes. See the task document for exact files and commands.

## Parallel work and concrete overlaps

- **No current source overlap with media T2/T3:** active media files are `backend/lib/sound_shelf/media.ex` and `backend/test/sound_shelf/media/master_test.exs`; the media plan also owns `storage.ex`, `storage_test.exs` and `test/support/media_fixtures.ex`. Library tasks do not edit any of them or call their technical operations.
- **No plan-file overlap:** media continues in `tasks/plan.md` and `tasks/todo.md`; this scope uses `tasks/read-only-library/*` only. Do not mark media tasks complete or inherit that plan's implementation/delegation permissions.
- **README overlap:** media T4 may update `backend/README.md`; L5 adds only a small library usage/limitations section there. Coordinate that edit or apply the small documentation hunk after media's edit. Leave `backend/docs/local-media.md` alone.
- **Later lifecycle overlap, not a present prerequisite:** L1 changes the `:list` block in `library/audiobook.ex` and read assertions in `audiobook_test.exs`. Future acceptance/publication/source-retention work changes the same resource/test files (including the known premature upload-reference clearing in `mark_ready`). Keep L1 narrowly scoped; coordinate shared-file edits and rerun library/lifecycle tests when integrating. Do not fix lifecycle behavior in this branch.
- **New dependency/config surface:** L2 owns narrow edits to `backend/mix.exs`, `backend/mix.lock`, `backend/assets/css/app.css`, `backend/assets/js/app.js` and `backend/config/config.exs`. Current media preparation does not require these files, but later dependency/job configuration may; coordinate those edits rather than sweeping in unrelated upgrades.
- **Later web overlap:** future import/retry/download routes will share `router.ex` and layout navigation. Reserve only the two read routes now. Future safe-error, HLS/cover and execution contracts should extend these pages later, not be approximated here.
- **Runtime overlap:** independent worktrees still share Postgres and default development ports. Use a unique `MIX_TEST_PARTITION` for library checks. A browser demo must use a separate port and test-owned data; do not seed/reset the shared `sound_shelf_dev`, reuse the media server or change its configuration.

## Verification and handoff

Use the [backend README checks](../../backend/README.md#checks-and-media-prerequisites), not `mix precommit` (which can format/unlock dependencies). Detailed focused commands and safe browser setup are in [todo.md](todo.md). Full CI includes existing real-media tests, so Postgres and FFmpeg/FFprobe remain prerequisites even though these views never invoke media work. No extension checks are needed when `extension/` is untouched.

The automated suite must cover ordering/ties/page bounds through the domain and Cinder, empty/out-of-range/read-error states, forged page-size/sort/filter URL inputs, saved states including stale activity, metadata escaping, safe diagnostic fallback, navigation/back/reload and malformed/unknown IDs. Cinder's first load is synchronous and later pages asynchronous; use PhoenixTest's actual async assertions, not sleeps or arbitrary timeout increases. Browser verification covers actual LiveSocket pagination/reconnect and ordinary list/detail navigation, keyboard operation, wrapping/zoom, console/network failures and no unintended media requests. PhoenixTest does not execute browser JavaScript.

At planning completion only document/scope/link checks are performed. Builds, database tests and browser checks have **not** been run for this plan; historical media evidence is not library verification.

## Follow-up investigation: Cinder 0.18.0

Status: **Selected by the operator** after investigation. Adding Cinder and its index-only direct execution of the existing resource read action are approved design changes. Nothing has been installed or implemented; the original planning-only restriction remains.

Cinder is planned for the **index only**. It provides table/list/grid layouts, fixed-size offset or keyset pagination, URL state, empty/error slots and a daisyUI theme. A list with a custom item slot would suit title/author/saved-state display without enabling search, filters, selection, bulk actions or user sorting. Detail metadata and safe diagnostics would remain ordinary HEEx.

Important findings from the published 0.18.0 documentation and tagged source:

- Its declared requirements accept this baseline's Elixir, Ash `3.37.2`, AshPhoenix `2.3.26`, LiveView `1.2.13` and Gettext `1.0.2`. This is a constraint comparison, not a successful dependency resolution/build; no package was installed.
- Cinder owns reading/pagination, not just markup. `resource={SoundShelf.Library.Audiobook}` with `action={:list}` would reuse the resource's actual read action and its preparations, rather than duplicate persistence rules. However, its query builder executes `Ash.read` internally, **not** `Library.list_audiobooks`. No public preloaded-records or custom-read callback was found in the collection API. This is the specifically approved exception to the explicit domain-function boundary; do not add an adapter/fork to pretend it calls the generated interface.
- L1 is still required. Without pagination on the selected Ash action, Cinder loads all records; simply setting its page size does not bound the database read. The default primary action here is `:read`, so explicitly selecting `:list` is essential.
- The selected minimal configuration uses `layout={:list}`, `page_size={20}`, `pagination={[mode: :offset, count: false]}`, the `daisy_ui` theme and no filter/search/sort/selection features. Its fixed-size validation ignores URL attempts to change the size. Keep stable ordering/max-page rules in the Ash action, and test them through both the domain interface and the collection.
- Use `initial_load={:sync}` to retain first-response rows. Subsequent pagination is asynchronous and Cinder-managed. URL sync uses `Cinder.UrlSync`; adapt PhoenixTest cases to wait for actual async results and verify page/back/reload behavior. Use Cinder's controls and the small empty slot described above rather than maintaining a second pager alongside Cinder. None of this supplies backend job truth or justifies live-progress labels.
- Integration adds one direct Hex dependency plus CSS imports, the documented colocated hook registration and theme configuration. Primary new touchpoints are `backend/mix.exs`, `backend/mix.lock`, `backend/assets/css/app.css`, `backend/assets/js/app.js` and `backend/config/config.exs`. These widen the shared web/config surface but do not require media/storage changes. Do not run Igniter automatically during planning.

**Decision:** use Cinder to remove handwritten collection/pager state. The operator accepts the dependency/asset integration and the narrow read-boundary exception. L2 now covers integration and L3 covers the actual collection and tests. The remaining detail UI stays ordinary LiveView/HEEx. Do not build a generic data-display layer or add search merely because the package supports it.

Sources:

- [Getting started and installation](https://cinder.hexdocs.pm/getting-started.md)
- [Pagination, URL state and initial loading](https://cinder.hexdocs.pm/advanced.md)
- [Default sorting and tie-breakers](https://cinder.hexdocs.pm/sorting.md)
- [0.18.0 collection API](https://github.com/sevenseacat/cinder/blob/v0.18.0/lib/cinder/collection.ex)
- [0.18.0 query execution](https://github.com/sevenseacat/cinder/blob/v0.18.0/lib/cinder/query_builder.ex)
- [0.18.0 fixed-page-size validation](https://github.com/sevenseacat/cinder/blob/v0.18.0/lib/cinder/page_size.ex)
- [0.18.0 dependency requirements](https://github.com/sevenseacat/cinder/blob/v0.18.0/mix.exs)

## Approval and deliberate deferrals

The operator has approved Cinder, its dependency and the index-only resource-action read exception. Separate authorization is still required to implement, commit, merge or delegate. Remaining proposed defaults are 20-item pages (domain maximum 50), Cinder offset/URL navigation, snapshot-only saved-state copy and safe generic diagnostics when no trusted message mapping exists. No architectural decision blocks media work.

Full W1/W2/W5/W6, W4 live execution truth, HLS/cover fields and both-origin real import flows remain deferred until backend contracts exist. This slice covers only the currently possible parts of W3/W7; it must not be reported as completion of W3's future queue/origin cases or the full initiative. More actionable error detail likewise needs a backend-owned safe diagnostic contract, not a UI regex-redaction framework.
