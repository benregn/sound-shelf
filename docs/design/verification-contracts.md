# Design: verification and master-read contracts

Status: FINAL — owner decisions locked in the Inbox thread "Architecture grilling: verification
contracts" (all five recommendations accepted; one amendment: contracts and master read land in
ONE PR). Grilling phase 3 of improve-codebase-architecture. Inputs: `scratch/reviews/arch-general-sol.md`,
`scratch/reviews/arch-general-deepseek.md` (candidate 2), `scratch/reviews/arch-modules-sol.md` (candidate 3),
`scratch/reviews/arch-modules-deepseek.md` (candidate 2), against main @ `9777553`. Working draft with
the full evidence trail: `scratch/reviews/grill-contracts-design-draft.md`.

Sequence position: mutations → facades → **contracts (this design)** → artifacts.

## 1. Owner decisions (locked)

1. **Reach: contracts + unified master read, landing in ONE PR** — "no need for extra ceremony".
2. **embed_cover verifies against the preservation contract.** No metadata parameter, no facade
   signature change; the full decode gate disappears from the operation.
3. **Boundary: `Media.Verification` owns both contracts; Library owns the master-read
   composition.** Storage stays content-agnostic.
4. **Names: source contract / preservation contract / `ProbedMaster`.** The two contract terms
   are added to `GLOSSARY.md` as a side effect of this grilling.
5. **Error surface: context-aware wording.** Candidate-phase verification failures say
   "The prepared audio…"; master-phase keeps "The published master…".

## 2. What the grilling verified in code

1. **The embed_cover verification-baseline drift is real and threefold** (`media/preparation.ex:51–66`):
   `prepared.duration` — the *candidate's* decoded duration — is passed into the context's
   `source_duration` slot; tags/chapters baselines are probed off the current candidate file rather
   than built from the approved metadata and source; and the facade doc promises "the same full
   verification" — doc, code and slot semantics are three different things.
2. **The full decode gate is the wrong tool for a stream-copy remux.** The chapter feature verifies
   with probe + streamhash + tag/artwork comparison; embed_cover stream-copies the same way but pays
   a full decode + loudness measurement — which is *weaker* for corrupted packets than the streamhash
   it doesn't use (a corrupted packet can decode within the loudness window; it cannot produce the
   same SHA256).
3. **The publish verification is a complete backstop.** Every publish path — fresh and recovery —
   runs `verify_published_master` against the retained source and approved metadata before
   `mark_ready` (`import_worker.ex` `publish_and_ready`/`verify_master`; `import_upload`/`import_hls`
   recovery paths). This is what makes the honest preservation contract safe: no candidate reaches
   ready without passing the full source contract.
4. **One contract shape covers all three remuxes: baseline input + intended change** —
   write: chapters become exactly the plan; restore: chapters become absent; embed: artwork becomes
   the supplied cover. Everything else identical: codec/container/layout preserved, compressed audio
   byte-identical, supported tags preserved, artwork preserved except the explicit replacement.
   "Chapters unchanged" is exact-match against the input's own chapters.
5. **The deep master read is re-composed in five places** — `MasterEligibility.verify`,
   `ValidateMaster.check_master`, `RestoreOriginal.run`, `audiobook_live/chapters.ex`,
   `ChapterWriteWorker` — and the worker hand-builds `%Storage.Master{}`, duplicating the trust
   reference `ReadyMaster` owns. Probe failure means retriable `:master_unavailable` in the worker
   but terminal `:invalid_media` in the validations: the unified read must preserve that
   distinction, not flatten it.
6. **One chapter write probes the same master three times.** The two media-internal probes are
   deliberate self-verification and stay; the worker-side probe is the caller-side composition gap
   this design closes. The chapters_state/write decision-merge is the chapter-write-state candidate,
   not this one.
7. **Verification failure atoms are persisted, user-facing vocabulary** (`ImportJobEvents.@safe_messages`),
   with the same drift one layer up: every message says "The published master…" but the atoms also
   fire during candidate preparation. embed_cover's own failure atoms never reach the user surface
   (the worker collapses them into the fallback warning), so the preservation move is not user-visible.
8. **Media operations have exactly one caller each** (`ChapterWriteWorker` / `ImportWorker`); the
   read compositions have exactly the five consumers predicted. The blast radius is bounded.
