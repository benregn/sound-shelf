# Spec: Extension-approved audiobook import

- Module id: `extension-import`
- Status: Approved by the user
- Depends on: `audiobook-backend`
- Initiative: [SPEC.md](SPEC.md)

## Objective

Extend the existing helsbib.dk extraction popup so the user can review/edit metadata, explicitly approve an HLS import, and learn whether the backend accepted it. The backend continues independently; progress, failures, retries, and downloads belong to the web library.

## Tech stack and existing contract

Retain WXT, Svelte 5, TypeScript, pnpm, and existing Vitest/jsdom tooling. Reuse the current extraction/content-message boundary and keep the established extraction safeguards and Copy URL workflow.

The existing [extraction spec](extension/SPEC.md) remains authoritative for supported source domains, player activation, UUID validation, timeouts, missing-metadata extraction behavior, cancellation/staleness, and clipboard behavior. This module supersedes its no-network boundary only for explicit approved backend submission and the minimal backend-origin configuration/permissions needed for that submission. It does not permit extension-side playlist/media fetching, stream checks, or downloading.

Consume the [backend HTTP contract](SPEC-audiobook-backend.md#extension-http-boundary), including its snake_case fields, structured errors, required request header, protected origins, relative `web_path`, and non-idempotent creation semantics. Do not invent a second import API.

## Features and user flow

1. Opening the popup extracts the current book using the existing workflow. Do not submit automatically on extraction, popup opening, field editing, or reopening.
2. Display the extracted playlist URL and editable title, author, series, source-details URL, and optional cover URL. Prefill reliable extracted metadata; combine the existing series name/number into editable text without inventing author/series records. Preserve the actual book-details URL rather than confusing it with the playlist URL.
3. Title and author are required for import approval. Missing metadata still permits extraction/copying, but submission stays unavailable until corrected. Optional artwork may remain blank; no new cover-scraping requirement is introduced.
4. An explicit Import action submits the reviewed playlist URL and edited metadata once. Disable repeated activation while pending. The current `.ts` filename suggestion is not an import/storage instruction and must not be sent as a destination filename.
5. Only a valid committed-acceptance response displays success, identifies the accepted item, and offers a link to the web item. Never label acceptance as completed downloading or processing.
6. Backend validation/rejection, backend unavailability, malformed responses, and unknown acceptance are distinct from extraction errors. Preserve editable fields for correction while the popup remains open.
7. Closing the popup must not cancel an already accepted import. Reopening is a fresh extraction and must not replay a previous submission. No persistent submission history or background progress dashboard is required.

## Configuration, permissions, and request safety

Use one explicitly configured backend base origin, supplied through local/build-time extension configuration; do not add a general settings/history feature. Document the configuration key, build/reload procedure, and matching backend extension-origin configuration during implementation. Permit the configured trusted local development endpoint for development verification without treating it as an allowed remote media destination.

The backend application origin is deliberately a private/Tailscale endpoint; the public-HTTPS media-fetch policy restricts URLs fetched by the backend, not the extension's connection to the trusted backend. Do not confuse these two boundaries.

Add only the host permissions needed for that backend origin and retain the existing source-page permission model. Perform the backend fetch from a trusted extension context, never by handing privileged request capability to arbitrary content scripts or visited websites. Include `Content-Type: application/json` and `X-Sound-Shelf-Client: extension`; validate the response shape before displaying success.

A successful response's `web_path` must resolve within the configured backend origin and identify the accepted item. Do not navigate to an arbitrary absolute URL supplied by untrusted data. Do not forward cookies, credentials, or authorization from the audiobook site.

The submission has no advertised idempotency protection. Never automatically retry a request after timeout, popup interruption, or connection loss. Where acceptance is uncertain, say so and offer the configured web-library link for checking before another approval. A failed connection is not proof that no import was created.

Use a finite request timeout and safe error messages. Do not log signed playlist/cover URLs, session data, or raw sensitive backend errors. Render metadata as text and keep buttons/feedback keyboard- and assistive-technology-accessible.

## Commands

Run from the repository root:

```sh
pnpm --dir extension dev
pnpm --dir extension check
pnpm --dir extension exec vitest run
pnpm --dir extension build
```

For integrated browser verification, also run `(cd backend && mix phx.server)` with its configured database and media executables. Configure the extension's backend origin and matching backend request protections before testing submission. Do not weaken checks to work around a configuration mismatch.

## Project structure

- `extension/src/entrypoints/popup/App.svelte` and `app.css`: Existing popup, editable review, submission state, and acceptance/error feedback.
- `extension/src/lib/`: A narrowly scoped typed backend client/response parser and tests, reusing existing metadata types where appropriate rather than changing extraction semantics.
- `extension/src/entrypoints/`: Existing content/background boundaries; add only the trusted request handling needed by the chosen WXT architecture.
- `extension/wxt.config.ts`: Minimum backend host permission/configuration.
- Colocated `*.test.ts`: Vitest/jsdom contracts and popup/submission interaction tests.
- `extension/README.md`: Local backend configuration and installed-Chrome verification instructions when implemented.

Generated `.wxt/` and `.output/` stay generated. Keep dependencies/build configuration inside `extension/`.

## Code style

Follow the existing strict TypeScript style, Svelte conventions, and formatter/linter configuration. Use explicit loading/success/error states and parse unknown messages/responses before use. Keep network handling out of metadata extraction helpers.

Existing type style:

```ts
export interface AudiobookMetadata {
  readonly title: string | null;
  readonly author: string | null;
  readonly series: AudiobookSeries | null;
}
```

Keep the extraction model distinct from the approved API input: a nullable extracted title is valid extraction data, not a valid approved import. Do not use assertions to hide that distinction.

## Testing strategy and acceptance criteria

Use the existing Vitest/jsdom setup, deterministic mocked backend responses, and existing extraction regression tests. Match backend contract fixtures exactly; isolated mocks do not replace the real installed-extension integration check.

Automated coverage is required for each case:

1. **E1 — Approval gate:** Extraction/opening/editing alone never submits. Missing title/author blocks import but not valid extraction/copy. User edits determine the submitted metadata, with source/playlist URLs kept distinct and no suggested filename/path sent.
2. **E2 — Submission:** One approval issues the protected JSON request to the configured backend, repeated activation is disabled while pending, and no content-script message can authorize arbitrary fetches or destinations.
3. **E3 — Acceptance:** Only a valid 202 response with the expected data shows accepted feedback and a same-origin item link; success does not imply ready/completed audio. Malformed/unexpected responses cannot show false success.
4. **E4 — Errors and uncertainty:** Field validation, forbidden/configuration failure, unavailable backend, timeout, and unknown acceptance have actionable feedback. Editable data survives local rejection; uncertain requests are never automatically replayed and direct the user to check the library.
5. **E5 — Lifetime:** An accepted import remains backend-owned when the popup/browser closes. Reopening does not replay an old approval; no persistent history/background progress feature is introduced.
6. **E6 — Safety and accessibility:** Untrusted text/links/responses cannot inject HTML or navigate outside the configured backend. Permissions are constrained; required header/origin integration works; controls and feedback remain accessible with long metadata/URLs.
7. **E7 — Regression:** Existing supported-page extraction, ambiguity/staleness protection, timeout/cancellation, missing optional metadata, Copy URL, and production build checks continue to pass. No extension-side media requests occur.

Also verify the installed Chrome extension on a representative helsbib.dk page with permission to use the signed-in session: review/edit, explicitly submit to the real backend, inspect the protected request/response, close the popup, find the same item in the web library, and confirm processing continues. Check console/network failures, keyboard operation, and Copy URL regression. Do not save private session data or signed URLs as fixtures. No numerical coverage target or deployment/backup verification is required.

## Boundaries

- **Always:** Follow [initiative boundaries](SPEC.md#boundaries), preserve extraction safeguards, require explicit approval, validate responses, and distinguish accepted/ready/unknown outcomes.
- **Ask first:** Add source domains, scraping requirements, persistent settings/history, unplanned dependencies/permissions, auto-retry/idempotency infrastructure, or destination integrations.
- **Never:** Fetch audiobook media/playlists, forward source sessions, submit before approval, auto-replay uncertain requests, loosen backend CORS globally, or claim acceptance means a finished master.

## Open questions

No unresolved product questions. The configured development/production backend origins and extension IDs are environment values to document during implementation, not reasons to add a settings framework or deployment work.
