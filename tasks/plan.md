# Plan: completed-HLS acquisition — FFmpeg-first feasibility

Status: the planning revision below (baseline `9c27b17`, branch `plan/completed-hls-acquisition`) is a proposal only — **that revision performed no runtime spike, media/test/build command or dependency installation**. Since then, **Task 1 has been executed** on branch `spike/hls-ffmpeg-feasibility` and ended in a decisive failure: native FFmpeg acquires HLS functionally but enforces no public-destination/peer policy and does not propagate TLS trust settings to nested HLS requests. Findings: [hls-feasibility.md](hls-feasibility.md); task state: [todo.md](todo.md). The operator decision that the plan asks for is **outstanding**, so every conditional section below is still a placeholder and no architecture, dependency or client design is selected.

> "Make sure the implementation is scoped according to the fact that this is personal hobby software -- simple solutions are way better than handling all possible edge cases in the universe."

## Direction and scope

`SPEC.md` and `SPEC-audiobook-backend.md` were re-read. The spec says: **"Prefer FFmpeg HLS acquisition with stream copying and a compatible intermediate container."** The earlier plan prematurely chose an application fetcher. No runtime evidence ruled native FFmpeg out. That architecture, Mint promotion, custom parser roadmap and concatenated scratch-TS design are withdrawn.

First investigate the installed/pinned FFmpeg. Then **STOP for an operator decision**, before choosing architecture, dependencies or an application HTTP client. Downstream work below is conditional, not an implementation-ready fallback plan. Prefer a few ordinary functions over reimplementing FFmpeg's HLS support, but simplicity cannot waive actual-connection public-HTTPS/TLS enforcement, ownership, local-media isolation, verification, subprocess bounds or safe diagnostics.

This track is a DB-free technical producer: acquire one completed recording into an owned MP3/M4A source. It creates no Audiobook/job/HTTP endpoint and does no normalization or publication. Specs, production code and `docs/system-design.md` are unchanged.

## Existing handoff — reuse, do not rebuild

Grounding remains `backend/docs/local-media.md`, `storage.ex`, `media.ex`, Probe/Runner and their tests, plus the backend instructions and linked capability specs.

A trusted caller uses `Storage.reserve_audiobook/2`; acquisition uses `allocate_source_attempt/2`, writes the initially absent fixed `source.mp3` or `source.m4a`, then calls `finish_source_attempt/3`. Completion checks ownership, actual codec/container, permissions and sync, returning only `audiobook_id`, `storage_directory`, `source_path`. `Media.prepare_source/3` already consumes that neutral reference for both formats. No new shared-boundary milestone or routing through upload staging is needed.

MP3 must stay MP3; AAC must become compatible M4A by stream copy, including any required packaging/bitstream adaptation, not a lossy intermediate. Unsupported codecs fail clearly. Retain useful source metadata, chapters and artwork where supported; do not infer chapters from segments or silently drop mandatory preservation requirements. Entered metadata, normalization and final candidate verification belong to preparation/shared work; publication belongs to the future coordinator.

## Task 1: bounded FFmpeg-first spike

**Executed on `spike/hls-ffmpeg-feasibility`; results in [hls-feasibility.md](hls-feasibility.md).** Summary: functional feasibility observed (MP3/AAC stream copy, deterministic selection), mandatory safeguards **not** met (no peer/public-destination policy; no TLS trust propagation to nested requests; no native byte/deadline/ENDLIST control), practical compatibility with a representative source still **unknown**. The STOP gate below was reached with a failure to present.

**Timebox: one focused session, at most two hours of investigation.** Stop earlier on a decisive counterexample. An incomplete result is valid research but not a security pass. Use a small generated fixture set, not a cross-product or permanent test infrastructure.

Record the executable path, exact version/build configuration, linked TLS backend/library versions where discoverable, protocol/demuxer help and all relevant options. The baseline's local-media evidence mentions FFmpeg 8.1.1; that is not proof of the binary currently available or its networking behavior. No binary replacement, dependency upgrade or privileged network configuration change is implied.

### Functional feasibility and early source compatibility

- Generate short MP3 and AAC ended recordings and a master with distinguishable variants. Exercise native HLS stream copy to MP3/M4A; inspect actual codec/container, duration and packet-copy behavior. Observe any required AAC packaging. Compare repeated/tied/reordered master cases and explicit stream/program selection to establish one deterministic selection rule. Do not assume `-map` prevents FFmpeg from probing/fetching other variants.
- Test ended media, a genuinely live/non-ended playlist, and a VOD-labeled playlist without ENDLIST. **Minimum complete-playlist evidence:** a valid, nonempty selected *media* playlist snapshot containing `EXT-X-ENDLIST`, reliably associated with the recording actually acquired. A master, VOD label, finite FFmpeg exit, duration cutoff or successful download is not that evidence, and none proves the original book is complete.
- Find the smallest trustworthy way to observe/check that selected snapshot using the binary's exposed behavior. If an additional bounded manifest inspection is necessary, identify the missing helper and its connection-policy obligations for the decision gate; do not build a general parser/downloader. An unsafe prefetch or an unrelated earlier GET followed by an unchecked different fetch is not proof. Non-ended input must fail clearly rather than run indefinitely or yield an accepted partial source.
- **Before fixing an input subset**, inspect/test a representative source only if the operator later authorizes it. Record its playlist/segment/codec/encryption features without retaining private URLs/content. If unavailable, report practical compatibility as unknown at the first gate, not as a last-step surprise. Synthetic map/key/redirect cases test request behavior without committing to support every HLS feature; no DRM, cookies, sign-in or authentication bypass.

