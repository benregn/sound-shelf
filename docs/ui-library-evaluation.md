# UI library evaluation — issue #120

Research snapshot: **2026-11-04 UTC**, against repository baseline `4ecd328`.
Revised premise: **full UI replacement**, following operator clarification.
The factual research snapshot above is unchanged; this revision changes the
selection criteria and recommendation, not the published-package evidence.
Scope: evaluation only; no dependency, asset, or application changes. The issue's
Mishka candidate is **Mishka Chelekom** (`mishka_chelekom`), as linked in
[issue #120](https://github.com/benregn/sound-shelf/issues/120).

## Context and criteria

This is a privately hosted, single-user audiobook tool. `SPEC-web-library.md`
requires import forms, uploads, status announcements, retry and download controls,
and a bounded library, not a large dashboard. `docs/system-design.md` explicitly
favors KISS/YAGNI and one Phoenix application.

The intent is to replace the current UI components and theme setup, not add a
kit alongside them. `CoreComponents`, handwritten presentation components,
existing daisyUI classes/themes and Cinder's collection are replaceable.
**Cinder is optional**: keeping it is a convenience, not a selection requirement.
A library that also supplies collection behavior would be a plus. Removing Cinder
is acceptable and does not disqualify a candidate.

The current frontend defines the migration scope:

- `backend/mix.lock`: Phoenix **1.8.16**, LiveView **1.2.13**, Cinder **0.18.0**,
  daisyUI **5.5.20**. `backend/config/config.exs` selects Tailwind CLI **4.3.3**
  and Cinder's `daisy_ui` theme. The Hex `tailwind` package version is the
  installer wrapper, not the CSS framework version.
- `backend/assets/css/app.css` uses Tailwind 4 CSS configuration, the daisyUI 5
  plugin, custom light/dark daisyUI themes, Cinder CSS and its daisyUI theme.
  Dark variants follow `[data-theme=dark]`.
- `backend/assets/js/app.js` already merges Cinder and application colocated
  hooks. A replacement must retain required application hooks; Cinder hooks can
  go if Cinder goes.
- `CoreComponents` (516 lines) already wraps daisyUI buttons, inputs, errors,
  flashes and tables. `Layouts` is 185 lines; `AudiobookComponents` is 91 lines
  of app-specific status presentation. The three LiveViews total 1,504 lines,
  including domain interaction and asynchronous state, not just markup.
  Import/detail pages use handwritten HEEx around shared components; the index
  already delegates collection/pagination/URL state to **Cinder.collection**.
  All three LiveViews' presentation is in scope. Collection ownership may move
  away from Cinder; backend/domain behavior still needs an application owner.
  Handwritten workflow logic is not a reason to reject a component library.

Use six criteria, equally weighted. **2 = direct fit with concrete evidence;
1 = usable with extra work or incomplete evidence; 0 = substantial mismatch.**
These are judgments for this repository, not general library rankings.

1. **Stack fit:** can serve as the design system for Phoenix 1.8 / LiveView 1.2 /
   Tailwind 4: theming/dark mode, whether daisyUI is required, and coverage of
   Cinder's current collection/table work (streams, pagination and URL state).
   Coexistence with existing styles is not required. Rendering a table or
   pagination control alone does not prove ownership of querying or URL state.
2. **LiveView fit:** HEEx, `FormField` inputs, LiveView events and stream-friendly markup.
3. **Solo ownership/exit:** few moving parts, inspectable source, permissive license,
   local control without a required service; ongoing source/CSS/JS upkeep and
   the ability to leave the chosen library after a full migration.
4. **Accessibility:** evidenced labels/ARIA and keyboard/focus behavior; no credit
   for a blanket marketing claim. Partial source evidence earns 1, not an audit pass.
5. **Maintenance confidence:** recent published work, contributor breadth and usable
   docs. Downloads indicate distribution, not quality or unique users.
6. **Adoption cost:** effort for a full replacement of shared components, themes,
   presentation in all three LiveViews, and collection wiring if Cinder is removed.
   Theme migration and replacement are expected work, not disqualifying penalties.
   Lower cost earns a higher score.

## Comparison

| Candidate | Stack | LiveView | Solo/exit | Accessibility | Maintenance | Cost | Total /12 |
|---|---:|---:|---:|---:|---:|---:|---:|
| SaladUI | 1 | 1 | 1 | 1 | 1 | 1 | **6** |
| Mishka Chelekom | 1 | 2 | 2 | 1 | 2 | 1 | **9** |
| daisy_ui_components | 1 | 2 | 2 | 1 | 1 | 2 | **9** |
| Petal Components | 1 | 2 | 1 | 1 | 2 | 1 | **8** |

All four have current Tailwind **4** integration paths; rejecting them all as
Tailwind 3-only would be incorrect. None has been installed or browser-tested
here. Stack scores describe source/documentation fit, not proven integration.
All stack scores are 1: each has a theme path and table primitives, but the
existing evidence does not establish a Cinder-equivalent collection owner for
querying, pagination and URL state. This is a verification gap, not a requirement
to retain Cinder. Daisy and Mishka tie overall; Daisy wins on replacement cost and
its smaller required dependency surface, while Mishka has stronger recent activity.
Petal's solo/exit score reflects its additional CSS/hook and dependency surface,
not a penalty for replacing existing components.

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

### SaladUI — its own theme system, more client-side upkeep

- **Model/compatibility:** HEEx function components, usable as a dependency or
  copied locally with `mix salad.install`; not exclusively copy-paste. Version
  1.0.0 requires LiveView `~> 1.2`, matching our 1.2.13. There is no direct Phoenix
  requirement in the published package; compatibility with Phoenix 1.8 follows
  the LiveView dependency path, not a separately verified Phoenix test matrix.
  The installer emits Tailwind 4 `@theme`, `@source` and `@custom-variant`
  directives. Do not apply old Tailwind 3 tutorials to this release.
- **Forms/streams:** `SaladUI.Form` accepts `Phoenix.HTML.FormField`. Its table is
  composable table/body/row primitives, not a built-in `LiveStream` rows adapter.
  Streams require caller-owned IDs and `phx-update="stream"` markup. Taking over
  Cinder's querying, pagination and URL-state ownership is not verified by this
  table API; budget application wiring rather than assuming a collection engine.
- **Themes/daisyUI:** color CSS has light tokens and `.dark` overrides. The setup
  patcher defines `--color-primary`, `--color-secondary` and `--color-accent`,
  names already used by daisyUI, and adds a `.dark`-based dark variant rather
  than our data-theme selector. Under full replacement, remove the old daisyUI
  plugin/themes and adopt Salad's tokens and dark-mode convention; matching the
  old tokens or selector is not required. It carries a theme system rather than
  requiring daisyUI. The overlapping token names no longer count against it.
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
- **Cost:** medium-to-high for a full replacement: replace shared APIs and page
  markup, migrate to its themes, set up JS hooks/cache, and wire collection state.
  Remove old imports rather than maintain two sets of same-named components.

Sources: [versioned README](https://hexdocs.pm/salad_ui/1.0.0/readme.html),
[setup task](https://hexdocs.pm/salad_ui/1.0.0/Mix.Tasks.Salad.Setup.html),
[ARIA patterns](https://hexdocs.pm/salad_ui/1.0.0/js_component_patterns.html),
[released source](https://github.com/bluzky/salad_ui/tree/v1.0.0)
(`lib/mix/tasks/helpers/tailwind_patcher.ex`, `priv/static/assets/colors/`,
`lib/salad_ui/{form,table}.ex`, `assets/salad_ui/components/dialog.js`).

### Mishka Chelekom — generated local design system

- **Model/compatibility:** a development-time generator of local HEEx modules,
  CSS and selected JS hooks, rather than a required runtime component service.
  The latest alpha declares optional LiveView `~> 1.2`; no direct Phoenix bound.
  That accepts our LiveView version but is not an independently verified Phoenix
  1.8 compatibility matrix. Tailwind 4 support was announced in 0.0.8 and is
  visible in current CSS/templates; older v3 material is not the current setup.
- **Forms/streams:** released `text_field.eex` accepts `FormField`;
  `table.eex` detects `LiveStream`, uses row IDs and `phx-update="stream"`.
  This establishes stream rendering, not verified ownership of Cinder's querying,
  pagination and URL synchronization. Those need application wiring or a separately
  verified collection solution if Cinder is removed.
- **Themes/daisyUI:** styled components have their own configurable light/dark
  palette and `dark:` utilities, not automatic daisyUI theme inheritance.
  Importantly, there is also a **headless** generator: local unstyled markup,
  slots and behavior hooks, which can be dressed with daisyUI classes.
  The changelog explicitly describes a daisyUI-skinned headless gallery.
  For a full design-system replacement, the styled kit supplies the palette without
  requiring daisyUI; the headless path leaves more styling to us. Neither must
  retain the old themes or Cinder styling.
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
- **Cost:** medium-to-high for the full styled-kit replacement: generate the
  needed components, adopt its palette/hooks, replace shared APIs and page markup,
  and wire collection state. Generated code remains ours to update.
  Evaluate stable 0.0.10 separately before selecting it; the alpha source evidence
  here must not be treated as proof that every feature exists in stable.

Sources: [getting started](https://mishka.tools/chelekom/docs),
[headless docs](https://mishka.tools/chelekom/docs/headless),
[Tailwind 4 announcement](https://mishka.tools/blog/introducing-mishka-chelekom-v0.0.8-with-tailwind-4-support-and-custom-configuration),
[released alpha source](https://github.com/mishka-group/mishka_chelekom/tree/v0.0.11-alpha.3)
(`priv/components/{text_field,table}.eex`, `priv/headless/dialog.eex`,
`priv/assets/js/focus_trap.js`),
[changelog snapshot](https://github.com/mishka-group/mishka_chelekom/blob/0eb31c480109cbc959870a1cdb74021b468cdb74/CHANGELOG.md).

### daisy_ui_components — simplest full replacement, requires daisyUI

- **Model/compatibility:** HEEx components as a Mix dependency; a separate archive
  installer can copy selected components locally. Version 0.9.9 requires LiveView
  `~> 1.2`, matching ours, with no direct Phoenix bound. Docs explicitly explain
  using Phoenix 1.8's existing daisyUI setup and Tailwind 4 `@source` discovery.
  Older LiveView 1.0 wording remains in the docs; the published requirement is
  authoritative for this release.
- **Forms/streams:** both `input` and `form_input` accept `FormField`. The table
  explicitly detects `LiveStream`, supplies stream row handling and renders
  `phx-update="stream"`. This can replace collection row rendering, but does not
  establish a Cinder-equivalent owner for querying, pagination and URL state.
  Cinder may be removed; its collection behavior must then be wired in the app
  rather than assumed to come with this table.
- **Themes/daisyUI:** wraps the actual `btn`, `modal`, `input`, etc. daisyUI
  classes; **daisyUI remains a required styling foundation**, not something this
  package replaces. It uses daisyUI's palette/theme plugin rather than its own
  independent palette. Existing light/dark data-theme values can style the classes,
  but the proposed migration replaces the current theme definitions and switch
  presentation with a deliberately chosen daisyUI setup. Cinder is not required.
  No browser verification of our exact theme combination was performed.
  The docs list the theme-controller wrapper and file-input wrapper as absent;
  theme-switch behavior and Phoenix live upload input still need application markup.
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
- **Cost:** lowest estimated full replacement: use the supplied core component
  APIs instead of `CoreComponents`, replace handwritten presentation, configure
  fresh daisyUI themes, add CSS source discovery/error translation, and wire the
  collection if removing Cinder. The existing class vocabulary lowers rewriting
  effort; retaining the old component implementations is not the proposal.
  Preserve accessible field/error behavior in the new markup, not the old module.

Sources: [versioned documentation](https://hexdocs.pm/daisy_ui_components/0.9.9/DaisyUIComponents.html),
[released source](https://github.com/phcurado/daisy_ui_components/tree/v0.9.9)
(`lib/daisy_ui_components/{modal,form,input,table}.ex`).

### Petal Components — packaged replacement with its own visual system

- **Model/compatibility:** packaged HEEx function components, not principally a
  copy-paste library. Version 4.17.1 requires Phoenix `~> 1.7` and LiveView `~> 1.1`;
  both ranges allow our Phoenix 1.8 and LiveView 1.2 (they are not pinned to the
  1.7/1.1 minor series). Version 3 migrated to Tailwind 4; current installation
  requires Tailwind **4.0.9+**, which our 4.3.3 meets. Version 4 removed Alpine.js;
  some inputs/widgets still need bundled JS hooks.
- **Forms/streams:** `field`/`input` use `FormField`; the table handles `LiveStream`
  rows and `phx-update="stream"`. Remove old core imports when switching APIs.
  Stream support is verified; ownership of collection queries, pagination and URL
  state equivalent to Cinder is not. Budget application wiring if Cinder is removed.
- **Themes/daisyUI:** CSS uses `pc-*` component names and semantic color scales
  such as `primary-50` through `primary-950`, with `dark:` rules. These provide a
  replacement theme foundation without requiring daisyUI; they do not automatically
  consume daisyUI's single-value theme tokens. Remove the old theme/plugin setup,
  choose Petal's palette and dark-mode convention, and configure the documented
  forms/typography assets. There is no requirement to match the old selector or
  to retain Cinder.
- **Accessibility:** modal source provides role, `aria-modal`, title labeling,
  Escape and initial-focus behavior. The inspected general modal implementation
  does not include a focus trap; initial focus is not equivalent to trapping it.
  Do not infer whole-library accessibility from ARIA attributes or newer native
  alert-dialog examples. No blanket accessibility certification was verified.
- **Docs/maintenance/ownership:** broad API/examples, explicit upgrade guide and
  manual install instructions. Largest contributor/download footprint here and
  recent publication/activity. MCP and paid Petal Pro are not required to use the
  MIT components. Source is available; its class API, CSS, hooks and additional
  required dependencies are ongoing upkeep for a solo maintainer.
- **Cost:** medium-to-high for a full replacement: migrate shared APIs and page
  markup, adopt its palette/assets/hooks, and wire collection state. Replacing the
  visual system is a benefit under this premise, not a coexistence problem.

Sources: [installation](https://petal.build/components/install),
[versioned upgrade guide](https://hexdocs.pm/petal_components/4.17.1/upgrade_guide.html),
[modal docs](https://petal.build/components/modals),
[released source](https://github.com/petalframework/petal_components/tree/v4.17.1)
(`assets/default.css`, `lib/petal_components/{field,input,table,modal}.ex`).

## Recommendation

**Adopt `daisy_ui_components` as the replacement component library.** This changes
the earlier recommendation from **adopt none**. Full replacement is now the goal;
the fact that existing controls work is no longer a reason to avoid adopting a kit.

Daisy and Mishka tie at 9/12. Choose Daisy for the lower full-replacement effort,
small required dependency surface and existing form/stream support. Its reliance
on daisyUI is explicit: adopt a fresh daisyUI theme setup as its design system,
not a second kit beside the current components. Mishka offers stronger recent
activity and generated ownership, but its newest verified source is alpha and
its broader generation toolchain adds upkeep. Petal is a viable independent
visual replacement with stronger maintenance evidence; its additional assets,
hooks and dependencies do not earn a demonstrated collection-state advantage
from the evidence gathered. Salad's theme collisions no longer matter, but its
docs/test-coverage warning and manual stream wiring still do.

No candidate receives credit for automatically replacing Cinder's collection
ownership: that capability was not verified. Removing Cinder is acceptable;
straightforward application-owned pagination and URL handling are a valid outcome,
not a reason to reject the library. Keeping Cinder temporarily is optional and
must not dictate the design-system choice.

The replacement involves:

- **Shared components:** replace `CoreComponents` calls/imports with the library's
  core APIs and error translation. Rewrite `Layouts` and `AudiobookComponents`
  presentation using library components; do not keep the old presentation as a
  parallel component system. Remove obsolete implementations after migration.
- **Themes:** replace the current custom daisyUI theme definitions and theme-switch
  presentation with a chosen light/dark daisyUI configuration. Daisy still needs
  the daisyUI plugin; selecting this candidate does not eliminate that dependency.
- **Collection:** if removing Cinder, replace `Cinder.collection` on the index with
  the library's table/row presentation and app-owned bounded reads, pagination,
  URL parsing and refresh handling. Remove Cinder CSS/theme imports, hooks and
  dependency once no longer used. Do not assume a table owns any of those behaviors.
- **Pages:** update presentation in **all three LiveViews**: import, audiobook
  index and audiobook detail. This is a complete presentation migration, not a
  single-widget trial left alongside old shared components.

What stays handwritten: page composition, audiobook status wording, upload and
submission wiring, accessible theme-switch/upload markup where wrappers are absent,
backend action calls, retry/busy/error behavior, live refresh, and collection query/
URL glue if Cinder goes. These are application-specific responsibilities, not
arguments against adopting a design system. Verify accessibility on the new UI.

## What adoption later would cost

Planning estimates, **not measured implementation times**, for shared components,
themes, all three LiveViews, collection rewiring without Cinder and a focused
regression pass: Daisy **three to five days**; Mishka styled kit **four to seven
days**; Petal **four to seven days**; SaladUI **five to eight days**. These replace
the earlier single-widget estimates. The ranges describe implementation effort,
not measured performance or a promise that integration will succeed.

Before implementation:

1. Recheck the published version and requirements; obtain approval for dependencies
   and the concrete migration plan. This evaluation does not install anything.
2. Define the replacement's component APIs and light/dark themes. Migrate the
   shared components and all three pages, preserving user-visible behavior and
   removing old imports. For generated source, preserve notices/upstream versions.
3. Decide whether to remove Cinder. If removing it, explicitly implement and test
   bounded library reads, pagination, URL state and live refresh; then remove its
   assets/hooks/dependency. None of these behaviors may disappear in a visual rewrite.
4. Check CSS source discovery, both themes and required application/library hooks.
   Preserve field error IDs, ARIA relationships, busy states and live uploads.
   Exercise a real stream update if using a streamed component.
5. Run backend checks/PhoenixTest and real-browser keyboard, focus, screen-reader
   spot checks and narrow/desktop layout checks. Include import, retry, download,
   pagination, URL reload and refresh behavior. Remove obsolete handwritten
   presentation only after its replacement passes those checks.

## Verification limits

Read the full issue via `gh`, repository instructions/specs/design, current
assets and representative LiveView/component source. Queried Hex package and
release APIs, inspected GitHub activity/contributor APIs, official docs and
released package source archives; license files agree with Hex metadata.

**Unverified:** end-to-end compatibility with this exact lockfile/assets,
whole-library ARIA/WCAG conformance, screen-reader results, exhaustive keyboard
coverage, a Phoenix 1.8 test matrix for the three packages without direct Phoenix
bounds, actual active-maintainer counts/response times, future maintenance and
adoption timings. A Cinder-equivalent collection/query/pagination/URL-state owner
in any candidate is also **unverified**; table/stream support alone is not that
proof. Documentation quality judgments concern the pages read; linked
Storybooks were not interactively tested. No dependency resolution, builds,
application tests or browser trials were run: this change is documentation-only
and does not access shared running services.
