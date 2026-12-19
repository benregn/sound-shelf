"""Run from devenv: python3 tagging.py NEW_DISPOSABLE_DIRECTORY."""

import json
from pathlib import Path
import subprocess as sp
import sys

TAGS = dict(title="Spike title", artist="Spike author", album="Spike series",
            comment="Spike comment", date="2024", genre="Audiobook", composer="Spike composer")
MARKS = [(5.123, 13.456, "Chapter 1"), (13.456, 24.0, "Chapter 2")]
TOLERANCE = 0.001  # Both generated containers expose a 1 ms chapter timebase.


def ffmpeg(*args, **opts):
    return sp.run(["ffmpeg", "-nostdin", "-hide_banner", "-v", "error", *args], check=True, **opts)


def probe(path):
    return json.loads(sp.check_output([
        "ffprobe", "-v", "error", "-show_format", "-show_streams", "-show_chapters", "-of", "json", path,
    ]))


def fingerprint(path, info):
    audio, = [s for s in info["streams"] if s["codec_type"] == "audio"]
    cover, = [s for s in info["streams"] if s["codec_type"] == "video"]
    assert cover["disposition"]["attached_pic"] == 1
    hashes = ffmpeg("-i", path, "-map", "0:a:0", "-map", "0:v:0", "-c", "copy",
                    "-f", "streamhash", "-hash", "sha256", "-", stdout=sp.PIPE).stdout.decode().splitlines()
    tags = {key.lower(): value for key, value in info["format"]["tags"].items()}
    return {"codec": audio["codec_name"], "cover_codec": cover["codec_name"],
            "hashes": hashes, "tags": {key: tags.get(key) for key in TAGS}}


def main(work):
    work.mkdir(mode=0o700)  # Refuse to reuse a directory or clobber any file.
    late = work / "late.ffmeta"
    zero = work / "zero.ffmeta"
    for metadata, marks in [(late, MARKS), (zero, [(0, *MARKS[0][1:]), MARKS[1]])]:
        metadata.write_text(";FFMETADATA1\n" + "".join(
            f"[CHAPTER]\nTIMEBASE=1/1000\nSTART={round(a*1000)}\nEND={round(b*1000)}\ntitle={title}\n"
            for a, b, title in marks
        ))
    for suffix in ["jpg", "png"]:
        cover = work / f"cover.{suffix}"
        ffmpeg("-f", "lavfi", "-i", "color=c=blue:s=64x64", "-frames:v", "1", "-update", "1", cover)
        for ext, codec in [("mp3", "libmp3lame"), ("m4a", "aac")]:
            source = work / f"before-{suffix}.{ext}"
            tag_args = [arg for key, value in TAGS.items() for arg in ("-metadata", f"{key}={value}")]
            ffmpeg("-f", "lavfi", "-i", "sine=frequency=440:sample_rate=44100:duration=24",
                   "-i", cover, "-map", "0:a:0", "-map", "1:v:0", "-c:a", codec, "-c:v", "copy",
                   "-disposition:v:0", "attached_pic", *tag_args, source)
            before = probe(source)
            assert before["chapters"] == []
            original = fingerprint(source, before)
            assert original["tags"] == TAGS, original
            for metadata in [late, zero]:
                candidate = work / f"{metadata.stem}-{suffix}.{ext}"
                ffmpeg("-i", source, "-f", "ffmetadata", "-i", metadata, "-map", "0:a:0", "-map", "0:v:0",
                       "-map_metadata", "0", "-map_chapters", "1", "-c", "copy",
                       "-disposition:v:0", "attached_pic", candidate)
                after = probe(candidate)
                actual = fingerprint(candidate, after)
                assert original == actual, (original, actual)
                chapters = [(float(c["start_time"]), float(c["end_time"]), c["tags"]["title"])
                            for c in after["chapters"]]
                first = MARKS[0][0] if metadata == late else 0
                expected = [(first, *MARKS[0][1:]), MARKS[1]]
                assert len(chapters) == len(expected)
                first_start_preserved = abs(chapters[0][0] - first) <= TOLERANCE
                print(json.dumps(dict(output=candidate.name, chapters=chapters, **actual,
                                      first_start_preserved=first_start_preserved,
                                      streams=[s["codec_type"] for s in after["streams"]])), flush=True)
                # Probe the late M4A start without requiring the muxer's known incorrect result.
                for index, ((start, end, title), (want_start, want_end, want_title)) in enumerate(zip(chapters, expected)):
                    if not (index == 0 and metadata == late and ext == "m4a"):
                        assert abs(start - want_start) <= TOLERANCE, (candidate, chapters)
                    assert abs(end - want_end) <= TOLERANCE, (candidate, chapters)
                    assert title == want_title, (candidate, chapters)


if __name__ == "__main__":
    main(Path(sys.argv[1]))
