# Product descriptions

## Purpose and scope

Build a personal audio application that can acquire audio, prepare files for listening, and manage custom Yoto playlists. A Chrome extension provides the initial source capture workflow.

The backend is one product with independently usable capabilities. Downloading does not require Yoto, and Yoto playlist management does not require downloading.

## Chrome extension

The existing Bib Grabber extension extracts an HLS stream URL from audiobook pages on helsbib.dk. It displays the URL and metadata such as title, author, and a suggested filename. It currently supports copying the URL and does not download audio.

The next step is to submit the URL and metadata directly to the backend. The popup confirms that the import was accepted, while the application handles processing and progress reporting.

The extension remains responsible for browser-specific extraction. It does not perform conversion or hold Yoto credentials.

## Audio downloading and preparation

The initial capability downloads an HLS stream, identified by an `.m3u8` playlist URL, and produces a regular audio file suitable for audiobook listening.

The application tracks each job and exposes progress, failures, and retries. Users can export completed files locally without connecting a Yoto account.

Audiobook processing includes loudness normalization and preservation of available metadata and chapter information. Exact output formats, loudness targets, and other audiobook optimizations remain to be selected. HLS segment boundaries must not be treated as chapter boundaries without source evidence.

Local file import also allows existing audio to enter processing or Yoto upload without a download.

## Yoto playlist management

The application uses the [Yoto API](https://yoto.dev/api/) to upload prepared audio and create or manage custom playlists. Users can work with downloaded audio or import existing local files.

The intended workflow supports choosing tracks, setting playlist metadata, and arranging playback order. The application stores remote identifiers and upload status so failures can be retried without unnecessarily uploading the same audio again.

Yoto authentication and credentials are managed by the backend. Yoto integration is optional for all local downloading and processing features.

## Future music support

Music is a planned extension of the same application. A new music source may need its own acquisition code, while reusing storage, job tracking, and file export.

Music processing uses a separate profile. Settings may include stereo preservation and album-level loudness normalization rather than audiobook-specific defaults. The source and processing requirements will be defined when music work begins.

## Main workflows

- Capture an audiobook in Chrome, download and process it, then export the audio locally.
- Capture and process an audiobook, then explicitly upload it to a Yoto playlist.
- Import existing audio and manage a Yoto playlist without using the extension or downloader.

## Open product decisions

- Choose whether the backend initially runs locally or on a server, and confirm how it accesses authenticated or expiring source URLs.
- Select output formats, processing defaults, and temporary file retention rules.
- Define chapter handling and how much metadata users can edit before export or upload.

The initial scope is personal use. Public distribution and multi-user hosting are outside the current plan.
