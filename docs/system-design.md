# System design decisions

Status: Agreed architecture and rationale, not a claim of implementation. The [initiative spec](../SPEC.md) owns product scope and shared safeguards; [capability specs](../SPEC.md#approved-capability-map) own behavior, contracts, and acceptance criteria.

## Simplicity and responsibility boundaries

Build usable personal software in one application. Apply KISS and YAGNI: ordinary modules are sufficient; no separate services, source/provider registry, plugin framework, or generic workflow engine is needed. A module does not need a dedicated process merely because it has a separate responsibility.

- Phoenix owns the web interface and API.
- Ash owns persistent resources and business actions in `SoundShelf.Library`, initially `Library.Audiobook` backed by `audiobooks`.
- Postgres owns records and file references; local disk owns audio files.
- Oban owns durable scheduling, execution attempts, and retries. Workers translate processing outcomes into job success/failure; they do not duplicate library rules.
- Technical acquisition, FFmpeg/FFprobe execution, probing, preparation, cover handling, and storage operations return results. Ash actions own persistent changes. Elixir coordinates external media executables.
- Delivery reads the master for downloads and, later, uploads to external services.

These are ownership boundaries, not a prescribed file tree. Keep long-running media work outside database transactions; use short actions for activity and lifecycle updates. Acceptance and manual retry connect to transactional job insertion through Ash hooks, as required by the [backend contract](../SPEC-audiobook-backend.md).

The extension owns extraction, review, approval, and acceptance feedback. The web library owns progress, failures, retries, and completed-master access. No second web approval is needed after extension acceptance; neither client must remain open for execution to continue.

## Durable execution without an orchestration subsystem

One library record represents the audiobook independently of execution history. One end-to-end Oban job acquires, prepares, verifies, and publishes its master. Activity labels describe that job, not separately scheduled stages or resumable checkpoints.

Run one import at a time while the web application remains available. This is a simplicity policy, not a measured capacity limit; longer waits for batches are an accepted tradeoff. Do not add resource allocation or parallel-processing controls initially.

Retrying the whole acquisition/preparation is an accepted cost of avoiding segment recovery and stage checkpoints. Use standard Oban facilities with bounded attempts; three total attempts including the initial attempt is a proposed default, not a fixed product requirement. Rare hard crashes may require documented manual intervention rather than guaranteed automatic repair. The [backend execution contract](../SPEC-audiobook-backend.md#execution-preparation-and-storage) owns the safe retry, publication, cleanup, and operator-procedure obligations.

### Lifecycle rationale

Use AshStateMachine with its default `state` attribute; no separate `status` column or `state_attribute :status` override is needed. Dedicated atomic actions check persisted state rather than trusting a previously loaded record. Keep this lifecycle separate from Oban execution state and transient activity. The [backend model](../SPEC-audiobook-backend.md#persistent-model-and-lifecycle) defines the allowed states/transitions and trusted verification boundary.

AshStateMachine enforces action transitions, not FFmpeg execution, filesystem transactions, or scheduling. See its [action-bound transition guide](https://hexdocs.pm/ash_state_machine/getting-started-with-ash-state-machine.html) and the [atomic transition implementation inspected for 0.2.13](https://github.com/ash-project/ash_state_machine/blob/v0.2.13/lib/builtin_changes/transition_state.ex). Version compatibility declarations are available in [release metadata](https://hex.pm/api/packages/ash_state_machine/releases/0.2.13); dependency declarations/locks, not this document, own installed versions. Declared compatibility is not runtime verification.

Prefer [generated lifecycle diagrams](https://hexdocs.pm/ash_state_machine/Mix.Tasks.AshStateMachine.GenerateFlowCharts.html) from resource transitions over maintaining a second transition definition in prose or diagrams.

## A master is the finished file

Keep one permanent master per audiobook, not a raw archive plus a listening copy. Downloads and future uploads use it directly. Destination-specific conversion is justified only by an actual integration and must leave the master unchanged.

Readable author/title folders and filenames make the collection independently usable without a filesystem catalogue or the running application. Internal IDs remain independent of paths. The [backend storage contract](../SPEC-audiobook-backend.md#execution-preparation-and-storage) owns layout, collision handling, retry identity, safe publication, and cleanup requirements.

Audiobook normalization generally decodes and re-encodes compressed audio. Preserving the source codec avoids a blanket conversion policy; it does not make normalization lossless. Acquisition should prefer FFmpeg HLS stream copying into a suitable intermediate container, avoiding lossy intermediate encoding. This preference is conditional on enforcing every remote-fetch restriction; an illustrative FFmpeg command is not a safe production recipe.

The backend spec owns the -16 LUFS target, MP3/AAC formats, upload allowlist, tags/chapters, artwork precedence, and verification limits. HLS segments are not chapters, and verification cannot prove the supplied recording contains the entire original book. Artwork and post-ready cleanup are best-effort so optional operations do not invalidate usable audio. FFmpeg supports [MP3 artwork](https://ffmpeg.org/ffmpeg-formats.html#mp3) and [embedded cover options](https://ffmpeg.org/ffmpeg-doc.html#Main-options) without an extra lossy audio encode.

Generic HLS acquisition must not become helsbib-specific scraping. It requires server-fetchable completed recordings, not DRM bypass or browser-only sessions. The [connection-level public-HTTPS/TLS policy](../SPEC-audiobook-backend.md#security-and-resource-limits) applies to all secondary requests and redirects. A top-level URL/DNS check cannot constrain later unrestricted FFmpeg requests. Ask before changing architecture or policy if a simple implementation cannot enforce it.

## Deployment and access

These are agreed decisions for a later deployment effort, **not deliverables or acceptance checks of the current initiative**.

Deploy with Docker Compose on the existing Proxmox-managed VM, which already hosts Compose applications. Do not introduce a new VM or deployment system. Run Phoenix and Oban together in one application container with FFmpeg installed there; run Postgres separately. No separate worker service, message broker, or storage service is needed.

Mount the VM's audio storage into the application container. Masters and covers remain ordinary readable files on the VM. Configure restic offsite backups as part of homelab deployment. Collection safety remains required, but the application does not schedule backups, manage retention, or provide backup/restore features.

Expose the web app and API only through Tailscale, with explicit access policy restricting approved devices or identity. Published container ports must not provide an alternative unrestricted route. No application accounts, passwords, or roles are initially needed: every permitted client has full control. This full-trust access is an accepted tradeoff and depends on enforcing the network boundary.

Keep browser-request protections: a website visited from a permitted device can still send unwanted requests. Tailscale does not relax the backend's remote-fetch restrictions. Deployment and backup/restore verification remain outstanding work for that later effort; local development setup is not evidence of a secure deployment.

## Future models and reuse

`Audiobook` describes the initial fields and rules; do not hide audiobook assumptions in a universal `AudioItem` model. Additional audiobook sources share preparation but may need their own acquisition when a real requirement demonstrates it.

Future music can reuse technical probing/FFmpeg, safe storage/publication, durable jobs, downloads, and delivery. Give music its own domain model once requirements are known; tracks, albums, and artists need not fit audiobook fields. Multi-track output is a possibility, not an agreed requirement. Do not extract shared persistent file records or a common parent table solely because both models contain audio.

Music preserves original encoded audio by default. It must not inherit audiobook loudness normalization, dynamic compression, stereo changes, or unnecessary lossy re-encoding. This future preservation policy does not justify building a configurable processing framework now. The [initiative scope](../SPEC.md#scope-and-deferred-work) owns the remaining deferred capabilities.
