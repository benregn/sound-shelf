# Spec: Extension-approved audiobook import

- Module id: `extension-import`
- Status: Approved by the user
- Depends on: `audiobook-backend`
- Initiative: [SPEC.md](SPEC.md)

## Objective

Extend the existing helsbib.dk extraction popup so the user can review/edit metadata, explicitly approve an HLS import, and learn whether the backend accepted it. The backend continues independently; progress, failures, retries, and downloads belong to the web library.

The explicit approval and configured backend submission flow described here is implemented. [extension/docs/verification.md](extension/docs/verification.md) records controlled coverage, partial installed-extension acceptance evidence, and remaining live gaps; it does not establish that every installed-toolbar or processing check is complete. Availability of status/retry APIs does not add extension polling, retry controls, or a progress dashboard to this scope.

## Tech stack and existing contract

Retain WXT, Svelte 5, TypeScript, pnpm, and existing Vitest/jsdom tooling. Reuse the current extraction/content-message boundary and keep the established extraction safeguards and Copy URL workflow.

The existing [extraction spec](extension/SPEC.md) owns supported source domains, player activation, UUID validation, timeouts, missing-metadata extraction behavior, cancellation/staleness, and clipboard behavior. This capability adds source-page and optional cover-URL extraction, removes the suggested filename, and keeps the playlist URL hidden in the popup. Network access is permitted only for explicit approved backend submission and the minimal backend-origin configuration/permissions needed for it. Extension-side playlist/media fetching, stream checks, and downloading remain prohibited.

