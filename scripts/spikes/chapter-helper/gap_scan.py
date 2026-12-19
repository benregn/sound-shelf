"""Run from devenv: python3 gap_scan.py /path/to/chapterless.mp3 (read-only)."""

import json
from pathlib import Path
import re
import shutil
import subprocess as sp
import sys
import tempfile
import time

TIMEOUT = 30
MAX_SUGGESTIONS = 150
PRESETS = [(-40, 1.5), (-40, 2.5), (-35, 2.5), (-35, 3.5)]
TOLERANCE = 0.25  # Synthetic starts, not a claim about real chapter alignment.


def ffmpeg(*args, **opts):
    return sp.run(["ffmpeg", "-nostdin", "-hide_banner", *args], check=True, **opts)


def chapters(path):
    output = sp.check_output([
        "ffprobe", "-v", "error", "-show_entries", "chapter=start_time",
        "-of", "json", path,
    ])
    return [float(chapter["start_time"]) for chapter in json.loads(output)["chapters"]]


def mute(gaps):
    return "volume=0:enable='" + "+".join(f"between(t,{a},{b})" for a, b in gaps) + "'"


def scan(path, noise, minimum):
    started = time.monotonic()
    log = b""
    try:
        log = ffmpeg(
            "-nostats", "-i", path, "-map", "0:a:0", "-af",
            f"silencedetect=n={noise}dB:d={minimum}", "-f", "null", "-",
            stderr=sp.PIPE, timeout=TIMEOUT,
        ).stderr
        # An EOF silence also emits silence_end; there is no following audio there.
        duration = float(sp.check_output([
            "ffprobe", "-v", "error", "-show_entries", "format=duration", "-of", "csv=p=0", path,
        ], timeout=max(0, TIMEOUT - (time.monotonic() - started))))
    except sp.TimeoutExpired as error:
        return dict(timed_out=True, suggestions=[], total=None, capped=False,
                    stderr_bytes=len(log or error.stderr or b""),
                    seconds=round(time.monotonic() - started, 2))
    ends = [float(end) for end in re.findall(rb"silence_end: ([\d.]+)", log)]
    usable = [end for end in ends if end < duration - 0.1]
    return dict(timed_out=False, suggestions=usable[:MAX_SUGGESTIONS], total=len(usable),
                capped=len(usable) > MAX_SUGGESTIONS, stderr_bytes=len(log),
                seconds=round(time.monotonic() - started, 2))


def score(ends, key):
    remaining = list(ends)
    hits = 0
    for start in key:
        near = [end for end in remaining if abs(start - end) <= TOLERANCE]
        if near:
            remaining.remove(min(near, key=lambda end: abs(start - end)))
            hits += 1
    return {"hits": hits, "misses": len(key) - hits, "non_key": len(remaining)}


def main(source, work):
    original = work / "original.mp3"
    shutil.copyfile(source, original)
    assert chapters(original) == [], "expected a chapterless source"

    fixture = work / "tones.wav"
    ffmpeg("-loglevel", "error", "-f", "lavfi", "-i", "sine=sample_rate=48000:duration=20",
           "-af", "asetnsamples=n=480:p=0," + mute([(3, 4), (7, 9), (12, 16), (18, 20)]), fixture)
    short_key = [4, 9, 16]

    # Plant known quiet gaps before independent, predetermined metadata starts.
    # Include short controls and deliberately leave the unmodified copy for the noise baseline.
    long_key = [900, 2400, 4200, 6600, 9000]
    tagged = work / "tagged.mp3"
    stripped = work / "stripped.mp3"
    metadata = work / "chapters.ffmeta"
    ends = long_key[1:] + [9430]
    metadata.write_text(";FFMETADATA1\n" + "".join(
        f"[CHAPTER]\nTIMEBASE=1/1000\nSTART={a * 1000}\nEND={b * 1000}\ntitle=Control {i}\n"
        for i, (a, b) in enumerate(zip(long_key, ends), 1)
    ))
    ffmpeg("-loglevel", "error", "-i", original, "-i", metadata, "-map", "0:a:0", "-map_chapters", "1",
           "-af", mute([(a - d, a) for a, d in zip(long_key, [1, 2, 3, 4, 5])]),
           "-c:a", "libmp3lame", "-q:a", "4", tagged)
    key = chapters(tagged)
    assert key == long_key
    ffmpeg("-loglevel", "error", "-i", tagged, "-map", "0:a:0", "-map_chapters", "-1", "-c", "copy", stripped)
    assert chapters(stripped) == []

    for preset in PRESETS:
        for name, path, key in [("fixture", fixture, short_key), ("original", original, []),
                                ("stripped", stripped, long_key)]:
            result = scan(path, *preset)
            suggestions = result.pop("suggestions")
            result.update(preset=preset, input=name, returned=len(suggestions))
            if not result["timed_out"]:
                if preset == (-40, 2.5) and name == "fixture":
                    assert len(suggestions) == 1 and abs(suggestions[0] - 16) <= TOLERANCE
                if key and not result["capped"]:
                    result.update(score(suggestions, key))
                if name == "fixture":
                    result["gap_ends"] = suggestions
            print(json.dumps(result), flush=True)


if __name__ == "__main__":
    with tempfile.TemporaryDirectory(prefix="chapter-gap-") as temporary:
        main(Path(sys.argv[1]), Path(temporary))
