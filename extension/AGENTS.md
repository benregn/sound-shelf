# Bib Grabber extension

Personal Chrome extension for extracting an audiobook streaming URL from helsbib.dk. No public distribution or backwards compatibility requirement.

Use [README.md](README.md) for setup, installation, use, and checks. Consult [SPEC.md](SPEC.md) for extraction changes and [the submission spec](../SPEC-extension-import.md) for approved backend-integration work. Preserve extraction safeguards; backend submission does not authorize extension-side media fetching. [Verification notes](docs/verification.md) are historical evidence, not a completion guarantee.

## Tools

This project uses:

- mise: toolchain version management
- pnpm: for Node package management
- wxt: extension framework
- svelte: UI framework
