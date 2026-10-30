# Plan: standalone completed-HLS acquisition

## Approved direction and current state

The operator reviewed Task 1's FFmpeg-first no-go and approved a standalone application
fetcher, scoped initially to the supplied PubHub recording rather than every HLS variation.
`SPEC-audiobook-backend.md` records the updated decision. Historical findings and their
limitations remain in [hls-feasibility.md](hls-feasibility.md).

Before implementation: remove the spike scratch files, update the spec and these tasks,
review, commit and push. Do not carry experimental fetch/runner code into production.
Implementation uses fresh MiniMax Herdr agents and fresh Codex Herdr reviewers, fixes required
findings before each next task, and commits/pushes stacked branches frequently.

## Observed input, not a general HLS engine

A bounded HTTPS manifest inspection of the operator-supplied recording found:
- A direct version-3 VOD **media** playlist with `EXT-X-ENDLIST`, five ordered `.ts` segments
  and about 521 seconds of declared audio; no master, map, byte range or alternate rendition.
- One identity `AES-128` key declaration with an explicit IV. Key and segments use HTTPS CDN
  URLs with query parameters. Do not store these URLs, keys, raw bodies or signed tokens in git.
- Decrypted codec, metadata and complete acquisition have **not** yet been verified. The
  supplied source is authorized for focused acquisition/inspection; do not use browser sessions
  or bypass authentication/DRM if ordinary key access fails.

Initially accept that media shape, plus unencrypted generated MP3/AAC MPEG-TS fixtures.
Reject masters/variants, alternate renditions, key rotation, implicit IVs, maps, byte ranges,
discontinuities and other acquisition-affecting features not explicitly supported. Harmless
comments and descriptive tags need not become unsupported errors. No source-host special case,
DRM implementation, segment resume, format registry or generic workflow framework.

## Small implementation boundaries

1. A synchronous bounded HTTPS transport using the existing locked HTTP stack. Prefer the
   already-locked Mint API if it supplies explicit address/hostname separation; verify its
   versioned docs/source first. Declaring an already-locked library directly may be necessary;
   no new package/version or upgrade is authorized. Restore existing locked backend dependencies
   for implementation/checks, without database resets, setup or seeds.
2. A narrow pure media-playlist parser. Validate completion, finite positive durations and
   ordered segment references against the exact bounded snapshot fetched; never refetch an
   unchecked different manifest. Parse just the supported encryption declaration, not all HLS.
3. A DB-free producer: fetch segments sequentially, decrypt ordinary AES-128 with OTP crypto,
   and remux locally with stream copy. A bounded per-segment buffer is acceptable; do not load
   a whole audiobook into RAM. Restrict local FFmpeg/FFprobe protocols/demuxers and do not pass
   any remote manifest/reference to them. Inspect codec and preserve MP3/AAC into MP3/M4A;
   unsupported codec/payload fails clearly. Do not silently drop mandatory metadata requirements.
4. Reuse `Storage.reserve_audiobook/2` -> `allocate_source_attempt/2` -> fixed complete source
   -> `finish_source_attempt/3` -> neutral reference -> existing `Media.prepare_source/3`.
   Introduce only the smallest checked, owned scratch operation demonstrated necessary for
   local remuxing. Clean failed partial source/scratch, preserve primary errors and siblings,
   retain completed sources. No resource/job/endpoint/normalization/publication integration.

## Unchanged fetch policy and finite defaults

Every manifest, key, segment and redirect uses trusted chain **and** hostname verification and
actual-connection public-HTTPS enforcement. Reject URL credentials, non-HTTPS schemes,
non-public IPv4/IPv6 including mapped forms, mixed allowed/forbidden DNS answers and rebinding.
Resolve/check all answers, pin the actual connection to an approved address while retaining
hostname/SNI verification, and do not use an unrestricted HTTP pool after a DNS precheck.
Redirects are explicit, revalidated and charged to shared acquisition budgets. No cookies,
proxy fallback or raw transport exceptions in results/logs.

Starting finite settings: 2,048-byte URLs, 1 MiB playlists, 32 MiB per media segment, exactly
16-byte AES keys, three redirects per chain, 20,000 total requests, 1 GiB aggregate received
bodies and owned source, 15-second idle, 60-second absolute request and four-hour overall
acquisition deadlines. Charge streamed bytes and redirect bodies, not just Content-Length or
final files. Reject budget exhaustion; no accepted partial audio. Keep Runner diagnostic
capture at 256 KiB and safe allowlisted errors; network/output limits are separate controls.
Settings must be validated and enforceable, not imaginary configuration flags. Raise a concrete
blocking incompatibility rather than silently relaxing limits.

## Sequence and evidence

Tasks are in [todo.md](todo.md): transport -> narrow manifest -> owned producer -> evidence/docs
-> final stacked branch removing this plan and the todo. Each task is reviewed before advancing.
Focused tests cover generated actual TLS connections, peer-policy rejection, redirects, limits,
parser rejection, encrypted/unencrypted real audio and one preparation handoff per format.
Use the authorized source for a focused standalone run; keep only secret-free feature/results
summaries. Generated tests are reproducible and must not depend on that URL staying valid.
Unavailable controlled-public/DNS evidence stays explicit; mocks alone do not prove connection
security. Run backend checks in isolated `MIX_TEST_PARTITION=_hls` without setup/reset/seed.

## Later integration remains separate

The durable track owns persistence, transactional acceptance and one end-to-end Oban worker.
Job args contain only `audiobook_id`; reruns verify/reuse owned published masters; post-ready
cleanup failure is warning/job success, never another encode. This standalone producer does not
prove whole-import/browser/download behavior or original-book completeness. Chapters, artwork,
normalization and publication still belong to their existing/later boundaries.
