# Issue #151 test-split evidence note (partial result)

Companion note for the partial change proposed under issue #151 ("split large async
backend test modules to improve parallel execution"). **This PR is deliberately
partial: it contains only the `MasterTest` split. The issue remains incomplete.**

## What changes

- `test/sound_shelf/media/master_test.exs` (58 tests) is replaced by seven cohesive
  `async: true` modules: `MasterPreparationTest` (8), `MasterAacPreparationTest` (10),
  `MasterAacRejectionTest` (5), `MasterInputIsolationTest` (7),
  `MasterCandidateRejectionTest` (15), `MasterPublishedMasterTest` (8),
  `MasterChapterTest` (5). Test bodies are byte-identical to the originals; the title
  ledger is 58/58.
- 17 private helpers moved verbatim to `test/support/master_helpers.ex` as `def`
  (plus `on_exit/1` import and `SoundShelf.Audio` alias there). No production code,
  fixture, timeout, tag, or fault-injection change; suite stays 631 tests.
- `test/support/module_timing_formatter.ex` (test env only): a passive
  `ExUnit.Formatter` writing module start/finish JSONL records. No dependencies
  added; it does not enable trace mode or alter scheduling.

## Configuration used for measurement

Isolated `MIX_TEST_PARTITION=_issue151` (own database + storage root only),
`ERL_FLAGS="+S 4:4"` (schedulers_online = 4 → configured `pool_size = 8`),
`--max-cases 20`, `--seed 854490`, one suite at a time. Elixir 1.20.4 / OTP 29,
FFmpeg 8.1.1, 10-core macOS under ordinary ambient load.

## Measured result (in that environment)

Suite-start→last-module-finish receipt spans from retained timing JSONL:
baseline median 169.98s (MAD 0.38) → post median 160.00s: **about −10s (~6%)**,
~26× baseline noise. The seven modules overlap for 12.6–13.4s; the family envelope
drops from ~103s to ~34s. `mix ci` and focused/randomized-seed runs were reported
green; raw CLI logs were not retained, so pass counts/CI are reported outcomes,
not artifact-reconstructible ones.

## Timing limitations (read before citing numbers)

- Records are formatter *receipt* timestamps, not event-emission timestamps, and
  were written by two formatter revisions (earlier runs lack `suite_finished`).
- JSONL counts test entries, not outcomes; it carries no seed/max-cases/exit
  status. Numbers above are module-span/receipt measurements, not test-result
  records.
- The ~10s result is established only for this capped local configuration; it is
  not evidence for an uncapped machine or CI runner.

## Explicit no-go outcomes (attempted and rejected under the same configuration)

- **`ImportWorkerTest` (26 tests, `DataCase`):** a five-module split was built and
  focused-green but was *reported* to fail full suites twice (6 collateral
  failures each; `queue_timeout` signatures consistent with the 8-connection
  pool). Reverted byte-identical. Neither "unsplittable" nor "a larger pool fixes
  it" is established — that is a separate experiment.
- **`MasterTagsArtworkTest` (21 tests, DB-free):** a five-module split was built
  and passed everything, but post samples were nominally slower than a drifting
  baseline under variable load — *no demonstrated improvement*. Withdrawn; the
  original module is unchanged.

## Status

Issue #151 remains open: one of three targeted splits is accepted with credible
local evidence; the other two need a differently configured, separately approved
benchmark environment before any benefit could be claimed.
