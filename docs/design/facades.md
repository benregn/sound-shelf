# Design draft: Storage and Media facade splits

Status: DRAFT — owner decisions pending in the Inbox thread "Architecture grilling: facade splits".
Grilling phase 3 of improve-codebase-architecture. Inputs: `scratch/reviews/arch-facade-sol.md`,
`scratch/reviews/arch-facade-deepseek.md` (+ HTML reports), target codebase per
`scratch/status/grill-mutations-design.md` (mutation ownership lands FIRST — this design assumes
its output: 21 storage operations including `with_stable_view/3` and `replace_candidate/3`,
`.stable-view-*` grammar, zero private-tree mutations in Media).

## Already decided by the owner (not re-asked)

- Facade splits happen, Storage then Media, AFTER the mutation-ownership refactor.
- Sequence: mutations → facades → contracts → artifacts.
- Thin caller-facing facades over private deep modules.

## What the grilling verified in code

1. **A shared substrate exists and its extraction is forced.** Static call-closure analysis of
   both files: `stat_fun`, `storage_root`, `under_static?`, root/uid/mode validation, fsync
   machinery are in the transitive closure of ALL 19 storage operations; the ffmpeg argv/isolation/
   progress machinery and the decode/verify gate are in the closure of 4+ of 6 media operations.
   Elixir private functions cannot cross module lines, so once anything splits out of
   `storage.ex`/`media.ex`, the shared machinery must live in shared modules — it cannot stay in a
   thin facade. The only open question is the granularity of what sits on top, not whether the
   substrate extracts.

2. **The sweep is inherently cross-artifact.** `sweep_chapter_backups` is one tree walk cleaning
   replacement temporaries, `.replace-in-progress` markers, stable views, chapter backups, restore
   claims AND empty book directories / owner markers (reservation lifecycle). No single artifact
   lifecycle owns everything the sweep cleans, so "sweep lives inside its artifact's module" is not
   fully attainable in ANY design — grammars must either centralize or the sweep must sit with the
   largest artifact family. This is the crux of the sol/deepseek divergence.

3. **Cross-lifecycle grammar use exists even in a coarse split.** `replace_candidate` (mutation
   machinery) must revalidate "the strict candidate basename for the source codec" — grammar that
   belongs to the candidate/publication lifecycle. The backup link is created inside
   `replace_master` but consumed by restore; restore itself reuses the replacement
   rename/post-sync machinery. Replacement, backups and restore are one interlocking machinery web
   whichever way they are grouped.

4. **Media verification: both reviewers actually agree the decode gate is shared.** deepseek's
   `Verification` is "single strict decode gate + verify_published_master", with identical-audio/copy
   checks in Remux; sol's "don't conflate normalization checks with chapter byte-preservation" is
   about the CHECK families, not the gate. The genuine divergence is narrower than the reports
   suggest: whether pure chapter rules (plan/ffmetadata/tolerances/matching) co-locate with the
   effectful chapter remux operations (sol) or stand alone as a pure-rules module with remux
   operations grouped by technique (deepseek). Dependency analysis: preparation verification also
   matches chapters within tolerance, so chapter matching has 2+ consumers — co-locating it inside a
   chapter-feature module that itself consumes the decode gate creates a module cycle unless the pure
   rules extract. The pure-rules extraction is forced in any non-cyclic media design.

5. **`defdelegate` supports default arguments** (verified in the project VM) — every existing
   `opts \\ []` operation can be a one-line delegate carrying `@doc` + `@spec`. Pure delegation is
   possible with zero wrapper logic.

