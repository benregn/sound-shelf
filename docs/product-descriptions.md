# Product scope and success criteria

This document owns product intent, initial capabilities, and future scope. The audiobook-import motivation and success criteria were confirmed by the user during the product interview. [System design decisions](system-design.md) owns the agreed architecture and processing policies; [program design](program-design.md) owns backend responsibility boundaries and implementation guarantees. These describe intended behavior, not proof of implementation.

## Purpose and user

Build a simple personal audio application to acquire audio, prepare files for listening, and keep master copies. The initial focus is reducing the manual work between finding an audiobook and having a finished, listening-ready master. It runs on the user's homelab, accessible through Tailscale.

The current friction is downloading, processing, preparing, transferring, and preparing playback. Preparation includes loudness normalization, metadata and artwork cleanup, and producing a compatible audio file. The current delivery workflow involves creating a Yoto playlist and uploading files.

Collection management is not the largest source of friction today, but keeping the collection safe is a requirement, not merely a by-product. Retain one finished master in readable local storage, usable independently of the application. Set up offsite backup using restic during homelab deployment; backup operation stays outside the application.

## Initial capabilities

- Accept completed HLS recordings identified by an `.m3u8` playlist URL and approved metadata, through either the extension or the web application.
- Accept local audio uploads for the same audiobook preparation workflow.
- Produce a regular audiobook master suitable for listening, with loudness normalization and preservation of available metadata and chapters. Exact codec, loudness, artwork, and storage policies are in [system design](system-design.md#the-master-is-the-finished-file).
- Provide a basic library with progress, visible failures, retries, and downloads of completed masters.

### Initial success

The user can approve an audiobook import, leave the browser, and later download a finished master without manually downloading or processing the audio. Failed imports remain visible and can be retried. Both local export and retention of a safe master are intended outcomes.

Acquisition and processing are useful on their own. The initial version does not need to automate Yoto delivery to provide enough value for regular use. Yoto playlist creation and uploading remain manual initially; advanced collection management is out of scope.

## Extension: existing capability and intended integration

The existing Bib Grabber extension extracts an HLS URL from helsbib.dk audiobook pages, displays title, author, optional series and a suggested filename, and lets the user copy the URL. It does not download audio. Its approved copy-only requirements are in [the extension spec](../extension/SPEC.md), with observed results and gaps in [its verification record](../extension/docs/verification.md).

The intended import integration adds metadata review/editing and explicit approval before submission to the backend. The backend then works independently of the browser, with no second approval screen. This future integration is specified by [system design](system-design.md#the-extension-owns-review-and-approval); it is not part of the existing copy-only extension contract or a claim of completed integration.

## Future scope

- Additional audiobook sources use the same audiobook preparation workflow and result in a stored master. Add source-specific acquisition only when required.
- Music may need source-specific acquisition while reusing storage, durable execution, and export capabilities. It has its own future domain model and preservation policy; it must not inherit audiobook processing defaults. Further requirements will be defined when music work begins.
- Yoto delivery includes uploading audio and basic playlist management (list, create, update).
- Post-import metadata editing should use the existing master without reacquisition; it is deferred from the initial version.
- Audiobookshelf integration is a possibility, not planned work.

No deletion workflow has been agreed. See [system design](system-design.md#implementation-details-and-deferred-scope) for unresolved policy and other initial limits.
