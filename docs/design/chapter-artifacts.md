# Design: the chapter-write arc deepened in `Media.Chapters`

Status: FINAL — owner decisions locked in the Inbox thread "Architecture grilling:
chapter-artifacts module". Grilling phase 3 of improve-codebase-architecture; third and last of
the owner's sequence (mutations → facades → contracts → **artifacts**). Inputs:
`scratch/reviews/arch-modules-deepseek.md` (candidate 1), `arch-general-deepseek.md`,
`arch-modules-sol.md`, against the post-contracts shape in `scratch/refactor-contracts` @
`f0b826d`. Full evidence trail and adversarial-review corrections:
`scratch/reviews/grill-artifacts-design-draft.md`. NO implementation yet.

## 1. Owner decisions (locked)

1. **Shape: the decision, derivation and execution of the write/restore arc merge into one deep
   operation module** — positions in, outcome out; the worker evaporates to fetch-positions +
   one call + outcome mapping. (Approved as "vertical feature module"; the placement was then
   revisited — see 2.)
2. **Home: `SoundShelf.Media.Chapters`, deepened in place** — the owner's own revisiting. No new
   top-level namespace. Inside the media namespace every machinery call is same-namespace, so
   the reach boundary needs zero surgery while the execution still merges fully (one probe).
3. **Justifiable access to media internals goes through expanding the `SoundShelf.Media`
   facade** — the owner's note, recorded as the standing mechanism; no `internal_callers`
   openings anywhere. Applied in this design to the plan derivation (§3).
4. **The knowledge leaf extracts to `Media.ChapterShape`** — parse/match/tolerance/supported
   chapters, renamed out of the fused `Media.Chapters`.
5. **Migration: one PR** — the contracts precedent; the blast radius is smaller.

## 2. What the grilling verified in code

