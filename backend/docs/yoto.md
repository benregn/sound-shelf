# Yoto provider contract

Contract facts for the v0.1 MYO delivery integration, recorded from the vendored
yoto.dev snapshot in `docs/vendor/yoto/` (fetched 2026-11-06, read-only) per
issue #165 and the approved spec `specs/yoto-delivery.md`. No live provider,
account, or portal verification has been performed.

Tags:

- **[doc]** — documented in the cached sources cited
- **[conflict]** — cached sources disagree; see Conflicts
- **[policy]** — SoundShelf proposed policy from the spec, not provider fact
- **[unverified]** — only the operator's live account/service can confirm

Citations use `vendor:` for `docs/vendor/yoto/` and jq paths into
`vendor:openapi.json`.

## Hosts

- `https://login.yotoplay.com` — `/authorize` and `/oauth/token` (per-path
  `servers`). [doc] `vendor:openapi.json` `.paths."/authorize"`, `.paths."/oauth/token"`
- `https://api.yotoplay.com` — all API operations (per-path `servers`). [doc]
- `https://dashboard.yoto.dev/` — developer portal for client/callback
  registration. [doc] `vendor:get-started/start-here.md`,
  `vendor:authentication/headless-cli-auth.md`

## Token

Authorization request — `GET https://login.yotoplay.com/authorize`
[doc] `vendor:openapi.json` `.paths."/authorize".get`,
`vendor:authentication/browser-auth.md`:

- Query params: `audience`=`https://api.yotoplay.com`, `scope`,
  `response_type`=`code`, `client_id`, `redirect_uri`, `code_challenge`,
  `code_challenge_method`=`S256`; OpenAPI also lists `state`, `nonce`,
  `prompt`, `max_age`. Responses 302/400.
- Requested scopes: `user:content:manage offline_access`
  (`user:content:manage` includes `user:content:view` and `user:icons:manage`;
  `offline_access` yields refresh tokens). [doc] `vendor:authentication/scopes.md`
- The guide examples omit `state`. [policy] The spec requires an unpredictable
  session-bound `state`; do not copy the omission.

Token exchange/refresh — `POST https://login.yotoplay.com/oauth/token`,
`application/x-www-form-urlencoded`
[doc] `vendor:openapi.json` `.paths."/oauth/token".post`,
`vendor:authentication/headless-cli-auth.md`:

- `grant_type=authorization_code`: `client_id`, `code`, `redirect_uri`
  (required per schema) + `code_verifier`; `client_secret` documented
  "Optional for public clients".
- `grant_type=refresh_token`: `client_id`, `refresh_token` (required);
  optional `scope`.
- Third grant `urn:ietf:params:oauth:grant-type:device_code` exists but the
  device-code flow is deprecated. [doc] `vendor:authentication/device-code-migration.md`
- Responses: 200/400/401. 200 body fields: `access_token` (required),
  `token_type`=`Bearer` (required), `expires_in` seconds (required),
  `refresh_token`, `scope`, `id_token`, `expires_at`.
- Access token is a JWT with `exp` (seconds); guides refresh ~30 s early.
  [doc] `vendor:authentication/headless-cli-auth.md`
- Refresh tokens are single-use and rotating: each refresh returns a new pair
  and invalidates the old refresh token. [doc] same file. [policy] Serialize
  refresh use; an ambiguous result requires reconnection, not reuse.

## Checksum upload

`GET https://api.yotoplay.com/media/transcode/audio/uploadUrl`, required scope
`user:content:manage`
[doc] `vendor:openapi.json` `.paths."/media/transcode/audio/uploadUrl".get`:

- Query: `sha256` — SHA256 of the source file, used server-side for an
  existence check; `filename` — optional. Neither is flagged `required`.
- 200 body `{upload: {uploadId, uploadUrl}}`; `uploadUrl` is `nullable`:
  `null` when a file matching the checksum already exists in Yoto's store —
  reuse `uploadId` without a PUT (documented checksum reuse).
- Example `uploadUrl` is an S3 presigned PUT (`x-id=PutObject`,
  `X-Amz-Expires=900`, host `yoto-media-api-test-uploads.s3.eu-west-2.amazonaws.com`).
- The SDK signature `getUploadUrlForTranscode(sha256, filename)` agrees with
  the OpenAPI parameters. [doc] `vendor:github/yoto-sdk-README.md`
- [conflict] The upload guide calls this endpoint with no query parameters.
  [doc] `vendor:myo/uploading-to-cards.md`

