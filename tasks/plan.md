# Implementation Plan: Yoto delivery v0.1

Status: Approved product scope; spec boundaries and slices corrected at the user's request after review. Tasks are tracked in GitHub Issues; implementation has not started.

## Goal

Explicitly send one ready audiobook shorter than 60 minutes to one new Yoto playlist. Keep the master unchanged, remember the playlist association, prevent repeat sends, and show no delivery progress.

Tasks are tracked in [GitHub Issues](https://github.com/benregn/sound-shelf/issues?q=is%3Aissue%20%22Yoto%20v0.1%22), with an ordered link index in [todo.md](todo.md). Acceptance criteria and execution status belong in the issues; review checkpoints remain in this plan. Existing-playlist delivery, silence splitting, and audition controls remain outside this plan.

## Spec boundaries

- [SPEC.md](../SPEC.md) owns the capability map and build order.
- [SPEC-yoto-connection.md](../SPEC-yoto-connection.md) owns connection cases C1-C5, its settings page, encrypted credentials, and the internal consumer contract. It depends on no other product capability.
- [SPEC-yoto-delivery.md](../SPEC-yoto-delivery.md) owns delivery cases D1-D9. It depends on `audiobook-backend` and `yoto-connection`, not the reverse.

These are root-level `SPEC-<module-id>.md` files, matching the repository's existing specification convention. Diffmap renders those files directly; do not maintain a second authoritative copy under `specs/`.

## Architecture decisions

- Extend Phoenix/Ash/Postgres/Oban, using the existing Req and crypto dependencies. No new service, dependency, provider registry, or public API.
- Add a `SoundShelf.Yoto` domain with one singleton connection resource and one delivery resource. Encrypt stored provider tokens with a dedicated runtime key. Keep provider access/refresh tokens out of sessions, jobs, and web payloads.
- Reuse `Library.master_download`, `Library.cover_read`, and `Audio.probe`; do not copy the ownership checks or alter the import pipeline.
- Run linear delivery jobs on `yoto: 1`, with `max_attempts: 1`. Only this consumer refreshes provider tokens; the web flow exchanges authorization codes but does not refresh tokens. No token-refresh process or generalized token service.
- Use small guarded Ash actions for persistent writes. Job insertion shares the acceptance/retry transaction. Remote requests, probes, and uploads happen outside transactions.
- Scope reconnect/acceptance guards so reconnect cannot replace credentials beneath an accepted delivery. Do not add account switching.
- Keep the provider independent of delivery: it owns short connection-row admission/replacement guards and checks active Oban work, without calling delivery actions or referencing the delivery resource.

## Duplicate prevention: the whole design

One delivery row has a database-unique `audiobook_id`, a nullable `playlist_id`, and a `status`. The status also guards playlist creation; there is no separate guard field.

1. Send creates `pending` and its job in one transaction. An existing row prevents another send.
2. Immediately before POST `/content`, atomically change `pending` to `creating`. Only a successful transition permits the POST.
3. Save the returned playlist ID with `delivered`. A repeated click reads the existing association.
4. A definite failure before creation, or a documented create rejection with no side effect, becomes `failed`. Explicit retry reuses the row, only after the old job is inactive.
5. A possibly successful create remains `creating` or becomes `unknown`. Neither status permits ordinary retry. The operator checks Yoto and uses the existing guarded actions to attach the confirmed playlist or authorize retry after the original worker has stopped.

Do not add an idempotency key system, lock table, delivery attempts table, lease, fencing token, stage checkpoints, stored upload URLs, reconciliation job, polling dashboard, or repair UI. Restarting upload/transcode work on a safe retry is acceptable; Yoto already supports source-checksum reuse. Rare hard-crash repair is manual.

Tests must prove this small contract, not create infrastructure to simulate stronger guarantees. In particular, do not promise exactly-once creation across the remote API and Postgres.

## Ordered tasks

### Slice A: The user can connect and see connection status

Tasks 2-3 are the small configuration/persistence prerequisites. Task 4 completes the browser flow with its settings page; do not defer the page to the delivery UI task. Task 5 adds the refresh/reconnect behavior to this working slice.

1. [#165: Review the provider contract](https://github.com/benregn/sound-shelf/issues/165). Labeled `ready-for-agent`.
2. [#166: Configure encrypted credentials](https://github.com/benregn/sound-shelf/issues/166).
3. [#167: Persist one connection](https://github.com/benregn/sound-shelf/issues/167).
4. [#168: Connect through Yoto's login page and settings](https://github.com/benregn/sound-shelf/issues/168).
5. [#169: Rotate credentials safely](https://github.com/benregn/sound-shelf/issues/169).

- [ ] Checkpoint after Task 3 (#167): focused tests and `mix ci` pass; encrypted connection actions work; imports/downloads still work without Yoto configuration. Review the domain/resource/configuration design before OAuth endpoints.
- [ ] Connection slice after Task 5 (#169): settings, login, persisted status, and refresh/reconnect are usable and tested independently of any delivery resource.

### Slice B: The user can send one short book and see its playlist

Tasks 6-7 establish the acceptance/eligibility boundary, including transactional queue insertion. Task 8 adds the bounded worker/client path; Task 9 completes this slice with the actual Send and final-association controls. These are parts of one user journey, not a backend milestone followed by a separate all-UI phase.

6. [#170: Accept one guarded delivery per book](https://github.com/benregn/sound-shelf/issues/170).
7. [#171: Reject ineligible books](https://github.com/benregn/sound-shelf/issues/171).
8. [#172: Run the bounded audio delivery path](https://github.com/benregn/sound-shelf/issues/172).
9. [#173: Send a short book and show its playlist](https://github.com/benregn/sound-shelf/issues/173).

- [ ] Checkpoint after Task 6 (#170): focused tests and `mix ci` pass; connect/reconnect and duplicate guards pass concurrent action tests before remote playlist creation exists. Duplicate prevention remains just a unique row and an atomic status transition.

- [ ] Checkpoint after Task 9 (#173): focused tests and `mix ci` pass; the running browser can send an eligible fixture through the controlled provider and show its saved association without progress UI. Reopening preserves the association and blocks another send; the master remains byte-identical and downloadable. No real-account upload is needed.

### Slice C: The user can understand failure, safely retry, and retain artwork

10. [#174: Handle delivery failures and safe retry without progress](https://github.com/benregn/sound-shelf/issues/174).
11. [#175: Include the saved cover](https://github.com/benregn/sound-shelf/issues/175).
12. [#176: Document operation and exceptional recovery](https://github.com/benregn/sound-shelf/issues/176).

- [ ] Checkpoint after Task 12 (#176): all C1-C5 and D1-D9 cases have automated coverage; `mix assets.build` and `mix ci` pass. Review desktop/mobile captures, lost-create-response handling, optional artwork, safe retry, and the short manual recovery procedure before requesting live delivery.

### Slice D: Verify the real listening result

13. [#177: Verify one approved real delivery](https://github.com/benregn/sound-shelf/issues/177). This is a separate operator-approved real-account gate, not permission inferred from approving the docs.

The issues have native GitHub dependencies in task order: each task after Task 1 is blocked by its predecessor. Only Task 1 is initially `ready-for-agent`. Keep execution sequential unless dependencies are explicitly revised; no agent delegation is assumed. Never run migrations concurrently.

## Acceptance coverage

The case IDs refer to the provider/delivery specs, not one shared numbering sequence:

- C1-C3, configuration/OAuth/persistence: Tasks 2-4.
- C4, refresh and consumer admission: Task 5, with real delivery integration in Tasks 6 and 8.
- C5, independent connection settings: Task 4, with reconnect feedback in Task 5.
- D1, eligibility: Task 7 and worker revalidation in Task 8.
- D2, durable acceptance: Tasks 6 and 8-9.
- D3-D5, upload/transcode/playlist creation: Tasks 8-9.
- D6, optional cover: Task 11.
- D7, duplicate safety: Tasks 6, 8, and 10; operator recovery in Task 12.
- D8, detail page without progress: Tasks 9-10.
- D9, import/master isolation: Tasks 7-9 and 13.

Each GitHub issue includes its acceptance criteria, focused tests, dependencies, and likely files. Every implementation task must compile without warnings; run `mix ci` at checkpoints. Use PhoenixTest for LiveView tests. Keep task sizes to about five files; the file lists are proposed paths, not promises that those files already exist.

## Risks and decision gates

- **API examples disagree:** Resolve payload shape from the cached operations/guides first, validate responses strictly, and record unresolved points. The documented guide's transcode route is usable despite being absent from OpenAPI; do not invent an alternate route.
- **Playback limits differ from upload limits:** Enforce the spec's conservative 100,000,000-byte and strictly-under-3,600-second policy on both source and transcoded media. Verify real behavior; do not loosen policy to make a test pass.
- **Private callback deployment:** Confirm the registered redirect URI is reachable from the user's browser without exposing SoundShelf publicly. Get permission before network checks or developer-portal changes.
- **Single-use refresh tokens:** One delivery consumer uses them, writes the rotated pair atomically, and stops for reconnection on an ambiguous exchange. Reconnect cannot race accepted work. No HTTP call belongs inside a database transaction.
- **Signed upload destination:** Verify the service's upload hosts before allowing PUT. Do not infer a broad S3 allowlist from one old example or forward bearer credentials.
- **Lost create response:** Accept manual intervention rather than automatic duplicate creation. The durable status transition is the entire mechanism.
- **Real-account side effects:** Before Task 13, obtain explicit confirmation naming the fixture/book and the upload/create operations. Do not delete the created playlist as cleanup without separate approval.

## Verification commands

From `backend/`, with the repository-pinned tools, Postgres, FFmpeg, and FFprobe:

```sh
mix phx.server
ffmpeg -version
ffprobe -version
mix test test/sound_shelf/yoto
mix test test/sound_shelf_web/controllers/yoto_auth_controller_test.exs
mix test test/sound_shelf_web/live
mix compile --warnings-as-errors
mix assets.build
mix ci
```

Do not run commands for future test paths until the corresponding task creates them. Record real results, not just these planned commands. A successful mock or POST is not audible-playback verification.

## Completion gate

- [ ] All C1-C5 and D1-D9 cases have automated coverage, local checks pass, and sanitized live evidence demonstrates connection persistence, correct delivery, unchanged master bytes, stored association, repeat-click prevention, and playback. If the operator's app/player is unavailable, leave playback verification explicitly incomplete.
- [ ] The user reviews the implementation and evidence; existing-playlist delivery, splitting, and audition UI remain outside v0.1.

Approval of this plan authorizes implementation of these tasks, not the later roadmap or unconfirmed remote account modifications. Issue #165 contains the corrected module spec snapshots for agents until the local planning files are committed. Keep those snapshots in sync with reviewed corrections; the root specs remain the canonical files.
