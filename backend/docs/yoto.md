# Yoto provider contract

Contract facts for SoundShelf's Yoto integration, initially recorded for v0.1
MYO delivery from the vendored yoto.dev snapshot in `docs/vendor/yoto/`
(fetched 2026-11-06, read-only) per issue #165 and the approved spec snapshot. No live provider, account, or portal
verification had been performed when this cache review was written. Since then,
v0.1 received one operator-approved live test-account delivery and append received
a separate provider spike; neither makes the cache live truth. The verification
state and remaining gaps are in [docs/yoto-v0.1-verification.md](../../docs/yoto-v0.1-verification.md)
and [SPEC-yoto-append.md](../../SPEC-yoto-append.md).

Tags:

- **[doc]** — documented in the cached sources cited
- **[conflict]** — cached sources disagree; see Conflicts
- **[policy]** — SoundShelf policy from the approved spec, not provider fact
- **[unverified]** — only the operator's live account/service can confirm

Citations use `vendor:` for `docs/vendor/yoto/` and jq paths into
`vendor:openapi.json`.

**Status note:** passages below about pre-live implementation gates,
first-real-delivery assumptions, permission gates and unverified account facts are
historical context from before the 2026-12-18/19 v0.1 run. Defer to the
verification record for what that run proved and what remains open. The runtime
configuration, delivery behavior and append-recovery procedure below remain
current operations; append recovery has controlled evidence only, not
live-provider proof, and its not-applied resolution is outside the approved
safety contract as noted at the action point. The implemented append action
also remains unreleased for ordinary playlists under the spec's real-provider
release gate: until the required round-trip, preservation, capacity and
stale-target proofs exist, use it only on disposable test-account playlists.

## Runtime Configuration And Token Key

The backend reads `SOUND_SHELF_YOTO_CLIENT_ID`,
`SOUND_SHELF_YOTO_REDIRECT_URI`, and `SOUND_SHELF_YOTO_TOKEN_KEY` in every
environment, under the `SoundShelf.Yoto.Credentials` application namespace.
All unset means Yoto is unavailable. Partial, blank or invalid values fail
closed for Yoto only; they add no startup requirement for imports/downloads.
There is no client secret or separate enable flag.

Use a nonempty client ID without whitespace/control characters and an exact
registered callback URI. SoundShelf accepts HTTPS, or HTTP only on
`127.0.0.1`, `[::1]`, or `localhost`; it rejects userinfo, queries, fragments,
wildcards, whitespace/control characters and backslashes. The original URI
is retained unchanged. Validation does not establish callback registration,
routing or reachability; those are operational registration/deployment facts,
not something configuration validation can prove.

Provision one CSPRNG-generated 32-byte token key, encoded as canonical standard
padded Base64 (44 characters), through the private environment/secret mechanism.
Generate it once, not on startup. Do not use a password, derive it from the
client ID or `SECRET_KEY_BASE`, store it in Postgres, or put it in shell
arguments, logs or source control. Keep it stable across restarts and back it
up securely, with restricted access separate from database backups.

`SoundShelf.Yoto.Vault` is a supervised Cloak vault. Absent/invalid Yoto
configuration starts it without a usable cipher; imports/downloads still boot.
Each credential operation validates current configuration and refuses use if
it differs from the vault's startup configuration. Restart the application
after any configuration change; live key reload/rotation is not supported.
Key loss or replacement makes old ciphertext unreadable and requires reconnecting
Yoto, never resetting the library. Reconnect after changing client registration
too: at-rest encryption does not establish OAuth grant ownership.

AshCloak uses this vault for resource attribute encryption. Cloak owns the
ciphertext format and AES-256-GCM implementation, configured with a fresh random
12-byte IV and a full 16-byte authentication tag. Only the dedicated GCM cipher
is configured; there is no CTR, legacy SSYT or plaintext fallback. The vault
checks canonical Cloak framing and accepts only authenticated binary results.
Its non-bang calls return bounded errors; bang calls required by AshCloak raise
only `SoundShelf.Yoto.CredentialError` with a bounded reason, never input values.
Vault status redacts key-bearing state. Protect host configuration access and
crash dumps separately.

`SoundShelf.Yoto.Connection` persists one connection. A private `slot = 1`
attribute, unique index and `CHECK (slot = 1)` constraint enforce the singleton
in the database; `save_connection` upserts on that identity, replacing the whole
token tuple in one transaction without decrypting the previous tuple. The pair
travels as the AshCloak-generated `tokens` argument — a sensitive constrained
map with required `access_token`/`refresh_token` members — and lands in
`encrypted_tokens`, a private sensitive binary; `require_reconnection` sets the
flag idempotently and a successful save clears it. `connection_status` is an
ordinary singleton read of stored metadata, not a health probe: it returns
`nil` or the row with its id, persisted `reconnect_required` flag and stored
grant names selected. Selecting grants is not inspecting or validating them.
It performs no configuration or vault readiness check and no decrypt — bad or
missing configuration, corrupt ciphertext, a wrong key, incomplete grants and
expiry do not change what it returns; a database failure stays an error rather
than a status. Selection is data minimization,
not an authorization boundary: trusted callers can select or load more through
the ordinary actions. It never returns token material.

Decryption stays explicit and private behind AshCloak's generated `tokens`
calculation: `decrypt_by_default []` means ordinary reads and save results
never decrypt the pair. Trusted code loads it with `Ash.load(record,
:tokens)` and revalidates the decoded value against the declared map
contract (`Ash.Type.apply_constraints`) before use — AshCloak returns
untagged legacy terms without applying the map cast. `on_decrypt` is an
approval hook, not a validator or error handler, and there is no audit
requirement, so it is omitted. One encrypted typed token-pair payload keeps
named access/refresh members together so field swaps cannot mix
ciphertexts. Cloak's fixed AAD does not bind the pair to a purpose; random
IV uniqueness is probabilistic, and encryption does not prevent replay of
an older valid pair. There is no key rotation service.

Development and test keep Ecto's native query logging for
`SoundShelf.Repo`: the default debug level renders SQL and supplied
parameter values. On a successful `save_connection` the token pair is
encrypted before the database write, so its stored parameter is ciphertext;
that is not a general plaintext-exclusion guarantee — raw queries render
any supplied value, including an accepted signed playlist or cover URL,
and error/changeset/stacktrace logging can expose values too (see F5).
Only synthetic URLs and credentials belong in dev/test fixtures and log
captures.
Production sets `log: false` in `config/runtime.exs`, which disables the
default automatic query-log lines; explicit per-query log options can
override it and application logging is unaffected. Nor does the switch
redact `[:sound_shelf, :repo, :query]` telemetry, which still carries raw
params and results to any attached handler; at the documented revision only
timing metrics are emitted and no payload exporter is enabled — any future
exporter must be audited for this channel separately.