File upload — `PUT <uploadUrl>` with the file bytes and `Content-Type`
matching the file's media type. [doc] `vendor:myo/uploading-to-cards.md`
No Authorization header is documented on the PUT. [policy] Never forward the
Yoto bearer token to the signed host.

## Transcode

`GET https://api.yotoplay.com/media/upload/{uploadId}/transcoded?loudnorm=false`
[doc] `vendor:myo/uploading-to-cards.md` — **this path is absent from the
cached OpenAPI** (verified `jq '.paths | keys'`); its response shape is
guide-documented only:

- Completion signal: `transcode.transcodedSha256` present.
- Media info: `transcode.transcodedInfo` with `duration`, `fileSize`,
  `channels`, `format`, `metadata.title`.
- The guide polls every 500 ms for 30 attempts. [policy] Bounded backoff with
  a finite total deadline instead; respect `Retry-After`.

Transcode output [doc] `vendor:openapi.json` `.tags[6].description` (Media
tag): MP4 container, AAC `libfdk_aac`, 128 Kbps; supported sample rates
11025/22050/44100/48000 Hz (others resampled to 44100); channels preserved.
Upload ceiling: an "arbitrary" 1 GB file-size limit; large transcodes can
time out or corrupt.

## Cover

`POST https://api.yotoplay.com/media/coverImage/user/me/upload?autoconvert=true&coverType=default`,
required scope `user:content:manage`
[doc] `vendor:openapi.json` `.paths."/media/coverImage/user/me/upload".post`,
`vendor:myo/uploading-cover-images.md`:

- Body: raw image bytes with an image `Content-Type`; alternative `imageUrl`
  query parameter (unused — the spec uploads saved bytes only). Optional
  `filename` param.
- `coverType` → dimensions table: default/activities/music/sfx/stories
  1011×638, `myo` 400×520, podcast/radio 600×600.
- 200 body `{coverImage: {mediaId, mediaUrl}}`; use `mediaUrl` as
  `metadata.cover.imageL` on create. Example mediaUrl host
  `card-content.aws.fooropa.com` is a serving host, not an upload target.
- Errors: 400 (missing body and `imageUrl`), 403 (media-account access
  denied), body `{error: {code, message}}`.

## Create

`POST https://api.yotoplay.com/content`, required scope `user:content:manage`
[doc] `vendor:openapi.json` `.paths."/content".post`,
`vendor:reference/card-content-schema.md`, `vendor:myo/how-playlists-work.md`:

- Absent `cardId` creates; present `cardId` updates (overwrites). v0.1 sends
  no `cardId`. `cardId` format `^[a-zA-Z0-9]+$`, exactly 5 characters.
- Request (v0.1 subset): `title` (required, 1–140 chars);
  `content.chapters` (required, ≥1); `metadata.media.{duration,fileSize}`;
  `metadata.cover.imageL`.
- Chapter: `key`, `title`, `tracks` (required); examples also send
  `overlayLabel`, `duration`, `fileSize`, `display.icon16x16`.
- Track: `key`, `title`, `trackUrl`=`yoto:#<transcodedSha256>`,
  `type`=`audio`, `format`, `duration`, `fileSize`, `overlayLabel`;
  `channels` documented as enum `stereo|mono`; `uid`, `display` appear in
  examples. `format` enum: mp3, aac, alac, flac, pcm_s16le, opus, ogg,
  x-m4a, wav, aiff, mpeg, or empty string.
- 200 body `{card: {_id, cardId, content, createdAt, metadata, title,
  updatedAt, userId}}`. 400 body `{error: {code, message}}` (example:
  deleted card cannot be restored).
- For later milestones only: `GET /content/mine` lists cards whose `content`
  omits `chapters` in the OpenAPI example; `GET /content/{cardId}` returns
  the full `card` including `chapters`. [doc]

## Schema/example conflicts

1. `channels`: `how-playlists-work.md` examples use the number `2`; its own
   zod schema, `card-content-schema.md`, and the OpenAPI create example use
   the enum `stereo|mono`. [policy] Use the transcode-returned channel
   representation; confirm on first real delivery.
2. Upload URL request: the guide omits the `sha256`/`filename` parameters
   that the OpenAPI and SDK document; checksum reuse depends on `sha256`.
3. Chapter `defaultTrackDisplay`, `defaultTrackAmbient`, `display`: required
   in `card-content-schema.md`; optional/nullable in the playlists zod
   schema; `null`/absent in OpenAPI and guide examples.
