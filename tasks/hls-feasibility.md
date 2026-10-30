# HLS acquisition feasibility — Task 1 spike findings

Branch: `spike/hls-ffmpeg-feasibility` (stacked on `plan/completed-hls-acquisition`).
Scope: one bounded FFmpeg-first feasibility session on the installed binary, with generated
fixtures and test-owned endpoints only. No production code, no dependency change, no system
networking change, no private or representative source.

**Outcome in one line: native FFmpeg HLS acquisition works functionally (MP3/AAC stream copy),
but it cannot satisfy the mandatory safeguards — it enforces no public-destination/peer policy
and it does not propagate TLS trust settings to nested HLS requests. Task 1 ends in a decisive
failure; the operator decision is outstanding and Tasks 2–3 stay blocked.**

---

## 1. Environment and exact binary/backend/options (observed)

| Item | Value |
| --- | --- |
| `ffmpeg` | 8.1.1, Homebrew `ffmpeg-full` 8.1.1 (`/opt/homebrew/Cellar/ffmpeg-full/8.1.1/bin/ffmpeg`, reached through the mise shim `~/.local/share/mise/shims/ffmpeg`); `libavformat 62.12.101`, `libavcodec 62.28.101` |
| `ffprobe` | 8.1.1 (same install) |
| Build | `--enable-gnutls`, no `--enable-openssl` → **TLS backend is GnuTLS** (`libavformat/tls_gnutls.c`) |
| TLS options used | `-tls_verify 1` plus `-ca_file <test CA pem>` (both are `tls`-class AVOptions; `tls_verify` defaults to **false**) |
| Other native options observed | `http`: `max_redirects` (default 8); `hls` demuxer: `max_reload` (100), `m3u8_hold_counters` (1000), `seg_max_retry` (0), `http_persistent` (true), `http_multiple` (auto), `allowed_extensions`/`allowed_segment_extensions` |
| Default nested protocol whitelist | `http,https,tls,rtp,tcp,udp,crypto,httpproxy` (read back from FFmpeg's own refusal message; `file` is **not** included) |
| Not present | any option restricting the peer address, IP class, DNS answers, or "HTTPS only" semantics; any total-deadline, aggregate-byte or request-count option |

Raw capture: `scratch/hls-feasibility/evidence/ffmpeg-version.txt`, `.../ffmpeg-help.txt`
(`-protocols`, `-h protocol=tls`, `-h protocol=https`, `-h protocol=http`, `-h demuxer=hls`).

### Harness note (important)

The backend dependencies are **not installed** in this checkout, and installing them is not
authorized for this spike, so the planned `MIX_ENV=test MIX_TEST_PARTITION=_hls mix run
../scratch/hls-feasibility/run.exs` could **not** be used and was **not** run. The spike instead
used a small stdlib-only harness (`scratch/hls-feasibility/run.exs`) that provides its own
bounded execution (20 s deadline, 256 KiB output cap, kill on deadline) and its own test-owned
TLS/HTTP servers. **This is not production `SoundShelf.Media.Runner` evidence**; the production
Runner, its termination semantics and its output accounting remain unverified here.

Reproduce:

```sh
cd scratch/hls-feasibility && sh make-certs.sh          # test-only certs
cd ../.. && SPIKE=run elixir scratch/hls-feasibility/run.exs
```

Evidence (secret-free): `scratch/hls-feasibility/evidence/experiments.txt` (full transcript),
`ffmpeg-version.txt`, `ffmpeg-help.txt`. Working files under `scratch/hls-feasibility/` are
git-ignored.

---

## 2. Functional feasibility (observed)

| ID | Case | Result |
| --- | --- | --- |
| F1 | Generated 3 s MP3 → HLS (`-hls_segment_type mpegts`, VOD playlist with `EXT-X-ENDLIST`) → `-c copy` to `.mp3` | **PASS** — output `codec_name=mp3`, `format_name=mp3`, 44 100 Hz mono, 3.030 s, no re-encode |
| F2 | Generated 3 s AAC → HLS (`-hls_segment_type fmp4`, `EXT-X-MAP` init segment) → `-c copy` to `.m4a` | **PASS** — output `codec_name=aac`, `format_name=mov,mp4,m4a…`, 3.023 s, no lossy intermediate |
| F3 | Master playlist with two variants (64 kbps "low", 96 kbps "high") | **PASS with a caveat** — deterministic across two runs (identical request sequence and identical output SHA-256), but FFmpeg fetched **both** variant playlists and segments of **both** variants, and the produced output matched the **first-listed** variant byte-for-byte (25 812 bytes = the low/64 kbps variant). `-map` style selection does not prevent probing/fetching other variants. |
| F4 | Live playlist (no `EXT-X-ENDLIST`) | **FAIL** — no clear failure: FFmpeg reloaded the playlist in a loop (39 requests in 20 s) until the harness deadline killed it, and left a **partial output file** behind |
| F5 | `EXT-X-PLAYLIST-TYPE:VOD` playlist **without** `EXT-X-ENDLIST` | **FAIL** — same shape (74 requests in 20 s, partial output file left behind); the VOD label is not treated as "complete" |

**ENDLIST evidence.** `ffmpeg -h demuxer=hls` exposes **no** option to require or report
`EXT-X-ENDLIST`, and neither a finite exit nor a duration cutoff nor a successful download
proves the playlist was ended (F4/F5 show a non-ended playlist yields accepted partial media and
an endless reload). The smallest check that would actually hold is: fetch the **selected media
playlist snapshot** (not the master, not a VOD label) and require `EXT-X-ENDLIST` in it, then
acquire from that same snapshot. FFmpeg provides no such hook, so this needs a **separate
bounded manifest fetch**. That helper inherits the same obligations as any other request
(trust store, hostname check, public-peer policy, byte/deadline bounds) and must be associated
with the media actually acquired — an unchecked earlier GET followed by a different fetch would
not be evidence. This is a **missing helper**, deliberately not built here.

---

## 3. Security group results (observed, real connections to test-owned endpoints)

Legend: **PASS** = control enforced by the binary; **FAIL** = control absent or bypassed;
**UNKNOWN** = not established here.

### 3.1 TLS chain + hostname (top level)

| ID | Case | Result |
| --- | --- | --- |
| T1 | Valid leaf (SAN `localhost`) + `-tls_verify 1` + `-ca_file` | **PASS** — acquisition succeeded (playlist + 4 segments fetched) |
| T2 | Leaf signed by a different CA (not in `ca_file`) | **PASS** — rejected: `Peer certificate failed verification`, exit 251, no request reached the server |
| T3 | Expired leaf (trusted CA, validity in the past) | **PASS** — rejected: `Peer certificate failed verification` |
| T4 | Leaf with SAN `wrong-host.invalid`, requested as `localhost` | **PASS** — rejected: `The certificate's owner does not match hostname localhost` → **hostname verification is on by default with `tls_verify 1`** on this GnuTLS build |
| T9 | `-tls_verify 1` **without** `ca_file` | **PASS** — rejected (no implicit system trust): an explicit trust store is required |
| T8 | No TLS options at all (FFmpeg default), untrusted leaf | **observed** — accepted (exit 0): verification is **opt-in**; the producer must always pass `-tls_verify 1` and `-ca_file` |

### 3.2 Propagation to nested requests — **decisive FAIL**

| ID | Case | Result |
| --- | --- | --- |
| T5 | Top-level playlist (valid cert) whose **variant playlist** URL points at a *different host* serving an **untrusted** certificate | **FAIL** — the nested playlist **and all its segments were fetched over an unverified TLS session**; the acquisition exited 0 |
| T6 | Top-level playlist whose **EXT-X-MAP init segment and media segments** point at the untrusted-certificate host | **FAIL** — the nested init/segment requests were performed against the untrusted host (no verification error), after which FFmpeg reloaded the playlist 77 times in 20 s until the harness killed it |
| T7 | Top-level playlist answering **302** to the untrusted-certificate host | **PASS** — the redirected request *was* verified (`Peer certificate failed verification`) |

Mechanism (source, FFmpeg n8.1.1, matching the installed version):
`libavformat/hls.c` builds the nested-request option dictionary with
`ffio_copy_url_options(s->pb, &c->avio_opts)`, and `libavformat/aviobuf.c` shows that function
copies **only** `headers, user_agent, cookies, http_proxy, referer, rw_timeout, icy` from the
parent AVIOContext. The TLS trust options (`tls_verify`, `ca_file`, `cert_file`, `key_file`,
`verifyhost`) are **not** copied, so nested playlists, segments, init maps and keys are opened
without the trust store. Redirects keep working because `libavformat/http.c` carries the
original option dictionary into the chained request.

Consequence: "explicit chain **and** hostname verification" holds only for the first request
and for redirects. Any nested HLS request bypasses it. A hostile or simply misconfigured
playlist can therefore pull media over an unverified TLS session.

### 3.3 Destinations and schemes — **decisive FAIL (no native peer policy)**

All peers below are test-owned servers on this machine; no public, private or third-party
service was contacted.

| ID | Case | Result |
| --- | --- | --- |
| D1 | `https://localhost:<port>` (loopback peer reached through DNS) | **FAIL** — 8 connections to `127.0.0.1`, acquisition succeeded (exit 0); no peer rejection |
| D2 | `https://127.0.0.1:<port>` (IPv4 literal) | **FAIL** — 5 connections to `127.0.0.1`, exit 0 |
| D3 | `https://[::1]:<port>` (IPv6 literal) | **FAIL** — 5 connections to `::1`, exit 0 |
| D4 | `https://[::ffff:127.0.0.1]:<port>` (IPv4-mapped literal) | **FAIL (policy)** — the TCP/TLS connection was attempted; it stopped only on the *hostname* mismatch (our cert has no `::ffff:127.0.0.1` SAN), never on the peer address class |
| D5 | `https://192.168.50.30:<port>` (**RFC1918 private peer**, this machine's LAN address, cert re-issued with that IP SAN) | **FAIL** — 5 connections from `192.168.50.30`, full acquisition succeeded (exit 0). (The shared request log also held a few late `127.0.0.1` entries carried over from the previous experiment; the decisive part is the exit status and the private-peer connections.) |
| D6 | `http://127.0.0.1:<port>` (plaintext, no TLS at all) | **FAIL** — full playlist + segments fetched in cleartext, exit 0 |
| D7 | `https://user:<synthetic-test-token>@localhost:<port>` | **observed** — no `Authorization` header was sent (credentials ignored), but the credential stays inside the URL that FFmpeg echoes into diagnostics (see L4) |
| D8 | Playlist referencing a **local `file://`** segment | **PASS** — refused: `Protocol 'file' not on whitelist 'http,https,tls,rtp,tcp,udp,crypto,httpproxy'` (local-media isolation holds for nested requests *by default*) |
| D9 | Playlist referencing a **plaintext `http://` segment on the RFC1918 peer** | **FAIL** — the nested requests to `192.168.50.30` were performed and served (init + segment), then the demuxer looped until the harness deadline |

Mixed DNS answers (public + private in one resolution) were **not** tested: no controlled DNS
authority was available and none may be installed. It is nevertheless certain that they cannot
be rejected, because no peer-address check exists at all (D1–D6, D9) — the mixed case is a
strict special case of that. A positive public-HTTPS run against a controlled public endpoint
was **not** performed (no such endpoint is available or authorized); it would not change the
FAIL, since the loopback/private successes already show the binary accepts non-public peers.

### 3.4 Finite work and diagnostics

| ID | Case | Result |
| --- | --- | --- |
| L1 | Redirect loop | **PASS** — native bound exists: `max_redirects` (default 8) → 10 requests, then `Error opening input: Input/output error` |
| L2 | Playlist trickled at 1 KiB/250 ms | **FAIL** — no native total deadline: 151 playlist requests in 20 s until the harness killed the process; a per-I/O `rw_timeout` is not a total deadline |
| L3 | 6 MiB playlist body | **FAIL (no byte cap)** — the whole body was transferred and rejected for *content* reasons (`Invalid data found when processing input`), never for size; no native byte ceiling exists |
| L2/F4/F5 | Reload storms on non-ended playlists | **FAIL** — bounded only by the HLS demuxer's own `max_reload`/`m3u8_hold_counters` and by the harness deadline; no aggregate request/byte/deadline budget |
| L4 | Diagnostics | **FAIL (must be handled by the caller)** — FFmpeg echoes the full request URL **including the query token** into stderr: `Error opening input file https://…/missing.m3u8?token=<synthetic-test-token>` (the transcript in the evidence file is redacted) |

What FFmpeg *does* offer natively: redirect count (`max_redirects`), per-I/O timeout
(`rw_timeout`), playlist reload counters (`max_reload`, `m3u8_hold_counters`), segment retry
count (`seg_max_retry`), and a nested protocol whitelist (which excludes `file` by default).
Everything else in the proposed budget list (aggregate bytes, total nested requests, total
absolute deadline, absolute per-request deadline, per-connection peer policy) has **no native
mechanism** in this binary.

---

## 4. Observations vs. documentation vs. unknowns

**Observed here (runtime evidence, this binary, this machine)**
- MP3 and AAC HLS → MP3/M4A by stream copy, no re-encode (F1, F2).
- Deterministic variant selection equal to the first-listed variant, while both variants are
  probed/fetched (F3).
- Non-ended playlists are not rejected; they loop and leave partial output (F4, F5).
- Top-level TLS chain and hostname verification work with `-tls_verify 1` + `-ca_file`;
  verification is off by default (T1–T4, T8, T9).
- Nested HLS requests do not inherit the TLS trust options; redirects do (T5, T6, T7 + source).
- Native FFmpeg connects to loopback (v4/v6), RFC1918 and plaintext peers and completes the
  acquisition (D1–D6, D9); `file:` nested references are refused (D8).
- Only redirects and playlist reloads are natively bounded; bytes and deadlines are not
  (L1–L3).

**Documentation / source claims (not runtime proof)**
- FFmpeg n8.1.1 `doc/protocols.texi` documents `tls_verify`, `ca_file` and `rw_timeout`;
  `doc/demuxers.texi` documents the HLS demuxer options used above.
- `libavformat/aviobuf.c` (`ffio_copy_url_options`) and `libavformat/hls.c`
  (`c->avio_opts`) explain the nested-propagation FAIL; `libavformat/http.c` (`chained_options`)
  explains why redirects keep the options; `libavformat/tls_gnutls.c` is the backend in use.
- IANA IPv4/IPv6 special-use registries define the address ranges a public-peer policy would
  have to exclude (the concrete check performed here was on loopback/RFC1918 addresses).

**Unknown / not established (must stay unknown)**
- Practical compatibility with any real, representative HLS source: **UNKNOWN** — no
  representative source was authorized or accessed. No supported subset has been chosen.
- Whether a *public* HTTPS source works at all with this binary under a public-peer policy:
  not testable here (no controlled public endpoint).
- Mixed public/private DNS answers and rebinding: not tested (no controlled resolver); their
  rejection is impossible in any case, since no peer check exists.
- Whether a successful acquisition of the **IPv4-mapped literal** peer is possible: the attempt
  was stopped by hostname mismatch, not by any address policy.
- Production `SoundShelf.Media.Runner` behaviour, its output accounting and its termination
  semantics under these loads: **not exercised** (dependencies unavailable, installation not
  authorized).
- Aggregate byte/request/deadline budgets: no native mechanism; values remain proposals.

---

## 5. Decisive failure and the smallest compliant alternatives (for the operator's decision)

**Missing safeguards, named precisely**

1. **No actual-connection public-destination enforcement.** Native FFmpeg has no peer-address
   policy at all (D1–D6, D9). Every mandatory case — loopback v4/v6, IPv4-mapped, RFC1918
   private, plaintext, nested references — was accepted, and the acquisition completed.
   A DNS pre-check before invoking FFmpeg would not fix this: FFmpeg resolves and connects on
   its own, so the answer it uses can differ from the checked one (mixed answers, rebinding).
2. **No TLS trust propagation to nested HLS requests** (T5, T6). Chain/hostname verification
   covers only the first request and redirects.
3. **No enforceable finite budget for bytes, total requests or total duration** (L2, L3), and no
   native way to require `EXT-X-ENDLIST` (F4, F5) — so "complete recording" and "bounded work"
   are not expressible with the binary alone.

**Smallest compliant alternatives (none implemented, none approved)**

- **A. Keep FFmpeg for decoding only; fetch through an in-application transport.** Resolve and
  connect ourselves (the repo already locks `req` 0.7.5 / `finch` 0.24.0 / `mint` 1.11.0 and
  `hls` 0.1.4 transitively), enforce public-peer + chain/hostname policy per connection, enforce
  aggregate byte/request/deadline budgets, fetch the selected media playlist ourselves (which
  also yields the `EXT-X-ENDLIST` evidence), and hand the already-fetched local media to FFmpeg
  for remux. Cost: a small fetcher plus manifest handling — this is the "custom client" the
  plan currently withdraws, so it needs its own approved design.
- **B. Keep FFmpeg as the network client but constrain it by construction.** Not achievable for
  the mandatory policy: no native peer control and no nested TLS propagation exist, so any
  wrapper would have to be a network sandbox/proxy (out of scope, needs approval).
- **C. Native connection through a controlled egress path** (e.g. an OS-level egress rule that
  permits only public addresses) — a system/network change, explicitly unauthorized here.
- **D. Pause HLS acquisition** and keep the existing upload/local-source path.

Under the current rules, **B, C and D are the only options that do not require a new approved
client design**; A is the only one that can also satisfy nested TLS propagation, the
`EXT-X-ENDLIST` evidence and the finite budgets. Tasks 2–3 remain blocked until the operator
chooses.

---

## 6. What was *not* done

- No production code, spec, `docs/system-design.md` or `backend/docs/local-media.md` change.
- No dependency installation (an attempted `mix deps.get` was stopped by the operator scope
  correction; the partially fetched git dependencies were removed and `backend/deps` deleted).
- No database setup, reset, migration or seed; no `mix test`, `mix ci` or `mix compile` run
  (the backend cannot compile without dependencies).
- No public endpoint, private service, representative source, source session URL or token used
  or retained; no secret stored in the report or in the evidence files.
