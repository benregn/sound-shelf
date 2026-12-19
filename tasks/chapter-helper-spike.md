# Chapter helper — Phase 1 spike notes

[Issue #215](https://github.com/benregn/sound-shelf/issues/215) · [spec](../SPEC-chapter-helper.md) · [plan](chapter-helper-plan.md). No library files or production routes were changed. Runs used FFmpeg and ffprobe **8.1.3** from `devenv shell` on arm64 macOS.

## T1 — Quiet-gap suggestions

Run `devenv shell -- python3 scripts/spikes/chapter-helper/gap_scan.py /path/to/chapterless.mp3`. The harness copies its input into a private disposable directory. For this run the input was itself a local copy of the supplied 82,361,252-byte MP3 (2:37:10.739, no embedded chapters). The original copy supplies the natural-gap count. A separate positive-control variant muted the 1, 2, 3, 4 and 5 seconds immediately before predetermined starts (900, 2400, 4200, 6600 and 9000 s) and wrote those starts as chapter metadata. `ffprobe` confirmed the key; `-map_chapters -1 -c copy` removed the chapters, and another probe confirmed none remained before scanning. This is a detector control, not a measure of recall on real chapter boundaries. The owner approved this synthetic answer key as sufficient for T1; no real chaptered book is required for this checkpoint.

The 20-second tone fixture has interior gaps ending at 4, 9 and 16 s (1, 2 and 4 s long), plus terminal silence. Entries below are `elapsed seconds / stderr bytes / suggested positions`; elapsed includes a duration probe for EOF, and silence ends at EOF do not count. Hits are one-to-one within ±0.25 s of a known start. “Off key” counts suggestions that didn't match the synthetic key; these were not independently classified as speech pauses or chapters.

| Noise / duration | Tone fixture | Unmodified book | Stripped control | Hits / misses / off key (control) |
| --- | --- | --- | --- | --- |
| −40 dB / 1.5 s | 0.14 / 1,304 / 2 | 6.19 / 8,226 / 44 | 7.69 / 8,712 / 47 | 4 / 1 / 43 |
| **−40 dB / 2.5 s** | 0.13 / 992 / 1 | 6.25 / 2,175 / 7 | 7.95 / 2,649 / 10 | 3 / 2 / 7 |
| −35 dB / 2.5 s | 0.14 / 995 / 1 | 7.52 / 2,986 / 12 | 7.39 / 3,458 / 15 | 3 / 2 / 12 |
| −35 dB / 3.5 s | 0.21 / 991 / 1 | 10.56 / 1,513 / 3 | 7.63 / 1,666 / 4 | 2 / 3 / 2 |

**Decision:** start with **−40 dB / 2.5 s**. It finds the three planted gaps that satisfy that duration while returning only seven candidates on the untouched book. The tone assertion verifies a single suggestion at 16.01 s, the gap *end*, not the start or EOF. Keep at most **150 suggestions** in time order; report truncation instead of implying a complete scan. The harness gives each scan and its duration probe a shared **30 s** budget; on timeout it reports an incomplete scan without suggestions or a score. The future UI must leave manual marking available. Start with a **page-bound asynchronous scan** using the existing media runner, not Oban: this long sample took 6–8 s at the chosen setting (10–11 s in reviewer runs), with under 3 KiB of diagnostics. Revisit with Oban only if representative slower hosts routinely time out or resumable scans become necessary. See FFmpeg's [`silencedetect` documentation](https://ffmpeg.org/ffmpeg-filters.html#silencedetect).

## T2 — Stream-copy chapter tagging

Run `devenv shell -- python3 scripts/spikes/chapter-helper/tagging.py NEW_DISPOSABLE_DIRECTORY`. The 24 s fixtures pair MP3 or AAC/M4A with one attached JPEG or PNG and all seven supported tags. Using [FFmetadata](https://ffmpeg.org/ffmpeg-formats.html#metadata), explicitly map the source audio, artwork and global tags and take chapters from the metadata input (`-map_chapters 1 -c copy`). Compare independent SHA-256 stream hashes (compressed audio and cover payload), disposition and the seven tags (`title`, `artist`, `album`, `comment`, `date`, `genre`, `composer`). All eight candidate remuxes preserved them. This is not a promise about arbitrary tags, artwork formats, chapter counts, or players.

| Requested first start | MP3 via ffprobe | AAC/M4A via ffprobe |
| --- | --- | --- |
| 5.123 s | 5.123 s | **0.000 s**, even with `-movflags +disable_chpl` |
| 0 s, explicitly marked | 0.000 s | 0.000 s |

Every second start was 13.456 s; first and second ends were 13.456 s and 24.000 s. `Chapter 1` and `Chapter 2` labels were exact. Use **±1 ms** container verification tolerance for this tested writing path; it does not excuse a timestamp moved to zero. MP3 stores ID3 chapters without another stream. M4A stores chapters in both a `chpl` atom and a chapter text track. In the late-start case, `chpl` retains 5.123 s and 13.456 s, but the first sample in the text track starts at 0 and lasts until 13.456 s. FFprobe and libmpv see the text-track timing. Terra independently verified that `-movflags +disable_chpl` removes the atom but still probes at 0.000 s. The harness reports `first_start_preserved` without asserting that the late M4A case must fail; publishing still requires the requested start to be preserved.

`player_check.py` opened both formats and both start cases using IINA’s bundled **libmpv 0.35.0-419** (null audio output, no user configuration; no GUI required). It saw both labels in each file, played from the opening, then selected the second chapter and measured playback at 13.431 s for MP3 and 13.456 s for M4A. The MP3 first chapter was visible at 5.098 s in the late case (about one encoder-delay frame from the container time), while playback still started at the opening. The M4A player also reported the late case's first chapter at zero. Reproduce on this Mac with `devenv shell -- env DYLD_FALLBACK_LIBRARY_PATH=/Applications/IINA.app/Contents/Frameworks /opt/homebrew/bin/python3 scripts/spikes/chapter-helper/player_check.py /Applications/IINA.app/Contents/Frameworks/libmpv.2.dylib NEW_DISPOSABLE_DIRECTORY/{late,zero}-jpg.{mp3,m4a}` (expand the braces from the calling shell).

**Decision:** Offer 0:00 as a selectable suggestion, never a forced mark. MP3 passes the tested stream-copy and pre-roll path. **Hold M4A publishing** under the current spec: a selectable zero does not make the nonzero case correct. Find a verified stream-copy path preserving a late first mark, or explicitly narrow supported formats before planning publication. Do not silently add or move a chapter to 0:00.

## T3 — Seek through the owned master

Run the two commands in [`seek.exs`](../scripts/spikes/chapter-helper/seek.exs) from `backend/` inside `devenv shell`, with project Postgres available. Choose a new absolute `NEW_WORK_DIR` under a real directory with no symlink components, such as the worktree's `scratch/`. On macOS, `/tmp` is a symlink, so using it here makes `Storage.stage_upload` return `:invalid_upload`. The script starts a separate loopback Bandit Plug, not a production route. It stages a private copy of the input into disposable storage, publishes only into that storage, and creates the ready record in a partitioned test transaction. The preview route passes only an audiobook ID and the server-owned scratch root to the existing `Library.master_download`; no browser path is used. It passes the resolved file/offset/length to `Plug.Conn.send_file/5` with inline media headers.

With the 82,361,252-byte MP3, curl observed 206 for bounded, suffix and open-ended single ranges; each 1,024-byte body matched the corresponding bytes of the input. An out-of-bounds offset got 416 with `Content-Range: bytes */82361252`. An unknown ID got 404. HEAD returned 200 and the full length without an attachment disposition. This is a feasibility harness; multipart ranges and conditional validators were not implemented.

On isolated **Chrome 159**, at a **390 px** viewport with **Fast 3G** throttling, native `<audio preload="metadata">` reported **9430.739 s**. The late preview button sought to **9310.739 s** and played through **9311.814 s**; pressing Enter on the focused button repeated the test through **9311.944 s**. DevTools showed a `bytes=0-` metadata request aborted by Chrome, followed by `bytes=80412672-` → **206**, `Content-Range: bytes 80412672-82361251/82361252`, length **1,948,580 bytes** (2.37% of the file, plus the partial metadata fetch). The browser buffered only the late span (9207.616–9430.739 s after the jump), not the whole book. This proves seeking on the MP3/Bandit/Chrome combination, not on all player and format combinations.

**Decision:** Add a separate inline preview through the existing owned-master resolution, with a single byte range handled using `send_file` offset/length and explicit range headers. Leave the existing attachment route untouched. This proves the feasibility of the route, not its behavior under concurrent file replacement; keep that separate from this spike.

## Checkpoint A

- **T1 gap scan — GO.** Use page-bound async scanning at −40 dB / 2.5 s, with a 30 s timeout and 150 suggestions maximum.
- **T2 chapter tagging — HOLD.** MP3 preserves the nonzero mark and opening audio; pinned FFmpeg's M4A path changes the first mark to 0:00. Resolve that or agree to narrow the supported formats before proceeding.
- **T3 browser seek — GO.** Chrome played a late preview through the same owned-master resolution using a 206 byte range, without receiving the entire file.

**Overall checkpoint: HOLD.** No Phase 2 implementation was started.
