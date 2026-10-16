# PhoenixTest skill sources and decisions

## Source inventory

| Source | Trust / confidence | Contribution | Usage constraints |
| --- | --- | --- | --- |
| User-supplied PhoenixTest API summary and complete module page (this request; page links to [upstream](https://github.com/germsvel/phoenix_test/blob/main/lib/phoenix_test.ex)) | Upstream docs supplied by user / high for documented API, medium for contradictory examples | Public helpers, options, setup, examples, warnings | Paraphrase into inline reference; correct internal contradictions rather than reproducing the entire page. Version indicated by installation example is ~> 0.12.1. |
| [Official HexDocs PhoenixTest module](https://hexdocs.pm/phoenix_test/PhoenixTest.html) | Official / high | Confirmed `select(label, option: ...)`, deprecated `from:`, LiveView-only timeouts and JS boundary | Page may change; check installed release for exact behavior. |
| [Upstream module source on main](https://github.com/germsvel/phoenix_test/blob/main/lib/phoenix_test.ex) | Upstream code / high for current main, lower for version in any project | Checked public delegates and obvious docs errors (`within/2` prose, download callback, stale form examples) | `main` is not necessarily the installed version; inspect installed driver for download specifics. |
| Repo `mix.exs`, `mix.lock`, `deps/`, tests; historical commit `76ff97d` / removal `ab9e3f4` | Local / high | No installed PhoenixTest here; previous skill bundled 1616-line reference, since removed; current skill layout under `.agents/skills/` | Do not restore removed full-page snapshot; use the repo's `.agents/skills/phoenix-test/` root. |
| Skill-writer workflow and repo conventions (`AGENTS.md`) | Local / high | Frontmatter, maintenance contract, validator, quality checks | No provider-specific mechanics needed. |

## Synthesis decisions

- **Class:** integration-documentation. **Shape:** inline-guidance; all invocations benefit from the compact helper tables and one testing workflow. No scripts, routes, delegated work, or optional bulk references are necessary. Portability: plain Markdown and repo-relative source paths, no provider-specific mechanics.
- **Adopted:** user's request to keep both summary lists inside `SKILL.md` rather than re-bundling the complete API page. Added runtime instruction to inspect `deps/phoenix_test` when present.
- **Adopted:** modern `select(label, option: text)` and `fill_in(label, with: text)`; reject deprecated/incorrect examples from supplied page. Note the download header documentation inconsistency instead of inventing exact driver behavior.
- **Rejected:** adding the prior 1616-line API reference, duplicating the full upstream documentation, and asserting that local code has been inspected when dependency is absent.
- **Deferred:** authoritative release-specific driver quirks and migration history until the dependency is installed or a target version is specified.

## Coverage matrix

| Dimension | Status | Evidence / action |
| --- | --- | --- |
| API surface and behavior | Covered | User module page + public heads; inline functions/assertions and key options. |
| Configuration/runtime options | Covered | Endpoint on conn vs test config, test-only dependency, sandbox caution. |
| Downstream use cases | Covered | Controller/LiveView navigation, CRUD form, duplicate forms, child LiveView, input state, async navigation, upload/download, JS boundary. |
| Issues and workarounds | Covered | Eleven symptom/action rows; exact names, deprecated select, missing labels, checkbox fallback, async waits, driver limits. |
| Version/migration variance | Partial | Supplied docs show ~> 0.12.1, `from:` deprecated; no local installed version or authoritative release-to-release comparison. Verify before version-specific guidance. |
| Negative/repair patterns | Covered | Stale examples corrected; arbitrary sleeps, JS assumptions, missing labels and guessed download headers avoided. |

**Retrieval stop:** Supplied full module documentation, official page, upstream module heads, and local prior art answer the requested summary and workflow. More remote collection is low-yield before an installed version or concrete failing test identifies a driver-specific question. Next retrieval if needed: inspect `deps/phoenix_test/lib/phoenix_test/` and dependency tests, then matching version's changelog/HexDocs.

## Trigger and precision review

- Should trigger: “write a PhoenixTest feature test for a LiveView form”; “why does PhoenixTest select warn about from?”; “set up PhoenixTest in ConnCase”; “debug assert_has timeout in PhoenixTest.”
- Should not trigger: “write an ExUnit unit test for an Ash action”; “test a JS hook with Playwright”; “use Phoenix.LiveViewTest render_click directly without PhoenixTest”; “refactor a Phoenix router without feature tests.”
- Description names PhoenixTest explicitly, scopes to feature tests, and excludes JavaScript-only and LiveViewTest-only work.
- Precision pass: **added with reason** (no existing skill at requested root); did not restore the large historical API snapshot. Maintenance/provenance moved to `SPEC.md` and `SOURCES.md`, leaving only runtime decisions in `SKILL.md`.

## Registration

The skill now lives under the repo's established `.agents/skills/phoenix-test/` directory, alongside its auto-discovered peers. No separate registration file is used in this repository.
