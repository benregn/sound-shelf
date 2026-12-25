# Bib Grabber

Bib Grabber is a personal Chrome extension for helsbib.dk audiobook pages. Its toolbar popup opens the site's internal player, shows editable title, author, optional series, source-page and cover URL fields, and lets you copy the hidden HLS stream URL. On a build configured with a Sound Shelf backend, the popup can also submit one explicitly approved import to that backend. It does not download audio.

## Tooling and commands

Install [Nix and devenv](../README.md#development) for the Node.js/pnpm tools pinned by [`../devenv.lock`](../devenv.lock). From the repository root:

```sh
devenv shell
cd extension
pnpm install
pnpm exec lefthook install  # Install the repository Git hooks
```

Run the following commands from `extension/` inside `devenv shell` (Postgres is not needed for extension-only work):

```sh
pnpm dev                 # Start WXT development mode
pnpm check               # Type-check Svelte and TypeScript
pnpm exec vitest run     # Run the DOM/unit test suite
pnpm build               # Build the Chrome extension
```

## Development/testing

Use a dedicated Chrome testing profile and only material pages/sessions authorized for testing; do not inspect unrelated tabs or save authenticated captures. See the [verification record](docs/verification.md) for recorded checks and remaining gaps.

To drive the popup against an already-open helsbib.dk tab from Chrome DevTools, open `chrome-extension://<id>/popup.html?tabId=<id>`. `tabId` is the reliable selector: it matches an exact tab ID, which is available even when Chrome hides tab URLs. To discover IDs, open `popup.html` with any query parameter and evaluate `await browser.tabs.query({})` in that popup's DevTools console. Selection precedence is `tabId`, then `tabUrl`, then the active tab in the current window. `tabUrl` selects the first URL starting with its value, but only works while an `activeTab` grant is fresh and Chrome exposes tab URLs.

## Install in Chrome

1. Run `pnpm build` from `extension/`.
2. Open `chrome://extensions` and enable **Developer mode**.
3. Select **Load unpacked** and choose `extension/.output/chrome-mv3` inside the repository.
4. After installing or updating the extension, **reload the helsbib.dk page**. The content script is injected on fresh page loads.
5. Open an audiobook material page and click the Bib Grabber toolbar icon.

## Backend submission configuration

Import submission targets exactly one Sound Shelf backend origin, fixed at build time via `WXT_SOUND_SHELF_BACKEND_ORIGIN`. The value must be a plain HTTPS origin — scheme, host, and optional port only; no path, query, fragment, or credentials. Plain `http` is permitted only for loopback development hosts such as `localhost`. A malformed value fails the build.

```sh
cd extension
WXT_SOUND_SHELF_BACKEND_ORIGIN="http://127.0.0.1:$PORT" pnpm build
```

Run the example inside that worktree's devenv shell: `PORT` is the allocated Phoenix port, which may differ from 4000 when several worktrees run at once.

The configured origin is added to the manifest as a narrow `host_permissions` entry so the popup can reach it. Chrome host permissions cannot express a port, so the permission covers every port on the configured scheme and hostname while requests and links still use the exact configured origin including its port. A build without the variable contains no backend permission and behaves exactly like the extraction-only build — the Import action stays disabled with an explanation. After rebuilding with a different configuration, reload the extension in `chrome://extensions` (and reload the helsbib.dk page) before opening the popup.

## Use

Open a material page while signed in if the site requires it, then click the toolbar icon and wait for extraction. Review the result and choose **Copy URL** to copy the stream URL as before. Errors are shown in the popup; if an error asks you to reload, reload the page and try again.

### Submitting an import

On a configured build, review the extracted metadata — title and author are required, the rest may be edited or left blank — then click **Import** once. Nothing is submitted automatically: not on popup opening, not on extraction, and not while editing. While the request runs, fields and the button stay disabled; a second click cannot fire.

The popup then reports one of three outcomes:

- **Rejected:** the backend refused the submission. Field-level problems are flagged on the matching inputs; your edits are preserved so you can correct and approve again.
- **Accepted:** the backend durably recorded the import. A validated **Open in Sound Shelf** link to the new item appears — it opens only when you choose it. Acceptance means the backend recorded the import; it does _not_ mean audio has been downloaded, processed, or is ready.
- **Uncertain:** the request timed out or the response could not be verified. The import may already be recorded on the backend. Check your Sound Shelf web library (for example, the configured origin's `/audiobooks` page) before approving again — the extension never retries on its own.

Closing the popup never cancels an accepted import; processing continues on the backend. Reopening the popup starts a fresh extraction and cannot replay a previous submission.

## Limits

- Chrome only; supported pages are HTTPS `helsbib.dk` and `www.helsbib.dk` material pages.
- One extraction per popup opening; there is no automatic retry loop.
- The result is discarded when the popup closes. Nothing is persisted — no submission history, tokens, or settings.
- There is no import polling, progress display, background completion work, or retry layer; processing, retries, and downloads belong to the backend and its web library.
- The extension does not download audio or fetch the HLS playlist, artwork, or any other media. Its only backend request is the single approved Import submission.
- An unambiguous already-open player is read without clicking; otherwise the site player is activated once and observed for a new modal.
- If an activation was dispatched but no result was delivered, further extraction is blocked until the helsbib.dk document is reloaded.
- The extension does not close the player. Modal closure and whether it stops audio have not been verified. Opening the site's player may trigger the site's own audio requests; the extension makes none.
