# Spec: Connect one personal Yoto account

Module id: `yoto-connection`.

Status: Approved product scope, separated from delivery at the user's request after spec review. Implementation has not started.

## Objective and assumptions

Let the personal SoundShelf user connect their own Yoto account once and retain that connection across browser and application restarts. Delivery and later playlist capabilities consume this connection without owning OAuth or stored credentials.

This capability depends on no other product capability. Postgres, Phoenix, Ash, Oban, and the existing HTTP/crypto libraries are application infrastructure. Keep one `SoundShelf.Yoto` domain in the existing application; splitting specs does not require separate domains, services, processes, or a general account framework.

Assumptions retained from the approved scope: one private installation, one Yoto account, no SoundShelf accounts, and a callback reachable from the user's browser without exposing the application publicly. Account switching, family/device data, playlist browsing, and delivery behavior are outside this spec.

The capability map and build order live in [SPEC.md](SPEC.md). This file owns the connection contract consumed by [yoto-delivery](SPEC-yoto-delivery.md).

## Connect and retain access

**Today:** There is no Yoto connection or settings page.

**Proposed:** `/settings/yoto` shows unavailable, disconnected, connected, or reconnect-required — derived from stored connection metadata and configuration availability, not live credential verification — and offers the appropriate Connect Yoto action. Ship this page with the connection flow, not after the delivery backend. It contains no token, device, family, or playlist details.

1. Explicit Connect starts authorization code with PKCE S256 at `https://login.yotoplay.com/authorize`, audience `https://api.yotoplay.com`, and scopes `user:content:manage offline_access`.
2. Bind a short-lived OAuth attempt to the initiating browser session with unpredictable state and a protected verifier. Reject missing, mismatched, expired, or replayed callbacks and denied consent. Do not copy the sample guides' omission of state.
3. Exchange the code once, server-side, at `https://login.yotoplay.com/oauth/token`, using the exact registered callback. Do not handle the user's Yoto password or send provider access/refresh tokens to the browser.
4. Validate the response and required grants. Save the encrypted token pair, expiry, and granted scopes atomically; a failed connection does not publish partial credentials.
5. Redirect to a clean settings URL with bounded success/failure feedback. Preserve the existing Phoenix browser session and CSRF protections. Suppress callback query strings, codes, tokens, verifiers, and private provider URLs in logs/errors/telemetry. Load no third-party assets from the callback response.

Use an ordinary Ash-backed singleton connection resource with a UUIDv7 ID and a database-enforced singleton identity. Encrypt stored tokens using an existing authenticated-encryption primitive and a stable operator-supplied key outside Postgres. Do not implement a cipher or assume the current signed-only Phoenix session encrypts secrets.

Runtime configuration:

- `SOUND_SHELF_YOTO_CLIENT_ID`: registered public-client ID.
- `SOUND_SHELF_YOTO_REDIRECT_URI`: fixed registered callback.
- `SOUND_SHELF_YOTO_TOKEN_KEY`: dedicated encryption key retained across restarts and backups.

Absent configuration disables only Yoto; imports/downloads remain usable. Invalid partial configuration fails closed for Yoto. Document key backup/loss: loss requires reconnection, not resetting the audiobook library.

```changes

```

## Consumer contract and refresh

This provider contract is internal trusted-server behavior, not a new HTTP API:

- **Read status:** Return the stored connection state — `nil` or the row with only its id and persisted `reconnect_required` flag selected — without credentials or raw provider errors. It is stored metadata, not a readiness or credential-usability verdict: configuration availability is a separate question the settings page answers through the existing configuration contract, and actual credential use must still fail closed at its own boundary. The settings page and consumers can use it before any delivery resource exists.
- **Admit work:** Resolve the current usable connection reference or return a bounded unavailable/reconnect-required error. A consumer must atomically pin that reference and enqueue work before releasing its short connection-row transaction.
- **Use credentials:** The single `yoto` queue consumer may obtain an in-memory access token for the pinned connection, refreshing when needed. Tokens never enter job arguments, client payloads, or delivery attributes. The web layer exchanges authorization codes but does not refresh.
- **Replace credentials:** Connect/reconnect refuses replacement while the `yoto` queue has active accepted work. Coordinate admission/replacement with short transactions on the existing connection row, not a new lock resource. The provider may inspect Oban's queue state; it must not call delivery actions or reference the delivery resource. This keeps the capability dependency one-way.
- **Failure:** A missing/revoked connection or ambiguous refresh returns reconnect-required. Consumers stop safely; the connection capability does not mark audiobook or delivery outcomes itself.

Refresh tokens rotate and are single-use. Only the serial consumer refreshes; atomically persist each rotated pair before another operation uses it. Invalid grants, an ambiguous token response, or failure to save the rotated pair require reconnection rather than retrying the old token.

All provider requests use ordinary verified HTTPS to the fixed login/API hosts. Disable redirects and automatic code-exchange/refresh retries. Keep remote HTTP outside database transactions; the short admission/replacement guards do not span an OAuth browser round-trip.

Account switching and migration of existing playlist associations remain unsupported. A consumer contract does not justify a generic token service, refresh scheduler, lease, refcount, or orchestration subsystem.