6. **Reach semantics verified against deps/reach 2.8:**
   - Declaring `"SoundShelf.Storage"` in `boundaries.public` makes every external call into
     `SoundShelf.Storage.*` submodules a `:public_api_boundary` violation
     (`top_level_api_call?`: callee under the namespace, caller not under it, callee not itself
     public/internal). Facade↔submodule and submodule↔submodule calls inside the namespace are
     exempt. This is the enforcement the design wants — Elixir has no real module privacy.
   - R8 pass-through-facade advisory (`facade_candidates.ex`): fires at ≥0.8 forward ratio, ≥3
     public functions — but only when ≤2 distinct target modules, and never for modules declared in
     `boundaries.public` (`intentional_boundary?` rejects). With 4-8 delegate targets the facade
     would escape R8 anyway, but declaring public is the correct intent marker regardless.
   - **Wrinkle found:** `SoundShelf.Storage.Source.cast/1` is called TODAY from
     `library/audiobook/changes/accept_staged_upload.ex:100` — outside the Storage namespace.
     Declaring Storage public without accommodation breaks `mix ci`. Options: declare
     `SoundShelf.Storage.Source` public as well (it is effectively public already — a reference
     type module with one casting function), or re-home `cast` onto the facade. Recommendation:
     declare `Storage.Source` public; re-homing would grow the facade surface beyond the existing
     interface, which the split must not do.
   - Same wrinkle, media side: `Media.Cover` is called from `ImportWorker`/`CoverRead`
     (obtain/verification_path/max_bytes). `Media.Cover` must be declared public alongside
     `SoundShelf.Media`. It is already a clean 298-line deep module (supplied-cover fetch/recovery
     boundary) — NOT part of the facade split itself.
   - `%Storage.Master{}`/`%Media.Prepared{}` struct construction and type references are not remote
     calls — Reach does not flag them. No other external calls into `Storage.*`/`Media.*` submodule
     functions exist (grep-verified).

7. **Media's private `Attempt` struct is explicitly documented as never leaving `SoundShelf.Media`.**
   Post-split it is shared between preparation flow and verification — it moves into the private
   implementation modules (or a small private struct module), never onto the facade. `Prepared` /
   `Verified` are public contract types and stay nested in the facade exactly as today.

8. **No layering impact.** `.reach.exs` `layer_coverage` already maps `SoundShelf.Storage.*` →
   storage, `SoundShelf.Media.*` → media with `require_all_modules: true`. Any in-namespace
   submodule is covered; no new layer edge, no cycle. Constraint: every new module stays under the
   existing namespaces — no top-level helper modules.

## Resolved decisions (recommendation recorded; owner can veto in review)

- **Facade thinness: pure documentation + typespecs + one-line delegates, zero logic.**
  The full invariant-first contract documentation stays on the facade operations, unchanged from
  today's `@doc`s. Rationale: the deep modules are `@moduledoc false` — docs moved there become
  invisible, and the interface is the contract surface. Bonus: docs never move, only implementations
  do — the smallest possible motion. Typespecs move with the delegates (they already reference
  `Storage.Master.t()` etc. — no re-exports needed). Struct modules (`storage/master.ex` etc.) and
  nested `Prepared`/`Verified` stay exactly where they are. Error-reason mappers are implementation
  and move into the deep modules.
- **Reach declarations land in the same PRs as the splits.** The declaration IS the enforcement of
  "private deep modules"; deferring it leaves the window the design exists to close. Same PRs add
  `"SoundShelf.Storage"`, `"SoundShelf.Storage.Source"` (wrinkle above), `"SoundShelf.Media"`,
  `"SoundShelf.Media.Cover"` to `boundaries.public`. Test hints in `.reach.exs` extended for the new
  lib paths in the same edits.
- **Slicing: pure-move PRs, substrate first, no behavior change in any slice.**
  PR B (storage, after PR A mutations): B1 substrate extraction (PrivateTree + grammars); B2 the
  artifact-mutation cluster (replacement/backups/views/sweep — the interlocking web, moved as one
  step into its final shape); B3 intake + publication clusters. PR C (media): C1 substrate
  (ffmpeg/argv/progress + metadata/artwork/tag contracts); C2 verification gate + pure chapter
  rules; C3 the flow modules. Each slice: compile green, full suite green, `mix ci` green. Rationale
  for one-cluster-per-step over one-module-per-step: cross-module internal references only settle
  when the whole cluster lands; half-moved interlocking webs are the worst review state.
- **Tests: unchanged, still calling only the facade.** The interface is the test surface; all 85+
  storage interface tests and the media behavior suites survive unmodified — that is the proof each
  slice is a pure move. No new tests for pure moves (behavior unchanged by construction). No direct
  unit tests of private modules — consistent with the existing suite, which already accepts the cost
  of filesystem/ffmpeg fixtures to keep one test surface. Test FILES keep their current
  per-operation organization (`replace_master_test.exs` etc.) — they mirror public operations, not
  internal structure.
- **Glossary: two additions proposed, file creation stays with the mutation implementation.**
  The mutation design already specifies GLOSSARY.md's creation and initial terms. This design adds:
  - **sweep** — the single aging pass over the private tree that removes artifact leftovers
    (replacement temporaries, in-progress markers, stale stable views, aged chapter backups and
    restore claims) once the time encoded in their strict names passes its cutoff, and reclaims
    empty book directories. Owned by Storage alone.
  - **publication** — the exclusive hard-link transition that turns one verified candidate into
    the book's master under its immutable title-derived name, never overwriting an existing master.
  (Both terms are already the vocabulary of the operations themselves; the glossary merely records
  them. No module is named after a concept the glossary lacks.)