Consume the [backend HTTP contract](SPEC-audiobook-backend.md#extension-http-boundary) using AshJsonApi's native JSON:API conventions: resource type `audiobooks`, snake_case fields inside `data.attributes`, identity in `data.id`, and top-level `errors` with field pointers. Retain the required request header, private LAN/Tailscale access boundary, relative `data.attributes.web_path`, and non-idempotent creation semantics. Do not invent a second import API or retain the superseded plain-JSON/202-only contract.

## Features and user flow

1. Opening the popup extracts the current book using the existing workflow. Do not submit automatically on extraction, popup opening, field editing, or reopening.
2. Review and approval happen inside the popup. Show editable title, author, series, source-page URL, and optional cover URL together; do not hide fields in an expandable section. Prefill reliable extracted metadata; combine the existing series name/number into editable text without inventing author/series records. Preserve the actual book-details URL rather than confusing it with the playlist URL. Extract the current book's cover URL when unambiguously identifiable in the page; leave it blank when missing or ambiguous, and allow the user to edit or clear it. Do not fetch the image to validate it.
3. Title and author are required for import approval. Missing metadata still permits extraction/copying, but submission stays unavailable until corrected. Series and artwork remain optional.
4. Make **Import** the clearly dominant primary action. Keep **Copy URL** as a small secondary button; it need not sit beside Import. Do not display the playlist URL or a suggested filename. Copy URL still copies the exact extracted playlist URL, including when required metadata is missing. On clipboard failure, preserve the result and allow another explicit copy attempt without revealing the playlist URL.
5. An explicit Import action submits the extracted playlist URL and edited metadata once. Disable repeated activation while pending. Do not send a suggested filename, destination path, or other storage instruction.
6. Only a valid HTTP 201 JSON:API creation response displays acceptance, identifies the accepted item by `data.id`, and offers the link from `data.attributes.web_path`. Check resource type `audiobooks`, valid identity/state, and the same-origin item path. Keep the popup open, show **Import accepted**, and offer **Open in Sound Shelf** without opening it automatically. Disable further submission for that popup session after acceptance. HTTP 201 means durable import acceptance, not completed downloading or processing.
7. Backend validation/rejection, backend unavailability, malformed responses, and unknown acceptance are distinct from extraction errors. Preserve editable fields for correction while the popup remains open.
8. Closing the popup must not cancel an already accepted import. Reopening is a fresh extraction and must not replay a previous submission. No persistent submission history or background progress dashboard is required.

## Configuration, permissions, and request safety

Use one explicitly configured backend base origin, supplied through local/build-time extension configuration; do not add a general settings/history feature. Document the configuration key and build/reload procedure during implementation. Follow the backend's approved minimal request-protection contract, whose backend enforcement gap is recorded there: do not add an origin allowlist or CORS framework unless installed-extension verification proves CORS necessary; then permit only that exact extension origin and document the configuration. Permit the configured trusted local development endpoint for development verification without treating it as an allowed remote media destination.

The extension connects to a configured trusted private backend origin. The backend's own [ordinary HTTPS URL validation](SPEC-audiobook-backend.md#security-and-resource-limits) applies to the media URLs the backend fetches.

Add only the host permissions needed for that backend origin and retain the existing source-page permission model. Perform the backend fetch from a trusted extension context, never by handing privileged request capability to arbitrary content scripts or visited websites. Include `Content-Type: application/vnd.api+json`, `Accept: application/vnd.api+json`, and `X-Sound-Shelf-Client: extension`; submit the reviewed fields in `data.attributes` with `data.type: "audiobooks"` and validate the response shape before displaying success. Keep the current private-network and browser-request protection boundary; do not add API credentials or accounts.

A successful response's `data.attributes.web_path` must resolve within the configured backend origin and identify the accepted `data.id`. Do not navigate to an arbitrary absolute URL supplied by untrusted data. Do not forward cookies, credentials, or authorization from the audiobook site.

The submission has no advertised idempotency protection. Never automatically retry a request after timeout, popup interruption, or connection loss. Where acceptance is uncertain, say so and offer the configured web-library link for checking before another approval. A failed connection is not proof that no import was created.

Use a finite request timeout and safe error messages. Do not log signed playlist/cover URLs, session data, or raw sensitive backend errors. Render metadata as text and keep buttons/feedback keyboard- and assistive-technology-accessible.

## Testing strategy and acceptance criteria

Use the existing Vitest/jsdom setup, deterministic mocked backend responses, and existing extraction regression tests. Match backend contract fixtures exactly; isolated mocks do not replace the real installed-extension integration check.

Automated coverage is required for each case:

1. **E1 — Approval gate:** Extraction/opening/editing alone never submits. All five metadata fields are visible and editable without expanding a section; the playlist URL and filename are absent from the popup. Missing title/author blocks import but not valid extraction/copy. User edits determine the submitted metadata, with source/playlist URLs kept distinct and no suggested filename/path sent.
2. **E2 — Submission:** One approval issues the protected JSON:API request with the specified media type, resource type, and attribute envelope to the configured backend, repeated activation is disabled while pending, and no content-script message can authorize arbitrary fetches or destinations.
3. **E3 — Acceptance:** Only a valid 201 JSON:API response with the expected resource type, identity, state, and relative web path shows **Import accepted** and the same-origin **Open in Sound Shelf** link. The popup stays open, no navigation happens automatically, and further submission is disabled for that popup session. Success does not imply ready/completed audio. Malformed/unexpected responses cannot show false success.
4. **E4 — Errors and uncertainty:** Native JSON:API `errors`, including field `source.pointer` values, map to actionable validation feedback. Forbidden/configuration failure, unavailable backend, timeout, and unknown acceptance remain distinct. Editable data survives local rejection; uncertain requests are never automatically replayed and direct the user to check the web library, not an API list endpoint.
5. **E5 — Lifetime:** An accepted import remains backend-owned when the popup/browser closes. Reopening does not replay an old approval; no persistent history/background progress feature is introduced.
6. **E6 — Safety and accessibility:** Untrusted text/links/responses cannot inject HTML or navigate outside the configured backend. Permissions are constrained and the required request-header integration works. Import is the prominent primary action; Copy URL is a small secondary button. Controls and feedback remain accessible with long metadata/URLs.
7. **E7 — Regression:** Existing supported-page extraction, ambiguity/staleness protection, timeout/cancellation, missing optional metadata, and production build checks continue to pass. Copy URL copies the exact hidden playlist URL and reports success only after the write succeeds; failure preserves the result and permits another explicit copy attempt. No extension-side media requests occur.
8. **E8 — Source and cover extraction:** The source-page URL identifies the current book-details page. An unambiguous cover URL from that book's page is prefilled; missing, malformed, or ambiguous cover data leaves the optional field blank without failing extraction or blocking import. Edited or cleared cover values determine the submission. Cover extraction stays bound to the current material, makes no image request, and does not broaden supported source domains.

Also verify the installed Chrome extension on a representative helsbib.dk page with permission to use the signed-in session: check source/cover extraction, review/edit the visible fields, explicitly submit to the real backend, inspect the protected request/response, and confirm the popup stays open with acceptance feedback and a working item link. Confirm no automatic navigation or further submission after acceptance, close the popup, find the same item in the web library, and confirm processing continues. Check the primary/secondary button hierarchy, console/network failures, keyboard operation, and Copy URL regression. Do not save private session data or signed URLs as fixtures.

## Boundaries

- **Always:** Follow [initiative boundaries](SPEC.md#boundaries), preserve extraction safeguards, require explicit approval, validate responses, and distinguish accepted/ready/unknown outcomes.
- **Ask first:** Add source domains, scraping requirements beyond the approved source-page/cover extraction, persistent settings/history, unplanned dependencies/permissions, auto-retry/idempotency infrastructure, or destination integrations.
- **Never:** Fetch audiobook media/playlists, forward source sessions, submit before approval, auto-replay uncertain requests, loosen backend CORS globally, or claim acceptance means a finished master.
