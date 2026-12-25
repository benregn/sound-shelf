# SoundShelf specification

SoundShelf is a personal audiobook library for the operator's own authorized audiobooks. It accepts approved recordings, prepares one verified master, keeps the library usable in a browser, supports local chapter drafting/writing on ready masters, and can deliver eligible audiobooks to one connected Yoto account.

This document is the approved product contract and capability map. It separates approved requirements from implementation and verification status. A feature being implemented does not mean every acceptance gate or live-provider behavior is verified; the linked specs and verification records remain authoritative. Do not treat implementation notes, controlled tests, or partial live evidence as permission to expand scope.

## Product contract

### Library and import

- The browser is the library interface for approving HLS/upload imports and returning later for progress, failure, retry, and download.
- The browser extension is a second input path for authorized Helsingør audiobook detail pages. It extracts the completed recording's HLS playlist URL and editable metadata, submits one explicit import, and then gets out of the way. It is not a progress, retry, download, playback, or Yoto interface.
- Import creation is not idempotent. Clients must not silently resubmit uncertain work; the web library is where the user checks before acting again.
- Backend workers own acquisition, preparation, verification, storage, retry, and cleanup. Long-running browser sessions are not required after acceptance.
- Approved metadata is fixed at acceptance. Post-acceptance editing is deferred and must not require reacquisition when it is eventually designed.
- The master remains private and owned. Clients never choose server paths. Verified replacement rules and trusted module ownership are part of the backend contract, not implementation trivia.
- No deletion behavior is approved. No accounts, multi-user model, cloud sync, or public deployment model is approved.

### Chapter helper

- The chapter helper is a local library feature on ready masters. It helps the user audition suggested quiet gaps, maintain resumable draft marks, write verified chapters into the same master, and restore the retained original while its backup remains.
- It does not depend on a Yoto connection and does not authorize any Yoto write. Its relationship to Yoto is limited to file consistency: Yoto upload readers use a stable view so a chapter replacement cannot make one operation hash one version and upload another.

### Yoto

- At most one installation-wide Yoto connection exists. Connection, token storage, and refresh are server-side and privacy-preserving. SoundShelf import/download/library behavior remains independent of Yoto availability.
- v0.1 delivery is explicit, durable, serial, duplicate-safe, and limited to one new playlist containing one chapter with one audio track for an eligible book.
- Existing-playlist append is explicit, durable, target-owner-checked, single-write, and verification-based. It adds one chapter with one track at the end of an owned playlist while preserving existing content.
- Neither Yoto feature is automatically triggered by import or chapter work. Neither authorizes deletion, reordering, replacement, synchronization, broader account management, or provider operations beyond its spec.
- Real Yoto operations require explicit operator authorization for the run. Spec approval or implementation approval is not provider-operation approval.

## Tech stack and provider boundaries

Use the existing repository architecture rather than introducing parallel systems:

- Phoenix/LiveView/HEEx and PhoenixTest for the web interface.
- Ash/AshPostgres/AshStateMachine and Postgres for resources and lifecycle transitions.
- AshJsonApi for the narrow extension HTTP boundary; no parallel custom JSON API.
- Oban for durable work, with serial `imports` and `yoto` queues plus separate chapter/maintenance work as documented in the backend.
- External FFmpeg/FFprobe for media probing, normalization, stream-copy remuxing, and metadata/chapter operations.
- WXT, Svelte 5, TypeScript, pnpm, and Vitest for the extension.
- Postgres records, local disk for private media, and vendored Yoto documentation as snapshot evidence — not live truth.

The backend owns validation, files, media execution, provider calls, and security policy. The web and extension layers do not duplicate provider/media rules. Implementation submodules remain internal unless the architecture boundary names them public.

[backend/docs/deployment.md](backend/docs/deployment.md) is the current operations reference for the supported private single-instance release: loopback or an operator-controlled TLS/access boundary, exactly one queue-consuming application instance, and backups that include both the database and media volume. That documentation does not approve public access, hosted multi-user operation, in-app backup management, or a verified deployment milestone.

## Scope and deferred work

The current scope is the approved personal library described above. The following remain deferred or unapproved unless a future issue explicitly changes them:

- post-import metadata editing;
- deletion of library items or masters;
- upload/download of whole collections, catalogue search/filtering beyond the current paginated library, shelves, or richer library management;
- automatic chapter detection/publishing beyond the existing suggestion/draft helper, chapter-title editing, direct editing of embedded chapters, waveform editing, or batch chapter operations;
- chapter-aware or marked-chapter splitting/delivery of longer books;
- extension progress browsing, background sync, additional sources, broader permissions, or Yoto controls;
- additional Yoto operations such as delete/update beyond the explicitly specified append update, reorder, replace, sync, cleanup, multiple accounts, or webhook-driven behavior;
- accounts, sharing, public access, multi-user behavior, or a hosted service.

Open design questions and work items belong in `tasks/`; they do not become approval by being listed there.

## Capability map

