# ADR-0001: Keep Yoto authorization attempts server-side

## Status

Accepted.

## Date

2026-11-25

## Context

SoundShelf connects one Yoto account for a privately hosted installation. Authorization codes are single-use, the browser session is signed rather than encrypted, and callback URLs and provider errors can contain sensitive data. The settings page must show connection status without decrypting credentials or contacting Yoto.

This record consolidates design rationale previously embedded in the connection flow, attempt store, token client, controller, settings page, configuration, and tests. It records the current design, not a new behavior change.

## Decision

### Separate the browser boundary from the connection flow

`YotoAuthController` owns sessions, CSRF, redirects, security headers, and flash messages. `ConnectFlow` validates configuration, manages attempts, classifies outcomes, exchanges codes, and calls the Yoto domain's guarded save action. Outcomes crossing back to the controller are bounded atoms, never provider bodies, credentials, or Ash error details.

Use a normal CSRF-protected HTTP POST for Connect because success navigates the browser to the provider. GET cannot initiate authorization. Use the configured callback URI verbatim in both OAuth requests rather than deriving it from request headers. Its path must match the web layer's verified callback route; the settings page uses the same check to avoid offering an action that cannot work.

### Keep pending attempts out of the signed session

Generate independent random binding, state, and PKCE verifier values. Store only the opaque binding in the browser session. The state travels in the authorization URL and callback; the verifier remains server-side until the server sends it to the token endpoint.

Keep attempts in a supervised in-memory map with a five-minute default lifetime measured using monotonic time. Restarting the application invalidates pending attempts, requiring the operator to start Connect again; persisted credentials are unaffected. Expired entries are pruned when the store is touched rather than by a separate sweeper. This avoids another process for the expected volume of a private installation, but idle expired entries remain in memory until the next store operation. Tests can override the lifetime on each write to expire attempts without sleeping.

Atomically consume an attempt only when both session binding and state match. A mismatch must not destroy a legitimate attempt. Consume a matching attempt before classifying its outcome so denial, malformed results, and failed exchanges cannot be replayed. Any `error` key prevents a code exchange, including list/map-shaped errors. Starting Connect again drops that session's previous attempt.

### Exchange once and validate confirmed grants

Use the public client ID and S256 PKCE proof without a client secret. Retain the HTTP client's verified TLS defaults. Disable redirects and retries: a lost response does not make a single-use code safe to submit again, and redirects must not forward the exchange elsewhere.

Accept only a successful JSON object containing usable access/refresh tokens, Bearer token type, bounded positive `expires_in`, and an explicit `scope` confirming every required grant. Never assume requested grants were granted or trust a provider-supplied absolute `expires_at`. A shared required-grant list drives both the request and persistence validation. The one-year expiry ceiling rejects implausible provider values and prevents calendar overflow; token strings exclude whitespace and control characters so stored values can be used in HTTP headers.

Revalidate configuration at callback time because it may have changed since initiation. After the exchange, check vault readiness before saving to reject predictable encryption failures with bounded feedback. This gate does not eliminate races. The domain's transactional replacement protects the previous credential tuple; infrastructure exceptions still crash the request under the project's [error-handling policy](../elixir-error-handling.md). The controller's vault-refusal test covers the pre-save gate, not a failing save transaction; resource-level tests cover rollback.

Token refresh remains outside this authorization-code client. The approved consumer contract assigns refresh to the single `yoto` queue consumer, but the current implementation does not enforce that boundary: the audiobook-page append picker, append acceptance, and shell append recovery can call `AccessToken.fetch/0` outside the queue, while delivery/append workers call it inside the queue. Those outside callers can refresh the single-use token concurrently with queue work or each other. This is an implementation/contract mismatch, not an approved relaxation; serial queue execution is not a refresh-serialization guarantee.

### Minimize browser and log exposure

Send the authorization URL only in the Location header of an empty-body redirect; Phoenix's ordinary redirect helper would duplicate it in HTML. Clear the session binding only after a matching callback consumes its attempt. Redirect every callback outcome to the clean settings URL with fixed feedback, `no-store`, and `no-referrer`, rather than retaining callback parameters or provider descriptions. Filter signed media URLs, OAuth secrets, and uncontrolled provider text from request logs while retaining Phoenix's default password/secret filters.

Render settings from configuration availability and persisted metadata, never a decrypt, live credential check, or provider request. Token expiry alone does not mean reconnection is required. Invalid configuration or a read error means Unavailable; otherwise the stored row and reconnection flag determine Disconnected, Connected, or Reconnect required. Offer Connect/Reconnect only where appropriate and render callback feedback through the ordinary flash treatment.

### Exercise external boundaries with synthetic data

Controller tests drive the endpoint with real session cookies and CSRF checks, inject process-local HTTP plugs, and use canaries to check that secrets do not appear in browser output or logs. Settings tests use PhoenixTest and seed metadata through domain actions; the controller suite owns HTTP exchange coverage.

Development and test configuration accept explicit `SOUND_SHELF_YOTO_DEV_AUTHORIZE_URL` and `SOUND_SHELF_YOTO_DEV_TOKEN_URL` environment variables for manual browser checks without a real Yoto account. Automated exchanges use injected plugs instead. `Provider` reads application overrides only when compiled in development or test; production compilation always uses the fixed Yoto authorize and token URLs even if endpoint overrides are configured. The guarantee is build-time: the release must be compiled with `MIX_ENV=prod`, as the Dockerfile does before `mix compile` and `mix release`; a development-compiled artifact keeps development override behavior even when started with `MIX_ENV=prod`.

## Alternatives considered

- **Store the verifier in the signed cookie:** rejected because signing does not conceal it.
- **Persist pending attempts or run a sweeper:** not chosen for short-lived attempts at private-installation volume; restart invalidation and lazy cleanup are accepted limits.
- **Retry code exchanges:** rejected because the provider may already have consumed the code.
- **Use LiveView events to initiate Connect:** not chosen because the result is an external browser navigation.
- **Decrypt credentials or call the provider on settings reads:** rejected because status should remain a local metadata read, not a credential-use operation.

## Consequences

Pending attempts cannot survive a restart, and an uncertain exchange requires a new Connect. Provider errors are deliberately less detailed to the operator. The vault check reduces predictable failures but does not turn infrastructure exceptions into recoverable errors. Manual provider overrides remain available in development and test; production ignores them.
