# Backend implementation and verification status

[Product scope](../../docs/product-descriptions.md), [system design](../../docs/system-design.md), and [program design](../../docs/program-design.md) describe intended behavior. This record separates that intent from source inspection and runtime evidence.

## Source-inspection baseline

At repository commit `6eeeb2a98f0848742a468908c9ef74a1530a8bf8`, inspection finds:

- A Phoenix application, Postgres-backed Ash audiobook resource, and AshStateMachine lifecycle actions. [The resource](../lib/sound_shelf/library/audiobook.ex) currently accepts uploads, not HLS, and has no cover fields.
- [Resource tests](../test/sound_shelf/library/audiobook_test.exs) and [database invariant tests](../test/sound_shelf/library/audiobook_database_test.exs). Their presence is not a claim that they passed during this documentation refactor.
- No complete import workflow: [the router](../lib/sound_shelf_web/router.ex) has no import/download endpoints, and [application supervision](../lib/sound_shelf/application.ex) does not start Oban. Acquisition, preparation, file verification/publication, and extension submission are not established by the lifecycle resource.

No backend commands, database setup, migrations, application tests, real imports, or deployment checks were executed for this documentation refactor. The runtime integration and end-to-end requirements below remain open.

## Historical compatibility evidence

The program design recorded on 2026-10-22 (`7ffe255`) noted that AshStateMachine 0.2.13 declares an Ash requirement of `~> 3.0 and >= 3.4.66`, including Ash 3.36.1. [Release metadata](https://hex.pm/api/packages/ash_state_machine/releases/0.2.13) supports declared compatibility; [the version-pinned transition source](https://github.com/ash-project/ash_state_machine/blob/v0.2.13/lib/builtin_changes/transition_state.ex) supports the persisted-state transition approach. This was not a completed runtime integration test.

Both versions are present in the inspected [lockfile](../mix.lock), and the resource uses AshStateMachine. These facts do not close runtime or end-to-end verification. Dependency declarations and current versions belong to [mix.exs](../mix.exs) and the lockfile.

## Remaining integration and real-import checks

- Complete HLS and upload acceptance, approved metadata and cover handling, durable upload staging, and transactional record/job insertion. Verify no job can start with request-scoped temporary input and no duplicate active job is created on retry.
- Integrate the processing action and one serial Oban queue; exercise automatic attempt exhaustion, manual retry, interrupted/killed jobs, stale activity, and the persisted-state transition guards.
- Verify FFmpeg HLS acquisition on completed media playlists, including selected variants, referenced media access, source codecs/intermediate containers, metadata and chapter preservation, and useful errors. Reject live/unfinished sources.
- Decide and verify allowed server-side destinations for HLS and covers, including nested playlists, segments, and redirects. Neither public-web-only nor unrestricted fetching has been approved; Tailscale does not settle this policy.
- Choose and verify encoder settings, the retry limit (three attempts remains a proposal), master validation, and temporary-file handling against real inputs. Check audiobook codec/loudness policies, no lossy intermediate encode, and optional artwork embedding without another audio encode.
- Verify traversal/collision handling, destination-filesystem staging, atomic publication, database/filesystem interruption recovery, existing valid-master recognition, and cleanup failure without repeat encoding. Verify partial masters never become available.
- Verify browser-independent progress, separate cover warnings, failures, retry, and completed-master downloads through the web application and eventual extension approval/submission integration.
- At deployment, verify restricted Tailscale access with no bypass through container ports, preserved browser request protections, readable mounted storage, and offsite restic backup configured outside the application. There is no completed deployment/restore verification record here.

These checks do not require another architecture interview. They do require implementation and evidence; do not reinterpret missing implementation as a changed requirement.
