# Approved personal-use supplied-cover design

The operator approved this simpler Req-based design for personal hobby software. It replaces the earlier Mint/pinned-connection and hardened-decoder proposal **for supplied covers only**. HLS keeps its separately approved ordinary-HTTPS policy.

## Small implementation

- Use Req with its normal certificate-chain and hostname verification.
- HTTPS port 443 only; reject credentials and obvious local/private IP literals. Recheck URL policy on each manual redirect, at most three.
- Cap accumulated response bodies at 10 MiB. Keep finite connection/pool/request/receive timeouts, sampling a nominal 30-second remaining budget between hops. An in-flight hop can overrun that budget.
- Require image Content-Type and basic JPEG/PNG signature/terminator/dimension checks.
- Store an exclusive private adjacent cover through existing checked Storage helpers. Never overwrite another file.
- Embed the cover in the import worker without another lossy audio encode; image failures become separate warnings and leave usable audio intact. The upload form accepts the optional cover URL.

## Accepted limits

Req resolves hostnames normally. This is not DNS pinning or protection against a hostname resolving/rebinding to a private address. Use operator-approved cover URLs; this is not a hardened arbitrary-URL fetch service.

Basic image checks are not complete decoding, animation detection, decoder-bomb prevention or aggregate-memory isolation. Local FFmpeg protocol restrictions and finite processing timeouts remain in place, but are not a memory sandbox.

These are explicit accepted scope changes, not claims that the older stronger safeguards were implemented. No custom transport, decoder framework, sandbox, new dependency or shared HLS transport is selected.

## Verification and integration

The standalone helper has generated-image/Req.Test coverage for response limits, redirect rejection, safe errors and storage ownership/no-clobber behavior. The streaming-cap regression fails when the cap is doubled. Supported Req adapter options were checked without a network request. Those generated-fixture, Req.Test and 477-test results are the historical C2 helper run; no live remote cover was fetched during it.

C2 helper work is complete under this revised contract. C3 worker embedding and C4 upload UI have landed; the controlled/generated-evidence qualification and accepted C2 personal-use policy still apply. See [actual helper and integration behavior](local-media.md#supplied-cover-fetch-and-import-embedding) and the [backend policy](../../SPEC-audiobook-backend.md#personal-use-supplied-cover-policy).