Token refresh lives in `SoundShelf.Yoto.AccessToken.fetch/0`, the shared trusted server-side token consumer used by the serial `yoto` worker path and by the audiobook-page append picker, append acceptance, and shell append recovery outside that queue; browser code does not call it. In one uncontended attempt it marks the row reconnect-required, sends the refresh token once, and saves the rotated pair (clearing the mark) before returning the new access token. Any failure leaves the mark unless a competing successful refresh clears it. There is no row lock, replacement guard, or cross-process refresh serialization. Concurrent trusted callers can both read the same unmarked expired connection and send the same refresh token; one caller's successful save can clear the mark before another caller fails, so a failed race does not necessarily leave the mark set. Those outside-queue callers are an implementation mismatch with the single-consumer refresh contract in `SPEC-yoto-connection.md`, not an approved relaxation. Treat that as a credential-invalidation/reconnect risk, not a one-shot guarantee. Reconnect simply replaces the pair.

### Required Security Gates For #167

- F4: use `SoundShelf.Yoto.Vault`, not direct Cloak decrypt/bang calls on stored
  bytes. Upstream `Cloak.MissingCipher` includes ciphertext in its exception
  message; never log or expose the original Cloak exception.
- F5: the vault's bounded exception contract does not cover all of AshCloak.
  Its stored-Base64 decoder uses `Base.decode64!`; its serialization/type-cast
  error paths raise `ArgumentError`. The pinned engine surfaces these — and the
  vault's `CredentialError` — as `Ash.Error.Unknown` whose `errors` head is an
  `Ash.Error.Unknown.UnknownError` carrying the exception's formatted banner
  (the exception struct does not survive the wrap). The status read selects no
  ciphertext and never enters this path; trusted code that loads `tokens`
  meets these raises directly and must not inspect, log or return the original
  error. Verified with synthetic
  canaries on the real load path (ash 3.37.2, ash_cloak 0.5.0): decode-failure
  messages contain `:error`, not the rejected value; untagged payloads return
  raw and are refused by constraint revalidation. Known upstream limitation,
  characterized by test: a rejected `:tokens` argument is echoed verbatim into
  `Ash.Error.Changes.InvalidArgument.value`/`vars` despite `sensitive?` — the
  error goes only to the trusted caller that supplied the pair, so no trust
  boundary is crossed, but raw error values must never be logged from the
  save path. A second upstream residual: authenticated stored bytes that are
  not an Erlang term raise inside `:erlang.binary_to_term/2`, where the
  decrypted bytes appear in the stack frame's arguments — `inspect(error)`
  is clean but `Exception.format/3` and an opt-in Ash tracer's `set_error/2`
  see them. Writing that payload requires the vault key (the map serializer
  cannot produce it), so this bounds error/stacktrace export, not ordinary
  tampering. Do not forward raw exceptions, changesets or decrypted records.
- F6: retain one encrypted typed token-pair payload with named access/refresh
  members and atomic replacement. A shared vault/tag does not authenticate the
  attribute, resource or row identity: two separately cloaked token attributes
  would accept each other's ciphertext. No field-swap protection follows from
  successful GCM authentication. Whole-pair replay remains outside this cipher's
  guarantees. A multi-field design requires a separate binding/security review.

These were #167 acceptance/review requirements during the pre-live implementation sequence. Connection persistence and the settings/refresh slices are now implemented; controlled and live outcomes are traced in the verification record and summarized in [SPEC-yoto-connection.md](../../SPEC-yoto-connection.md).