4. Track `uid`, `display`: required in `card-content-schema.md`;
   optional/empty/absent in the zod schema and examples.
5. Track `overlayLabel`: optional in `card-content-schema.md`; required in
   the zod schema; `""`/`"1"` in examples.
6. `metadata.media.readableFileSize`: sent by the upload guide; absent from
   the `Media` schema (only `duration`, `fileSize`).
7. Transcode poll path documented only in the guide; no OpenAPI operation
   covers `/media/upload/{uploadId}/transcoded` or its response fields.
8. The OpenAPI `/content` body schema declares no `required` array — all
   requiredness above derives from the schema guide and examples.
9. `coverType=default` (spec choice) targets 1011×638; a `myo` 400×520
   option exists. Keep `default` per spec; change only with approval.

## Strict runtime/byte policy

[policy] From the approved spec:

- Duration: finite positive, **strictly less than 3,600 s**; exactly 3,600 s
  is ineligible; decide on the unrounded FFprobe value.
- Bytes: conservative ceiling of **100,000,000 bytes** for both the source
  upload and the transcoded track; unknown size/duration is ineligible.
- Basis: MYO support limits (support.yotoplay.com article cited in the spec,
  consulted 2026-11-06; not part of the vendored cache) — 100 MB and 60 min
  per track, 100 tracks and 500 MB / 5 h per card. The provider's 1 GB
  upload ceiling is looser, so the MYO limits govern. [unverified] Whether
  the provider's "MB" means 10^6 or 2^20 bytes.
- Shape: v0.1 sends exactly one chapter with one `audio` track.

## Candidate upload hosts

- Only documented example host:
  `yoto-media-api-test-uploads.s3.eu-west-2.amazonaws.com` (S3 presigned PUT,
  eu-west-2). The name contains "test" — [unverified] whether production
  returns this host, a sibling bucket, or a CDN hostname.
- [policy] Signed-URL destination policy: HTTPS only, port 443, no userinfo,
  no redirects, hostname must match an approved allowlist confirmed on the
  first real `uploadUrl` response, and never forward the bearer token. A
  different host stops delivery for approval.

## Callback registration prerequisites

- A **public client** must exist in the developer portal
  (`https://dashboard.yoto.dev/`), yielding the `client_id` used by
  authorize/token calls. [doc] `vendor:authentication/headless-cli-auth.md`,
  `vendor:get-started/start-here.md`
- The exact `redirect_uri` must be registered with that client; wildcard
  entries (e.g. `https://*.netlify.app/api/auth/callback/yoto`) are
  documented as allowed. [doc] `vendor:authentication/headless-cli-auth.md`
- Unverified apps show a consent-screen warning and the developer email;
  users can still grant access after explicitly accepting.
  [doc] `vendor:get-started/verification-status.md`
- [unverified] The actual client ID and registered callback for the private
  SoundShelf deployment — an implementation gate.

## Permission gates for real operations

This document required none of these. Per the spec's "Ask first"/"Never"
boundaries and issue #165, each of the following needs **separate explicit
operator approval** before it happens, and none occurred here:

- Real browser consent/login against the operator's Yoto account.
- Real token exchange or refresh using that account.
- Real `uploadUrl` requests, PUT uploads, transcode polls on real uploads,
  cover uploads, or `POST /content` creates.
- Any developer-portal change: client registration, callback registration,
  or verification submission.
- First-real-delivery verification gates (spec): registered client/callback
  config on the private deployment, signed-upload hostname policy, MYO
  byte-limit interpretation, actual transcode response/channel
  representation/accepted source formats/minimal playlist payload.
- Never regardless of approval: committing credentials or signed URLs,
  logging secrets/codes/verifiers, client-supplied paths, automatic
  delivery, playlist overwrite in v0.1, blind retry of uncertain creates,
  master modification.

## Unverified account facts

Not established by the cache; confirm during the first approved real
operations:

- Registered public-client ID and exact registered redirect URI.
- App verification status (consent-warning presence).
- Production signed-upload hostname(s) and URL TTL (example shows
  `X-Amz-Expires=900` ≈ 15 min).
- Live transcode response fields (`transcodedSha256`,
  `transcodedInfo.{duration,fileSize,channels,format,metadata.title}`),
  `loudnorm` effect, and accepted source formats.
- Provider byte-limit interpretation, live create-response shape, and
  rate-limit/`Retry-After` behavior — the ToS reserves unilateral limits.
  [doc] `vendor:reference/terms-and-conditions.md`
