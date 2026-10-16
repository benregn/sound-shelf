---
name: phoenix-test
description: Guides writing, debugging, and reviewing PhoenixTest feature tests for Phoenix controller pages and LiveView. Use for PhoenixTest setup, user journeys, form interactions, uploads or downloads, assertions, async LiveView tests, and questions about PhoenixTest helpers. Not for testing browser JavaScript or Phoenix.LiveViewTest alone.
---

# PhoenixTest

Write server-rendered feature tests from the user's perspective, including navigation between controller pages and LiveViews. PhoenixTest does **not** execute browser JavaScript; use a browser-capable tool for JS hooks or client-side behavior.

## Before writing a test

1. Check `mix.exs`, `mix.lock`, test support (`ConnCase`/`FeatureCase`), and neighboring tests. If PhoenixTest is installed, inspect `deps/phoenix_test/lib/phoenix_test.ex` and its drivers/tests for signatures and behavior that matter to this task. Search narrowly (for example, `rg -n 'def (select|assert_download)' deps/phoenix_test/lib`). The installed dependency wins over this summary when versions differ. If it is absent, use the documented API below and verify after installation; do not claim you checked local source.
2. Import `PhoenixTest` in the project's case module. Start with a `Plug.Conn` and `visit(conn, path)`. Configure the endpoint either on the conn with `PhoenixTest.put_endpoint(conn, MyAppWeb.Endpoint)` or in `config/test.exs` with `config :phoenix_test, :endpoint, MyAppWeb.Endpoint`. Preserve the project's existing database sandbox setup. For an absent dependency, add a test-only dependency using a compatible version; the supplied docs show `{:phoenix_test, "~> 0.12.1", only: :test, runtime: false}` (Phoenix 1.7+ / LiveView 1.0+ officially supported by that documentation).
3. Run the focused feature test, then the repository's required checks. Keep `open_browser/1` as temporary debugging only.

```elixir
test "creates a user", %{conn: conn} do
  conn
  |> visit("/users")
  |> click_link("New user")
  |> fill_in("Name", with: "Aragorn")
  |> select("Race", option: "Human")
  |> click_button("Create")
  |> assert_has(".user", "Aragorn")
end
```

Target controls by their associated labels or accessible names; add a CSS selector only to disambiguate. Labels take precedence over `aria-label`, which takes precedence over `aria-labelledby` (not necessarily browser accessible-name behavior). Use `exact: false` for a label containing extra markup. Button/link text matches substrings. Fix missing labels in the application instead of relying on brittle selectors where possible.

## Function summary

All functions below accept/return a session unless indicated otherwise. The first argument is omitted in signatures here to make pipeline usage easier to scan. Optional selector overloads also require the label/text; check the installed source for exact arities.

| Helper (remaining arguments) | Use |
| --- | --- |
| `visit(conn, path)` | Create a session from a conn; detects controller vs LiveView page. |
| `put_endpoint(conn, endpoint)` | Configure routing for this conn. |
| `click_link(text)` / `click_link(selector, text)` | Follow a link, live navigate/patch, or dispatch `phx-click`; text is substring-matched. |
| `click_button(text)` / `click_button(selector, text)` | Trigger a button, submit its form, or dispatch `phx-click`; text is substring-matched. |
| `fill_in(label, with: value, ...)` / `fill_in(selector, label, with: value, ...)` | Fill a labeled text input or textarea; `with:` is required. |
| `select(label, option: text, ...)` / `select(selector, label, option: text, ...)` | Select an option by text. Use `option:`; older `from:` syntax is deprecated. Both label and option default to exact matching (`exact:` / `exact_option:`). |
| `choose(label, opts \\ [exact: true])` / `choose(selector, label, opts)` | Select a radio option. |
| `check(label, opts \\ [exact: true])` / `check(selector, label, opts)` | Check a checkbox. |
| `uncheck(label, opts \\ [exact: true])` / `uncheck(selector, label, opts)` | Uncheck a checkbox. |
| `upload(label, path, opts \\ [exact: true])` / `upload(selector, label, path, opts)` | Upload a file; supports LiveView uploads. |
| `submit()` | Submit the last filled form without clicking a button (Enter-like). |
| `within(selector, fn session -> ... end)` | Scope actions to a form or child LiveView (child must use an ID selector). |
| `reload_page()` | Revisit current page. |
| `assert_download(file_name_or_callback)` | Verify a download by filename or inspect its content with a callback. |
| `unwrap(fn native -> ... end)` | Escape to LiveViewTest view or Plug.Conn; return a `render_*` result or conn respectively. |
| `open_browser()` | Inspect current HTML during debugging; remove before finishing. |

