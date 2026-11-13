# Bib Grabber extension

Personal Chrome extension for extracting an audiobook streaming URL from helsbib.dk. No public distribution or backwards compatibility requirement.

Use [README.md](README.md) for setup, installation, use, and checks. Consult [SPEC.md](SPEC.md) for extraction changes and [the submission spec](../SPEC-extension-import.md) for approved backend-integration work. Preserve extraction safeguards; backend submission does not authorize extension-side media fetching.

## Tools

This project uses:

- devenv/Nix: toolchain version management (root `devenv.nix` and `devenv.lock`)
- pnpm: for Node package management
- wxt: extension framework
- svelte: UI framework