9. **Storage's one content probe** (`finish_source_attempt` codec check) is intake validation, not
   precedent — evidence for keeping Storage content-agnostic, not for extending it.
10. **Append conflict surface: minimal** — `feat/yoto-append` reuses Send-style eligibility; the only
    shared file is `ValidateMaster`'s composition (merge friction at most, no semantic conflict).

## 3. The source contract

One typed struct replacing the loose verification-context map and the `Attempt` struct's duplicated
expectation fields, owned by `Media.Verification`:

```
%Media.Verification.SourceContract{
  codec, demuxer, sample_rate, channels,   # the approved format of the fresh source probe
  source_duration,                          # the freshly measured decoded source duration
  measurement,                              # the loudnorm values the encode consumes (encode input, not an expectation)
  expected_tags,                            # approved metadata precedence over supported source tags
  expected_chapters,                        # supported source chapters, same symmetric rule
  chapter_tolerance,                        # codec/sample-rate dependent, as today
  expected_artwork                          # source or supplied-cover expectation with digest
}
```

- **Constructor**: resolves the owned source, probes, derives the approved format, measures once,
  assembles expectations — the orchestration `prepare` and `verify_published_master` currently
  repeat. Both consumers call the one constructor; preparation additionally reads `measurement`
  for the encode. The constructor is the single place the baseline means *source*.
- **Gate**: the same decode+probe+checks chain in the same order with the same atoms, typed against
  the contract instead of the loose map. The `before_verification` callback point is unchanged.
- **`Media.Attempt` slims** to what verification doesn't own: the storage attempt descriptor and
  the encode observations (source loudness, normalization type). The expectation fields are the
  contract, carried once.

## 4. The preservation contract

```
%Media.Verification.PreservationContract{
  codec, demuxer, sample_rate, channels,   # the probed input file's format
  audio_hash,                               # streamhash of the input's compressed audio, computed once at build
  expected_tags,                            # the input's supported tag values
  chapters,                                 # {:exactly, plan} | :absent | :preserved
  artwork                                   # :preserved | {:replace, supplied_expectation}
}
```

- **Constructor**: probes the input file once, hashes its audio stream once, reads the intended
  change from the caller. write_chapters: input master + `{:exactly, plan}`; restore: input master
  + `:absent`; embed_cover: input candidate + `{:replace, supplied}` with `:preserved` chapters
  (exact-match at the one-millisecond container tolerance — fixture-verified during implementation,
  exactly as the chapter write's timebase was; if fixtures prove the copy needs the codec-dependent
  tolerance, that is an implementation-time finding to report, not a silent widening).
- **Check chain**: probe output → codec/container/layout → streamhash vs `audio_hash` → supported
  tags → chapters per shape → artwork per flavor. All atoms already exist
  (`:invalid_candidate_media`, `:audio_mismatch`, `:metadata_mismatch`, `:chapter_mismatch`,
  `:artwork_mismatch`); write/restore chains consolidate onto it unchanged in behavior.
- **Machinery arrangement** (implementation detail): the streamhash invocation moves from
  `Media.Chapters` to `Media.FFmpeg` — invocation machinery, needed by the contract owner without
  a dependency cycle (Verification already depends leaf-ward on Chapters for plan/matching).
  Chapter-shape knowledge stays in `Media.Chapters`.

### embed_cover after

