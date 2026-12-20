# Chapter helper verification

Issue: [#218](https://github.com/benregn/sound-shelf/issues/218) · Branch: `feat/218-chapter-verify` · Verification date: 2026-12-20

This is the phase-4 verification record for [SPEC-chapter-helper.md](../SPEC-chapter-helper.md) and the [chapter-helper plan](../tasks/chapter-helper-plan.md). The full browser journey first ran when the implementation base was `5fa08f4`. After review moved the base forward, the branch was rebased onto the current `feat/217-chapter-write` head `e950012b` (`fix(chapters): consume restore claims only after success`, itself following the terminal-write/restore-claim fixes in `ae4b64a`) and the failure/race tests plus a fresh restore, write and playback cycle were repeated on that integrated stack. The #218 changes above the base are documentation and test-only; they do not change the runtime implementation. The media fixtures are generated synthetic signals, not real recordings. No Yoto account or network service was involved.

## Result

**Pass on the integrated `e950012b` stack.** The long-book browser journey, AAC/M4A first-chapter behavior, compatible-player check, restore path, race/failure tests and backend checks passed. The support statement is deliberately narrow: verified current master formats and the observed players below, not every player or input file.

The small tracked reproducibility record is [chapter-helper verification evidence](chapter-helper-verification-evidence.md). It contains the exact browser byte-range result, player inputs/outputs, hashes, regeneration commands and integrated-stack test results. Bulky screenshots and complete logs are explicitly local-only supporting artifacts, not evidence required from a fresh checkout.

## Environment

- FFmpeg/FFprobe 8.1.3 from the repository-pinned devenv environment.
- Elixir 1.20.4 on Erlang/OTP 29.
- Google Chrome 159.0.0.0 on macOS, driven through the operator's real browser with Ardia.
- IINA's bundled libmpv, `mpv 0.35.0-419-gf79458476b-dirty`, used as the compatible chapter-reading player.
- Local Phoenix application at `http://127.0.0.1:4000`, with project Postgres from `devenv up`.

## Integrated race-fix re-verification

The final base includes the two race-fix layers: `ae4b64a` makes terminal writes require a fresh master probe and in-transaction terminal-job identity check before a queued mark edit can commit, and makes accepted restores create fresh hard-link claims so the monthly sweep cannot delete the only original before the worker uses it; `e950012b` consumes those restore claims only after a successful atomic restore. These implementation paths were inspected after the rebases.

The relevant failure/race suites passed on the final integrated tree: **90 tests**, seed 855736, covering terminal-write re-probing for mark and unmark, pre-replacement editability, restore claim protection across the sweep, stale-claim rejection, save/restore exclusion and stale-page refusals.

A fresh browser cycle then ran against the real application compiled from the final rebased worktree:

1. The long book began in its saved chaptered state, SHA-256 `e47c815fa36ee2ad0585a52f7b1f166d2f4a9ed1ce1bae1bf04df474f24b5349`, with four embedded chapters and one backup.
2. Chrome restored the original through **Restore original file**. The page returned to the editable draft with the same four marks; the master again had the original SHA-256 `b503c24678e0e39c10d27461518296f8f7b4fbf9f0ac97044ca2009edf89c1a6`, no embedded chapters and no remaining backup or restore-claim files.
3. Chrome saved those marks again through the native **Save chapters to file** button. The page became the read-only chapter list **Chapter 1 0:00**, **Chapter 2 20:00**, **Chapter 3 40:00**, **Chapter 4 1:04:30**, with **Restore original file** available.
4. FFprobe verified the written chapters at the expected times. The chaptered master SHA-256 was again `e47c815fa36ee2ad0585a52f7b1f166d2f4a9ed1ce1bae1bf04df474f24b5349`, and one backup existed.
5. IINA/libmpv played that final application-written MP3 and chapter-seeked to Chapter 4 at 3869.974943 s; the exact output is in the tracked evidence record. The chaptered file was left in place for reviewers.

This repeat is the authoritative write/playback/restore evidence for the final integrated stack. The earlier full walkthrough remains the evidence for scan, preview, marking, reload and layout behavior, and their results are reproduced below. The edit-gating and restore-claim surfaces changed by the base fixes are covered directly by the failure/race suites above; the critical restore/write/playback cycle was repeated end-to-end.

## Long-book journey evidence

The long fixture was a generated 3,900-second stereo 44.1 kHz MP3, 15,529,885 bytes before import, with no chapters and three bounded digital-silence gaps ending at 1,200.007 s (20:00), 2,400.014 s (40:00) and 3,870.000 s (1:04:30). It was uploaded through the real local import form as **Chapterless 65 Minute Journey Book** and reached `ready`.

The exact range request/response and regeneration commands are tracked in [the evidence record](chapter-helper-verification-evidence.md). Full browser JSON and screenshots are local-only artifacts identified there.

| Journey step | Observed result |
| --- | --- |
| Quiet-gap scan | Completed in 5.077 s in the browser. It offered exactly 0:00, 20:00, 40:00 and 1:04:30; no truncation or failure. |
| Late preview without downloading the book | Previewing 1:04:30 played 3868.000–3869.175 s of the 3,900 s file. Chrome made one media request with `Range: bytes=15335424-`; the response was HTTP 206 with `Content-Range: bytes 15335424-15530380/15530381` and `Content-Length: 194957`. |
| Keyboard operation | Tab moved from **Mark start here** to **Scan for quiet gaps**, and Enter started the scan. A manual mark was also made by focusing **Mark start here** and pressing Enter. The player is the browser's native audio control and appears in the tabbable control list. |
| Out-of-order marking and renumbering | 1:04:30 was marked first and became Chapter 1. Marking 20:00 next made 20:00 Chapter 1 and 1:04:30 Chapter 2. After also marking 40:00 and 0:00, the stored order was 0:00, 20:00, 40:00, 1:04:30. |
| Manual mark and unmark | A manual 1:04:29 mark became Chapter 4 and moved the scan-marked 1:04:30 to Chapter 5. Unmarking the manual row restored the four intended chapters and numbering. |
| Reload before publishing | The same four rows, in the same playback order, were restored after a browser reload before anything was written to the file. |
| Narrow layout | At 390×844 CSS pixels there was no horizontal overflow (`documentScrollWidth` and `bodyScrollWidth` both 390). The audio control, scan button, manual-mark button and save button were visible; the save action was performed at this width. Desktop screenshots at 1280×900 were also captured. |
| Saved view | After save, the page showed the read-only file chapters **Chapter 1 0:00**, **Chapter 2 20:00**, **Chapter 3 40:00**, **Chapter 4 1:04:30** and offered **Restore original file**. |

The saved MP3 was probed independently with FFprobe in both the initial pass and the fresh integrated write:

| Chapter | Start | End |
| --- | ---: | ---: |
| Chapter 1 | 0.000000 | 1200.007000 |
| Chapter 2 | 1200.007000 | 2400.014000 |
| Chapter 3 | 2400.014000 | 3870.000000 |
| Chapter 4 | 3870.000000 | 3900.000000 |

The compressed audio stream hash was identical in the chaptered master and the retained pre-chapter backup (`3faab44dcc65dc04a777bfbd822686137070116295f4217867d1c864e0838b31`). The probed non-chapter tags were identical. The browser long-book fixture carried no artwork; artwork preservation is covered by automated media/chapter-write fixtures.

## Compatible-player evidence

IINA's bundled libmpv read the saved long MP3's four chapter labels exactly as `Chapter 1` through `Chapter 4`, started playback, and a chapter seek to Chapter 4 landed at 3869.974943 s. libmpv reports the MP3 chapter positions about 25 ms earlier than the container times because of MP3 encoder delay: Chapter 1 appeared at -0.025057 s, Chapter 2 at 1199.981943 s, Chapter 3 at 2399.988943 s and Chapter 4 at 3869.974943 s. FFprobe reports the container times themselves exactly as written. This is a player timeline observation, not a rewrite or re-encode.

The integrated-stack player check used the actual application-written MP3 after the rebase, not a disposable remux. Its exact output is tracked in [the evidence record](chapter-helper-verification-evidence.md).

## Restore evidence

The restore path was exercised through the browser in the original pass and again on the final integrated `e950012b` stack. The button's confirmation copy was recorded before enabling confirmation programmatically for the automation:

> Restore the original file? This replaces the chaptered file. The saved chapter marks stay stored and become editable again.

After each restore:

- the page returned to the editable draft helper;
- the same four marks remained stored and editable;
- the master SHA-256 was again `b503c24678e0e39c10d27461518296f8f7b4fbf9f0ac97044ca2009edf89c1a6`, byte-identical to the pre-chapter master;
- FFprobe reported no embedded chapters;
- the consumed backup was no longer present.

Repeated saves produced the same chaptered-file hash for the same original and marks. On the integrated stack, save-after-restore was repeated and the chaptered file was left in place for independent reviewer playback.

## AAC/M4A first-chapter caveat evidence

A generated 24-second mono 44.1 kHz AAC/M4A file was imported through the same browser upload path. In its chapter helper the player position was set to 13.456 s and the manual mark was made through the normal button. The draft row showed the late mark as `Chapter 1 0:13`, while the review before writing showed:

- `Chapter 1 starts at 0:00`

After save, both the saved view and FFprobe showed exactly one chapter, `Chapter 1`, from 0.000000 to 24.009000. IINA/libmpv read that chapter at 0.0 s. The exact FFprobe and player outputs are tracked in [the evidence record](chapter-helper-verification-evidence.md).

An independent ffmetadata probe also reproduced the underlying container behavior: requesting a first AAC/M4A chapter at 5.123 s produces a probed first chapter at 0.000 s, while the second chapter keeps 13.456 s.

The user-facing consequence is important: if the first draft mark is late in AAC/M4A, it becomes the first chapter's title at 0:00; no separate chapter is invented at the late position. To make a later boundary a separate chapter, the listener must also mark 0:00, making the later boundary Chapter 2 or later. The review shows the adjusted starts before the write.

## Backend checks

The plan's original backend-check commands passed on the pre-rebase pass: the two focused test commands each had 99 passed, and `mix compile --warnings-as-errors`, `mix assets.build` and `mix ci` all exited 0 (`mix ci`: 1,144 passed). After the rebase, verification was repeated on the integrated tree:

| Integrated check | Result |
| --- | --- |
| Failure/race suites listed in the evidence record | exit 0 — 90 passed, seed 855736 |
| `mix test test/sound_shelf/media/chapter_write_test.exs` | exit 0 — 12 passed, seed 877335, including the new PNG-artwork digest fixture |
| `mix assets.build` | exit 0 |
| `mix ci` | exit 0 — 1,152 ExUnit tests passed, seed 202771; 13 JavaScript hook tests passed; strict Credo, duplication and architecture checks clean |

`mix ci` includes `compile --warnings-as-errors`, format, all ExUnit tests, JavaScript hook tests, strict Credo, duplication and architecture checks.

## Verified formats and limits

- **Containers/codecs covered here:** MP3 audio in an MP3 container and AAC audio in an M4A/MPEG-4 container, which are the current master formats. The browser evidence used a 44.1 kHz stereo MP3 and a 44.1 kHz mono AAC/M4A.
- **Writing:** chapter writing remuxes with stream copy; it does not re-encode the audio. Compressed-audio identity and non-chapter tags were verified on the long MP3. Automated fixtures now cover supported JPEG and PNG attached-picture preservation across chapter writing in both containers.
- **Chapter times:** FFprobe exposed millisecond container times exactly as written on the generated fixtures. libmpv's MP3 timeline was shifted about 25 ms by encoder delay; the AAC/M4A player times were exact.
- **First chapter:** The phase-1 spike and automated media tests show that MP3 preserves a late first start. AAC/M4A cannot represent that shape through this muxing path, so chapter 1 is written at 0:00 and the adjusted start is shown before and after writing.
- **Scan:** suggestions are ends of quiet gaps detected at −40 dB for at least 2.5 s. A scan has a shared 30 s probe/scan budget and keeps at most 150 suggestions. Silence running into the end of the file is not suggested. The 65-minute fixture completed in about 5 s, but the budget is the guarantee, not a universal runtime promise.
- **Preview:** the preview route serves the owned master inline with byte ranges. The observed Chrome late-preview request used one partial response. This is evidence for Chrome 159 and this server path, not a promise about every browser's buffering strategy.
- **Players:** chapter reading was verified with IINA's bundled libmpv 0.35.0-419. Players differ in how they expose MP3 encoder delay and container chapters; support is not claimed for every player.
- **Editing and restore:** written chapters are read-only in the helper. While the private backup remains, **Restore original file** replaces the chaptered file with the original, consumes that backup and returns the stored marks to an editable draft. Backups are retained for at least 30 days; the monthly sweep removes expired backups, so exact deletion can happen later than the thirtieth day. Once the backup is consumed or expired, the written chapters cannot be changed through this helper.
- **Scope:** only ready audiobooks whose owned masters have no embedded chapters are eligible. Existing embedded chapters are not rewritten. Chapter titles are the fixed sequential `Chapter 1`, `Chapter 2`, … labels; there is no waveform editor or chapter-title editor.
