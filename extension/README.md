# Bib Grabber

The existing personal Chrome extension extracts metadata and an HLS URL from supported audiobook pages, then lets you copy the URL. It does not download audio. [Extraction requirements](SPEC.md) and [verification evidence/limits](docs/verification.md) distinguish required behavior from observed results. [Backend submission](../SPEC-extension-import.md) is specified separately, not claimed implemented here.

## Tooling and commands

Use the [shared tool/dependency sources](../SPEC.md#tech-stack-and-baseline) and [setup, development, checks, and production-build commands](../SPEC.md#commands). [Mise](https://mise.jdx.dev/) manages repository tools; extension dependencies stay local to this project.

## Development/testing

To drive the popup against an already-open helsbib.dk tab from Chrome DevTools, open `chrome-extension://<id>/popup.html?tabId=<id>`. `tabId` is the reliable selector: it matches an exact tab ID, available even when Chrome hides tab URLs. To discover IDs, open `popup.html` with any query parameter and evaluate `await browser.tabs.query({})` in that popup's DevTools console.

Selection precedence is `tabId`, then `tabUrl`, then the active tab in the current window. `tabUrl` selects the first URL starting with its value, but only works while an `activeTab` grant is fresh and Chrome exposes tab URLs.

## Install in Chrome

1. Build the production Chrome extension using the [shared build command](../SPEC.md#commands).
2. Open `chrome://extensions` and enable **Developer mode**.
3. Select **Load unpacked** and choose the [production Chrome output directory](../SPEC.md#project-structure) inside the repository.
4. After installation/update, **reload the source page** so the content script is injected on a fresh load.
5. Open a supported audiobook material page and click the Bib Grabber toolbar icon.

## Use

If the site requires sign-in, sign in before opening the toolbar popup. Wait for extraction, review the result, and choose **Copy URL**. Errors appear in the popup; follow any reload instruction before retrying.

[Supported pages and popup lifetime](SPEC.md#approved-defaults), [player selection/copy behavior](SPEC.md#user-flow), and [media/persistence exclusions](SPEC.md#out-of-scope) are defined in the extraction spec. [Cleanup evidence](docs/verification.md#task-5--player-cleanup) records whether player closure/audio stopping were established; do not infer them from extraction success.