1. **Two of the original scan's three complaints are already fixed by the merged sequence.**
   Post-mutations, Storage owns every grammar, the backup/claim/restore machinery and the sweep,
   consolidated in `Storage.Replacement`. Extracting that machinery fails the deletion test — it
   would move complexity, not concentrate it — and contradicts two ratified decisions ("Storage
   owns every private-tree mutation", "Storage stays content-agnostic"). The filesystem machinery
   stays in Storage; it was never the real deepening surface.
2. **The chapter-write decision is split across the worker↔Media seam — one decision, two
   modules, three probes.** Post-chunk-C: the worker probes through `ProbedMaster` for the codec,
   derives the plan in Library, calls `Media.chapters_state` (probes again) for classification,
   interprets the tri-state in the worker, then `Media.write_chapters` probes a third time and
   executes. The classification and the decision are two halves of one question living in two
   namespaces; the restore side repeats the shape.
3. **`Media.Chapters`↔`Media.Verification` is a mutual dependency in the contracts shape.**
   chapters.ex builds/checks `PreservationContract` while verification.ex and both contracts
   consume its parsing/matching/tolerance knowledge. The cause: `Media.Chapters` fuses pure
   knowledge (zero deps) with the operations. The leaf extraction breaks the cycle; verified:
   Verification consumes only pure knowledge, never operations.
4. **The AAC/M4A first-chapter rule has two homes in two layers** — `WritePlan` adjusts in
   Library, `check_first_chapter_start` guards in Media. One container rule that can drift
   silently. The review page shares the derivation (audiobook_live/chapters.ex:388), so it is
   user-facing truth.
5. **The artifact lifecycle's feature truth spreads thinly but shallowly** — availability
   (`RestoreOriginalStatus`), protection (`RestoreOriginal`'s claim), consumption (worker+Media),
   sweep (maintenance worker). Each composition is already small and in the mandated Ash-action
   shape; verified no hidden coupling (`consume_restore_claims` deliberately removes all claims
   of the consumed backup including the action-level one). Not a deepening target — they stay.
6. **`Media.Chapters` already orchestrates everything the deepened module needs** — it calls
   `Storage.resolve_master`/`replace_master`/`restore_master_backup` directly today
   (chapters.ex:30,36,45,48). This is the fact that settled the placement: the module's content
   is media operations, and the spanning of media+storage is what media operations already do.
7. **The reach architecture policy** (`backend/.reach.exs`, enforced in `mix ci`) fires
   `public_api_boundary` when a caller outside the `SoundShelf.Media` namespace calls media
   implementation modules — verified against the reach source. In-place placement makes every
   machinery call same-namespace: **zero reach changes of any kind** — no internal openings, no
   public listings, no layer entries. The one cross-namespace consumer (the review page's plan
   derivation) is served through the existing `write_plan` Ash action delegating to a facade
   operation — exactly the seam the reach config's own comment blesses: "the write policy the
   chapter page and the write worker must agree on… sharing one derivation keeps the reviewed
   preview identical to what lands in the file."
8. **Positions input is feasible with no correctness blocker** (adversarial-verified): WritePlan
   never customizes titles (always "Chapter N"), within-duration validation runs inside the
   operation after derivation exactly as today, positions are neutral data, and "Chapter N"
   titling is file-content policy — both honest in a media module that already carries product
   policy (`:chapters_exist` exists because "the chapter helper exists for chapterless books").
9. **Probe-merge safety is comparative, not absolute** (adversarial correction). The only
   in-system mutators of the master inode are the chapter write/restore themselves, serialized by
   per-book job uniqueness; the sweep never touches the master path; embed_cover is
   pre-publication; delivery is read-only. External modification is physically possible and
   unprotected in both shapes — today's second probe is not atomic with the remux either. What
   the merge eliminates is the stale-classification window between `chapters_state` and
   `write_chapters` — strictly an improvement.
10. **Delivery consumes stable views, not chapter knowledge; chapter-aware delivery is future.**
    SPEC-yoto-delivery v0.5 decides chapters-vs-tracks ("temporary per-destination files only").
    Nothing is built for it now; the leaf is the seam it will consume. The stable view is a
    generic master-read artifact — not chapter arc — and stays in Storage.
11. **Append (PR #231) conflict surface: none** — verified file-by-file. Its chapters are Yoto
    playlist chapters, not embedded ones; it shares only `with_stable_view`/`ValidateMaster`,
    which this refactor doesn't touch.
12. **The blast radius is bounded** — exactly one consumer worker for the three media operations;
    exactly two callers of the write-plan derivation (worker, review page); the storage test
    suites survive untouched.

## 3. The deepened shape

`Media.Chapters` collects the whole arc: positions in, one probe, plan derivation,
classification, remux, verification, commit — outcome out. The knowledge leaf extracts beside it.

```
Library workers/actions (job policy, eligibility, enqueue — thin, unchanged in kind)
        │  calls the media facade (public, as today)
        ▼
SoundShelf.Media  ← facade: write_chapters/restore_original_master delegates change contract;
        │           chapters_state deleted; chapter_plan/2 delegate added (owner decision 3)
        ▼
Media.Chapters  ← the deep module: positions → probe once → derive → classify → remux →
        │         verify → commit → outcome
        ├── Media.ChapterShape (pure knowledge leaf: parse/match/tolerance/supported — renamed)
        ├── Media.Verification.PreservationContract (consumed, not owned)
        ├── Media.FFmpeg / Audio (invocation substrate)
        └── Storage (artifact lifecycle — untouched)
```

Dependency check: acyclic — Verification depends on the leaf, operations depend on Verification
and the leaf, the leaf depends on nothing. The mutual dependency is gone by construction, inside
one namespace.

### Interface (the test surface)

`Media.write_chapters(reference, positions_ms, opts)` — facade contract change:

```
{:ok, outcome} | {:error, atom}
outcome :: :written | :already_written | :chapters_mismatch
```

The input is the book's draft positions in milliseconds — not a write-shaped chapter list. The
operation owns the whole pending-write derivation internally: one probe yields codec and
duration, the codec-adjusted plan is derived inside, classification and execution run against
that one probed truth. Titles are always the generated "Chapter N". The tri-state outcome is the
file's own truth; the worker maps it to job results (`:written`/`:already_written` → `:ok`,
`:chapters_mismatch` → discard) — the mapping stays job policy. All machinery failures stay
`{:error, atom}` with today's exact atoms, and **the atoms stay distinct per failure site** —
today's `master_unreadable`/`probe_failed`/`write_failed` are separate bounded warning events and
one operation must not collapse them. `:written` carries the backup's owned relative path under
`:backup_path` as today.

`Media.restore_original_master(reference, opts)` — same shape:

```
{:ok, outcome} | {:error, atom}
outcome :: :restored | :already_chapterless
```

`restored` carries `:restored_backup_path` as today. `already_chapterless` is the file truth;
the worker keeps its attempt-count interpretation (first attempt → discard `:not_saved`; retry →
`:ok`). `:backup_missing` stays an error atom with the worker's discard mapping unchanged.

`Media.chapter_plan(positions_ms, codec)` — the new facade delegate of the shared derivation
(owner decision 3: justifiable access goes through the facade). Same output as today's
`WritePlan.run`. Its consumers: the `write_plan` Ash action (thin delegation — the review page's
seam, unchanged interface). The worker never calls it — the operation derives internally. The
codec first-start rule now has one home: the derivation adjusts, the operation verifies — same
module, adjacent code. The `WritePlan` actions-module file is deleted; the Ash action itself
stays and forwards to the facade.

### The worker after

Write half: fetch record (not-found/not-ready stay discards) → resolve the owned reference →
fetch draft positions (empty stays the `:no_marks` discard) → one facade call → map outcome →
announce. The worker needs only the typed reference — **`ReadyMaster` suffices, not
`ProbedMaster`**: the codec probe the worker performs today exists only to feed the plan
derivation, now inside the operation. Chunk C's concurrent rewiring of this worker onto
ProbedMaster is transitional, not load-bearing — the artifacts implementation drops the worker's
probe composition back out. Every retry semantic is preserved atom-for-atom: resolution and probe
failures surface as distinct error atoms out of the operation and stay retriable exactly as
today.

### The leaf

`Media.ChapterShape` — the pure chapter-shape knowledge renamed out of the fused module:
`chapter/1` parsing, `supported_chapters`, `chapter_match?`, the tolerances
(`chapter_tolerance/1`, the one-millisecond write tolerance), `check_chapters`,
`check_remuxed_chapters`, `check_copied_chapters`. Verification's three modules retarget their
imports; nothing outside the media namespace consumes it. Plan *construction* and mark
validation are write-specific and stay with the operations — the leaf is parse/match/tolerance
only.

## 4. What moves, what stays

| Seam | Verdict | Where it lives after |
|---|---|---|
| write/restore classification + decision | **moves in** | `Media.Chapters` |
| plan derivation + codec first-start rule | **moves in** | `Media.Chapters` (facade-shared) |
| ffmeta generation + remux invocation | **stays in place** — already there | `Media.Chapters` |
| backup content verification (`verify_original_backup`) | **stays in place** — already there | `Media.Chapters` |
| chapter-shape knowledge (parse/match/tolerance/supported) | **extracts** beside it | `Media.ChapterShape` |
| backup/claim/restore filesystem machinery | **stays** — deletion test fails extraction | `Storage.Replacement` |
| stable view | **stays** — generic master-read artifact | `Storage` |
| sweep + grammars incl. `.ffmeta` branch | **stays** — mutations-ratified | `Storage.Sweeper` |
| queue-state ownership, eligibility, lock (candidate 3) | **stays** — separate candidate | Library |
| `SaveChapters`/`RestoreOriginal`/`RestoreOriginalStatus` compositions | **stay** — thin Ash-action shapes | Library |
| master-read composition (`ProbedMaster`) | **stays** — contracts boundary | Library |
| `write_plan` Ash action | **stays** — thin delegation, the page's blessed seam | `Library.ChapterWrite` |
| LiveView display-side normalization | **stays** — presentation, contracts-decided | web |

## 5. Resolved decisions (owner-visible, vetoed by none)

- **The chapters_state/write decision-merge is in scope.** The contracts non-goal note assigned
  it to the write-state candidate, but that candidate is about *queue-derived* state while the
  decision-merge is *file* truth — artifact interpretation, inseparable from this candidate.
  The queue-state ownership remains a viable separate future grilling.
- **The `:chapters_exist` atom disappears — a deliberate contract change**, honestly stated: the
  operation's contract changes from "never writes over embedded chapters" to "classifies and
  decides". Foreign chapters are a `:chapters_mismatch` classification — refused, never written —
  so the protection survives in stronger form. Exactly one test asserts the atom (a direct media
  call); it rewires.
- **The contracts boundary is respected whole**: `Media.Verification` owns both contracts (the
  module consumes them, same namespace); Library owns the master-read composition (untouched);
  Storage stays content-agnostic (the module performs no private-tree mutation of its own — every
  commit goes through `Storage.replace_master`/`restore_master_backup` as today).
- **No speculative delivery read** — the leaf is the seam chapter-aware delivery will consume;
  nothing is built for it now.
- **`.ffmeta` grammar stays in the sweep** — one regex branch, mutations-ratified; per-producer
  grammar injection is machinery for one suffix.
- **Error atoms frozen** except the `:chapters_exist` removal; atoms stay distinct per failure
  site so the worker's bounded warnings keep their granularity.

## 6. Tests

- **Survive unchanged**: replace_master_test (17), chapter_backup_sweep_test (11) — the storage
  seam does not move. The save/restore library suites (25+10) — same outcomes, same atoms, same
  job behavior; the worker is thinner but externally identical.
- **Rewired, same assertions**: chapter_write_test (12) — same facade, same real-ffmpeg fixtures;
  the inputs become positions and the assertions retarget the outcome shape. The one
  `:chapters_exist` case (writes the same marks twice) becomes an `:already_written` idempotency
  case; a foreign-chapters case becomes a `:chapters_mismatch` classification case.
- **New**: the tri-state write classification through the facade (already_written /
  chapters_mismatch as outcomes, not job mappings); the one-home codec first-start rule
  (derivation and guard agreeing by construction); positions-input validation.
- **Moved**: WritePlan's pure tests move with the derivation to the facade operation.
- **Deleted**: `chapters_state` as a public operation and its direct tests — absorbed into the
  write.

## 7. Glossary

`GLOSSARY.md` gained **chapter-write arc** as a side effect of this grilling (added already, at
the start of the arc section — the term the section's other terms hang off; its module reference
updated to `SoundShelf.Media.Chapters` with this finalization). No ADR: the candidate was
accepted, not rejected.

## 8. Non-goals

- The chapter-write-state ownership consolidation (queue-state vocabulary, LiveView state
  derivation, `MasterEligibility`) — a viable future grilling, untouched.
- Chapter-aware delivery and any new read operation for it — YAGNI until v0.5.
- The private-tree substrate extraction (arch candidate 4) and reference typing (candidate 5).
- Stable-view, sweep, grammar, retention, claim-timing or replacement-ordering changes of any
  kind — the artifact machinery is behavior-frozen.
- `.ffmeta` grammar relocation; LiveView display-side normalization.
- Any behavioral change beyond the `:chapters_exist`→classification contract change.

## 9. File-by-file change list (ONE PR)

- `backend/lib/sound_shelf/media/chapters.ex` — the deepened module: positions input, plan
  derivation and first-start rule moved in, classification+decision merged into write/restore,
  knowledge extracted out. `chapters_state` deleted.
- `backend/lib/sound_shelf/media/chapter_shape.ex` — NEW: the pure knowledge leaf
  (`Media.ChapterShape`).
- `backend/lib/sound_shelf/media.ex` — `write_chapters`/`restore_original_master` delegate
  contracts rewritten honestly (positions in, outcome out); `chapters_state` delegate deleted;
  `chapter_plan/2` delegate added.
- `backend/lib/sound_shelf/media/verification.ex`, `verification/source_contract.ex`,
  `verification/preservation_contract.ex` — knowledge imports retargeted to `Media.ChapterShape`.
- `backend/lib/sound_shelf/library/chapter_write_worker.ex` — slimmed: `ReadyMaster`, positions,
  one facade call, outcome mapping; announcements unchanged.
- `backend/lib/sound_shelf/library/chapter_write/actions/write_plan.ex` — deleted; the
  derivation lives in media.
- `backend/lib/sound_shelf/library/chapter_write.ex` — the `write_plan` action now delegates to
  `Media.chapter_plan/2`; moduledoc updated to the queue-truth-plus-shared-derivation scope.
- `backend/lib/sound_shelf_web/live/audiobook_live/chapters.ex` — unchanged (it already calls
  `Library.chapter_write_plan`, whose interface is unchanged).
- `backend/test/sound_shelf/media/chapter_write_test.exs` — positions inputs, outcome-shape
  assertions, atom remaps per §6.
- Write-plan tests move with the derivation; `chapter_write` action tests updated for the
  delegation.
- `GLOSSARY.md` — the arc term (done in this grilling).

Zero changes to: `.reach.exs`, every storage file, every yoto file, the sweep worker, the job
events, `SaveChapters`/`RestoreOriginal`/`RestoreOriginalStatus` (their compositions already
call the same seams), `MasterEligibility`.

## 10. Validation

`mix compile --warnings-as-errors`, `mix format --check-formatted`, `mix ci` (tests,
`credo --strict`, `ex_dna --max-clones 0`, `reach.check --arch --smells`). Behavior-preserving
except the deliberate `:chapters_exist` contract change; every other atom, outcome and ordering
is frozen. The reach pass validates with zero configuration changes — itself proof the placement
is inside the architecture's grain.