## THE owner decision: module granularity of the deep split

Both reviewers converge on: facade, forced substrate extraction, mutation-first sequencing, tests
on facade. They diverge on ONE axis — how fine the deep modules slice. This is a daily-navigation
taste decision the owner lives with; everything else was resolvable.

**Media: DECIDED — feature-grouped (owner, Inbox).** Facade + 6 deep modules: `Media.FFmpeg`,
`Media.Verification`, `Media.Metadata`, `Media.Artwork` (shared machinery), `Media.Chapters` (the
chapter feature whole: write/restore/state + pure rules + preservation checks), `Media.Preparation`
(prepare_source + embed_cover, candidate-phase work).

**Storage: owner asked to see the medium granularity before picking** — designed below as option M.

### Storage — 19+2 operations. The three coherent maps:

**Option A — coarse lifecycle modules (sol-leaning), facade + 3 deep modules:**

| Module | Operations | Holds |
|---|---|---|
| `Storage.PrivateTree` | (internal) | root/owner-marker/uid/mode validation, fsync machinery, trusted-file validation, test seams |
| `Storage.Ingest` | reserve_audiobook, discard_reservation, stage_upload, allocate/finish/resolve/discard_source_attempt, store_cover, resolve_cover, allocate/discard_candidate_attempt, expected_master_path, publish_master, resolve_master (14) | the whole birth pipeline: how a book's files go from upload to published master — reservation labels, staging/copy, source lifecycle, covers, candidate allocation, exclusive publish, master resolution (~800-900 lines) |
| `Storage.Artifacts` | replace_master, replace_candidate, claim/restore/resolve_chapter_backup, with_stable_view, sweep_chapter_backups (7) | the whole mutation+cleanup web: replacement engine, backup link/selection/claims/restore, stable-view bracket, sweep — writer/parser/cleanup of every swept artifact under ONE roof, ~1,000-1,100 lines |

