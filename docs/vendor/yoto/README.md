# Yoto developer docs (vendored cache)

Local cache of the Yoto developer documentation at <https://yoto.dev>, fetched
2026-11-06. Markdown is preferred over HTML for agent consumption.

## Layout

- `llms.txt` — upstream machine-readable index of the docs site.
- `openapi.json` — full OpenAPI 3.0.3 spec for the Yoto API. This is the source
  the interactive API reference at <https://yoto.dev/api/> is generated from;
  it covers all endpoints (auth, content, devices, family, icons, media).
- `authentication/`, `get-started/`, `icons/`, `myo/`, `players-mqtt/`,
  `reference/` — guide pages, mirrored as served (each page is also available
  on the site as `<path>.md`; paths here match the URL structure).
- `github/` — context from <https://github.com/yotoplay>: `repos.md` lists the
  public org repos; `yoto-sdk-README.md` and `examples-README.md` are the
  READMEs of the TypeScript SDK and sample-apps repos.

## Refreshing

```sh
cd docs/vendor/yoto
curl -sL https://yoto.dev/llms.txt -o llms.txt
curl -sL https://yoto.dev/openapi.json -o openapi.json
# Re-download every .md page listed in llms.txt:
grep -o 'https://yoto\.dev/[^)]*\.md' llms.txt | while read -r url; do
  path="${url#https://yoto.dev/}"
  mkdir -p "$(dirname "$path")"
  curl -sL "$url" -o "$path"
done
```

Note: the rendered pages under <https://yoto.dev/api/> have no `.md` variants;
`openapi.json` is their authoritative source.
