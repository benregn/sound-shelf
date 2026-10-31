# Approved personal-use supplied-cover design

The operator approved this simpler Req-based design for personal hobby software. It replaces the earlier Mint/pinned-connection and hardened-decoder proposal **for supplied covers only**. HLS keeps its separate policy and approval gate.

## Small implementation

- Use Req with its normal certificate-chain and hostname verification.
- HTTPS port 443 only; reject credentials and obvious local/private IP literals. Recheck URL policy on each manual redirect, at most three.
- Cap accumulated response bodies at 10 MiB. Keep finite connection/pool/request/receive timeouts, sampling a nominal 30-second remaining budget between hops. An in-flight hop can overrun that budget.
- Require image Content-Type and basic JPEG/PNG signature/terminator/dimension checks.
- Store an exclusive private adjacent cover through existing checked Storage helpers. Never overwrite another file.
- Attempt embedding in C3 without another lossy audio encode; image failures become separate warnings and leave usable audio intact. C4 adds the input only after integration works.

## Accepted limits

Req resolves hostnames normally. This is not DNS pinning or protection against a hostname resolving/rebinding to a private address. Use operator-approved cover URLs; this is not a hardened arbitrary-URL fetch service.

Basic image checks are not complete decoding, animation detection, decoder-bomb prevention or aggregate-memory isolation. Local FFmpeg protocol restrictions and finite processing timeouts remain in place, but are not a memory sandbox.

These are explicit accepted scope changes, not claims that the older stronger safeguards were implemented. No custom transport, decoder framework, sandbox, new dependency or shared HLS transport is selected.

## Verification and integration

The standalone helper has generated-image/Req.Test coverage for response limits, redirect rejection, safe errors and storage ownership/no-clobber behavior. The streaming-cap regression fails when the cap is doubled. Supported Req adapter options were checked without a network request. Approved-partition full CI passed 477 tests.

C2 helper work is complete under this revised contract. C3 worker/embedding integration and C4 UI remain separate tasks; no live remote cover was fetched during C2 verification. See [actual helper behavior](local-media.md#supplied-cover-fetch-helper-not-integrated) and the [backend policy](../../SPEC-audiobook-backend.md#personal-use-supplied-cover-policy).
