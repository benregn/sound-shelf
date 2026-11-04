# UI library evaluation — issue #120

Research snapshot: **2026-11-04 UTC**, against repository baseline `4ecd328`.
Scope: evaluation only; no dependency, asset, or application changes. The issue's
Mishka candidate is **Mishka Chelekom** (`mishka_chelekom`), as linked in
[issue #120](https://github.com/benregn/sound-shelf/issues/120).

## Context and criteria

This is a privately hosted, single-user audiobook tool. `SPEC-web-library.md`
requires import forms, uploads, status announcements, retry and download controls,
and a bounded library, not a large dashboard. `docs/system-design.md` explicitly
favors KISS/YAGNI and one Phoenix application.

The current frontend is not a blank slate:

- `backend/mix.lock`: Phoenix **1.8.16**, LiveView **1.2.13**, Cinder **0.18.0**,
  daisyUI **5.5.20**. `backend/config/config.exs` selects Tailwind CLI **4.3.3**
  and Cinder's `daisy_ui` theme. The Hex `tailwind` package version is the
  installer wrapper, not the CSS framework version.
- `backend/assets/css/app.css` uses Tailwind 4 CSS configuration, the daisyUI 5
  plugin, custom light/dark daisyUI themes, Cinder CSS and its daisyUI theme.
  Dark variants follow `[data-theme=dark]`.
- `backend/assets/js/app.js` already merges Cinder and application colocated
  hooks. An additional library must preserve both.
- `CoreComponents` (516 lines) already wraps daisyUI buttons, inputs, errors,
  flashes and tables. `Layouts` is 185 lines; `AudiobookComponents` is 91 lines
  of app-specific status presentation. The three LiveViews total 1,504 lines,
  including domain interaction and asynchronous state, not just markup.
  Import/detail pages use handwritten HEEx around shared components; the index
  already delegates collection/pagination/URL state to **Cinder.collection**.
  A UI kit will not replace that domain logic or collection ownership.

Use six criteria, equally weighted. **2 = direct fit with concrete evidence;
1 = usable with extra work or incomplete evidence; 0 = substantial mismatch.**
These are judgments for this repository, not general library rankings.

1. **Stack fit:** Tailwind 4 and coexistence with daisyUI 5, Cinder and current themes.
2. **LiveView fit:** HEEx, `FormField` inputs, LiveView events and stream-friendly markup.
3. **Solo ownership/exit:** few moving parts, inspectable source, permissive license,
   selective use without a service or wholesale rewrite.
4. **Accessibility:** evidenced labels/ARIA and keyboard/focus behavior; no credit
   for a blanket marketing claim. Partial source evidence earns 1, not an audit pass.
5. **Maintenance confidence:** recent published work, contributor breadth and usable
   docs. Downloads indicate distribution, not quality or unique users.
6. **Adoption cost:** a small incremental addition, rather than another design system
   or replacing already-working controls.

## Comparison

| Candidate | Stack | LiveView | Solo/exit | Accessibility | Maintenance | Cost | Total /12 |
|---|---:|---:|---:|---:|---:|---:|---:|
| SaladUI | 0 | 1 | 1 | 1 | 1 | 0 | **4** |
| Mishka Chelekom | 1 | 2 | 2 | 1 | 2 | 1 | **9** |
| daisy_ui_components | 2 | 2 | 2 | 1 | 1 | 2 | **10** |
| Petal Components | 1 | 2 | 1 | 1 | 2 | 1 | **8** |

All four have current Tailwind **4** integration paths; rejecting them all as
Tailwind 3-only would be incorrect. None has been installed or browser-tested
here. Stack scores describe source/documentation fit, not proven integration.

### Release and maintenance evidence

Latest **Hex publication**, not the newest version string on a GitHub branch.
Downloads are package-wide totals and trailing-week counts from the Hex API.
Contributors are entries returned by GitHub's paginated `/contributors` endpoint
(default non-anonymous scope; potentially includes bots), not a count of active
maintainers. Dates are UTC. Every repository was unarchived when checked.

| Package | Latest Hex version; publication date | Downloads total / week | License | GitHub contributors; latest default-branch commit |
|---|---|---:|---|---|
| salad_ui | 1.0.0; 2026-08-11 | 171,495 / 2,351 | MIT | 21; 2026-08-11, `64090ea` |
| mishka_chelekom | 0.0.11-alpha.3; 2026-11-01 | 78,709 / 1,756 | Apache-2.0 | 11; 2026-11-01, `0eb31c4` |
| daisy_ui_components | 0.9.9; 2026-09-02 | 46,529 / 952 | Apache-2.0 | 14; 2026-09-07, `fb7a7db` |
| petal_components | 4.17.1; 2026-10-09 | 1,501,427 / 6,484 | MIT | 58; 2026-10-21, `9f61e26` |

Mishka's newest **stable** Hex release is **0.0.10 (2026-10-25)**; its newest
publication is explicitly alpha. GitHub branch commits say daisy 0.9.10 and Petal
4.18.0, but neither was published on Hex at this snapshot. GitHub's “latest
release” endpoint also lags Petal's Hex releases. Use Hex release metadata for
package selection, not those signals interchangeably.

Metadata sources (queried directly):

- [Salad Hex API](https://hex.pm/api/packages/salad_ui), [release requirements](https://hex.pm/api/packages/salad_ui/releases/1.0.0), [GitHub activity](https://github.com/bluzky/salad_ui/commits/main/), [contributors API](https://api.github.com/repos/bluzky/salad_ui/contributors?per_page=100).
- [Mishka Hex API](https://hex.pm/api/packages/mishka_chelekom), [alpha requirements](https://hex.pm/api/packages/mishka_chelekom/releases/0.0.11-alpha.3), [GitHub activity](https://github.com/mishka-group/mishka_chelekom/commits/master/), [contributors API](https://api.github.com/repos/mishka-group/mishka_chelekom/contributors?per_page=100).
- [Daisy Hex API](https://hex.pm/api/packages/daisy_ui_components), [release requirements](https://hex.pm/api/packages/daisy_ui_components/releases/0.9.9), [GitHub activity](https://github.com/phcurado/daisy_ui_components/commits/main/), [contributors API](https://api.github.com/repos/phcurado/daisy_ui_components/contributors?per_page=100).
- [Petal Hex API](https://hex.pm/api/packages/petal_components), [release requirements](https://hex.pm/api/packages/petal_components/releases/4.17.1), [GitHub activity](https://github.com/petalframework/petal_components/commits/main/), [contributors API](https://api.github.com/repos/petalframework/petal_components/contributors?per_page=100).

## Per-candidate notes

### SaladUI — capable, but conflicts with our theme conventions

- **Model/compatibility:** HEEx function components, usable as a dependency or
  copied locally with `mix salad.install`; not exclusively copy-paste. Version
  1.0.0 requires LiveView `~> 1.2`, matching our 1.2.13. There is no direct Phoenix
  requirement in the published package; compatibility with Phoenix 1.8 follows
  the LiveView dependency path, not a separately verified Phoenix test matrix.
  The installer emits Tailwind 4 `@theme`, `@source` and `@custom-variant`
  directives. Do not apply old Tailwind 3 tutorials to this release.
- **Forms/streams:** `SaladUI.Form` accepts `Phoenix.HTML.FormField`. Its table is
  composable table/body/row primitives, not a built-in `LiveStream` rows adapter.
  Streams require caller-owned IDs and `phx-update="stream"` markup.
- **Themes/daisyUI:** color CSS has light tokens and `.dark` overrides. The setup
  patcher defines `--color-primary`, `--color-secondary` and `--color-accent`,
  names already used by daisyUI, and adds a `.dark`-based dark variant rather
  than our data-theme selector. This is a concrete overlapping-token/selector
  integration problem, not proof the two can never coexist. Mapping/scoping
  tokens and preserving our selector needs manual work; do not blindly run setup.
- **Accessibility:** docs describe ARIA state configuration. Released dialog JS
  sets dialog role, modal state, title/description relationships, handles Escape
  and activates a focus trap. That verifies specific mechanisms, not complete
  accessibility of every component or screen-reader behavior.
- **Docs/maintenance/ownership:** task docs, component API, JS architecture guides
  and a Storybook are linked. However, the 1.0.0 README still says beta and
  recommends beta.3; it also warns that v1 components lack unit-test coverage.
  This makes onboarding less trustworthy than the release number suggests.
  Copying source offers an exit but also transfers JS maintenance to us; library
  mode adds `tw_merge`, its cache setup and installer dependencies.
- **Cost:** high relative to the current need: theme reconciliation, JS hooks,
  cache setup and component naming conflicts before replacing useful controls.

Sources: [versioned README](https://hexdocs.pm/salad_ui/1.0.0/readme.html),
[setup task](https://hexdocs.pm/salad_ui/1.0.0/Mix.Tasks.Salad.Setup.html),
[ARIA patterns](https://hexdocs.pm/salad_ui/1.0.0/js_component_patterns.html),
[released source](https://github.com/bluzky/salad_ui/tree/v1.0.0)
(`lib/mix/tasks/helpers/tailwind_patcher.ex`, `priv/static/assets/colors/`,
`lib/salad_ui/{form,table}.ex`, `assets/salad_ui/components/dialog.js`).

### Mishka Chelekom — local ownership, more kit than we need

- **Model/compatibility:** a development-time generator of local HEEx modules,
  CSS and selected JS hooks, rather than a required runtime component service.
  The latest alpha declares optional LiveView `~> 1.2`; no direct Phoenix bound.
  That accepts our LiveView version but is not an independently verified Phoenix
  1.8 compatibility matrix. Tailwind 4 support was announced in 0.0.8 and is
  visible in current CSS/templates; older v3 material is not the current setup.
- **Forms/streams:** released `text_field.eex` accepts `FormField`;
  `table.eex` detects `LiveStream`, uses row IDs and `phx-update="stream"`.
- **Themes/daisyUI:** styled components have their own configurable light/dark
  palette and `dark:` utilities, not automatic daisyUI theme inheritance.
  Importantly, there is also a **headless** generator: local unstyled markup,
  slots and behavior hooks, which can be dressed with our daisyUI classes.
  The changelog explicitly describes a daisyUI-skinned headless gallery.
  That is a viable coexistence path, with more caller-owned styling than Daisy.
- **Accessibility:** headless docs claim WAI-ARIA wiring. The released dialog
  template actually supplies `role="dialog"`, modal and title/description ARIA
  attributes; its `FocusTrap` hook implements Escape, focus cycling/restoration
  and trigger ARIA state. This supports the headless claim for that component,
  not a library-wide audit or a guarantee about every styled component.
- **Docs/maintenance/ownership:** installation, component examples, headless
  anatomy, keyboard contracts and changelog are substantial. Recent stable and
  alpha publications show activity, but review version boundaries carefully.
  Generation allows small selective copies and no required hosted service.
  “Zero runtime dependencies” does not mean no tooling: the latest alpha's Hex
  requirements include Igniter, CSS/JS patchers, Spark and MCP-related tooling.
- **Cost:** medium for one headless widget plus its hook and daisyUI skin; high
  for adopting the styled kit broadly. Generated code remains ours to update.
  Evaluate stable 0.0.10 separately before selecting it; the alpha source evidence
  here must not be treated as proof that every feature exists in stable.

Sources: [getting started](https://mishka.tools/chelekom/docs),
[headless docs](https://mishka.tools/chelekom/docs/headless),
[Tailwind 4 announcement](https://mishka.tools/blog/introducing-mishka-chelekom-v0.0.8-with-tailwind-4-support-and-custom-configuration),
[released alpha source](https://github.com/mishka-group/mishka_chelekom/tree/v0.0.11-alpha.3)
(`priv/components/{text_field,table}.eex`, `priv/headless/dialog.eex`,
`priv/assets/js/focus_trap.js`),
[changelog snapshot](https://github.com/mishka-group/mishka_chelekom/blob/0eb31c480109cbc959870a1cdb74021b468cdb74/CHANGELOG.md).

### daisy_ui_components — closest fit, limited immediate gain

- **Model/compatibility:** HEEx components as a Mix dependency; a separate archive
  installer can copy selected components locally. Version 0.9.9 requires LiveView
  `~> 1.2`, matching ours, with no direct Phoenix bound. Docs explicitly explain
  using Phoenix 1.8's existing daisyUI setup and Tailwind 4 `@source` discovery.
  Older LiveView 1.0 wording remains in the docs; the published requirement is
  authoritative for this release.
- **Forms/streams:** both `input` and `form_input` accept `FormField`. The table
  explicitly detects `LiveStream`, supplies stream row handling and renders
  `phx-update="stream"`. Keep Cinder's collection rather than replacing it with
  this table just because one is available.
- **Themes/daisyUI:** wraps the actual `btn`, `modal`, `input`, etc. daisyUI
  classes; it does not require a second palette or theme plugin. Our existing
  light/dark data-theme values can style these classes, including alongside
  Cinder. No browser verification of our exact theme combination was performed.
  The docs list the theme-controller wrapper and file-input wrapper as absent;
  retain our existing theme switch and Phoenix live upload input.
- **Accessibility:** modal source has a native `<dialog>`, Phoenix `focus_wrap`,
  Escape handling, focus-first/pop-focus commands and a labeled close button.
  It opens by setting `open`, not by calling native `showModal()`; therefore do
  not assume browser top-layer/inert-background behavior. Accessible naming still
  needs caller-supplied attributes. No verified headless-library or blanket
  WCAG-conformance claim; test the actual widget chosen.
- **Docs/maintenance/ownership:** clear setup, API docs, component availability
  matrix and Storybook links. Docs warn about `CoreComponents`/layout import
  collisions and offer `core_components: false`. It has the fewest downloads
  here and 14 contributor entries, with September activity: reasonable for a
  small dependency, but less maintenance evidence than Petal or recent Mishka.
  Apache-2.0 source and selective use make exit straightforward; preserve notices
  if copying. Only LiveView is a required package dependency.
- **Cost:** low for a single missing wrapper: add the dependency, CSS source path,
  error translator if needed, and a qualified module call. Avoid wholesale
  `use` imports or replacing our customized input/error behavior.

Sources: [versioned documentation](https://hexdocs.pm/daisy_ui_components/0.9.9/DaisyUIComponents.html),
[released source](https://github.com/phcurado/daisy_ui_components/tree/v0.9.9)
(`lib/daisy_ui_components/{modal,form,input,table}.ex`).

### Petal Components — maintained, but introduces another visual system

- **Model/compatibility:** packaged HEEx function components, not principally a
  copy-paste library. Version 4.17.1 requires Phoenix `~> 1.7` and LiveView `~> 1.1`;
  both ranges allow our Phoenix 1.8 and LiveView 1.2 (they are not pinned to the
  1.7/1.1 minor series). Version 3 migrated to Tailwind 4; current installation
  requires Tailwind **4.0.9+**, which our 4.3.3 meets. Version 4 removed Alpine.js;
  some inputs/widgets still need bundled JS hooks.
- **Forms/streams:** `field`/`input` use `FormField`; the table handles `LiveStream`
  rows and `phx-update="stream"`. Qualified calls avoid core-component collisions.
- **Themes/daisyUI:** CSS uses `pc-*` component names and semantic color scales
  such as `primary-50` through `primary-950`, with `dark:` rules. Prefixing reduces
  component-class collisions, but it does not automatically consume our daisyUI
  single-value theme tokens. Additional palette/CSS and the documented forms/
  typography setup need review beside Cinder and daisyUI. Preserve the existing
  data-theme dark variant instead of copying a `.dark` example unchanged.
- **Accessibility:** modal source provides role, `aria-modal`, title labeling,
  Escape and initial-focus behavior. The inspected general modal implementation
  does not include a focus trap; initial focus is not equivalent to trapping it.
  Do not infer whole-library accessibility from ARIA attributes or newer native
  alert-dialog examples. No blanket accessibility certification was verified.
- **Docs/maintenance/ownership:** broad API/examples, explicit upgrade guide and
  manual install instructions. Largest contributor/download footprint here and
  recent publication/activity. MCP and paid Petal Pro are not required to use the
  MIT components. Source is available, but adopting its class API, CSS and hooks
  creates a larger migration surface than adding one daisyUI wrapper.
- **Cost:** medium for a small isolated component, high for a broad restyle:
  palette alignment, asset/hook setup, imports and regression checks.

Sources: [installation](https://petal.build/components/install),
[versioned upgrade guide](https://hexdocs.pm/petal_components/4.17.1/upgrade_guide.html),
[modal docs](https://petal.build/components/modals),
[released source](https://github.com/petalframework/petal_components/tree/v4.17.1)
(`assets/default.css`, `lib/petal_components/{field,input,table,modal}.ex`).

## Recommendation

**Adopt none now.** Keep Phoenix shared components + Tailwind 4 + daisyUI 5 +
Cinder. This is a positive choice for the current scope, not a claim that these
libraries are unsuitable in general.

`daisy_ui_components` wins the candidate comparison because it reuses the
existing class/theme system and has a small dependency surface. However, the
current application already has the basic inputs, buttons, errors and collection
it needs. Replacing those would incur review and regression work without a
specific missing capability. No candidate removes our approval, upload, status
or retry logic. Accessibility remains something we must verify in the actual UI.

When a concrete missing widget appears, **trial one qualified
`daisy_ui_components` component first**. Consider a selectively generated Mishka
headless component only if that widget needs behavior Daisy does not supply.
Do not introduce SaladUI's token system or Petal's broader styling merely for
visual consistency already provided by daisyUI.

## What adoption later would cost

Planning estimates, **not measured implementation times**, for one widget and a
focused regression pass: Daisy **half to one day**; Mishka headless **one to two
days**; Petal **one to three days**; SaladUI **two to four days** because of theme
reconciliation. A whole-app migration is not estimated or recommended.

Before any later adoption:

1. Recheck the published version and requirements; obtain approval for the new
   dependency. Keep Cinder and the existing daisyUI plugin/themes in place.
2. Add one missing component on one page with a qualified module name. For
   generated components, copy only the component and required behavior/assets;
   preserve license notices and record the upstream version.
3. Check CSS source discovery, both themes, current Cinder pages and hook merging.
   Preserve our field error IDs, ARIA relationships, busy states and live uploads.
   Exercise a real stream update if using a streamed component.
4. Run backend checks/PhoenixTest and a real-browser keyboard, focus, screen-reader
   spot check and narrow/desktop layout check. Reject the trial if it adds more
   glue than the widget saves. Reverting one component should not affect domain code.

## Verification limits

Read the full issue via `gh`, repository instructions/specs/design, current
assets and representative LiveView/component source. Queried Hex package and
release APIs, inspected GitHub activity/contributor APIs, official docs and
released package source archives; license files agree with Hex metadata.

**Unverified:** end-to-end compatibility with this exact lockfile/assets,
whole-library ARIA/WCAG conformance, screen-reader results, exhaustive keyboard
coverage, a Phoenix 1.8 test matrix for the three packages without direct Phoenix
bounds, actual active-maintainer counts/response times, future maintenance and
adoption timings. Documentation quality judgments concern the pages read; linked
Storybooks were not interactively tested. No dependency resolution, builds,
application tests or browser trials were run: this change is documentation-only
and does not access shared running services.
