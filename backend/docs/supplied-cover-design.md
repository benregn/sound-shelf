# Supplied covers: design blocked before implementation

C1's immutable cover URL and private result fields are implemented. The operator subsequently selected a small Req-based helper instead of the Mint proposal below. That standalone helper is implemented and tested, but has no worker/UI integration; automatic fetching remains unapproved against the stronger contract described here. See [actual helper behavior and limits](local-media.md#supplied-cover-fetch-helper-not-integrated). The upload core works without remote covers. HLS retains its separate approval gate; no cover transport choice selects an HLS fallback.

## Feasible connection approach

Installed Mint 1.11.0 supports connecting to a validated literal IP while retaining the original DNS hostname for HTTP Host, TLS SNI and certificate-name verification. This can prevent DNS rebinding at connection time; a DNS preflight followed by a normal hostname connection cannot.

The proposed fetcher would validate all A/AAAA answers, reject mixed public/non-public results, pin the actual connection, verify CA chain and hostname, and repeat the policy for every redirect. A peer-address check complements pinning; it does not replace it. DNS-name URLs are source-supported. Public IP-literal URL certificate verification remains unresolved in this design; do not enable that case without proof or explicitly narrow the supported URL policy.

## Blocking image-validation gap

The current design has not established bounded JPEG/PNG parsing and decoding:

- Existing audio `Probe` is not an image validator. FFprobe may invoke a decoder before reporting dimensions.
- FFmpeg's PNG decoder expands compressed text metadata using an unlimited output buffer. Small dimensions and a small compressed download therefore do not establish a memory bound.
- `-max_pixels` and `-max_alloc` provide useful controls, but the latter limits individual allocations, not aggregate process memory. A deadline and stdout limit do not close this gap.
- Decoding one frame does not prove a file contains exactly one non-animated image.

This is an unproved boundary, not proof that every possible decoder or conservative image subset is infeasible. Further design work must establish a source-backed bounded validation path or an explicitly approved isolation mechanism. Do not implement a fetcher first and rely on future bomb tests to justify the missing boundary. Approval cannot waive mandatory safeguards.

## Other proposed boundaries

These are design proposals, not installed cover defaults:

- HTTPS port 443 only; no credentials, proxies, cookies or forwarded authorization.
- A versioned conservative public-address policy, bounded A/AAAA resolution and manual redirect validation.
- Passive receives, bounded headers and Location values, byte counting independent of Content-Length, and rejection of non-identity Content-Encoding.
- Proposed maxima: 10 MiB body, three redirects and a 30-second cooperative work budget. Cleanup and filesystem-sync behavior must be described separately; no hard real-time promise.
- Private adjacent storage with checked ownership, exclusive same-filesystem hard-link publication, no overwrite fallback, and reuse of validated existing content before refetch.
- Safe allowlisted errors only; no raw URLs, response bodies or transport/decoder diagnostics in logs or UI.

C2 is limited to fetch/validation/storage helpers and tests. Worker integration and embedding belong to C3, UI to C4. No generic transport framework or new dependency is selected. Deterministic security tests and the final code review remain required after a feasible design receives explicit operator approval.

## Evidence

- [Mint 1.11.0 connect options](https://hexdocs.pm/mint/1.11.0/Mint.HTTP.html#connect/4-options), [passive receive](https://hexdocs.pm/mint/1.11.0/Mint.HTTP.html#recv/3), and [HTTPS transport source](https://github.com/elixir-mint/mint/blob/v1.11.0/lib/mint/core/transport/ssl.ex).
- [OTP SSL options](https://www.erlang.org/doc/apps/ssl/ssl.html) and [bounded DNS resolver API](https://www.erlang.org/doc/apps/kernel/inet_res.html#resolve/5).
- [FFmpeg n8.1.1 PNG decoder](https://raw.githubusercontent.com/FFmpeg/FFmpeg/n8.1.1/libavcodec/pngdec.c), [codec options](https://raw.githubusercontent.com/FFmpeg/FFmpeg/n8.1.1/libavcodec/options_table.h), and [allocation implementation](https://raw.githubusercontent.com/FFmpeg/FFmpeg/n8.1.1/libavutil/mem.c).

The design and its security review inspected documentation/source only. No cover request, application/test implementation, service change or new dependency was made. Remote covers remain deferred pending resolution of the feasibility gaps and operator approval.
