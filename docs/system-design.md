# System design decisions

Status: Agreed design decisions.

## Simplicity is a design constraint

Build usable personal software in one application. Apply KISS and YAGNI: ordinary modules are sufficient; no separate services, source/provider registry, plugin framework, or generic workflow engine is needed. A module does not need a dedicated process merely because it has a separate responsibility.

- Phoenix owns the web interface.
- Ash owns persistent resources and business actions in `SoundShelf.Library` and `SoundShelf.Yoto`.
- APIs should be exposed via Ash packages, e.g. AshJsonApi.
- Postgres owns records and file references; local disk owns audio files.
- Oban owns durable scheduling, execution attempts, and retries. Workers translate processing outcomes into job success/failure.
- Technical acquisition, FFmpeg/FFprobe execution, probing, preparation, cover handling, and storage operations return results. Ash actions own persistent changes. Elixir coordinates external media executables.
- Downloads and approved external delivery workers (Yoto delivery/append) read the owned master through Library/Storage contracts without changing it, rather than from client-supplied paths.

Keep long-running media work outside database transactions; use short actions for activity and lifecycle updates. Acceptance and manual retry connect to transactional job insertion through Ash hooks, as required by the [backend contract](../SPEC-audiobook-backend.md).

The extension owns extraction, review, approval, and acceptance feedback. The web library owns progress, failures, retries, and completed-master access. No second web approval is needed after extension acceptance; neither client need remain open for execution to continue.

## Durable execution without an orchestration subsystem

One library record represents the audiobook independently of execution history. One end-to-end Oban job acquires, prepares, verifies, and publishes its master. Activity labels describe that job, not separately scheduled stages or resumable checkpoints.

Serial processing is a simplicity policy, not a measured capacity limit; longer waits for batches are an accepted tradeoff. Do not add resource allocation or parallel-processing controls initially.

