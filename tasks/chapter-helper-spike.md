# Chapter helper — Phase 1 spike notes

[Issue #215](https://github.com/benregn/sound-shelf/issues/215) · [spec](../SPEC-chapter-helper.md) · [plan](chapter-helper-plan.md). No library files or production routes were changed. Runs used FFmpeg and ffprobe **8.1.3** from `devenv shell` on arm64 macOS.

## T1 — Quiet-gap suggestions

Run `devenv shell -- python3 scripts/spikes/chapter-helper/gap_scan.py /path/to/chapterless.mp3`. The harness copies its input into a private disposable directory. For this run the input was itself a local copy of the supplied 82,361,252-byte MP3 (2:37:10.739, no embedded chapters). The original copy supplies the natural-gap count. A separate positive-control variant muted the 1, 2, 3, 4 and 5 seconds immediately before predetermined starts (900, 2400, 4200, 6600 and 9000 s) and wrote those starts as chapter metadata. `ffprobe` confirmed the key; `-map_chapters -1 -c copy` removed the chapters, and another probe confirmed none remained before scanning. This is a detector control, not a measure of recall on real chapter boundaries.

The 20-second tone fixture has interior gaps ending at 4, 9 and 16 s (1, 2 and 4 s long), plus terminal silence. Entries below are `elapsed seconds / stderr bytes / suggested positions`; elapsed includes a duration probe for EOF, and silence ends at EOF do not count. Hits are one-to-one within ±0.25 s of a known start. “Off key” counts ordinary/background pauses relative to the synthetic key; parts of the real book were not independently annotated as speech pauses or chapters.

| Noise / duration | Tone fixture | Unmodified book | Stripped control | Hits / misses / off key (control) |
| --- | --- | --- | --- | --- |
| −40 dB / 1.5 s | 0.14 / 1,304 / 2 | 6.19 / 8,226 / 44 | 7.69 / 8,712 / 47 | 4 / 1 / 43 |
| **−40 dB / 2.5 s** | 0.13 / 992 / 1 | 6.25 / 2,175 / 7 | 7.95 / 2,649 / 10 | 3 / 2 / 7 |
| −35 dB / 2.5 s | 0.14 / 995 / 1 | 7.52 / 2,986 / 12 | 7.39 / 3,458 / 15 | 3 / 2 / 12 |
| −35 dB / 3.5 s | 0.21 / 991 / 1 | 10.56 / 1,513 / 3 | 7.63 / 1,666 / 4 | 2 / 3 / 2 |

**Decision:** start with **−40 dB / 2.5 s**. It finds the three planted gaps that satisfy that duration while returning only seven candidates on the untouched book. The tone assertion verifies a single suggestion at 16.01 s, the gap *end*, not the start or EOF. Keep at most **150 suggestions** in time order; report truncation instead of implying a complete scan. Hard-stop FFmpeg at **30 s**; timeout must leave manual marking available. Start with a **page-bound asynchronous scan** using the existing media runner, not Oban: this long sample took 6–8 s at the chosen setting and produced under 3 KiB of diagnostics. Revisit with Oban only if representative slower hosts routinely time out or resumable scans become necessary. See FFmpeg's [`silencedetect` documentation](https://ffmpeg.org/ffmpeg-filters.html#silencedetect).
