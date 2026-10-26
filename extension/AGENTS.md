# Bib Grabber extension

This personal, non-public Chrome extension captures audiobook stream URLs from helsbib.dk. There is no backwards compatibility requirement.

For behavior changes, consult [the approved spec](SPEC.md); it owns extraction, lifetime, permission, and scope constraints. [README](README.md) owns installation and development commands; [verification](docs/verification.md) owns observed evidence and remaining work.

## Working rules

- Follow the existing TypeScript/Svelte style. Use small functions, descriptive names, explicit absence handling, and separate DOM parsing from rendering where useful; avoid non-null assertions on page content.
- Write failing fixture/regression tests before changing DOM, formatting, or lifetime behavior. Do not suppress checks or remove tests to get green.
- Ask before adding dependencies, expanding supported domains, persisting extracted data, adding network requests, or introducing downloads. Only Vitest and one DOM environment were approved for testing; do not silently expand permissions or add persistence to work around integration failures.
- Obtain permission before using a signed-in test session. Do not inspect unrelated tabs, credentials, or tokens; keep fixtures and verification notes sanitized and never commit authenticated captures.
- Do not bypass authentication or access restrictions. Browser-only acceptance cases need real-browser evidence, not fixtures alone.

## Tools

This project uses:

- mise: toolchain version management
- pnpm: for Node package management
- wxt: extension framework
- svelte: UI framework