Form controls in a LiveView form with `phx-change` trigger that event; documented controls outside a form can use `phx-click`. `click_link`/`click_button` can emulate Phoenix.HTML.js `data-*` submissions, **not** prove the browser has loaded that JavaScript. An unchecked checkbox contributes no submitted value by itself; test the hidden fallback input when one is needed.

## Assertion summary

These accept a session as their first argument. Assertions return the session for chaining.

| Helper (remaining arguments) | Use |
| --- | --- |
| `assert_has(selector)` / `assert_has(selector, text_or_opts)` / `assert_has(selector, text, opts)` | Require a matching element; by default multiple matches are allowed. |
| `refute_has(selector)` / `refute_has(selector, text_or_opts)` / `refute_has(selector, text, opts)` | Require the matching element/content to be absent. |
| `assert_path(path)` / `assert_path(path, opts)` | Require current path; `query_params:` matches exactly, `*` matches one path segment. |
| `refute_path(path)` / `refute_path(path, opts)` | Require current path/query not to match. |

For `assert_has`/`refute_has`, use **one** of `text:`, `value:`, `selected:`, or `checked:`; `label:` can narrow field-state assertions. Use `count:` to assert cardinality, `at:` for a position, `exact: true` for exact element text (with `value:`/`selected:`, exactness applies to the label, not that value), and positional text for a substring match. `timeout:` on these and path assertions only waits for LiveView async activity/navigation; defaults to `0`. Do not replace a missing event with sleeps or an arbitrary large timeout.

## Common tasks and failure checks

| Situation | Action |
| --- | --- |
| Flow moves from a controller page to LiveView or back | Continue the same session through `click_link`; assert the destination's visible result. |
| Multiple forms reuse `Name` or `Save` | Scope with `within("#form-id", fn session -> ... end)`; otherwise use selector-plus-label overloads. |
| Child LiveView ignores the event | Target its ID with `within("#child-id", fn session -> ... end)`. |
| Input is not found | Check associated `<label>` or ARIA name, and try `exact: false` for decorated labels; do not delete accessible labels. |
| Select raises or warns about `from:` | Replace `select("Human", from: "Race")` with `select("Race", option: "Human")`. |
| Need to assert a field's state | Use `assert_has("input", value: "...", label: "...")` or `checked: true/false`; for selects use `selected:`. |
| Submit omits an unchecked checkbox | Confirm a hidden default input exists; unchecked HTML checkboxes send no value. |
| Test needs LiveView async output or navigation | Put a justified `timeout:` on the specific assertion; live-patch path capture can be intermittent. |
| Upload or download fails | Confirm a labeled file input and actual file path; for downloads inspect the installed driver/header handling before asserting filenames/content. The supplied docs' `Content-Type: attachment; filename=...` note appears to confuse Content-Type and Content-Disposition. |
| Action depends on JavaScript or a hook | Use a browser-capable runner; PhoenixTest does not execute JS. |
| No high-level helper supports an event | Use `unwrap/2` only as a last resort, returning the required native result; inspect the installed driver if uncertain. |

The upstream docs include stale examples (`fill_in(..., name: ...)`, `select(..., from: ...)`, a download callback referring to an undefined `file`, and `within/2` prose). Follow the documented signatures and verify ambiguous details in the installed implementation rather than copying those examples.