Bounded re-execution avoids the orchestration complexity of segment recovery and stage checkpoints. Where the worker has already retained a source, retry reuses that source rather than silently acquiring a different one; there are still no resumable stage checkpoints. Standard Oban facilities and exceptional manual intervention keep recovery bounded without promising automatic repair after every crash. Queue/attempt policy and recovery obligations are defined in the [backend retry contract](../SPEC-audiobook-backend.md#acceptance-and-retries).

### Lifecycle rationale

Use AshStateMachine with its default `state` attribute. Dedicated atomic actions check persisted state rather than trusting a previously loaded record. Keep this lifecycle separate from Oban execution state and transient activity. The [backend model](../SPEC-audiobook-backend.md#persistent-model-and-lifecycle) defines the allowed states/transitions and trusted verification boundary.

AshStateMachine enforces action transitions, not FFmpeg execution, filesystem transactions, or scheduling. See its [action-bound transition guide](https://hexdocs.pm/ash_state_machine/getting-started-with-ash-state-machine.html).

Prefer [generated lifecycle diagrams](https://hexdocs.pm/ash_state_machine/Mix.Tasks.AshStateMachine.GenerateFlowCharts.html) from resource transitions.

## External writes are not exactly-once

Yoto playlist creation has no documented idempotency key. The delivery worker therefore claims `pending -> creating` atomically, performs one create POST, and treats transport loss, timeout, malformed replies and unproven HTTP errors as ambiguous rather than rejected. `creating` and `unknown` preserve that ambiguity; ordinary retry is reserved for failures known to have happened before create.

There are exactly two manual create-delivery resolutions: attach a positively confirmed existing playlist ID/title, or explicitly authorize one replacement job after a positively confirmed absence. Both are shell-only operator actions with the no-active-job and no-existing-association checks inside the atomic write. Delivery has no repair UI, sweeper, automated reconciliation or exactly-once promise because the provider does not supply the evidence those mechanisms would need. The tested procedure is in the [Yoto operations runbook](../backend/docs/yoto.md#operations-runbook-174).

Existing-playlist append applies the same uncertainty discipline to an update: one claimed `POST /content` with `cardId`, never a create fallback or rewrite, then read-only canonical verification of addition and normalized preservation evidence. Append does have a narrow sweep for rows whose jobs are observably stranded — re-enqueue only pre-write pending work and mark stranded writes unconfirmed — but it never reconciles by writing again. Its durable target hold, digest exclusions, residual evidence limits, and open divergences from the stricter approved stale/foreign-write and hold-release gates are in [SPEC-yoto-append.md](../SPEC-yoto-append.md).

## A master is the finished file

Keep one permanent master per audiobook, not a raw archive plus a listening copy. Downloads and approved external uploads (including Yoto) use it directly. Destination-specific conversion is justified only by an actual integration and must leave the master unchanged.

Readable author/title folders and filenames make the collection independently usable without a filesystem catalogue or the running application. Internal IDs remain independent of paths. The [backend storage contract](../SPEC-audiobook-backend.md#execution-preparation-and-storage) owns layout, collision handling, retry identity, safe publication, and cleanup requirements.

Private mutation boundaries are deliberate architecture, not incidental module layout: Library owns state and trusted context, Media owns production/verification, and Storage owns private-tree allocation, publication, replacement, stable views, and cleanup. Initial publication is an exclusive hard link; verified post-publication replacement is atomic. Chapter writes are the legitimate post-publication replacement path and keep chapter backups/restore claims under strict ownership and sweep rules. Yoto owns its own Ash state and may consume Library's owned-media contract plus Storage's stable-view/Audio contracts; Library does not depend on Yoto, and Media may use Storage/Audio rather than the reverse. Yoto upload readers use a stable-view hard link so size, probe, checksum, and upload observe one master version. Media's source and preservation contracts are distinct typed verification contracts; neither proves original-book completeness. The vocabulary is in [GLOSSARY.md](../GLOSSARY.md), enforcement in [backend/.reach.exs](../backend/.reach.exs), and implementation detail in [backend/docs/local-media.md](../backend/docs/local-media.md).

Audiobook normalization generally decodes and re-encodes compressed audio. Preserving the source codec avoids a blanket conversion policy; it does not make normalization lossless. Acquisition should prefer FFmpeg HLS stream copying into a suitable intermediate container, avoiding lossy intermediate encoding. That copy has to happen locally: FFmpeg does not download the playlist, the key or the segments. An illustrative FFmpeg command that fetches remote input is not a safe production recipe.

Follow the backend's [media preparation policy](../SPEC-audiobook-backend.md#media-preparation) and [upload allowlist](../SPEC-audiobook-backend.md#upload-formats). HLS segments are not chapters, and verification cannot prove the supplied recording contains the entire original book. Artwork and post-ready cleanup are best-effort so optional operations do not invalidate usable audio. FFmpeg supports [MP3 artwork](https://ffmpeg.org/ffmpeg-formats.html#mp3) and [embedded cover options](https://ffmpeg.org/ffmpeg-doc.html#Main-options) without an extra lossy audio encode.

Generic HLS acquisition must not become helsbib-specific scraping. It requires server-fetchable completed recordings, not DRM bypass or browser-only sessions. The acquisition is source-independent: the [fetch policy](../SPEC-audiobook-backend.md#security-and-resource-limits) is ordinary HTTPS URL validation with the ordinary certificate and hostname verification of the `Req`/`Mint` stack, not an address-level control and not a host allowlist. It does not fetch redirects, so a redirect target is never followed.

## Future models and reuse

`Audiobook` describes the initial fields and rules; do not hide audiobook assumptions in a universal `AudioItem` model. Additional audiobook sources share preparation but may need their own acquisition when a real requirement demonstrates it.

Future music can reuse technical probing/FFmpeg, safe storage/publication, durable jobs, downloads, and delivery. Give music its own domain model once requirements are known; tracks, albums, and artists need not fit audiobook fields. Multi-track output is a possibility, not an agreed requirement. Do not extract shared persistent file records or a common parent table solely because both models contain audio.

Music preserves original encoded audio by default. It must not inherit audiobook loudness normalization, dynamic compression, stereo changes, or unnecessary lossy re-encoding. This future preservation policy does not justify building a configurable processing framework now. The [initiative scope](../SPEC.md#scope-and-deferred-work) owns the remaining deferred capabilities.
