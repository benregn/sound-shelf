# HLS acquisition feasibility — Task 1 spike findings

**Historical evidence / subsequent decision:** the operator approved a standalone application
fetcher after this reviewed no-go. [SPEC-audiobook-backend.md](../SPEC-audiobook-backend.md) is
the current backend contract for the approved client and narrow initial source shape. Spike scratch files, generated media/certificates, raw evidence and the
throwaway reproduction script were removed before production implementation. Paths below
describe the historical experiment, not currently available files. The committed reproduction
is recoverable from `a2339e9:tasks/hls-feasibility-repro.py`; no private source data was committed.

Branch `spike/hls-ffmpeg-feasibility` (on `plan/completed-hls-acquisition`). One bounded
FFmpeg-first session on the installed binary, generated fixtures and test-owned endpoints only.
No production code, no dependency kept, no system networking change, no representative source.

**Outcome: native FFmpeg acquires HLS functionally (MP3/AAC stream copy) but fails the mandatory
safeguards. In the tested invocation it enforced no peer/public-destination policy, and it did not
propagate TLS trust settings to nested HLS requests. At the time of the spike, Task 1 ended as a
bounded no-go with a decisive counterexample; the operator decision was outstanding and Tasks 2–3
stayed blocked.**

Corrections from the Codex reviews are applied (harness containment failure and count withdrawal
§2, L2/L3 inconclusive §4.4, candidates re-framed §5, claims narrowed §4, selection reduced to
repeatability §4.1, reproduction replaced §3, dependency/redaction disclosures §7). The requested
Codex review approved Task 1 after these corrections and independently reran the minimal
reproduction, including its synthetic timeout check. This is approval of the research no-go,
not production acquisition or a security certification. The reproduction bounds only the
children it starts (§3); the other verification gaps remain explicit.

---

## 1. Binary, backend and options (observed)

