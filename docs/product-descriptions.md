# Product descriptions

## Purpose and scope

Build a personal audio application that can acquire audio, prepare files for listening, and keep master copies of any audio. A Chrome extension provides the initial source URL capture workflow.

Agreed architecture decisions are recorded in [System design decisions](system-design.md). The approved [implementation specs](../SPEC.md) cover audiobook imports, the web library, and extension submission. Deployment and backups are outside this implementation effort, not removed from the longer-term requirements.

## Chrome extension

The existing Bib Grabber extension extracts an HLS stream URL from audiobook pages on helsbib.dk. It displays the URL and metadata such as title, author, and a suggested filename. It currently supports copying the URL and does not download audio.

## Audio downloading and preparation

The initial capability downloads an HLS stream, identified by an `.m3u8` playlist URL, and produces a regular audio file suitable for audiobook listening.

The application tracks each job and exposes progress, failures, and retries. Users can download completed files.

Audiobook processing includes loudness normalization and preservation of available metadata and chapter information. Loudness target is -16 LUFS. MP3 sources produce MP3 masters. AAC sources produce AAC masters in M4A containers. Other source codecs, encoder settings, and audiobook optimizations remain to be selected. HLS segment boundaries are not chapter boundaries.

Local file upload initially accepts MP3 audio in `.mp3` files and AAC audio in MPEG-4/M4A `.m4a` files. Validate actual contents and reject other formats clearly; expand support when a real input requires it.

Entered title and author take precedence. Preserve other metadata, available chapters, and existing artwork where practical; successfully embedded supplied artwork replaces existing artwork. Artwork failure does not invalidate usable audio.

Verify acquisition/processing results, expected output format, plausible duration, and decodable audio. This verifies the supplied recording, not whether it contains the entire original audiobook. Cleanup after readiness is best-effort and cannot turn a successful import into a failure.

## Future source support

Another audiobook source is a planned extension of the same application. Regardless of the audiobook source, they should all go through the same processing pipeline and result in a stored master file.

Music is a planned extension of the same application. A new music source may need its own acquisition code, while reusing storage, job tracking, and file export.

Music masters preserve the original encoded audio by default. Music should never reuse audiobook-specific defaults, including loudness normalization. Further source and processing requirements will be defined when music work begins.

## Future exports

Uploading audio to Yoto playlists is a planned extension of the same application. This would include basic management of Yoto playlists (list, create, update).

Integrating with OSS project Audiobookshelf is a potential integration in the future but not planned at the moment.

## Initial workflows

- Capture an audiobook URL in Chrome, download and process it, then export the audio locally.
- Capture and process an audiobook, resulting in a stored master copy.

## Other remarks

- Application will be hosted on a homelab server reachable on the user's Tailscale private network.
- The initial scope is personal use.