| Capability | Spec | Depends on | Implementation / verification status |
|---|---|---|---|
| Audiobook backend | [SPEC-audiobook-backend.md](SPEC-audiobook-backend.md) | none | Implemented in main. Controlled HLS fixtures and generated/representative upload evidence exist; a real complete HLS import remains unverified. API/extension marker enforcement is documented as a residual backend gap, not silently satisfied. |
| Web audiobook library | [SPEC-web-library.md](SPEC-web-library.md) | `audiobook-backend` | Implemented in main. Browser evidence covers specific upload, close/reopen, retry, download, playback, form, keyboard, and layout observations; live end-to-end HLS and several accessibility/browser claims remain open in the linked records. |
| Browser extension import | [SPEC-extension-import.md](SPEC-extension-import.md), [extension/SPEC.md](extension/SPEC.md) | `audiobook-backend` | Implemented in main. Automated extraction/submission coverage is extensive; one authorized installed-extension submission reached validated 201 and the item URL. Real complete HLS import and a second toolbar-driven import were not verified. |
| Chapter helper | [SPEC-chapter-helper.md](SPEC-chapter-helper.md) | `audiobook-backend`, `web-library` | Implemented in main. Controlled verification passed on the cited earlier integrated stack; it was not a live Yoto verification or a fresh verification of later refactors. |
| Yoto connection | [SPEC-yoto-connection.md](SPEC-yoto-connection.md) | none | Implemented in main. Controlled OAuth/privacy/refresh/restart coverage is traced; live test-account connection succeeded. Natural-expiry refresh and some consent/wire details remain recorded gaps. The implemented added view-grant requirement and shared-consumer concurrent-refresh behavior are documented divergences from approved requirements, not silent scope changes. |
| Yoto delivery v0.1 | [SPEC-yoto-delivery.md](SPEC-yoto-delivery.md) | `audiobook-backend`, `web-library`, `yoto-connection` | Implemented in main. One authorized real test-account delivery completed end-to-end with operator-confirmed audible playback; live gate closed only under amended v0.1 criteria, with the open gaps preserved in [docs/yoto-v0.1-verification.md](docs/yoto-v0.1-verification.md). |
| Yoto append | [SPEC-yoto-append.md](SPEC-yoto-append.md) | `audiobook-backend`, `web-library`, `yoto-connection` | Implemented in main with controlled-provider/unit/integration coverage; it reuses delivery media/eligibility without requiring a prior Send or create association. A real-provider Phase-1 spike informed the contract, but **no end-to-end real-provider verification of the implemented append feature exists.** The approved stale/foreign-write proof and strict hold-release proof gates remain open divergences. |

## Boundaries

### Always

- Handle only content the operator is authorized to possess and use.
- Keep secrets, account data, signed media URLs, credentials, tokens, local paths, and provider payloads out of source control, browser responses, job arguments, telemetry, and logs.
- Preserve explicit user approval for imports, chapter writes, connection, delivery, append, and recovery actions.
- Prefer durable state plus rereads over client memory, broadcasts, or inferred progress.
- Fail closed for unsafe files, uncertain writes, unproven ownership, malformed provider data, or untrusted input.
- Preserve existing audiobook content and masters; use the documented verification/replacement rules rather than overwriting casually.
- Keep tests, fixtures, and documentation free of real copyrighted content, account identifiers, signed URLs, tokens, and private paths.

### Ask first

- Add a source, provider operation, permission, dependency, schema beyond a spec's contract, account model, public deployment mode, background synchronization, or automatic provider write.
- Change media limits, security policy, OAuth scopes, Yoto target rules, deletion behavior, or recovery semantics.
- Expand browser automation beyond the authorized Helsingør player interaction.
- Use real provider operations or real library content in verification.

### Never

- Bypass DRM, authentication, consent, or provider restrictions.
- Commit or log secrets, session cookies, tokens, signed URLs, private account data, or copyrighted media.
- Expose client-selected server paths or arbitrary static media directories.
- Retry ambiguous non-idempotent creates/updates automatically.
- Treat tests or controlled fixtures as proof of live provider behavior.
- Expand scope because an implementation detail makes expansion easy.

## Acceptance and verification policy

Capability specs keep stable acceptance-case IDs. Do not delete or rewrite those IDs when implementation evolves. When implementation diverges from an approved requirement, document both the requirement and the implemented gap; do not edit the requirement merely to match code. Do not mark a checkbox or close a gate from code presence alone. Cite automated results only when they were actually run and recorded, and separate controlled evidence from real browser/provider observations. Installed-extension submission verification belongs to the extension-import capability and must not be claimed complete by backend API tests.

Historical verification records remain dated evidence, not current truth beyond what they observed. Current tracked records include:

- [backend/docs/web-import-verification.md](backend/docs/web-import-verification.md)
- [backend/docs/local-media.md](backend/docs/local-media.md)
- [extension/docs/verification.md](extension/docs/verification.md)
- [docs/chapter-helper-verification.md](docs/chapter-helper-verification.md)
- [docs/yoto-v0.1-verification.md](docs/yoto-v0.1-verification.md)
- [backend/docs/yoto.md](backend/docs/yoto.md)
