# Audiobook import intent

Confirmed by the user during the product interview.

## Outcome and user

Build a personal application that reduces the manual work between finding an audiobook and having a finished, listening-ready master. The application runs on the user's homelab and is accessible through Tailscale.

The current friction is downloading, processing, preparing, transferring, and preparing playback. Processing includes loudness normalization, metadata and artwork cleanup, and producing a compatible audio file. The current delivery workflow involves creating a Yoto playlist and uploading files.

Collection management is not the largest source of friction today, but keeping the collection safe is a requirement, not merely a by-product.

## Initial success

The user can approve an audiobook import, leave the browser, and later download a finished master without manually downloading or processing the audio. Failed imports remain visible and can be retried, as described in the existing design.

Acquisition and processing are useful on their own. The initial version does not need to automate Yoto delivery to provide enough value for regular use.

## Constraints and preservation

- Keep the application simple and focused on personal use.
- Retain one finished master in readable local storage, usable independently of the application.
- Set up offsite backup using restic as part of homelab deployment.
- Keep backup operation outside the application; do not add application backup features.

## Out of scope initially

- Yoto playlist creation and uploading. These remain manual.
- Music support.
- Advanced collection management. The basic library, progress, errors, retries, and downloads remain in scope.

## Relationship to the design

This intent records the motivation and success criteria; it does not replace the agreed technical decisions or expand the initial feature scope.

- [Product descriptions](../product-descriptions.md) defines capabilities and future scope.
- [System design decisions](../system-design.md) records agreed architecture and processing policies.
- [Program design](../program-design.md) describes the proposed implementation, not completed functionality.
