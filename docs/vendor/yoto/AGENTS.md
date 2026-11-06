# Yoto docs cache

Vendored snapshot of <https://yoto.dev> (2026-11-06). Read-only reference — edit by re-running `./refresh.sh`, not by hand.

- `openapi.json` is ~10k lines. Do NOT read it whole; explore with `jq`, e.g. `jq '.paths | keys' openapi.json` or `jq '.paths."/content".post' openapi.json`.
- Guides are markdown in `authentication/`, `get-started/`, `icons/`, `myo/`, `players-mqtt/`, `reference/` — paths mirror site URLs.
- `github/` has org context; `llms.txt` is the upstream page index.