```changes

```

## Acceptance cases

Every numbered case requires automated coverage:

1. **C1 - Configuration:** Missing configuration leaves the rest of SoundShelf usable; invalid partial configuration refuses Yoto use. Modified ciphertext and a wrong key fail closed without a plaintext fallback.
2. **C2 - OAuth:** Correct session-bound PKCE and grants establish one connection. Missing/mismatched/expired/replayed state or callbacks, denied consent, invalid responses, and missing grants do not establish a partial connection.
3. **C3 - Persistence and privacy:** The token pair is replaced atomically and survives restart. Database values are encrypted; public reads, browser responses, jobs, logs, and telemetry contain no provider credentials. Production disables the default automatic Ecto query log; dev/test keep native Ecto logging, where debug level can render SQL and supplied params — on a successful save the stored pair parameter is ciphertext, but raw queries and error/changeset/stacktrace objects can expose supplied values. Dev/test use synthetic values only.
4. **C4 - Consumer boundary:** Unexpired credentials are reused; serial refresh saves the rotated pair before reuse. Invalid/ambiguous rotation requires reconnection. Concurrent admission/replacement cannot change credentials beneath accepted work, without depending on the delivery resource.
5. **C5 - Settings:** The settings page renders the connection states and explicit Connect/reconnect action, including failure feedback, with keyboard-accessible desktop/mobile controls. It works independently of audiobook delivery.

Completion needs all cases plus sanitized real login/refresh/restart evidence. A mocked callback alone is not real-provider verification. Obtain permission before network checks or developer-portal/account operations.

## Commands

Run from `backend/` with repository-pinned tools and Postgres. Focused test paths are implementation targets; use them after the corresponding files exist.

```sh
mix phx.server
mix test test/sound_shelf/yoto/connection_test.exs
mix test test/sound_shelf_web/controllers/yoto_auth_controller_test.exs
mix test test/sound_shelf_web/live/yoto_live/settings_test.exs
mix compile --warnings-as-errors
mix assets.build
mix ci
```

`mix ci` includes the repository's formatting, test, and static-analysis gates; do not weaken or duplicate them.

## Project structure and code style

- `backend/lib/sound_shelf/yoto.ex` and `backend/lib/sound_shelf/yoto/`: connection resource/actions and narrow technical credential/HTTP code.
- `backend/lib/sound_shelf_web/controllers/yoto_auth_controller.ex`: planned browser initiation/callback boundary.
- `backend/lib/sound_shelf_web/live/yoto_live/settings.ex` and `backend/lib/sound_shelf_web/router.ex`: planned settings UI and protected routes.
- `backend/test/sound_shelf/yoto/`, `backend/test/sound_shelf_web/controllers/`, and `backend/test/sound_shelf_web/live/yoto_live/`: action, HTTP-boundary, and PhoenixTest coverage.
- `backend/config/runtime.exs`, `backend/priv/repo/migrations/`, and `backend/priv/resource_snapshots/`: configuration and generated persistence artifacts.
- `backend/docs/yoto.md` and `backend/README.md`: planned operations/configuration documentation; `tasks/plan.md` links the GitHub tasks.

Follow existing domain action interfaces. A real declaration from [[backend/lib/sound_shelf/library.ex]] illustrates the style:

```elixir
define :get_audiobook, action: :read, get_by: [:id]
```

Use normal Ash create/update actions for persisted changes, UUIDv7 IDs, top-level aliases/imports, the existing formatter, and forward migrations. Business rules belong in actions, not controllers or workers. Do not define resource functions or add `authorize?: false`. Consult the component rules and Ash/Phoenix skills.

## Testing strategy and boundaries

Use ExUnit/Postgres action and concurrency tests, a controlled HTTP boundary for token responses, isolated configuration/key fixtures, and PhoenixTest for settings/callback journeys. Cover every C case; no numerical coverage threshold is required. Inspect running desktop/mobile UI and record sanitized real-provider results separately.

**Always:** Preserve existing app access/session protections, keep credentials server-side and encrypted, minimize provider data, use verified HTTPS, run relevant checks before commits, and report verification gaps.

**Approved:** One singleton connection resource and its migration/snapshot, minimal callback/settings routes, and credential configuration using existing dependencies.

**Ask first:** New dependencies, extra permissions/data, account switching, changed deployment exposure, broader credential frameworks, or additional persistence.

**Never:** Commit/log credentials or callback codes, expose provider tokens to clients, collect Yoto passwords, weaken checks/TLS, or make this capability depend on delivery.

## Open implementation gates and references

Confirm the registered public client and reachable callback on the private deployment. Verify actual token/grant response behavior with permission; do not treat an unverified example as observed behavior.

Source policies and guides: [[backend/AGENTS.md]], [[backend/README.md]], [[docs/vendor/yoto/authentication/browser-auth.md]], [[docs/vendor/yoto/authentication/headless-cli-auth.md]], [[docs/vendor/yoto/authentication/scopes.md]], and [[docs/vendor/yoto/get-started/data-privacy.md]]. The vendor cache is read-only.
