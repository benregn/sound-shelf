# Spec: Yoto connection

- Module id: `yoto-connection`
- Status: Approved product contract; encrypted persistence, OAuth, settings, and refresh are implemented with the verification limits linked below. [docs/yoto-v0.1-verification.md](docs/yoto-v0.1-verification.md) records sanitized real-provider login, controlled forced-expiry refresh, restart persistence, the remaining gaps, and LIVE-01's real registration/grant mismatch; the scope above stays the approved contract and is not rewritten for that observed difference.
- Depends on: no other product capability
- Consumed by: `yoto-delivery`, `yoto-append`
- Initiative: [SPEC.md](SPEC.md)

## Objective

Manage this one personal SoundShelf installation's connection to one Yoto account, for v0.1 delivery and the implemented append capability. SoundShelf's books, masters, and imports keep working whether or not Yoto is configured or connected. This spec covers only connection establishment, safe storage, usable access tokens, and the small operator-facing settings surface. Delivery rules belong to [SPEC-yoto-delivery.md](SPEC-yoto-delivery.md); append rules belong to [SPEC-yoto-append.md](SPEC-yoto-append.md).

This spec does not authorize delivery or provider calls. A delivery is approved only under its own spec and explicit operator authorization. There is no delete/update/sync or other Yoto account management here.

## Product contract

### Configuration boundary

Backend-only runtime configuration supplies exactly `SOUND_SHELF_YOTO_CLIENT_ID`, `SOUND_SHELF_YOTO_REDIRECT_URI`, and `SOUND_SHELF_YOTO_TOKEN_KEY`: the registered public OAuth client ID, exact registered callback URL, and token-encryption key. The key is a canonical Base64-encoded 32-byte value. Missing configuration makes only Yoto unavailable. Partial or malformed configuration is invalid, not a partially working connection. Invalid or unsupported callback shapes are refused; the configured callback path must match the route actually served. Configuration changes require a vault/application restart. Configuration values never appear in public status, browser responses, logs, telemetry, or errors.

The exact callback is a private deployment fact and is never committed. HTTPS is required except loopback development hosts. Tampered ciphertext, ciphertext encrypted under another key, malformed stored Base64, and a wrong key fail closed without plaintext fallback. Keep the key stable across restarts and backed up securely, separate from database backups. Key loss/replacement makes old ciphertext unreadable and requires reconnecting Yoto; it never requires resetting the audiobook library. Client-registration changes also require reconnection.

### OAuth and account scope

The operator explicitly starts connection from `/settings/yoto` using a CSRF-protected POST to `/settings/yoto/connect`; GET cannot initiate it. The backend redirects to Yoto with `response_type=code`, the configured public client ID and exact redirect URI, the API audience, session-bound state, and a fresh PKCE S256 challenge/verifier. There is no client secret. The verifier stays in the server-side attempt store, not the browser; attempts expire after five minutes and do not survive process restart.

The approved v0.1 grant contract is `user:content:manage offline_access`. The implementation now requests and requires `user:content:manage user:content:view offline_access`, in that order, because the append spike found that canonical detail reads need the explicit view grant even though cached scope prose says manage includes it. No owner decision approving that additional required scope is recorded in the tracked product documentation. The untracked append implementation prompt (`scratch/prompts/implement-append-phase2.md`) directed adding the grant, but that coordination instruction did not amend this approved connection spec. Treat the added view grant as an implemented divergence and scope expansion unless it is explicitly ratified in the product documents. The operator acceptance in the v0.1 record covered broader auto-included portal/consent permission text for the test connection; it did not approve changing the product grant contract.