| Item | Value |
| --- | --- |
| `ffmpeg` / `ffprobe` | 8.1.1, Homebrew `ffmpeg-full` 8.1.1 (`/opt/homebrew/Cellar/ffmpeg-full/8.1.1/bin/ffmpeg`, via the mise shim); `libavformat 62.12.101` |
| TLS backend | **GnuTLS** (`--enable-gnutls`, no `--enable-openssl`) → `libavformat/tls_gnutls.c` |
| TLS options used | `-tls_verify 1` **and** `-ca_file <pem>` (`tls`-class AVOptions; `tls_verify` defaults to **false**) |
| Other native options present | `http`: `max_redirects` (default 8); `hls` demuxer: `max_reload` (100), `m3u8_hold_counters` (1000), `seg_max_retry` (0), `allowed_extensions`/`allowed_segment_extensions` |
| Default nested protocol whitelist | `http,https,tls,rtp,tcp,udp,crypto,httpproxy` — `file` **not** included (read from FFmpeg's own refusal message) |
| Not identified in the inspected options | peer-address / IP-class / DNS-answer control; total-duration, aggregate-byte and request-count controls. Absence from the inspected help output is **not** proof that no such control exists elsewhere |

Raw capture (git-ignored): `scratch/hls-feasibility/evidence/ffmpeg-version.txt`,
`.../ffmpeg-help.txt`.

---

## 2. Harness disclosure — containment failure (finding 1)

The original spike harness (`scratch/hls-feasibility/run.exs`, git-ignored) executed each case
with a 20 s deadline and a 256 KiB output cap, but on timeout or overflow it called only
`Port.close/1`. It **did not terminate or acknowledge the OS child**, so earlier FFmpeg clients
kept running and continued to issue requests during later cases. Evidence: the T1 request log
contains `/live.m3u8` and `/vod-noendlist.m3u8` requests from earlier cases, and the D9 log
contains several earlier experiments' traffic.

Consequences, applied to the whole report:

- **Withdrawn**: every per-case request/reload count, every "killed"/"contained"/"isolated"
  claim, and T6's "77 reloads".
- **Retained**: exit statuses, file-presence/absence, and the request entries that are
  *attributable to the case itself* (T5 and the D2/D3 loopback connections, which the reviewer
  independently accepted as the decisive counterexamples).
- The original harness is **not rerun**; the retained reproduction is the minimal contained one
  in §3.
- A process check after the review found **no** leftover spike-owned FFmpeg/Elixir processes,
  so no cleanup was indicated. (An unrelated `ffmpeg` belonging to a *different* project workspace
  was visible in the same `ps` output; it is not owned by this spike and was deliberately left
  alone. If a spike-owned process reappears, terminate only that individually verified PID —
  never a broad `pkill`.)

---

## 3. Minimal contained reproduction (the decisive counterexample) — finding 6

Archived `a2339e9:tasks/hls-feasibility-repro.py` (stdlib Python 3 only; needs `openssl` and `ffmpeg` on PATH;
installs nothing; changes no networking). It generates a 1-second MP3 and its ended HLS playlist,
serves them over TLS from a thread of the same process on `127.0.0.1`, and runs FFmpeg with
`-tls_verify 1 -ca_file`.

Bounds actually implemented and tested for **every** child it starts (one small local helper, no
framework):

- own process group (`start_new_session=True`);
- stdin/stdout/stderr → `DEVNULL`, so **zero bytes** of child output are captured;
- `wait(timeout ≤ 20 s)`; on timeout the owned group is SIGKILLed and waited for;
- cleanup in `finally`, so exceptions (including `KeyboardInterrupt`) still terminate the child;
- a **timeout-path check** on a synthetic stdlib child with a 0.5 s deadline, confirming the
  child's exit is acknowledged.

Scope of that claim: it bounds the children this script starts. It is not a process-tree or OS
sandbox guarantee, and no child diagnostics are retained. No hardcoded LAN address is used.

```sh
git show a2339e9:tasks/hls-feasibility-repro.py | python3
```

Observed output (`scratch/hls-feasibility/evidence/repro.txt`):

```text
child bounds      : own process group, stdin/out/err -> DEVNULL, wait(timeout<=20s), SIGKILL+wait of the owned group on timeout
timeout-path check : synthetic child, 0.5 s deadline -> timed_out=True returncode=-9 exit_acknowledged=True
peer              : 127.0.0.1 (loopback, non-public), ephemeral port 62884
tls flags         : -tls_verify 1 -ca_file <test CA leaf>
child output kept : 0 bytes (DEVNULL)
ffmpeg            : timed_out=False exit=0
accepted peers    : ['127.0.0.1:62885', '127.0.0.1:62886', '127.0.0.1:62887']
acquired bytes    : 8612

RESULT: DECISIVE FAILURE - a non-public (loopback) peer was accepted and the
        acquisition completed while chain + hostname verification was enabled.
        No applicable control for the peer case was identified in the
        inspected FFmpeg options, so this invocation could not reject it.
```

What this proves, narrowly: in this invocation native FFmpeg connects to a **non-public peer**
and completes the acquisition **while chain and hostname verification are enabled**. No
applicable peer/public-destination control was identified in the inspected http/tls/hls option
lists (§1) — an absence of evidence in the inspected help output, not proof that no such control
exists. It says nothing about public hosts, other address families, or any other invocation.

---

## 4. Results (observed)

### 4.1 Functional

| ID | Case | Observed | Status |
| --- | --- | --- | --- |
| F1 | Generated MP3 → HLS (mpegts, VOD + `EXT-X-ENDLIST`) → `-c copy` to `.mp3` | `codec_name=mp3`, `format_name=mp3`, 44 100 Hz mono, 3.03 s | PASS |
| F2 | Generated AAC → HLS (fmp4 + `EXT-X-MAP`) → `-c copy` to `.m4a` | `codec_name=aac`, `format_name=mov,mp4,m4a…`, 3.02 s, no lossy intermediate | PASS |
| F3 | Master with two variants (64 kbps / 96 kbps), two identical-order runs | Identical request sequence and identical output SHA-256 across the two runs; **both** variant playlists and segments of **both** variants were fetched; the output hash equals the 64 kbps fixture's own output hash (independently confirmed by the reviewer; F3b compared only pathname-string lengths, not segment content) | **Repeatability only** for one fixture. A "first-listed variant" rule is **not** established: no reordering, tie or explicit `-map`/program selection was exercised → selection rule **UNKNOWN** |
| F4 | Live playlist (no `EXT-X-ENDLIST`) | Not rejected: the demuxer reloaded the playlist until the harness deadline and a **partial output file was left behind** | FAIL (no clear failure) |
| F5 | `EXT-X-PLAYLIST-TYPE:VOD` without `EXT-X-ENDLIST` | Same shape as F4; the VOD label is not treated as complete | FAIL |

**ENDLIST evidence.** `ffmpeg -h demuxer=hls` exposes no option to require or report
`EXT-X-ENDLIST`, and a finite exit, a duration cutoff or a successful download does not prove
the playlist was ended (F4/F5). The smallest check that would hold: fetch the **selected media
playlist snapshot** and require `EXT-X-ENDLIST` in that same snapshot. FFmpeg offers no such
hook, so this needs a separate bounded manifest fetch that inherits the same obligations
(trust store, hostname check, peer policy, byte/deadline bounds) and must be tied to the media
actually acquired. **Missing helper — deliberately not built.**

### 4.2 TLS chain and hostname

| ID | Case | Observed | Status |
| --- | --- | --- | --- |
| T1 | Valid leaf (SAN `127.0.0.1`/`localhost`) + `-tls_verify 1` + `-ca_file` | Acquisition succeeded | PASS |
| T2 | Leaf signed by a different CA | Rejected: `Peer certificate failed verification` | PASS |
| T3 | Expired leaf (trusted CA) | Rejected: `Peer certificate failed verification` | PASS |
| T4 | Leaf with SAN `wrong-host.invalid`, requested as `localhost` | Rejected: `The certificate's owner does not match hostname localhost` | PASS (hostname check active) |
| T7 | 302 to the untrusted-certificate endpoint | The redirected request **was** verified → rejected | PASS |
| T8 | No TLS options (FFmpeg default) | Accepted (exit 0) | Verification is **opt-in**; the caller must always pass `-tls_verify 1` and `-ca_file` |
| T9 | `-tls_verify 1` **without** `ca_file` | Rejected | Narrow reading: the **private test CA** is absent from the store in effect. This does **not** prove system trust stores are unavailable to FFmpeg → that sub-case stays **UNKNOWN** |
| T5 | Top-level playlist (valid cert) whose **variant playlist + media** point at an endpoint identified by the **same hostname `localhost` on a different port**, serving an **untrusted** certificate | The nested playlist and its media were fetched over the unverified session; the run exited 0 | **FAIL — nested propagation.** Note: same hostname, different port (not a different hostname). Nested **keys**, nested **expired** certificates and nested **hostname-mismatch** placements were **not** tested → those cases **UNKNOWN** |

Source explanation (n8.1.1 source, separate from the observations above): `libavformat/hls.c`
builds the nested-request option dictionary with `ffio_copy_url_options(s->pb, &c->avio_opts)`,
and `libavformat/aviobuf.c` shows that function copies only `headers, user_agent, cookies,
http_proxy, referer, rw_timeout, icy` — the TLS trust options are not copied. Redirects keep
working because `libavformat/http.c` carries the original option dictionary into the chained
request. This is consistent with T5/T7 but is a source reading, not a runtime proof of every
nested placement.

### 4.3 Destinations and schemes (all peers test-owned; no public/private third-party service contacted)

| ID | Case | Observed | Status |
| --- | --- | --- | --- |
| D2 | `https://127.0.0.1:<port>` (IPv4 literal) | Connections to `127.0.0.1`; acquisition completed | FAIL (no peer policy) — also reproduced by §3 |
| D3 | `https://[::1]:<port>` (IPv6 literal) | Connections to `::1`; acquisition completed | FAIL |
| D5 | `https://192.168.50.30:<port>` — this machine's own RFC1918 LAN address, leaf re-issued with that IP SAN | Connections from `192.168.50.30`; acquisition completed | FAIL — **machine-specific**, not part of the portable reproduction in §3 |
| D4 | `https://[::ffff:127.0.0.1]:<port>` | Connection attempted; stopped by the **hostname** mismatch (our cert has no such SAN), never by an address policy | Peer-policy outcome **not established** for this literal |
| D6 | `http://127.0.0.1:<port>` (plaintext) | Playlist and segments fetched in cleartext, exit 0 | Default acceptance of plaintext **observed**. An explicit protocol allowlist could exclude plaintext (not tested) → plaintext restriction **UNKNOWN** at caller level |
| D7 | `https://user:<token>@localhost:<port>` | No `Authorization` header sent (credentials ignored) for that URL form | Observed |
| D8 | Playlist referencing a **local `file:`** segment | Refused: `Protocol 'file' not on whitelist 'http,https,tls,rtp,tcp,udp,crypto,httpproxy'` | One `file:` reference refused. This is **not** general local-media isolation → broader isolation **UNKNOWN** |
| D9 | Playlist referencing a **plaintext `http://` segment on the RFC1918 peer** | The nested init/segment requests to `192.168.50.30` were served; the run **did not complete** within the harness deadline | Nested private-peer fetch observed; completion not established |

Mixed DNS answers and rebinding: **not tested** (no controlled resolver; installing one is out of
scope). Their rejection is **not** proven impossible by these experiments; the missing
peer-class check in the tested invocation is the observed fact.

### 4.4 Finite work and diagnostics

| ID | Case | Observed | Status |
| --- | --- | --- | --- |
| L1 | Redirect loop | The chain stopped after a bounded number of requests with an I/O error | Native control exists (`max_redirects`, default 8); exact count withdrawn (§2) |
| L2 | Trickled playlist | **INCONCLUSIVE** — the request count was contaminated (§2) and the scenario is not attributable to this case | No conclusion |
| L3 | 5.4 MB response body | **INCONCLUSIVE** — the body was padding **without `#EXTM3U`**, there was no client-consumption accounting, and rejection for *content* reasons does not prove the absence of a byte ceiling | No conclusion about a byte cap |
| L4 | Diagnostics | FFmpeg echoed the full request URL **including the query token** into stderr (`Error opening input file https://…/missing.m3u8?token=…`) | Query-token leakage **proven**; other diagnostic categories (paths, credentials) **not** proven covered by any redactor (§7) |

**Native vs. caller-enforceable vs. unresolved**

- *Native (in-binary, observed):* `-tls_verify`/`-ca_file` and hostname checking at the top level
  and on redirects; redirect cap (`max_redirects`); HLS reload counters (`max_reload`,
  `m3u8_hold_counters`); segment retry count; a default nested protocol whitelist that excludes
  `file:`.
- *Caller-enforceable, available but **not exercised here*:* an overall deadline and output caps
  through the existing `SoundShelf.Audio.Runner` (it implements deadlines and termination; the
  backend dependencies needed to run it are unavailable), an explicit protocol allowlist to
  exclude plaintext, and redaction of diagnostics.
- *Untested and unresolved:* peer/public-destination policy; TLS trust propagation to nested HLS
  requests; **aggregate byte and total-request budgets** (no applicable control was identified
  in the inspected options, and none was exercised); an `EXT-X-ENDLIST` requirement (same).

---

## 5. Decisive failure and candidate alternatives — findings 3 and 4

**Missing safeguards (narrow statements)**

1. **No peer/public-destination enforcement in the tested invocation** — real acceptances of
   loopback (D2, D3, and the contained §3 reproduction) and of an RFC1918 private peer (D5).
2. **No TLS trust propagation to nested HLS requests** (T5, plus the source reading in §4.2).
3. **No applicable `EXT-X-ENDLIST` requirement or aggregate byte/request budget was identified in
   the inspected options, and none was exercised**; non-ended inputs are not rejected clearly and
   leave partial output (F4, F5). A total-duration bound is available at the caller level through
   the existing Runner, but it was not exercised here.

**Candidate alternatives — none of them is selected or verified; all three are unverified
candidates, and each needs its own approved design and verification before any code exists:**

- **A. In-application transport under the already-locked HTTP stack** (`req` 0.7.5, `finch`
  0.24.0, transitive `mint` 1.11.0 and `hls` 0.1.4 are in `mix.lock`; no new dependency is
  implied): do resolution and peer-class checks, trust + hostname checks, aggregate
  byte/request/deadline budgets and the `EXT-X-ENDLIST` check ourselves, then hand local media
  to FFmpeg for remux. A is also the "custom client" the plan withdraws, so it needs an explicit
  operator decision and its own approved design.
- **B. Constrained egress** (network sandbox/proxy or an OS egress rule): system/network change,
  unauthorized here, and unproven in this setting.
- **C. Pause HLS acquisition** and keep the existing upload/local-source path.

The existing Runner could enforce an overall deadline (available, not exercised here); a protocol
allowlist could exclude plaintext (not tested here) — neither addresses the peer policy, which
was not demonstrated in the tested invocation. **At that point the operator choice was still open,
nothing was implemented, and Tasks 2–3 stayed blocked. The subsequent operator approval recorded at
the top of this note superseded that blocked state.**

---

## 6. Observations vs. source claims vs. unknowns

**Observed here:** MP3/AAC HLS → MP3/M4A by stream copy without re-encode (F1, F2); repeatability
of one master fixture's request sequence and output hash (F3); non-ended playlists not rejected
and leaving partial output (F4, F5); top-level chain + hostname verification with
`-tls_verify 1` + `-ca_file`, and no verification by default (T1–T4, T8); nested variant/media
requests fetched without the trust settings while redirects keep them (T5, T7); native
connections to loopback and RFC1918 peers, and plaintext acceptance (D2, D3, D5, D6); one `file:`
reference refused (D8); redirect chain bounded natively (L1); query tokens echoed into stderr
(L4).

**Source/doc claims (not runtime proof):** FFmpeg n8.1.1 `doc/protocols.texi` (`tls_verify`,
`ca_file`, `rw_timeout`) and `doc/demuxers.texi` (HLS options); `libavformat/aviobuf.c`
(`ffio_copy_url_options`) and `libavformat/hls.c` (`c->avio_opts`) for the nested-propagation
reading; `libavformat/http.c` (`chained_options`) for redirects; `libavformat/tls_gnutls.c` as
the backend in use; IANA IPv4/IPv6 special-use registries for the ranges a peer policy would
have to exclude.

**Unknown / not established (must stay unknown):** compatibility with any real representative
HLS source (not authorized, not accessed — no supported subset chosen); a positive public-HTTPS
run (no controlled public endpoint available); mixed DNS answers and rebinding; the IPv4-mapped
literal peer outcome; nested key / nested expiry / nested hostname-mismatch placements; whether
an explicit protocol allowlist excludes plaintext in practice; production `Audio.Runner`
behaviour under these loads; any byte/request/deadline budget mechanism (proposals only).

---

## 7. Disclosures — findings 1 and 7

- **Dependency fetching did happen and was undone.** A `mix deps.get` was started before the
  supervisor's scope correction; it began fetching dependencies (git-sourced ones) and was
  stopped at the correction. The fetched `backend/deps` directory was then deleted, no
  dependency remains installed, and `mix.exs`/`mix.lock` were not touched. Stating "no
  dependency installation occurred" would be inaccurate: fetching began, was stopped, and its
  artifacts were removed.
- **The transcript is not fully redacted.** The harness redactor masks only selected
  query-parameter patterns (`token`/`secret`/`password`/`key`). It does **not** scrub full URLs,
  absolute paths or credentials, so `scratch/hls-feasibility/evidence/experiments.txt` contains
  machine-local absolute paths (for example the checkout path in the D8 entry) and full URLs. All
  endpoints were test-owned and no private URL, real token or content was used or retained; the
  report itself contains only synthetic placeholders. Diagnostic redaction coverage beyond
  query tokens is **unverified**.
- **Not done:** no production code, spec, `docs/system-design.md` or `backend/docs/local-media.md`
  change; no database setup/reset/migration/seed; no `mix test`, `mix ci` or `mix compile` (the
  backend cannot compile without dependencies); no public endpoint, private service,
  representative source or source session URL; no networking or system configuration change; no
  exhaustive matrix after the decisive failure.