### Security and limits: focused evidence, not assumptions

Use generated content and test-owned TLS/DNS/HTTP endpoints and local sentinels only. Observe requests/connections using endpoint records or available non-privileged tracing. Controlled loopback capability tests may expose unsafe behavior, but **cannot pass the production public-destination policy**. A public-policy positive run needs a controlled public HTTPS endpoint; unavailable hosting or safe DNS instrumentation means unknown, not permission to probe private services.

1. **TLS and nested requests:** enable an explicit trust store plus certificate-chain **and hostname** checks. Test valid, untrusted, expired and wrong-host certificates. Establish option propagation to nested playlists/variants, segments, initialization maps, keys and redirects, including requests made during probing. Use a few secondary-request placements, not every certificate/tag permutation. Capture the actual backend's behavior; `tls_verify` accepted on the command line is not enough.
2. **Destinations and schemes:** determine whether native fetching can reject non-public IPv4/IPv6 actual peers, literals, mapped addresses, mixed DNS answers and rebinding. Use controlled direct/nested/redirect counterexamples; mixed-answer rejection is required even if the address actually selected happens to be public. Check HTTPS-only targets, URL credentials, local-file references and protocol-changing redirects. A DNS precheck followed by unrestricted FFmpeg is unacceptable. A protocol allowlist alone does not prove public peers or HTTPS-only URL semantics when underlying TCP/TLS protocols are needed. Do not infer a per-connection policy hook from generic FFmpeg library APIs or options unavailable in the CLI.
3. **Finite work and diagnostics:** test slow/trickled or stalled responses, tiny oversized/chunked playlists/segments, bounded nesting/request counts, redirect loops and aggregate byte/deadline enforcement. Determine actual native controls versus harness-only cutoffs and missing controls. Per-I/O timeout is not a total deadline; output `-fs` is not a downloaded-byte limit; checking final file size is not an in-flight transfer cap. Exercise bounded Runner termination/nonzero exits and synthetic-secret diagnostics. Raw URLs/query tokens, credentials, bodies and absolute paths must not reach logs/errors. Retain file-only/forced-demuxer restrictions for later local probing/preparation and use generated local-read/network sentinels when testing malicious references.

### Budget proposals to evaluate, not promised controls

For safe spike experiments: generated recordings at most 30 seconds, ordinary fixture bodies at most 2 MiB, each invocation externally bounded to 20 seconds through Runner, stdout/diagnostics at most 256 KiB, isolated temporary output. Tiny overflow/timeout cases test the controls rather than transferring large files. These harness limits contain experiments; they do not establish that FFmpeg enforces production network policy or byte budgets.

Provisional production targets to discuss after measuring support: URLs 2,048 bytes, playlists 1 MiB, three redirects per chain, 20,000 total nested requests, 1 GiB aggregate media and owned source, 15-second idle and 60-second absolute request limits, four-hour total acquisition, 256 KiB captured stdout/diagnostics. All are proposals, not approved defaults or claims of configurable installed-binary support. Identify the mechanism, scope and tested enforcement for each; missing required controls remain blockers. Do not introduce configuration keys for imaginary controls.

### Required report and STOP gate

Produce a short `tasks/hls-feasibility.md` in the future spike, with minimal generated reproduction commands, exact versions/backend/options and **pass / fail / unknown** for the necessary functional/security/limit controls. Separate observed results, official docs/source claims and unresolved limitations. Record any source-compatibility gap. A fake resolver/transport or documentation alone cannot establish native connection enforcement.

**STOP and present that report to the operator.** Do not continue automatically:

- **Current state:** the report was produced and presented ([hls-feasibility.md](hls-feasibility.md)); the native-FFmpeg branch **failed** (missing peer policy, missing nested TLS propagation, missing finite byte/deadline/ENDLIST controls). The operator decision on the smallest compliant alternative is still pending, so nothing below is authorized.

- If native FFmpeg meets the contract, request approval of the smallest FFmpeg-based producer and evidence-derived supported subset/budgets, then refine the conditional tasks below.
- If it fails, name the specific missing safeguard/counterexample and the smallest alternatives for decision. A constrained in-application transport using existing dependencies, or pausing HLS, may be considered; no custom-client design is selected here. No assumed Mint/parser fallback, external fetch service, proxy/sandbox infrastructure, dependency addition or policy waiver. Every alternative must preserve the same safeguards and obtain approval before further design/building.
- Unknown mandatory controls block a go decision. A compatible source or successful remux cannot outweigh a security failure.

