# PhoenixTest Skill Specification

## Intent and scope

Help agents write, review, and debug PhoenixTest feature tests for server-rendered Phoenix and LiveView flows. Cover setup, user-facing interactions, assertions, asynchronous LiveView behavior, and library limitations. Do not use PhoenixTest as evidence of browser JavaScript behavior; do not replace the project's test conventions or install a dependency unless the task calls for it.

## Users and triggers

- Trigger for PhoenixTest setup, helpers, feature-test workflows, or failures in PhoenixTest tests.
- Do not trigger solely for Phoenix.LiveViewTest, Ecto unit tests, or browser/JavaScript automation without PhoenixTest.

## Runtime contract

- Check the installed version and local source (`deps/phoenix_test`) when available; treat it as authoritative over the summary.
- Follow existing test support and sandbox conventions, test observable outcomes, and use documented waits only for LiveView async work.
- Include function and assertion summaries directly in `SKILL.md`; no bundled runtime references or copied API page.

## Evidence and maintenance

- `SOURCES.md` records provenance, coverage decisions, and remaining gaps.
- Recheck the installed version, HexDocs, and driver/tests when changing signatures, default options, download behavior, or timing advice. Keep the inline summary aligned with the verified version, noting differences when necessary.
- Do not store private test data, secrets, or unnecessary absolute paths.

## Validation

- Check skill structure with the skill-writer quick validator and manually check names, helper coverage, examples, and false-positive triggers.
- For changes to application tests made while following the skill, run a focused test and the repository's required quality gate.

## Known limitation

This checkout does not have PhoenixTest in `mix.exs`, `mix.lock`, or `deps/phoenix_test`. The summary reflects the supplied API page (installation example ~> 0.12.1), not an installed-version verification.