- Grammars for swept artifacts live inside Artifacts (sol's writer/parser/cleanup rule) — strongest
  possible drift protection: no cross-module grammar dependency at all for swept artifacts. The
  only sweep work outside the family is empty-book/owner-marker reclaim, small and inevitable in
  any grouping. Cross-lifecycle grammar needs are thin: candidate basenames are two fixed literals.
- Pro: maximum locality for the mutation invariants — the replacement that writes a backup, the
  restore that selects it and the sweep that ages it sit in one file. Two story-shaped modules:
  how files are born (Ingest), how they are mutated and cleaned (Artifacts). Fewest files.
- Con: both lifecycle modules are large — the file-length navigation symptom persists at reduced
  scale; seven unrelated caller-facing operations (replacement vs sweep vs views serve different
  callers) share one module; Ingest merges the source-side and publication-side lifecycles whose
  only true link is sequence.

**Option M — medium: merge exactly the interlocking web, facade + 5 deep modules:**

| Module | Operations | Holds |
|---|---|---|
| `Storage.PrivateTree` | (internal) | same substrate |
| `Storage.Sources` | intake incl. covers (9) | same as fine |
| `Storage.Publication` | candidate/publish/master resolution (5) | same as fine |
| `Storage.Replacement` | replace_master, replace_candidate, claim/restore/resolve_chapter_backup, with_stable_view (6) | the safe-mutation family whole: the replacement engine PLUS everything that exists because replacement happens — the chapter backups it writes, the restore that consumes them (a replacement variant itself), the stable view that keeps bytes readable mid-replacement — and every swept-artifact grammar single-defined here, so writer/parser/cleanup share one roof without dragging the sweep in. ~700-800 lines telling ONE story: how masters and candidates are replaced safely |
| `Storage.Sweeper` | sweep_chapter_backups (1) | the honest cross-artifact walk, consuming grammars from `Storage.Replacement` — one directional dependency, still single-definition |

Why this is the honest middle rather than an arbitrary midpoint: coarse's only strong claim was the
interlocking web (replacement writes backups, restore consumes them, both share rename/marker/sync
machinery) — medium merges exactly that web and nothing more. The birth side splits at the natural
source/master boundary because it has no such coupling, only sequence. The sweep stands alone
because it is genuinely cross-artifact — but grammars do NOT need a central `Names` kernel: swept
artifact grammars live once in `Storage.Replacement` (the artifact owner) and the sweep reads them
there; non-swept grammars (labels, basenames, attempt names) co-locate with their lifecycle modules,
which is BETTER locality than fine's centralization. The drift-killer test survives intact: one
grammar definition, generated via the operation, interpreted by the sweep, proven round-trip.

Code-verified support: the sweep region (storage.ex:1866-2135) references ONLY mutation-family
grammars — `@backup_directory`/`@backup_file_name`/`@restore_claim_name` (backups),
`@replacement_in_progress`/`@replacement_temp_name` (replacement), `@send_view_name`→`@stable_view_name`
(views), the creation-posix parsers for those same families — plus the substrate's `@owner_file`.
No source/candidate/master basename grammars, no attempt names, no labels. Everything the sweep
interprets belongs to the mutation family in the first place, so grammar co-location in
`Storage.Replacement` costs the sweep exactly one dependency and buys single-definition without a
kernel module.

- Pro: every module tells one story at 250-800 lines; the invariant web reads in one file; no
  grammar kernel everyone depends on; dependencies acyclic (PrivateTree leaf; Replacement depends
  on it; Sweeper depends on Replacement's grammars + PrivateTree; Sources/Publication independent).
- Con: Replacement is the largest module at ~700-800 lines — one story, but a long one; the view
  bracket's conceptual fit ("exists because replacement happens") is true but one step removed —
  it is the family member most easily argued back out into its own module.

**Option F — fine per-artifact modules (deepseek), facade + 8 deep modules:**

| Module | Operations | Holds |
|---|---|---|
| `Storage.PrivateTree` | (internal) | same substrate as A |
| `Storage.Names` | (internal) | single definition of every strict artifact grammar: labels, source/candidate/master basenames, attempt names, backup/claim/temp/view/marker names, timestamp+posix parsing — pure leaf, producers and sweeper cannot drift |
| `Storage.Sources` | same 9 as Intake | intake lifecycle incl. covers |
| `Storage.Publication` | same 5 | candidate/publish/master resolution |
| `Storage.Replacement` | replace_master, replace_candidate | the shared marker/temp/produce/verify/rename/post-sync engine (calls ChapterBackups for the backup link) |
| `Storage.ChapterBackups` | claim/restore/resolve_chapter_backup | backup naming/selection/claims/restore-consume |
| `Storage.StableViews` | with_stable_view | the bracket: validation chain, bounded-retry link, best-effort release |
| `Storage.Sweeper` | sweep_chapter_backups | two-level scan, marker liveness, aging — one cross-artifact walk consuming Names |

- Pro: every module small and single-purpose (largest ~500 lines); grammars physically unable to
  drift (one leaf module); sweep honestly cross-artifact rather than pretending to belong to one
  lifecycle; dependencies form a clean acyclic DAG (Names/PrivateTree leaves → ChapterBackups →
  Replacement; Sweeper and StableViews independent).
- Con: the replacement↔backup↔restore invariant web spreads across three modules talking through
  Names and cross-calls — Replacement calls ChapterBackups for the backup link; restore reuses small
  pieces of the replacement machinery; more files, more indirection hops when tracing one artifact's
  life.

### Media — 6 operations. Convergence first, then the same axis:

Forced in BOTH options (usage topology, verified against the code): `Media.FFmpeg` (argv
construction, input isolation, muxer/encoder policy, progress/diagnostics parsing — the
media-specific invocation policy over Audio's execution substrate), `Media.Verification` (the
single strict decode gate + `verify_published_master`; the two verification families are already
separate in today's code — `verify_chaptered` composes its own preservation check chain instead of
using the gate — so sol's "don't conflate" is satisfied in both options), `Media.Metadata` (the tag
contract — what encode writes AND what verification expects, single definition), `Media.Artwork`
(artwork expectation/digest/compare/warning — same writer/verifier contract shape), and — crucially
— ONE pure chapter-knowledge unit: probed-chapter parsing, matching+tolerance, plan building, mark
normalization/ordering, ffmetadata generation. The parsing and matching halves of that unit are
consumed by both the verification machinery and the chapter operations (verified in code:
`verify_media`'s `check_chapters` parses and matches; `verify_chaptered` and `chapters_state`
reuse the same primitives), so the unit can never live inside a consumer module — it is a leaf in
every non-circular arrangement, and it stays ONE unit exactly as sol requires. The only open
question is whether the unit shares a file with the chapter operations or stands alone — which is
the A/B choice below. Implementation arrangement note (not owner-level): keep module dependencies
one-directional — the pure unit leaf-ward, gate and primitives mid-level, flows on top.

**Option A — feature-grouped (sol-leaning), facade + 6 deep modules:**

| Module | Operations |
|---|---|
| `Media.FFmpeg`, `Media.Verification`, `Media.Metadata`, `Media.Artwork` | (shared machinery, above) |
| `Media.Chapters` | write_chapters, restore_original_master, chapters_state — the chapter feature: pure chapter rules (plan building, mark normalization/ordering, ffmetadata generation, chapter parsing) AND the chapter remux operations AND their preservation check chain in one module |
| `Media.Preparation` | prepare_source, embed_cover — candidate-phase media work: probe chain, measure/loudnorm/encode, cover remux, normalization-check orchestration |

- Pro: the chapter arc — the codebase's hottest recent area — reads as one file: the rules a write
  must satisfy sit next to the write. Lifecycle-clean split: candidate-phase vs master-phase.
- Con: embed_cover's remux sits away from the other remuxes though it shares their shape
  (produce-at-temp + verify inside a Storage replacement callback); the module mixes pure rules
  with effectful ffmpeg flows, so internal arrangement needs slightly more care.

**Option B — technique-grouped (deepseek), facade + 7 deep modules:**

| Module | Operations |
|---|---|
| `Media.FFmpeg`, `Media.Verification`, `Media.Metadata`, `Media.Artwork` | (shared machinery, above) |
| `Media.Chapters` | (internal, pure) — chapter plan building, mark normalization/ordering, ffmetadata generation, parsing/state rules only; a leaf module with no effectful operations |
| `Media.Remux` | write_chapters, restore_original_master, chapters_state, embed_cover — all four effectful remux operations: identical-audio/copy checks, produce-at-temp orchestration, zero private-tree mutations (post-mutation) |
| `Media.Preparation` | prepare_source — measure/loudnorm/encode pipeline only |

- Pro: clean acyclic dependency DAG (FFmpeg/Chapters/Metadata leaves → Artwork/Verification →
  Remux/Preparation); pure rules physically separated from ffmpeg effects; remux shape (produce at
  temp + verify inside a Storage replacement callback) written once, reused.
- Con: the chapter feature's correctness rules and its operations live in different files — the
  hottest area needs two-file navigation; embed_cover (cover concern) roomed with chapter remuxes
  on technique affinity alone.

### Recommendation

One principle applied consistently: **group by artifact family and feature, not by file length —
but never let one module re-create the navigation problem.**

For Storage: **Option M** (updated after designing the middle ground) — fine was the initial
recommendation, but designing the medium split exposed that fine pays real costs (the interlocking
web spread over three modules, a grammar kernel everyone depends on) for a benefit that is mostly
file length, while medium's merges are exactly the ones the coupling evidence justifies and its
splits are exactly the ones the evidence leaves uncoupled. Coarse still fails the navigation test:
two unrelated-caller operations families merged at 1,100 lines.

For Media: **Option A — DECIDED by the owner.** — the forced extractions already happened in both options; what remains is
where the chapter arc's operations live, and feature-locality wins exactly where change is hottest:
the write a chapter plan must satisfy sits next to the plan rules, and the codebase's most recently
active area reads as one file. The candidate-phase/master-phase split (Preparation vs Chapters)
mirrors the storage lifecycle the operations act on. Option B's payoff — one remux-shape written
once — is real but thin: post-mutation, each remux flow is already a thin produce+verify callback
over the shared primitives, and the price is splitting the chapter feature's rules from its
operations across two files.

## Non-goals (carried from the reviews and mutation design)

- Typed-reference constructors / `%CandidateAttempt{}` rehydration cleanup — arch candidate 5,
  owner already chose minimal.
- Verification-contract redesign (`prepared.duration` drift) — separate candidate.
- Any new public operation, option, error atom or behavior change — the split is pure code motion.
- Moving `Media.Cover` — already a clean seam.
- Test reorganization, Ash/Oban/routes/schema changes, on-disk layout changes.

## Validation per slice (both PRs)

`mix compile --warnings-as-errors`, `mix format --check-formatted`, `mix ci` (tests,
`credo --strict`, `ex_dna --max-clones 0`, `reach.check --arch --smells`). The unchanged test suite
IS the proof of pure motion; any test edit in a facade PR is a smell except reach test-hint config.
