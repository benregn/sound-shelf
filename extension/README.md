# Bib Grabber

Bib Grabber is a personal Chrome extension for helsbib.dk audiobook pages. Its toolbar popup opens the site's internal player, displays the title, author, optional series, and a suggested filename, and lets you copy the HLS stream URL. It does **not** download audio. Backend submission is [approved work](../SPEC-extension-import.md), not an installed feature; no backend-origin configuration is implemented yet.

[Extraction requirements](SPEC.md) define the workflow; the [historical verification record](docs/verification.md) lists observed behavior and unfinished browser checks. A working build is not proof of site integration.

## Tooling and commands

The project uses [mise](https://mise.jdx.dev/) to manage the Node.js/pnpm versions pinned in [`../mise.toml`](../mise.toml). Install mise, then install the project's pinned tools:

From the repository root:

```sh
mise install
cd extension
pnpm install
```

Run the following commands from `extension/`:

```sh
pnpm dev                 # Start WXT development mode
pnpm check               # Type-check Svelte and TypeScript
pnpm exec vitest run     # Run the DOM/unit test suite
pnpm build               # Build the Chrome extension
```

## Development/testing

Use a dedicated Chrome testing profile and only material pages/sessions authorized for testing; do not inspect unrelated tabs or save authenticated captures. To drive the popup against an already-open helsbib.dk tab from Chrome DevTools, open `chrome-extension://<id>/popup.html?tabId=<id>`. `tabId` is the reliable selector: it matches an exact tab ID, which is available even when Chrome hides tab URLs. To discover IDs, open `popup.html` with any query parameter and evaluate `await browser.tabs.query({})` in that popup's DevTools console. Selection precedence is `tabId`, then `tabUrl`, then the active tab in the current window. `tabUrl` selects the first URL starting with its value, but only works while an `activeTab` grant is fresh and Chrome exposes tab URLs.

## Install in Chrome

1. Run `pnpm build` from `extension/`.
2. Open `chrome://extensions` and enable **Developer mode**.
3. Select **Load unpacked** and choose `extension/.output/chrome-mv3` inside the repository.
4. After installing or updating the extension, **reload the helsbib.dk page**. The content script is injected on fresh page loads.
5. Open an audiobook material page and click the Bib Grabber toolbar icon.

## Use

Open a material page while signed in if the site requires it, then click the toolbar icon and wait for extraction. Review the result and choose **Copy URL**. Errors are shown in the popup; if an error asks you to reload, reload the page and try again.

## Limits

- Chrome only; supported pages are HTTPS `helsbib.dk` and `www.helsbib.dk` material pages.
- One extraction per popup opening; there is no automatic retry loop.
- The result is discarded when the popup closes. Nothing is persisted.
- The extension does not download audio or fetch the HLS playlist.
- An unambiguous already-open player is read without clicking; otherwise the site player is activated once and observed for a new modal.
- If an activation was dispatched but no result was delivered, further extraction is blocked until the helsbib.dk document is reloaded.
- The extension does not close the player. Modal closure and whether it stops audio have not been verified. Opening the site's player may trigger the site's own audio requests; the extension makes none.