Under implemented behavior, connections stored without `user:content:view` must be reconnected before append use. Storing a pair missing any implemented required grant is refused before any write; additional well-formed returned grants are preserved. The real developer registration/consent flow can present broader account permissions and application-registration permissions (for example automatically included view/icons grants and account email/region/language statements). The operator accepted that real-provider behavior for the v0.1 test connection; it is recorded in [docs/yoto-v0.1-verification.md](docs/yoto-v0.1-verification.md#65-entries-from-the-completed-live-run-2026-12-1819), not silently generalized into a new product requirement.

The callback is a GET to the exact configured `/settings/yoto/callback` route. It must match the browser session's opaque binding and single-use state. Missing, mismatched, cross-session, expired, replayed, or concurrent duplicate callbacks do not establish a partial connection. Denial and malformed callbacks are terminal, consume the attempt, and produce fixed bounded feedback. A valid code is exchanged once server-side; invalid token responses fail closed. Successful reconnection atomically replaces the whole token tuple and clears reconnect-required. Callback query strings, codes, verifiers, and private provider URLs stay out of logs/errors/telemetry, the callback response loads no third-party assets, and the user is redirected to a clean settings URL.

The Yoto connection is installation-wide and account-wide: one account supplies every v0.1 delivery of this installation. There are no Yoto accounts per SoundShelf user (there is no SoundShelf account system) and no account-switching workflow. Switching to a different account mid-delivery is unsupported.

### Stored credential privacy

Persist at most the access/refresh token pair, token expiry, returned grant list, and reconnect-required marker. Do not persist Yoto user identifiers, account names/emails, client configuration, verifier/state/code, signed URLs, or provider diagnostics. The database uses one singleton row (slot `1`) and stores the token pair through AshCloak encryption; public reads return metadata only and never decrypt credentials.

Delivery rows deliberately do not pin credentials. There is no admission or replacement guard, so a reconnect between acceptance and execution can change which current credential pair the in-flight delivery resolves. Atomic replacement prevents torn reads, not mutation of what accepted work observes. This is a deliberate simplification for one user/account and a serial Yoto queue; the old guarantee that credentials cannot change beneath accepted work is not claimed. If reconnecting mid-delivery makes the next refresh fail, the row becomes reconnect-required again.

No endpoint returns or accepts raw tokens. Jobs carry IDs only. Browser responses and logs must not contain credential material, OAuth parameters, bearer headers, signed URLs, or private local paths. Production disables the automatic Ecto query log; even when query logging is enabled in controlled tests, stored SQL parameters render ciphertext rather than plaintext.

### Internal consumer contract and provider HTTP behavior

The internal status read returns `nil` or the singleton row with its ID, persisted reconnect-required flag, and stored grant names selected. It is stored metadata, not a health/usability probe: it performs no decrypt, configuration/vault readiness check, or provider call. [`RuntimeReadiness`](backend/lib/sound_shelf/yoto/runtime_readiness.ex) is the separate metadata-only readiness composition that also checks configuration/vault readability and, for append, the stored view grant. Trusted consumers may use richer private reads through the ordinary actions. This contract is internal trusted-server behavior, not a new HTTP API.

Provider token requests use ordinary verified HTTPS to the fixed login host. Redirects and automatic code-exchange/refresh retries are disabled. Remote HTTP stays outside database transactions. No token service, refresh scheduler, lease, lock, or orchestration subsystem is added. There is also no row lock or replacement guard around refresh/reconnect.

### Refresh behavior

The approved refresh requirement remains serial: only the serial `yoto` queue consumer refreshes; refresh tokens rotate and are single-use; and the rotated pair is atomically persisted before the new access token is used. Invalid or ambiguous rotation and failed saves require reconnection. No explicit owner decision relaxing that serial requirement is recorded in the tracked product documentation or the append implementation direction.

Implemented behavior diverges. [`AccessToken.fetch/0`](backend/lib/sound_shelf/yoto/access_token.ex) is the shared trusted server-side token consumer used by the serial `yoto` worker path and by the audiobook-page append picker, append acceptance, and shell append recovery outside that queue; browser code does not call it. There is no row lock or distributed lock. Concurrent trusted callers can both read the same unmarked expired connection before either marks it, and then both send the same refresh token. A successful save by one caller can clear the reconnect-required mark before the other fails, so the failed call does not necessarily leave the mark set. The implementation therefore does not satisfy the approved serialization or one-shot-under-race requirement; this is a residual credential-invalidation/reconnect risk, not an accepted guarantee. Those outside-queue callers are a mismatch with the single-consumer refresh requirement above, not evidence that the requirement has been relaxed.

Within one uncontended attempt, a token valid beyond the 60-second expiry margin is reused. Otherwise the row is first marked reconnect-required, the stored refresh token is sent once by that attempt, and the rotated pair must be saved (clearing the mark) before the new access token is returned. A failure or crash in that attempt leaves the mark unless a competing successful refresh clears it. Refused, malformed, or ambiguous rotations and failed saves do not retry the old token within that attempt. The only persisted failure outcome is reconnect-required; a bounded failure-class atom may be logged without token or response data.

Missing configuration, an unusable vault, no row, or a marked row fail closed as unavailable/reconnect-required before media work. Reconnecting replaces the pair and clears the mark without first refreshing. The refresh provider must not depend on the delivery resource. Keep token use in memory only; never place it in job arguments, telemetry metadata, URLs, or response bodies.

Natural-expiry live behavior remains unverified. Controlled forced-expiry refresh succeeded once during the operator-approved live verification, but the first attempt's failure class remains unknown and wire-level rotation was not captured. See the linked verification gaps rather than treating refresh as fully live-proven.

### Settings surface

`/settings/yoto` renders exactly the installation connection state available from configuration plus persisted metadata: Unavailable, Disconnected, Reconnect required, or Connected. Rendering neither decrypts credentials nor contacts Yoto. Token expiry alone does not make the page reconnect-required. Connect/Reconnect appears only for disconnected or reconnect-required states and uses the POST form above. Fixed feedback distinguishes successful connection, denial, and failure without exposing provider details. Import, library browsing, and download remain usable when Yoto configuration is missing, partial, invalid, or disconnected.

## Implementation points

- [`ConnectFlow`](backend/lib/sound_shelf/yoto/connect_flow.ex) owns authorization initiation/callback coordination and session-bound attempt consumption.
- [`Credentials`](backend/lib/sound_shelf/yoto/credentials.ex) validates operator configuration.
- [`Connection`](backend/lib/sound_shelf/yoto/connection.ex) is the singleton encrypted resource; [`RequiredGrants`](backend/lib/sound_shelf/yoto/connection/validations/required_grants.ex) enforces required scopes.
- [`AccessToken`](backend/lib/sound_shelf/yoto/access_token.ex) owns reuse/one-shot refresh.
- [`TokenClient`](backend/lib/sound_shelf/yoto/token_client.ex) and [`Provider`](backend/lib/sound_shelf/yoto/provider.ex) isolate provider endpoints and request shapes.
- [`YotoLive.Settings`](backend/lib/sound_shelf_web/live/yoto_live/settings.ex) renders the small settings page; [`YotoAuthController`](backend/lib/sound_shelf_web/controllers/yoto_auth_controller.ex) owns connect/callback HTTP.
- The delivery/append resources consume this connection; they do not own connection policy.

The vendored provider documentation remains at `docs/vendor/yoto/`; treat its cached OpenAPI/reference as snapshot evidence, not live truth. Do not modify the vendor cache as part of product documentation updates.

## Acceptance cases

The IDs are stable acceptance gates. Automated coverage is recorded against them in [docs/yoto-v0.1-verification.md](docs/yoto-v0.1-verification.md#2-coverage-trace--connection-cases-c1c5). Controlled tests passing does not close live-provider gaps.

1. **C1 — Configuration:** Missing configuration leaves the rest of SoundShelf usable. Invalid partial configuration refuses Yoto use. Modified ciphertext and wrong key fail closed without plaintext fallback.
2. **C2 — OAuth:** Correct session-bound PKCE and grants establish one connection. Missing/mismatched/expired/replayed state or callbacks, denied consent, invalid responses, and missing grants do not establish a partial connection.
3. **C3 — Persistence and privacy:** Token pairs are replaced atomically and survive restart. Database values are encrypted. Public reads, browser responses, jobs, logs, and telemetry contain no credentials. Production disables the automatic Ecto query log; dev/test may keep native query logging only with synthetic credentials/URLs.
4. **C4 — Refresh:** Unexpired credentials are reused; serial refresh saves the rotated pair before use. Invalid/ambiguous rotation or failed save requires reconnection. The provider does not depend on the delivery resource. No guarantee is claimed that accepted work is pinned to unchanged credentials. The implemented shared-consumer race documented above is a gap against this approved serial-refresh case, not a rewrite of it.
5. **C5 — Settings:** Settings renders the four states and explicit Connect/Reconnect actions, including fixed failure feedback, independent of delivery. Keyboard-accessible desktop/mobile controls are part of the product requirement, but the verification record leaves their browser observation open.

## Verification status

The controlling record is [docs/yoto-v0.1-verification.md](docs/yoto-v0.1-verification.md). Its automated connection trace was closed at the traced revision for C1/C2/C4, with C3 partial only because the production query-log flag is inspection-verified rather than test-asserted and C5 partial because keyboard/viewport behavior is observation-only. That trace predates the later shared-consumer refresh divergence and does not close the approved serial-refresh requirement. The live test-account connection succeeded on 2026-12-18/19 after a fresh consent retry, but natural-expiry refresh and exact consent/grant wire details remain recorded gaps; its `LIVE-01` row separately documents the real registration/grant mismatch. Read [setup and connection](backend/docs/yoto.md#setup-and-connection) plus [the operations runbook](backend/docs/yoto.md#operations-runbook-174) for operator configuration, recovery, and privacy rules.

## Boundaries

- **Always:** Follow [initiative boundaries](SPEC.md#boundaries), keep provider logic server-side, use exact registered redirect/scope values, preserve atomic replacement, redact secrets, and leave non-Yoto functionality usable.
- **Ask first:** Add scopes/grants, another account or per-user account model, background sync, provider webhooks, portal/client registration changes, persistent user identifiers, a new token-store design, or any provider operation beyond connection/refresh.
- **Never:** Commit credentials/callback secrets, expose/decrypt tokens in reads or logs, place tokens in jobs or browser responses, disable TLS verification, bypass consent, silently broaden scopes, or treat Yoto unavailability as an import/master failure.