## Conditional continuation after explicit approval

1. Implement the approved small producer around demonstrated FFmpeg controls and the existing owned-source API. Reject live, inaccessible, malformed or observed unsupported inputs clearly. Keep chosen variants and complete-playlist evidence consistent with actual acquisition; no silent codec conversion or skipped missing media. Add focused generated-media tests and one preparation handoff smoke test per format, not a duplicate normalization suite.
2. Cover ordinary acquisition failure/cleanup and finish standalone evidence/docs. Acquisition cleans failed partial sources and any necessary scratch through checked Storage operations, preserving its primary error and the caller's reservation/siblings. Do not add scratch machinery unless the chosen approach needs it. Successful sources remain for preparation; preparation cleans failed candidates. Retry reacquires HLS, with no segment resume. Runner uses argument arrays/null stdin, finite deadlines/output and direct-child termination; its existing documented descendant limitation is not a new sandbox guarantee. Keep safe allowlisted diagnostics only.

These are high-level placeholders until the gate resolves transport, complete-playlist checking, compatibility and enforceable budgets. No generic pipeline, registry, catalogue, reconciliation service or cleanup scheduler.

## Cross-track integration — unchanged, later

The durable-workflow track owns resources/migrations, lifecycle, publication and one end-to-end worker. Minimal later HLS needs are acquisition kind, a bounded sensitive playlist URL and constraints allowing HLS without an upload reference; no ImportRequest/incoming-file resource or competing schema work here.

Only after durable uploads **and** standalone acquisition pass, a later slice combines transactional HLS acceptance/job insertion with worker branching on source kind. Job args contain only `audiobook_id`. Before either branch acquires/encodes, reruns verify/reuse an already-published owned master. The worker passes the neutral source to preparation, publishes/marks ready and asks Storage for checked success cleanup. HLS sources are disposable/reacquired on retry; failed uploads retain durable sources. Post-ready cleanup failure is warning/job success, never another encode.

Final metadata/chapters/artwork/normalization and whole-import HTTP/browser/download evidence remain required in shared/later integration; they are not waived or claimed by this DB-free spike. No acquisition from `source_url` metadata, no browser sessions, no extra source-specific scraping.

## Research retained as unproved leads

These leads were written before the spike and are kept as research history; the runtime outcome
is in [hls-feasibility.md](hls-feasibility.md). Where the spike contradicts a lead, the runtime
observation wins: the installed binary's GnuTLS backend did verify chain **and** hostname at the
top level, but the same binary did **not** propagate those settings to nested HLS requests
(`ffio_copy_url_options` copies only `headers`, `user_agent`, `cookies`, `http_proxy`,
`referer`, `rw_timeout`, `icy`), and it has no peer-address control at all.

- FFmpeg 8.1.1 tagged [protocol documentation](https://github.com/FFmpeg/FFmpeg/blob/n8.1.1/doc/protocols.texi) describes `tls_verify`, `ca_file`, protocol allowlists and per-I/O `rw_timeout`. Its OpenSSL hostname warning differs from the tagged [OpenSSL implementation](https://github.com/FFmpeg/FFmpeg/blob/n8.1.1/libavformat/tls_openssl.c), whose TLS client path includes `SSL_set1_host`; [GnuTLS source](https://github.com/FFmpeg/FFmpeg/blob/n8.1.1/libavformat/tls_gnutls.c) includes hostname checking. These are backend/version-specific research leads, neither a runtime pass nor a reason to reject FFmpeg without testing.
- [HLS demuxer docs](https://github.com/FFmpeg/FFmpeg/blob/n8.1.1/doc/demuxers.texi), [AAC bitstream filter docs](https://github.com/FFmpeg/FFmpeg/blob/n8.1.1/doc/bitstream_filters.texi) and [RFC 8216](https://www.rfc-editor.org/rfc/rfc8216) inform variant/ENDLIST/stream-copy experiments, not production recipes. IANA [IPv4](https://www.iana.org/assignments/iana-ipv4-special-registry/iana-ipv4-special-registry.xhtml)/[IPv6](https://www.iana.org/assignments/iana-ipv6-special-registry/iana-ipv6-special-registry.xhtml) define relevant special-use ranges.
- Existing locks include Req 0.7.5, Finch 0.24.0, transitive Mint 1.11.0 and HLS 0.1.4. Earlier [Mint API](https://hexdocs.pm/mint/1.11.0/Mint.HTTP.html#connect/4) research indicates tuple-address/hostname separation; [HLS parser source](https://preview.hex.pm/preview/hls/0.1.4/show/lib/hls/manifest.ex) is permissive. Neither establishes an application-fetch architecture; no dependency change is proposed.

Unresolved questions for the supervisor/operator: which smallest compliant alternative should replace native fetching (an in-application transport under the existing locked HTTP stack, a constrained egress path, or pausing HLS), whether a controlled public fixture and a later authorized representative source can be supplied, and which subset/budgets should be approved afterwards. The spike answered the FFmpeg-first question in the negative on the mandatory safeguards; no runtime answer is claimed for representative-source compatibility.
