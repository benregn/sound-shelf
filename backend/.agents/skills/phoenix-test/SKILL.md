---
name: phoenix-test
description: Guides writing, reviewing, and debugging PhoenixTest feature tests for Phoenix controller pages and LiveViews. Use for PhoenixTest setup, user journeys, form interactions, uploads and downloads, assertions, and async LiveView behavior. Not for browser JavaScript tests or Phoenix.LiveViewTest-only work.
---

# PhoenixTest

Test server-rendered flows from the user's perspective. Follow links across controller pages and LiveViews in the same session, and assert visible results. PhoenixTest does not run browser JavaScript; use a browser-capable runner for hooks or client-side behavior.

## Setup

- Follow neighboring tests: use `SoundShelfWeb.ConnCase`, `import PhoenixTest` in the test module, and set the endpoint on the conn in setup with `PhoenixTest.put_endpoint(conn, SoundShelfWeb.Endpoint)`. Preserve the case's sandbox and any existing authentication setup. A `config :phoenix_test, :endpoint, ...` setting is also supported, but don't change shared setup just for one test.
- Check `mix.lock` and consult `deps/phoenix_test/lib` for version-specific behavior. This summary was checked against [PhoenixTest 0.14.0](https://hexdocs.pm/phoenix_test/0.14.0/PhoenixTest.html); prefer the installed implementation when docs disagree.
- Run the focused feature test, then the repository's required checks. Remove temporary `open_browser/1` calls.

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

## Interactions

Prefer visible link/button text and associated field labels. Clicks try substring text matches before falling back to labels or ARIA names. For field label lookup, PhoenixTest prefers `<label>`, then `aria-label`, then `aria-labelledby`. Use `exact: false` to match part of a label, not merely because the label contains markup. Fix missing labels; scope by CSS or use a selector-plus-label/text overload to disambiguate.

Except for `visit(conn, path)`, the helpers below take the session as their first argument and return it for chaining.

| Helper in a pipeline | Use |
| --- | --- |
| `visit(conn, path)` | Start a session from a conn; detects controller vs LiveView. |
| `click_link(text)` / `click_button(text)` | Follow a link or click a button, dispatching a supported event or submitting a form as appropriate. Both accept `(selector, text)` to disambiguate. |
| `fill_in(label, with: value)` | Fill a labeled input or textarea. `with:` is required. |
| `select(label, option: text)` | Select by option text. Prefer `option:` over deprecated `from:`. Label and option default to exact matches (`exact:` and `exact_option:`). |
| `choose(label)` / `check(label)` / `uncheck(label)` | Choose a radio option, check a box, or uncheck it. For a form checkbox, `uncheck` requires a same-name hidden input; the unchecked box itself sends no value. |
| `upload(label, path)` | Use a labeled file input and an existing file. A LiveView upload can trigger `phx-change`; don't trigger it again manually. |
| `submit()` | Submit the active form (like Enter). Use `click_button` for a specific submitter, or if no field interaction selected a form. |
| `within(selector, fn session -> ... end)` | Scope actions and assertions to a CSS region. Use an ID selector for a nested LiveView. Return the session from the callback. |
| `reload_page()` | Revisit the current page. |
| `unwrap(fn native -> ... end)` | Use only if a higher-level helper can't express the action. Return a `render_*` result for a LiveView or a conn for a controller page. `render_hook` tests the server handler, not the browser hook. |

Field helpers also accept a selector before the label and support `exact:`. LiveView field interactions can fire `phx-change`; `fill_in` checks the input binding before the form binding. Some controls outside a form support `phx-click`. Click helpers can emulate Phoenix.HTML.js `data-method` submissions without proving that the browser loaded the script.

## Assertions

| Helper in a pipeline | Use |
| --- | --- |
| `assert_has(selector)` / `assert_has(selector, text_or_opts)` / `assert_has(selector, text, opts)` | Require at least one match by default. Use `count:` for exact cardinality. |
| `refute_has(selector)` / `refute_has(selector, text_or_opts)` / `refute_has(selector, text, opts)` | Require no matches by default. Omit `count:` for absence; a count refutes only that cardinality. |
| `assert_path(path, opts)` / `refute_path(path, opts)` | Match or refute a literal path, a path with `*` for one segment, or a regex. Options are optional. If supplied, `query_params:` compares the entire decoded query map and `refute_path` rejects only the matching path-and-query combination. |
| `assert_download(filename_or_callback)` | Assert a controller download, not a LiveView session. The filename comes from `Content-Disposition: attachment; filename="..."`; the callback gets `name`, `mime_type`, and `content`. For a LiveView download link, assert the link and test the controller response separately. |

For element assertions, use at most one of `text:`, `value:`, `selected:`, or `checked:`. Use `label:` to narrow field-state assertions and `at:` for a one-based position. Text matches substrings by default; use `exact: true` for exact text. With `value:` or `selected:`, `exact:` controls label matching instead.

For async LiveView output or navigation, give the relevant element or path assertion a bounded `timeout:` (default `0`). It retries failed assertions and returns as soon as one passes. For disappearance, establish presence first or wait for a positive completion signal before refuting. Controller assertions don't retry. Avoid sleeps and arbitrary large timeouts; live patch path capture can be intermittent.

When maintaining this skill, see [SPEC.md](SPEC.md) for scope and [SOURCES.md](SOURCES.md) for API evidence.