Library references: [AshCloak setup](https://hexdocs.pm/ash_cloak/0.5.0/getting-started-with-ash-cloak.html)
and [Cloak vault](https://hexdocs.pm/cloak/1.1.4/Cloak.Vault.html).

## Delivery acceptance boundary (#170)

`SoundShelf.Yoto` exposes the internal delivery boundary; none of these actions
performs a remote Yoto call:

- `accept_delivery(audiobook_id)` — the audiobook ID is the only ordinary
  input. A missing, malformed or unknown ID is the fixed `not_found` refusal,
  and an existing delivery is the fixed `duplicate` refusal before current
  master/connection eligibility is considered; the unique index still decides
  concurrent first accepts. Otherwise the action resolves the owned ready
  master through `Library.master_download`, checks the real file size and
  source duration before opening the write transaction, checks the stored
  connection status in that transaction, and commits one `pending` row
  together with one job. Refusals use the fixed bounded reasons `not_found`,
  `not_ready`,
  `master_unavailable`, `invalid_media`, `unknown_duration`,
  `too_large`, `not_connected`, `reconnect_required`, `duplicate`,
  `active_job`, and `job_not_started`.

  `too_long` remains valid in the failure-code constraint so historical
  rows stay readable, but no runtime path produces it any more: it records
  SoundShelf's former 60-minute gate, removed in #240 after first-party
  evidence showed over-hour audio under the byte ceiling working on Yoto's
  own website. Current media validation never refuses duration alone.
- `retry_delivery(delivery)` — atomically requires the persisted row to be
  `failed`, reruns the same eligibility and connection checks, clears the safe
  failure code, moves the same delivery ID back to `pending`, and inserts one
  replacement job in the same transaction. `pending`, `creating`, `delivered`
  and `unknown` rows cannot be retried; any active delivery job, however old,
  blocks retry while terminal or absent job history does not.
- `claim_delivery_creation(delivery)` — the small atomic `pending -> creating`
  claim. It inserts no job and performs no external work. Only the caller that
  wins this transition may create the remote playlist later.
- `get_delivery(id)` — the ordinary read interface.

The delivery row stores only its UUIDv7 ID, audiobook reference, status,
safe failure code, nullable playlist ID/title and timestamps: no connection
reference, credential, checksum, path, upload ID, job ledger or provider
response. Its job is the `SoundShelf.Yoto.DeliveryWorker` job carrying exactly
`%{"delivery_id" => delivery.id}` on queue `yoto` with
`max_attempts: 1`, and is unique for the same worker/delivery across
`available`, `scheduled`, `executing`, `retryable` and `suspended` states with
`period: :infinity`. Oban is configured with queues
`[imports: 1, chapters: 1, yoto: 1, maintenance: 1]`; under the Basic engine
exactly one application instance may consume those queues. The
shared active-job predicate used by the page, ordinary retry and recovery
actions names the same worker, queue, delivery argument and states.

#172 includes the performing worker and the audiobook-page Send control. The
job remains ID-only. `DeliveryWorker` is the thin Oban shell and delegates the
flow to the plain `DeliveryOrchestrator`, so orchestration can be tested
without job mechanics. The orchestrator rereads the delivery, resolves the
owned ready master again through `Library.master_download`, probes the exact
stable view being uploaded for the source-duration rule, hashes and
streams that same view without converting or writing it, obtains a token
through `AccessToken.fetch/0`, uploads or reuses the checksum upload ID,
validates the transcoded media, and only then uses `claim_delivery_creation`
immediately before the single playlist-create POST. It uses
`delivery_for_audiobook` and
the read-only `delivery_eligibility` check for page state. That create-delivery
page state reads stored connection metadata only and never refreshes or decrypts
a credential; the separate append picker/acceptance paths are outside-queue
`AccessToken.fetch/0` callers, as noted above.

Persisted outcomes are deliberate and narrow. Pre-create failures move
`pending` to `failed` with one safe fixed code. A valid create response moves
`creating` to `delivered` with the validated playlist ID and exact submitted
bounded title in the same write. A lost, malformed or otherwise unproven
create response, or a failed local association write after a valid response,
moves `creating` to `unknown` when that guarded write commits. A crash or
unavailable database leaves `creating` intact. `creating` and `unknown` are
never ordinary-retryable, no response is treated as a safe create rejection,
and the create POST is never retried: even a 4xx body is not proof that no
card was written. Only the two operator-confirmed recovery actions in the
runbook below may resolve those states. Acceptance, retry, operator recovery
and terminal rows are announced only after their commit by the resource's Ash
PubSub notifier with an ID-only message. The topic name is exposed through
the `delivery_topic` action. A separate Oban settlement listener emits the
same ID-only invalidation when a delivery job completes or is discarded,
including a crash that sends no worker result notification.

## Marked-chapter delivery and append modes (#241)

Whole book remains the default everywhere: an ordinary Send, an ordinary
whole-book append, existing rows and every action call without an explicit
`segmentation: :marked_chapters` keep the one-chapter behavior unchanged.
The web page exposes separate explicit **Send using marked chapters** and
**Add using marked chapters** controls. Browser events without a mode are
whole-book events; a forged or unknown mode is rejected rather than treated
as an alias for either mode.

Marked mode uses only ordered server-side `ChapterMark.position_ms` values.
At acceptance the action reads them once and persists that exact snapshot in
the row's private `marked_positions_ms` array. Later draft edits do not
rewrite an accepted row. Ordinary retry and confirmed-absence retry
revalidate the stored snapshot itself; they never reread the current draft
or replace it. `nil` means whole book. A non-null malformed list is invalid,
never a whole-book fallback.

Each mark starts `Chapter 1`, `Chapter 2`, and so on. A chapter ends at the
next mark and the last chapter ends at EOF. When the first mark is after
zero, `[0, first_mark)` becomes a separate `Introduction` chapter; the mark
is not moved and the opening audio is not dropped. This delivery rule is
separate from the AAC file-write rule that places the first embedded chapter
at zero. Draft marks on a chapterless master are usable without saving them
to the file. After a chapter save, the stable master must contain exactly
the helper's matching write plan (including the AAC comparison adjustment);
foreign, malformed, partial or extra embedded chapters, and any active or
newly started chapter write/restore, are a conflict. Restore returns to the
ordinary draft path.

The worker transcodes one interval at a time from one stable master inode
into a private temporary `.replace-*` file beside the master. The master is
never renamed, published, normalized again or edited. Metadata, artwork and
embedded chapters are stripped; output keeps the approved codec, sample
rate and channel layout and is strictly decoded before upload. Every part
must be independently playable, have positive duration and be at most
100,000,000 bytes. The whole source may
exceed the whole-master byte ceiling in marked mode, but its duration still
must fit the 18,000-second playlist ceiling and every generated part plus
playlist aggregate must fit the same 100-track / 18,000-second /
500,000,000-byte capacity policy. Capacity counts every occurrence, even
when two parts reuse one transcode URL. Over-capacity create is
`marked_chapters_do_not_fit`; over-capacity append remains `target_full`.
Local preparation failure is `chapter_audio_failed`; empty marks are
`no_chapter_marks`; chapter state disagreement is `chapter_conflict`.

Marked media preparation is serial inside one 40-minute monotonic budget.
Access tokens are fetched through the normal rotate-once `AccessToken`
flow after local encoding/hashing, before authenticated upload/transcode
reads, again for the playlist stage, and again at the final write boundary
when the existing token may have aged. Signed PUTs never carry bearer
credentials. Whole-book media keeps its preexisting token flow.

A marked Send creates one playlist whose chapters correspond one-to-one to
the ordered parts (`01`, `02`, ... chapter keys, one `01` track in each).
A marked append still sends exactly one playlist update and preserves the
freshly read target. Before that write it persists marked evidence:
`claim_digest` for the untouched prefix plus `claim_suffix_count` and
`claim_suffix_digest` for the ordered suffix witness. Whole-book appends
keep the original `claim_chapter_key` / `claim_track_reference` evidence.
The marked witness digests ordered
`[chapter_key, chapter_title, track_key, track_title, track_reference]`
tuples and ignores provider-derived numerics or injected display/default
fields. Verification and recovery split exactly the last
`claim_suffix_count` chapters after proving the untouched prefix digest:
the unchanged target is `not_applied`, the complete exact suffix is
`applied`, and every partial, reordered, extra, title-altered or otherwise
conflicting shape is inconclusive. An inconclusive post-write outcome
remains `unconfirmed`, retains the target hold and is never rewritten.

The controlled implementation contract is not live-provider evidence. The
lowercase-hex source SHA256 encoding and the explicit numeric `1/2` to
`"mono"`/`"stereo"` channel mapping remain controlled assumptions whose live
wire representation was not captured. After the first live attempt exposed the
transcode-polling defect, the implemented rule was amended: only a present
`transcodedSha256` completes a poll; every response without one — including an
unrecognized shape and a 404 while the provider creates the record — stays
pending until the finite deadline. Once the hash is present, malformed or
over-limit media values fail fast. The successful amended-criteria live delivery
proves end-to-end completion of the updated flow, not the actual response shape,
byte-unit interpretation, channel representation, exact create payload, or broad
format support; those remain open in the verification record. Cover upload is
implemented as the #175 slice, with exact live cover identity still unconfirmed.
The exceptional delivery recovery path added in #174 is shell-only and is
documented in the runbook below; it is not a repair UX, sweeper or automated
reconciliation mechanism. Append has its own narrow stranded-row sweep and
read-only recovery, documented below and in [SPEC-yoto-append.md](../../SPEC-yoto-append.md).

## Operations runbook (#174)

This is the setup and exceptional-recovery procedure for the private single-user
deployment. It assumes the release shell is already trusted. Open that shell on
the running deployment with:

```sh
docker compose exec app /app/bin/sound_shelf remote
```

These commands are not routes, LiveView controls, public API operations or
ordinary domain calls. Never pass a delivery/card ID or recovery instruction
from a browser.

### Setup and connection

1. In `https://dashboard.yoto.dev/`, register a **public** client with PKCE.
   Do not switch to a confidential client or invent a client secret. Register
   the exact browser-reachable callback URI of the deployment,
   `https://<host>/settings/yoto/callback` for a deployment or
   `http://localhost:4000/settings/yoto/callback` for a local loopback server.
   HTTPS is required except for supported localhost/loopback HTTP. The URI must
   match exactly, including scheme, host, port and path.
2. The implementation currently requires the scopes `user:content:manage`,
   `user:content:view` and `offline_access`. Connections stored before
   `user:content:view` was added must be reconnected; append reads fail closed
   without it. The approved-scope divergence is documented in
   `SPEC-yoto-connection.md`.
3. Configure exactly these three variables and restart the application after
   changing any of them:

   ```sh
   export SOUND_SHELF_YOTO_CLIENT_ID='<public client id>'
   export SOUND_SHELF_YOTO_REDIRECT_URI='https://<host>/settings/yoto/callback'
   export SOUND_SHELF_YOTO_TOKEN_KEY='<44-character padded Base64 key>'
   ```

   Generate the key once as 32 random bytes in canonical padded Base64, for
   example `openssl rand -base64 32`. Keep it secret, keep a secure backup
   separate from database backups, and never place it in shell history,
   command arguments, logs, source control or crash reports. Use the
   deployment's private environment mechanism rather than a literal shell
   export in production.
4. All three variables absent disables only Yoto; imports, downloads and the
   rest of the application still run. Partial, blank or invalid configuration
   also fails closed for Yoto only. A lost or replaced key makes stored token
   ciphertext unreadable: reconnect at `/settings/yoto`; do not reset the
   library, deliveries or database. Client-registration changes likewise
   require reconnection.
5. Use `/settings/yoto` to Connect or Reconnect. Reconnect uses the same
   settings flow; no library or delivery reset is part of it. The settings page
   reads connection metadata only and never decrypts or refreshes token material.
   The separate append picker/acceptance paths can refresh through
   `AccessToken.fetch/0` outside the queue, as noted above.

### Ordinary operation and limits

- Send and ordinary Retry originate only on the audiobook page. Ordinary Retry
  is offered only for a persisted `failed` row with no active delivery job, a
  usable connection and an eligible owned master. Acceptance disables it
  through the durable `pending` state; uncertain states offer neither Send nor
  Retry.
- Downloads and import behavior are unchanged by Yoto delivery. Delivery never
  edits, converts, normalizes or replaces the master; a failed or uncertain
  delivery does not make the download unavailable.
- In whole-book mode the source master and the returned transcoded track
  must each be at most **100,000,000 bytes**. The source duration must be a
  positive number, at any length — there is no duration maximum since #240.
  Missing, zero, negative or otherwise untrustworthy duration metadata is
  ineligible. In marked mode those gates apply to each generated part; the
  source may be oversized but must still have known positive duration within
  the playlist ceiling and usable chapter marks.
- Runtime ceilings are: ordinary API request 30 seconds, signed upload PUT 10
  minutes, transcode polling 30 minutes, and the whole worker 45 minutes.
- Run exactly one `yoto` consumer on one queue-consuming node. Oban is
  configured with one worker per queue; the delivery design assumes that serial
  consumer. Do not manually reinsert, replay, edit or cancel delivery jobs as
  a recovery mechanism.

### When recovery is needed

Use this procedure only for a delivery stuck in `creating` or `unknown`. A
`failed` row is already the safe ordinary-retry case. A stranded `pending`
row is not evidence for reset or replay. If the facts cannot be established,
leave the book blocked: the master download remains available and no provider
write is risked.

First identify the local IDs. In the trusted release shell:

```elixir
audiobook_id = "<local audiobook UUID>"
{:ok, delivery} = SoundShelf.Yoto.delivery_for_audiobook(audiobook_id)
delivery_id = delivery.id
SoundShelf.Yoto.get_delivery!(delivery_id)
```

Inspect the recorded history of the original worker:

```elixir
SoundShelf.Repo.query!(
  """
  SELECT id, state, attempt, max_attempts, inserted_at, scheduled_at,
         attempted_at, completed_at, discarded_at, cancelled_at
  FROM oban_jobs
  WHERE queue = 'yoto'
    AND worker = 'SoundShelf.Yoto.DeliveryWorker'
    AND args->>'delivery_id' = $1
  ORDER BY id
  """,
  [delivery_id]
)
```

Check whether the queue still records an active job:

```elixir
SoundShelf.Repo.query!(
  """
  SELECT count(*)
  FROM oban_jobs
  WHERE queue = 'yoto'
    AND worker = 'SoundShelf.Yoto.DeliveryWorker'
    AND args->>'delivery_id' = $1
    AND state IN ('available', 'scheduled', 'executing', 'retryable', 'suspended')
  """,
  [delivery_id]
)
```

These reads are evidence, not proof of process state. Before changing the row,
the operator must wait for or positively verify that the original worker
process has stopped on the single queue-consuming node. A stale `executing`
row, missing job history, job age or a requested cancellation alone does not
prove that. If execution may still be in flight or the facts are indeterminate,
stop here. Do not edit the job row.

Next inspect the **correct connected Yoto account** in the Yoto app. The app
state is the provider observation; do not infer it from a response loss, title
similarity, a partial search or the local database. There are only two
acceptable positive outcomes.

#### Resolution A: the playlist positively exists

If the exact playlist is present, copy its confirmed five-character
alphanumeric `cardId` and its observed nonblank title (1-140 characters). Do
not match only by title and do not guess an ID. Reload the local row
immediately before the write, then run exactly:

```elixir
delivery = SoundShelf.Yoto.get_delivery!(delivery_id)

delivery
|> Ash.Changeset.for_update(:attach_confirmed_playlist, %{
  playlist_id: "AB12C",
  playlist_title: "<exact confirmed title>"
})
|> Ash.update()
```

Expected success is `{:ok, delivery}` with the same row ID, status `delivered`,
the exact playlist ID/title and no failure code. This action performs no
provider call and inserts no job. Expected refusals leave the row unchanged:
`active_job` when queue ownership is still active, `playlist_attached` when an
association already exists, a state-machine refusal when the row is no longer
`creating`/`unknown`, or a validation refusal for a malformed ID/title. A stale
operator record must lose to the committed state.

#### Resolution B: no playlist positively exists

Use this only when absence is explicit and conclusive in the correct account.
If the search is inconclusive, take no action. Reload the row and run exactly:

```elixir
delivery = SoundShelf.Yoto.get_delivery!(delivery_id)

delivery
|> Ash.Changeset.for_update(:retry_after_confirmed_absence, %{
  confirm_no_playlist: true
})
|> Ash.update()
```

Expected success is `{:ok, delivery}` with the same row ID, status `pending`,
no failure code and exactly one replacement job carrying
`%{"delivery_id" => delivery_id}` on queue `yoto` with `max_attempts: 1`.
Inspect the committed job with the history query above. The action reruns the
same owned-master and stored-connection eligibility checks as ordinary retry.
If validation, eligibility, the active-job guard or job insertion fails, the
row remains `creating` or `unknown`; no partial repair is committed. A missing
or false confirmation is refused.

After either successful action, reread the projection and reload the book page:

```elixir
SoundShelf.Yoto.delivery_controls!(audiobook_id)
SoundShelf.Yoto.get_delivery!(delivery_id)
```

The actions publish the same ID-only change notification after commit, so an
open page rereads persisted state. Never use generic SQL updates, manual job
replay, provider-create calls or provider "repair" calls as a substitute.

### Append recovery

Use this procedure only for an append stuck in `appending` or `unconfirmed`.
A `failed` append is already settled and a `pending` one has never been
claimed. While an append to a playlist is in either state, further SoundShelf
appends to that same playlist hold indefinitely; unrelated targets are not
affected. There is no automatic or manual re-POST of an uncertain update.

The approved product gates remain stricter than this implemented procedure:
provider-backed proof that a stale/foreign write cannot write through, and
provider-backed proof that an uncertain write never occurred and cannot still
apply, are both still open. No tracked product decision relaxing them is recorded.
Resolution B's two-read mechanism is implemented behavior only. It cannot
provide the approved proof, so it is not authorized as a hold-release procedure
under the current gate unless the required provider-backed proof exists or the
owner explicitly approves a tracked product change. Until then, operators must
retain the target hold even if two reads match. Resolution B below documents
what the implemented action does, not permission to use it to release the hold;
`SPEC-yoto-append.md` owns the exact divergence and residual risk.

A maintenance sweep reconciles stranded rows every fifteen minutes, so most
interruptions need no operator action at all: a `pending` row whose job is
gone is re-enqueued — it never reached any write — and an `appending` row
whose executor is observably gone (its job ended without a settlement, or
its claim-or-evidence timestamp is older than the conservative worker-deadline
margin however the job row looks) is marked `unconfirmed` automatically. Wait
for one sweep cycle before treating
an `appending` row as stuck. The implemented manual recovery actions refuse a live
`appending` row; only `unconfirmed` rows — whether settled by the worker or
the sweep — are accepted by those actions. Acceptance by the implementation is
not authorization to use Resolution B contrary to the approved gate above.

The write is the point of no return. Before it, every failure or refusal is
provably write-free and settles `failed` or `refused` without a hold. Once
the single update POST is sent, no response status — not even a validated
4xx, which an intermediary can equally produce — proves the write did not
and will not apply, so every post-write non-success is `unconfirmed` and
the target hold is retained.

First identify the append. In the trusted release shell:

```elixir
audiobook_id = "<local audiobook UUID>"
appends = SoundShelf.Yoto.appends_for_audiobook!(audiobook_id)
```

Inspect the append row. For a whole-book append the claim evidence fields
(`claim_chapter_key`, `claim_track_reference`, `claim_digest`) identify
exactly what was intended to be written. For a marked append
`claim_digest`, `claim_suffix_count` and `claim_suffix_digest` identify the
untouched prefix and complete ordered suffix instead. Operator observation
in the Yoto app is useful context, but
it is never sufficient evidence by itself: both recovery actions reread the
canonical playlist detail through the provider before they can commit. The
applied action performs one positive read. The not-applied action performs
two reads with a fixed 60-second settle delay between them. Those reads are
the only provider calls the actions make; they are read-only, insert no job
and send no write. Every detail read must still belong to the frozen owner
identity. If a read is unavailable, the evidence is incomplete, the owner
or content shape changed, or the playlist matches neither implemented
outcome check, the action is refused and the hold remains.

#### Resolution A: the addition positively exists

Use this only when the intended final chapter is present with its audio and
the prior content is intact. Reload the row and run exactly:

```elixir
append = SoundShelf.Yoto.get_append!(append_id)
SoundShelf.Yoto.confirm_append_applied(append)
```

The action verifies the canonical detail before committing. For a
whole-book append, the claimed chapter key must be the last chapter, one
of its tracks must carry the claimed track reference, and the projection
formed by removing that last chapter must digest-match the claimed
pre-write projection. For a marked append, the untouched prefix must match
`claim_digest` under the same normalized projection digest, and the final
`claim_suffix_count` chapters must match the exact ordered
`claim_suffix_digest` witness of chapter and track keys, titles and stable
track references. This is a normalized comparison, not byte-for-byte proof:
the projection digest excludes every `duration` and `fileSize` member at any
level and all of `metadata.media`, and the marked suffix witness excludes
provider-derived numerics and injected display/default fields. The check
neither verifies the whole added chapter or chapters nor excludes the
possibility of an outside-edit race. Extra preceding chapters do not evade
the check; they make the digest mismatch and the outcome inconclusive.
Expected success is
`{:ok, append}` with status `appended`. The target hold for this playlist is
released. Any other canonical state is refused.

#### Resolution B: implementation-only not-applied recovery

**Not authorized as a hold-release procedure under the current approved gate.**
Two unchanged normalized reads cannot prove that an uncertain write never
occurred and cannot still apply. Unless provider-backed proof or an explicit
owner-approved change in tracked product documentation exists, do not run this
action to release the hold; retain the hold and continue investigation. The
rest of this section records implemented behavior for audit and a future
product decision, not permission to use it now.

When invoked, the implemented action has this shape:

```elixir
append = SoundShelf.Yoto.get_append!(append_id)
SoundShelf.Yoto.confirm_append_not_applied(append, %{confirm_not_applied: true})
```

The explicit boolean is operator intent, not evidence. The action verifies
the canonical detail before committing: the whole normalized projection must
digest-match the claimed pre-write projection on two reads 60 seconds apart.
For a marked append the same test is the unchanged pre-write target with no
suffix. The same exclusions apply as in Resolution A, so a matching digest is
not a byte-for-byte unchanged read and cannot prove absence of every outside
edit or later provider effect. Only when both reads match does expected
success become `{:ok, append}` with status `failed`. The target hold is then
released, and a deliberate new request for the same pair is accepted again;
the old operation is never retried. That implemented release is precisely the
step not authorized by the current approved gate without the proof or explicit
owner-approved change described above.

If either read satisfies the implemented applied check — for a whole-book
append, the claimed last chapter key/track reference plus a matching
projection after that chapter is removed; for a marked append, the untouched
prefix plus the exact complete ordered suffix — the action resolves the
append as `appended` instead: the canonical evidence contradicts the
operator's absence claim. A positive
first read resolves immediately; it does not wait for the settle delay. A
changed but contradictory or incomplete shape remains inconclusive, keeps
status `unconfirmed`, and retains the hold.

The 60-second second read bounds, but does not eliminate, the delayed-write
race. Yoto provides no provider-backed way to prove that a timed-out POST
can never apply. The residual window is a write whose effect becomes visible
only after the second matching read — more than 60 seconds after the first matching read, whether the write applied late or read-after-write lag hid it. A successful Resolution B is therefore implementation-specific risk acceptance, not satisfaction of the approved hold-release standard. A missing or false confirmation is refused, as is every inconclusive or contradictory canonical state.

### Tested evidence for this runbook

The operator actions above are the ones exercised by the controlled tests; no
live-provider claim is made here. From `backend/` with the test database and
FFmpeg prerequisites available:

```sh
mix test test/sound_shelf/yoto/delivery_recovery_test.exs
mix test test/sound_shelf/yoto/delivery_concurrency_test.exs
mix test test/sound_shelf/yoto/delivery_worker_test.exs
mix test test/sound_shelf/yoto/append_orchestrator_test.exs
mix test test/sound_shelf/yoto/append_sweep_test.exs
mix test test/sound_shelf_web/live/audiobook_live/show_test.exs
```

The recovery tests rehearse both outcomes against the controlled provider:
one recorded create whose reply is lost is attached without another create,
while a crash before create recording plus explicit confirmed absence produces
exactly one replacement job and one total create when that replacement drains.
The concurrency test races attach against absence retry on independent
transactions. The worker tests preserve the lost-reply, crash-after-claim and
failed-local-association regressions, including replay remaining inert.

## Hosts

- `https://login.yotoplay.com` — `/authorize` and `/oauth/token` (per-path
  `servers`). [doc] `vendor:openapi.json` `.paths."/authorize"`, `.paths."/oauth/token"`
- `https://api.yotoplay.com` — server for the delivery-flow operations in this
  contract (per-path `servers`). [doc] The vendored Labs TTS guide uses a
  different host (`labs.api.yotoplay.com`) that is not part of this flow.
  [doc] `vendor:myo/labs-tts.md`
- `https://dashboard.yoto.dev/` — developer portal for client/callback
  registration. [doc] `vendor:get-started/start-here.md`,
  `vendor:authentication/headless-cli-auth.md`

## Token

Authorization request — `GET https://login.yotoplay.com/authorize`
[doc] `vendor:openapi.json` `.paths."/authorize".get`,
`vendor:authentication/browser-auth.md`:

- OpenAPI-required query params: `audience` (=`https://api.yotoplay.com`),
  `scope`, `response_type` (=`code`), `client_id`, `redirect_uri`, and
  **`state`** (`required: true`, "Opaque value for preventing CSRF attacks").
  Also listed, not flagged required: `code_challenge` (S256 challenge used by
  the guides), `code_challenge_method`, `nonce`, `prompt`, `max_age`.
- [conflict] Both authentication guide examples omit `state`, which OpenAPI
  marks required. [policy] Per the spec, send an unpredictable session-bound
  `state` and validate it on callback; reject missing, mismatched, expired,
  or replayed callbacks. Do not copy the guides' omission.
- Responses 302/400. The 302 `Location` returns `code` and `state` for the
  code flow (the same description also lists implicit `token`/`id_token`
  response types — [policy] do not use them; the spec approves code+PKCE
  only). The 400 body is an OAuth error object `{error: <enum string>,
  error_description?, error_uri?}` — different from the media
  `{error:{code,message}}` shape.
- Requested scopes [implemented divergence]: the implementation requests
  `user:content:manage user:content:view offline_access`. The approved v0.1
  contract was `user:content:manage offline_access`; no tracked product decision
  approving the added required view grant is recorded. `user:content:view` is required for
  canonical playlist detail reads used by append. [doc]
  `user:content:manage` permits view/create/edit/**delete** of MYO
  content and includes `user:content:view` and `user:icons:manage`;
  `offline_access` yields refresh tokens. [doc]
  `vendor:authentication/scopes.md`. Requested ≠ granted — see granted-scope
  handling below.

Token exchange/refresh — `POST https://login.yotoplay.com/oauth/token`,
`application/x-www-form-urlencoded`
[doc] `vendor:openapi.json` `.paths."/oauth/token".post`,
`vendor:authentication/headless-cli-auth.md`:

- `grant_type=authorization_code`: required `grant_type`, `client_id`,
  `code`, `redirect_uri`; `code_verifier` for PKCE; `client_secret`
  documented "Optional for public clients".
- `grant_type=refresh_token`: required `grant_type`, `client_id`,
  `refresh_token`; optional `scope`, `client_secret`.
- Third grant `urn:ietf:params:oauth:grant-type:device_code` exists but the
  device-code flow is deprecated; its `authorization_pending`/`slow_down`
  polling pattern does not apply here. [doc]
  `vendor:authentication/device-code-migration.md`
- 200 body: `access_token`, `token_type`=`Bearer`, `expires_in` (seconds)
  are the schema-required fields; optional: `refresh_token`, `scope`
  (described as the space-separated **granted** scopes), `id_token`,
  `expires_at`.
- Error bodies (400/401): `{error: <enum string>, error_description?,
  error_uri?}`. 400 enum includes `invalid_request`, `invalid_client`,
  `invalid_grant`, `unauthorized_client`, `unsupported_grant_type`,
  `invalid_scope`, `authorization_pending`, `slow_down`, `expired_token`;
  401 is `invalid_client`. [policy] Distinguish credential/configuration
  failures (`invalid_grant`, `invalid_client`) from retryable transport
  failures, and bound/sanitize `error_description` in diagnostics.
- Access token is a JWT with `exp` (seconds); the headless guide refreshes
  ~30 s early, while the browser example waits until expiry. This is expiry
  bookkeeping, not JWT verification. [doc]
  `vendor:authentication/headless-cli-auth.md`
- Refresh tokens are single-use and rotating: each refresh returns a new
  pair and invalidates the old refresh token. [doc] same file.
  [policy] Per the spec: mark the row reconnect-required before one refresh
  attempt, atomically persist each rotated pair before reuse, and never
  auto-retry a possibly-consumed refresh token. Trusted server-side worker
  and read-only append validation/recovery callers can all reach this path;
  there is no row lock or cross-process serialization guarantee. An
  ambiguous result, lost rotated token, malformed replacement, or invalid
  grant requires reconnection. These are application decisions, not provider
  guarantees.
- Granted scopes [policy]: the optional `scope` field reports granted
  scopes; establish that the needed grants are present (when the field is
  absent, treat grant state as unconfirmed rather than assuming requested =
  granted). Do not broaden requested scopes to fix authorization failures.

## Checksum upload

`GET https://api.yotoplay.com/media/transcode/audio/uploadUrl`, documented
required scope `user:content:manage`
[doc] `vendor:openapi.json` `.paths."/media/transcode/audio/uploadUrl".get`:

- Query: `sha256` — SHA256 of the source file; the parameter description
  says Yoto re-hashes the uploaded file and compares it, so compute it over
  the actual uploaded source bytes. `filename` — optional. Neither is
  flagged `required`.
- 200 body `{upload: {uploadId, uploadUrl}}`; `uploadUrl` is `nullable`:
  `null` when a file matching the checksum already exists in Yoto's store —
  reuse `uploadId` without a PUT (documented checksum reuse). The reuse path
  skips the PUT only; transcode polling and media validation still apply.
- Example `uploadUrl` is an S3 presigned PUT (`x-id=PutObject`,
  `X-Amz-Expires=900`, host `yoto-media-api-test-uploads.s3.eu-west-2.amazonaws.com`) —
  an example, not a production guarantee.
- The SDK signature `getUploadUrlForTranscode(sha256, filename)` agrees with
  the OpenAPI parameters. [doc] `vendor:github/yoto-sdk-README.md`
- [conflict] The upload guide calls this endpoint with no query parameters,
  and its example throws on a falsy `uploadUrl` — the very `null` that
  OpenAPI documents as the checksum-reuse path.
  [doc] `vendor:myo/uploading-to-cards.md`

File upload — `PUT <uploadUrl>` with the file bytes and `Content-Type`
matching the file's media type. [doc] `vendor:myo/uploading-to-cards.md`
No Authorization header is documented on the PUT, and the PUT
response/error contract is not specified in the cache. [policy] Require an
appropriate successful HTTP result before polling, use a separate client
from the bearer-authenticated API calls, and never forward the Yoto bearer
token to the signed host.

## Transcode

`GET https://api.yotoplay.com/media/upload/{uploadId}/transcoded?loudnorm=false`
[doc] `vendor:myo/uploading-to-cards.md` — **this path is absent from the
cached OpenAPI** (verified `jq '.paths | keys'`); no required scope, typed
response schema, pending/error taxonomy, or `loudnorm` semantics is
established for it:

- Guide flow: bearer auth, check `response.ok`, complete when
  `transcode.transcodedSha256` is present.
- Expected media info (guide property usage, not a typed schema):
  `transcode.transcodedInfo` with `duration`, `fileSize`, `channels`,
  `format`, `metadata.title`.
- The guide polls every 500 ms for 30 attempts. [policy] Bounded backoff
  with a finite total deadline instead (spec proposes 30 min); respect
  `Retry-After` — no published numeric rate limit or guaranteed
  `Retry-After` behavior is documented. The spec also proposes 30 seconds
  for API/token requests and 10 minutes for an audio PUT. [policy]
  [implementation] HTTP-date parsing stays deliberately hand-rolled after
  library research: Cowlib does not validate civil dates, Hackney is a
  whole client stack, OTP `inets` is deprecated for this use, Req 0.7.5
  parses only IMF-fixdate, `Localize` is lenient locale/CLDR parsing, and
  even closest-match `gleam_time` would be an extra dependency for a small
  fixed grammar. The local parser uses exact wire shapes, SP/HTAB-only outer
  whitespace, the injected UTC clock for delay subtraction, calendar/time
  validation, and maps `23:59:60` to the following POSIX second. Weekday
  agreement is tolerated. Owner scope deliberately uses naive obsolete-year
  resolution (`00..49` as 20xx, `50..99` as 19xx) and skips RFC 9110's
  rolling 50-year window; the polling deadline bounds wrong-century delays.
  If this is ever upstreamed, extend Req's non-bang HTTP-date parser rather
  than add a date dependency.

Transcode output [doc] `vendor:openapi.json` `.tags[6].description` (Media
tag prose, not live observation): MP4 container, AAC `libfdk_aac`, 128 Kbps;
the source literally lists sample rates "11,025kHz, 22,050kHz, 44,100kHz,
48,000kHz" (units as written — plausibly Hz values) with resampling to
"44,100kHz"; channels preserved. Upload ceiling: the source's "arbitary"
limit, written literally as "1Gb" (sic — unit unverified); large transcodes
can time out or corrupt.

## Cover

`POST https://api.yotoplay.com/media/coverImage/user/me/upload?autoconvert=true&coverType=default`,
documented required scope `user:content:manage`
[doc] `vendor:openapi.json` `.paths."/media/coverImage/user/me/upload".post`,
`vendor:myo/uploading-cover-images.md`:

- Body: raw image bytes with an image `Content-Type` — established by guide
  code only; the OpenAPI `requestBody.content` is `{}` (empty), so no
  machine-readable binary-body schema exists (see Conflicts). Alternative
  `imageUrl` query parameter (unused — the spec uploads saved bytes only).
  Optional `filename` param.
- `coverType` → dimensions table (the columns are **height × width**):
  default/activities/music/sfx/stories height 1011 × width 638, `myo`
  400 × 520, podcast/radio 600 × 600.
- 200 body `{coverImage: {mediaId, mediaUrl}}`; the guide places `mediaUrl`
  at `metadata.cover.imageL` on create. Example mediaUrl host
  `card-content.aws.fooropa.com` is a serving host, not an upload target.
- Errors: 400 (missing body and `imageUrl`), 403 (media-account access
  denied), body `{error: {code, message}}`.

## Create

`POST https://api.yotoplay.com/content`, documented required scope
`user:content:manage`
[doc] `vendor:openapi.json` `.paths."/content".post`,
`vendor:reference/card-content-schema.md`, `vendor:myo/how-playlists-work.md`:

- Absent `cardId` creates; present `cardId` updates (overwrites). v0.1 sends
  no `cardId`. The `cardId` format `^[a-zA-Z0-9]+$`/exactly-5-characters and
  the 1–140 `title` bound are reference-guide constraints, not OpenAPI
  request constraints.
- Request (v0.1 subset): `title` (required per reference guide, 1–140
  chars); `content.chapters` (required, ≥1 per guide prose);
  `metadata.media.{duration,fileSize}`; `metadata.cover.imageL` when a cover
  was uploaded — see conflict #6 for the schema coverage gap.
- Chapter: `key`, `title`, `tracks`, and `display` (object containing
  `icon16x16`, which may be `null`) are required by both the playlists zod
  schema and the reference table; examples also send `overlayLabel`,
  `duration`, `fileSize`.
- Track: `key`, `title`, `trackUrl`=`yoto:#<transcodedSha256>`,
  `type`=`audio`, `format`, `duration`, `fileSize`, `overlayLabel`;
  `channels` documented as enum `stereo|mono` (see conflict #1); `uid`,
  `display` appear in examples. `format` enum: mp3, aac, alac, flac,
  pcm_s16le, opus, ogg, x-m4a, wav, aiff, mpeg, or empty string.
- 200 body `{card: {_id, cardId, content, createdAt, metadata, title,
  updatedAt, userId}}`; 400 body `{error: {code, message}}` (example:
  deleted card cannot be restored). No response `required` arrays exist —
  [policy] validate the returned `card.cardId` before reporting success
  rather than assuming field presence. The response schema's `content.chapters`
  items are untyped. [doc]
- For append: `GET /content/mine` returns `{cards: [...]}`; its description
  says card objects omit `chapters`. `GET /content/{cardId}` returns
  `{card: ...}` with a `chapters` property (200/400/404 documented). Both
  document `user:content:view` scope. [doc] These reads are outside v0.1
  new-playlist delivery but are implemented inputs to append target choice,
  authorization, verification, and read-only recovery.

## Schema/example conflicts

1. `channels`: `how-playlists-work.md` examples use the number `2`; its own
   zod schema and `card-content-schema.md` declare the enum
   `stereo|mono` (optional); the OpenAPI create property is a plain string
   with example `"mono"`. The transcode response's actual `channels`
   representation is unverified. **Implemented choice, still live-unverified**
   [policy] accept `stereo|mono` strings and explicitly map numeric `1`/`2`
   to `mono`/`stereo`; emit the string representation on create. No
   numeric→string mapping is provider-documented. One live delivery using the
   emitted shape was accepted, but the actual wire payload and transcode
   representation were not captured, so this remains an open verification gap
   rather than a resolved provider fact.
2. Upload URL request: the guide calls it with no query parameters and its
   example throws on falsy `uploadUrl`; the OpenAPI and SDK document
   `sha256`/optional `filename` and a `null`-URL checksum-reuse branch.
3. Chapter `defaultTrackDisplay` and `defaultTrackAmbient`: required in
   `card-content-schema.md`; `.optional().nullable()` in the playlists zod
   schema; `null`/absent in OpenAPI and guide examples. Chapter `display`
   is **not** part of this drift — it is required by both guide schemas
   (OpenAPI examples send `{icon16x16: null}`); only the nested icon is
   nullable.
4. Track `uid`, `display`: required in `card-content-schema.md`;
   optional/empty/`null` in the zod schema (`uid` `""` in OpenAPI examples,
   `display` `nullable` there).
5. Track `overlayLabel`: optional in `card-content-schema.md`; required in
   the zod schema; `""`/`"1"` in examples.
6. Cover placement: the OpenAPI `/content` request schema's `metadata`
   contains only `creators`, `description`, `media` — no `cover` property.
   `metadata.cover.imageL` comes only from the cover guide and
   `card-content-schema.md`. Omission from `properties` is incomplete
   coverage, not proof of invalidity (no `additionalProperties: false`).
   [policy] Include cover retention in the approved first-create
   verification.
7. `metadata.media.readableFileSize`: sent by the upload guide; absent from
   the `Media` schema (only `duration`, `fileSize`).
8. Transcode poll path documented only in the guide; no OpenAPI operation
   covers `/media/upload/{uploadId}/transcoded` or its response fields.
9. `state`: required by the `/authorize` OpenAPI operation but omitted by
   both guide examples (see Token).
10. The OpenAPI `/content` body schema declares no `required` arrays — all
    requiredness above derives from the schema guide and examples.
11. `coverType=default` (spec choice) targets height 1011 × width 638; a
    `myo` 400 × 520 option exists. Keep `default` per spec; change only
    with approval.

## Strict runtime/byte policy

[policy] From the approved spec:

- Duration: positive numeric, **no maximum**; decide on the unrounded
  FFprobe value. (Before #240: strictly less than 3,600 s, with exactly
  3,600 s ineligible — the historical v0.1 gate.)
- Bytes: conservative ceiling of **100,000,000 bytes** for both the source
  upload and the transcoded track; unknown size/duration is ineligible.
- Basis: MYO support limits (support.yotoplay.com article cited in the
  spec, consulted 2026-11-06; not part of the vendored cache) — 100 MB and
  60 min per track, 100 tracks and 500 MB / 5 h per card. The provider's
  "1Gb" upload ceiling is looser, so the MYO byte limit governs. The
  60-minute per-track line is contradicted as a hard API limit by the
  owner's first-party website test in #240 (61-minute and roughly two-hour
  files under 100 MB), so it is no longer a SoundShelf gate; the per-card
  totals remain documented MYO guidance SoundShelf applies on append, not
  proven API enforcement. [unverified]
  Exact byte-unit interpretation on both sides ("MB"/"Gb" = 10^6 vs 2^20,
  bit vs byte as literally written).
- Shape: v0.1 sends exactly one chapter with one `audio` track.

## Candidate upload hosts

- Only documented example host:
  `yoto-media-api-test-uploads.s3.eu-west-2.amazonaws.com` (S3 presigned PUT,
  eu-west-2). The name contains "test" — [unverified] whether production
  returns this host, a sibling bucket, or a CDN hostname.
- [policy] Signed-URL destination policy: HTTPS only, port 443, no userinfo,
  no redirects, and never forward the bearer token. The URL arrives from the
  authenticated API over verified TLS, so v0.1 uses no hostname allowlist.
  Use ordinary TLS verification; the cache and spec establish no DNS/address
  pinning. Redact signed query strings from errors, logs, and telemetry.

## Callback registration prerequisites

These were the pre-live registration prerequisites. The v0.1 verification record
reports the registration and callback facts actually observed; use it for the
current evidence.

- A client must exist in the developer portal
  (`https://dashboard.yoto.dev/`), yielding the `client_id` used by
  authorize/token calls. The portal offers **public or confidential**
  clients (confidential clients keep a `client_secret` server-side without
  PKCE). [doc] `vendor:get-started/glossary.md`,
  `vendor:authentication/headless-cli-auth.md`. [policy] The approved spec
  chooses a **public** client with server-side PKCE — an application choice,
  not a provider mandate; do not silently switch client types.
  [unverified] The actual registered client type/ID.
- The exact `redirect_uri` must be registered with that client; wildcard
  entries (e.g. `https://*.netlify.app/api/auth/callback/yoto`) are
  documented as allowed in the loopback guide's registration note.
  [doc] `vendor:authentication/headless-cli-auth.md`
- Unverified apps show a consent-screen warning and the developer email;
  users can still grant access after explicitly accepting. For verified
  apps, approved scopes are locked and changes need another review —
  [unverified] the permitted/locked scope set for this app is an account
  fact to confirm. [doc] `vendor:get-started/verification-status.md`
- [unverified] The actual client ID, registered callback, and granted scope
  set for the private SoundShelf deployment were pre-live implementation gates.

## Permission gates for real operations

This cache review itself required none of these, and none occurred while it was written. Later approved live operations are recorded separately in the verification documents; that run was not blanket approval. Per the spec's "Ask first"/"Never" boundaries and issue #165, each of the following needs **separate explicit operator approval** before it happens. Operator permission, provider app verification, OAuth consent/grants, and user delivery approval are distinct gates — none substitutes for another:

- Real browser consent/login against the operator's Yoto account.
- Real token exchange or refresh using that account.
- Real `uploadUrl` requests, PUT uploads, transcode polls on real uploads,
  cover uploads, or `POST /content` creates.
- Any developer-portal change: client registration/type change, callback
  registration, or verification submission.
- The pre-live first-real-delivery verification gates were registered
  client/callback config on the private deployment, signed-upload destination
  behavior, MYO byte-limit interpretation, actual transcode response/channel
  representation/accepted source formats/minimal playlist payload (incl. cover
  `imageL` retention). Their outcomes and residual gaps are in the verification
  record.
- Never regardless of approval: committing credentials or signed URLs,
  logging secrets/codes/verifiers/signed query strings, client-supplied
  paths, automatic delivery, playlist overwrite in v0.1, blind retry of
  uncertain creates (no provider idempotency guarantee is documented),
  master modification.

## Pre-live account facts not established by the cache

These facts were not established by the cache when this contract was first
recorded. Consult the verification record for what the first approved real run
established and what remains open; do not read this list as current status:

- Registered public-client ID, client type, and exact registered redirect
  URI; app verification status and permitted/locked scope set.
- Production signed-upload destination shape and URL TTL (example shows
  `X-Amz-Expires=900` ≈ 15 min).
- Live transcode response fields (`transcodedSha256`,
  `transcodedInfo.{duration,fileSize,channels,format,metadata.title}`),
  `channels` representation, `loudnorm` effect, and accepted source formats.
- Provider byte-unit interpretation, live create-response shape/field
  presence, and rate-limit/`Retry-After` behavior — the ToS reserves
  unilateral limits. [doc] `vendor:reference/terms-and-conditions.md`