Probe candidate → build preservation contract with `{:replace, supplied}` →
`Storage.replace_candidate` with the produce+verify callback unchanged in shape. The source
resolution and source probe disappear from the operation (the remux input is the candidate; its
format comes from the candidate's own probe). No full decode; verification is probe + two
streamhash passes + digests. Facade signature unchanged. The facade doc is rewritten honestly:
the remuxed candidate is verified as a faithful copy of the verified candidate with the supplied
artwork, and the published master still passes the full source verification before the book is
ready — the composition that was always true.

## 5. The master-read composition

`Library.Audiobook.Actions.ProbedMaster.resolve(audiobook_id, storage_root)` —
`{:ok, reference, path, media} | {:error, :not_found | :not_ready | :master_unavailable | :invalid_media}`.

One reload → ready-check → owned resolution (`ReadyMaster`) → probe chain. The reference carries
the master path inside it, so the triple suffices. `:master_unavailable` covers resolution failure;
`:invalid_media` covers probe failure — features keep their exact current mapping of that
distinction (worker retries, validations refuse). The probe function is a trusted per-call option,
preserving `ValidateMaster`'s acceptance-test seam.

Consumers rewired, feature checks layered on top unchanged:

- `MasterEligibility.verify` — drops its master/probe halves, keeps not-saving + no-embedded-chapters;
- `ValidateMaster.check_master` — drops master/probe, keeps size/duration bounds and exact refusal atoms;
- `RestoreOriginal` — drops ready_master/probe, keeps chaptered-check + backup claim;
- `audiobook_live/chapters.ex` — drops master_download+probe, keeps its exact state derivation;
- `ChapterWriteWorker` — drops hand-built `%Storage.Master{}` + resolve + probe; keeps
  not-found/not-ready as discards, master/probe failure as retriable error. The media operations'
  internal probes stay (self-verifying operations).

`MasterDownload` is untouched — the download endpoint doesn't probe and shouldn't pay for one.

## 6. Context-aware error wording (mechanism)

The seven gate atoms (`:decode_failed`, `:duration_mismatch`, `:metadata_mismatch`,
`:chapter_mismatch`, `:artwork_mismatch`, `:loudness_out_of_range`, `:true_peak_too_high`) are the
only phase-ambiguous ones: the other import atoms are already phase-neutral or phase-correct.
Post-redesign the source gate has exactly two consumers — `prepare_source` (always candidate-phase)
and `verify_published_master` (always master-phase) — so the operation IS the phase.

Mechanism: the import worker tags prepare-phase gate failures structurally. When `prepare_source`
fails with one of the seven atoms, the worker returns `{:error, {:candidate, atom}}`; every other
failure passes through untouched. `ImportJobEvents` gains exactly one projection clause mapping
`{:candidate, atom}` to the new messages; master messages are byte-identical to today:

- "The prepared audio could not be decoded completely."
- "The prepared audio does not match the length of the source."
- "The prepared audio does not match the book."
- "The prepared audio lost its chapters."
- "The prepared audio lost the attached artwork."
- "The prepared audio is not loudness normalized."
- "The prepared audio is too loud."

No new media atoms; the media layer stays ignorant of presentation. **Migration nuance is better
than presented in the question**: master wording is unchanged and candidate wording is purely
additive, so every already-stored message still re-projects exactly — nothing degrades.

## 7. Resolved decisions (owner-visible, vetoed by none)

- **Contract shape: typed data, not behaviors.** Exactly two contracts exist and no third is
  coming; struct + constructor + one gate/comparison chain, matching the codebase's reference-struct
  style. Preparation builds the source contract once and the encode consumes the same tag/artwork
  expectations the verification checks.
- **Media operations stay self-verifying** — the mutating operations keep their internal
  resolve+probe; only the caller side deduplicates.
- **Feature-specific user messages and outcome atoms are frozen** except the additive
  candidate-phase messages of §6.
- **`prepared.duration` needs no struct change** — both duration fields are honest observations;
  the drift was their use, and the misuse disappears by construction (a preservation contract has
  no source-duration slot).
- **HLS probes are out of scope** — a different subsystem, not a master read of this kind.
- **The LiveView's display-side chapter normalization stays as-is** — presentation formatting of
  already-probed data, not verification; pre-existing and unrelated to the read composition.

## 8. Tests

- **Surviving unchanged**: the prepare/published-master suites, the chapter write/restore suites,
  the library/yoto action tests, the worker tests. Same facade, same atoms, same behavior — the
  proof the restructure is motion plus the deliberate embed_cover behavior change.
- **Updated**: embed_cover failure-injection cases in `master_tags_artwork_test.exs` move from
  decode-gate vocabulary to preservation vocabulary; happy paths unchanged. ImportJobEvents tests
  gain the candidate-phase projection cases.
- **New**: preservation coverage earned by the reshape — a remux that drops a supported tag or
  chapter fails embed with the preservation atom; embed of a chaptered candidate round-trips the
  copied chapters at the proven tolerance. No direct unit tests of private modules — the interface
  stays the test surface, consistent with the existing suite.

## 9. Glossary

`GLOSSARY.md` gains two terms as a side effect of this grilling (added already):

- **source contract** — the expectations a normalized candidate or published master must satisfy,
  derived once from the owned source and the approved metadata: the approved codec, container,
  sample rate and channel layout, the freshly measured decoded source duration and its encode
  tolerances, the loudness and true-peak gates, the exact expected tags, the supported source
  chapters and the artwork expectation. Built and checked only inside the media namespace.
- **preservation contract** — the expectations a stream-copy remux must satisfy against its input
  plus its one intended change: the compressed audio byte-identical, the codec, container and
  layout unchanged, the supported tags and artwork preserved except an explicit replacement, and
  the chapters exactly as written, absent as restored, or unchanged as copied.

`ProbedMaster` needs no glossary term — it is a resolution in `ReadyMaster`'s family, not a new
domain concept.

## 10. Non-goals

- The chapter-write-state ownership consolidation (arch-general-deepseek candidate 3) — separate
  candidate; the chapters_state/write decision-merge belongs to it.
- The chapter-artifact deep module (arch-modules candidate 1) — next in the sequence.
- Typed-reference constructors / `%CandidateAttempt{}` rehydration — owner already chose minimal.
  The master-read composition removes the worst instance (the worker's hand-built
  `%Storage.Master{}`) as a side effect, without taking on the general cleanup.
- `finish_source_attempt`'s intake probe moving out of Storage — pre-existing; noted as evidence.
- Any new verification capability, tolerance change, or check — the only behavioral deltas are
  embed_cover's contract correction, its internal error vocabulary, and the additive messages.
- Append-feature work — no conflict; see §2.10.
- HLS probes — different subsystem.

## 11. File-by-file change list (ONE PR)

- `backend/lib/sound_shelf/media/verification.ex` — `SourceContract` and `PreservationContract`
  structs, constructors and check chains; the gate typed against the source contract.
- `backend/lib/sound_shelf/media/ffmpeg.ex` — streamhash invocation moved here from chapters.
- `backend/lib/sound_shelf/media/chapters.ex` — write/restore verifications rewired onto the
  preservation contract; streamhash machinery moved out; chapter-shape knowledge stays.
- `backend/lib/sound_shelf/media/preparation.ex` — prepare consumes the source-contract
  constructor; embed_cover rewired to the preservation contract; source probe dropped from embed.
- `backend/lib/sound_shelf/media/attempt.ex` — slimmed to the storage attempt descriptor and
  encode observations.
- `backend/lib/sound_shelf/media.ex` — embed_cover facade doc rewritten honestly; no signature change.
- `backend/lib/sound_shelf/library/import_worker.ex` — prepare-phase gate failures tagged
  `{:candidate, atom}`.
- `backend/lib/sound_shelf/library/import_job_events.ex` — one projection clause + seven candidate
  messages.
- `backend/lib/sound_shelf/library/audiobook/actions/probed_master.ex` — new composition.
- `backend/lib/sound_shelf/library/chapter_mark/changes/master_eligibility.ex` — rewired.
- `backend/lib/sound_shelf/yoto/delivery/changes/validate_master.ex` — rewired; probe seam preserved.
- `backend/lib/sound_shelf/library/audiobook/actions/restore_original.ex` — rewired.
- `backend/lib/sound_shelf_web/live/audiobook_live/chapters.ex` — rewired.
- `backend/lib/sound_shelf/library/chapter_write_worker.ex` — rewired; hand-built reference deleted.
- `backend/test/sound_shelf/media/master_tags_artwork_test.exs` — embed failure cases re-vocabularied.
- `backend/test/sound_shelf/library/import_job_events_test.exs` — candidate-phase projection cases.
- `GLOSSARY.md` — the two contract terms (done in this grilling).

## 12. Validation

`mix compile --warnings-as-errors`, `mix format --check-formatted`, `mix ci` (tests,
`credo --strict`, `ex_dna --max-clones 0`, `reach.check --arch --smells`). Unlike the facade PRs
this is not pure motion: embed_cover's verification behavior changes deliberately, and the import
error surface gains the additive candidate-phase messages. Everything else must survive unchanged.
