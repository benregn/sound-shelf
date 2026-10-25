# Architecture and rationale

## Status and purpose

This records agreed ownership, rationale, and tradeoffs—not a claim that the complete workflow exists. The [capability specs](../SPEC.md#approved-capability-map) define intended behavior; the [baseline](../SPEC.md#tech-stack-and-baseline) distinguishes existing code from required additions.

## Simplicity and tradeoffs

Build usable personal software with ordinary modules in one application. Add abstractions only for current requirements; do not introduce separate services, plugin/provider frameworks, a source registry, or a workflow engine. A responsibility does not require its own process or elaborate interface.

Repeated downloading/preparation is acceptable when it avoids recovery and orchestration machinery. This tradeoff does not relax [safe retries](../SPEC-audiobook-backend.md#execution-and-recovery) or [verification and its limits](../SPEC-audiobook-backend.md#verification).

[Serial imports](../SPEC-audiobook-backend.md#execution-and-recovery) are a simplicity policy, not a measured capacity limit. Longer batch waits are accepted; the web application must remain available. Do not add resource-allocation or parallel-processing controls initially.

The [finished-master model](../SPEC-audiobook-backend.md#storage-and-publication) avoids maintaining separate unprocessed and listening copies. Future destination conversion must not compromise that master.

Choose straightforward encoder/tag settings, finite limits, and an enforceable fetch mechanism within the backend contracts. Technical defaults do not require another architecture interview or extra user-facing features. If required safeguards cannot be enforced, stop for approval rather than change architecture or policy silently.

## Application ownership

- Phoenix provides the web interface and API.
- Ash owns persistent resources and business actions; keep the existing AshStateMachine-backed audiobook lifecycle.
- Postgres stores application records/file references; Oban supplies durable execution and retries.
- Local disk stores files; Elixir coordinates external FFmpeg/FFprobe operations.
- The extension retains WXT, Svelte, TypeScript, and pnpm, with separate [extraction](../extension/SPEC.md) and [submission](../SPEC-extension-import.md) responsibilities.

Dependency/tool versions and authorized additions belong to the [baseline/configuration sources](../SPEC.md#tech-stack-and-baseline), not a second list here.

### Business rules and execution

The existing [library domain](../backend/lib/sound_shelf/library.ex) and [audiobook resource](../backend/lib/sound_shelf/library/audiobook.ex) are code entry points, not templates for another service layer. Both clients use the same [backend actions and contracts](../SPEC-audiobook-backend.md#provider-contracts). Business logic and persistent changes go through Ash actions, following [backend instructions](../backend/AGENTS.md).

An internal Ash action coordinates the import; an Oban worker owns durable execution and translates results into job success/failure without duplicating library rules. Technical acquisition, probing, preparation, artwork, and storage operations return results; they do not own persistent changes. Keep audiobook-specific policy in its owning actions/preparation rather than a universal media framework.

Long-running media work stays outside database transactions. Short persistence actions record activity/transitions; enqueue side effects participate in the acceptance/retry transaction under the [atomic execution contract](../SPEC-audiobook-backend.md#execution-and-recovery).

Conceptually, the library owns metadata and master references, acquisition obtains source audio, preparation creates/verifies the master, and delivery supplies downloads or future integrations. Those responsibilities guide ownership, not prescribed module names or file layouts.

## Access boundary

Expose the application only through Tailscale, explicitly restricted to approved devices or identity. Every permitted client has full access; do not add application accounts, passwords, or roles initially. Web, API, and extension use this boundary.

That full-control trust is an accepted tradeoff, and deployment must enforce it without an unrestricted alternative route. Network restrictions do not stop unwanted requests from websites visited on an approved device: keep [browser-request protections](../SPEC-audiobook-backend.md#browser-request-protection).

Infrastructure enforcement is an external assumption, not delivered/verified by the current specs. It does not relax [public-HTTPS/TLS media-fetch restrictions](../SPEC-audiobook-backend.md#security-and-resource-limits), or change the extension's [trusted-backend-origin distinction](../SPEC-extension-import.md#configuration-permissions-and-request-safety).

## Deferred operations

These remain deployment decisions for a later effort. Container setup, Tailscale policy configuration, and backup/restore work are not deliverables or acceptance checks of the current implementation specs.

Deploy with Docker Compose on the existing Proxmox-managed VM. The VM also hosts other applications managed with Compose. Do not introduce a new VM or another deployment system for this application.

Run Phoenix and Oban together in one application container. Include FFmpeg in that container so jobs can invoke it directly. Postgres runs separately from the application container. Do not add a separate worker service, message broker, or storage service.

Mount the audio storage directory from the VM into the application container. Masters and covers remain ordinary, readable files accessible on the VM without the application.

Container networking must preserve the [restricted Tailscale access boundary](#access-boundary). Do not expose an alternative unrestricted route through published container ports.

Configure restic offsite backups as part of the later homelab deployment setup. Keeping the collection safe remains a requirement. Backup management belongs to deployment and homelab operations; the application does not schedule backups, manage retention, or provide backup and restore features.

## Future music separation

Music is [planned future scope](../SPEC.md#initial-scope-and-deferred-capabilities), not an initial deliverable. Keep the audiobook model specific to audiobook rules rather than hiding them inside a universal `AudioItem` model.

Future music can reuse technical probing/FFmpeg execution, safe storage/publication, durable jobs, and delivery. A source may need different acquisition code; define its domain model when requirements are known rather than forcing tracks/albums/artists into audiobook fields. Multiple-track import is not an agreed requirement.

Preserve original encoded music by default; do not inherit audiobook normalization, dynamic compression, stereo changes, or unnecessary lossy re-encoding. This preservation policy does not require a configurable processing framework now.

Extract shared persistent file records only if demonstrated requirements justify them, not merely because both models contain audio.
