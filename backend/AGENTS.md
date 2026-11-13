# Agent instructions

This project is intended as a personal, privately hosted application. We should always favor clean forward migrations (database and code), not to maintain backwards compatibility.

This is a web application written using the Ash framework and Phoenix web framework.

Always consult the "ash-framework" skill before writing any Ash code (almost always the case for files in `lib/sound_shelf`).

- Keep changes small and simple.
- Preserve existing files unless the user asks you to remove them.
- No `try`/`rescue`/`catch`/`after` in application code: return tuples and let the process crash (see [Error handling: let it crash](../docs/elixir-error-handling.md))

<important if="writing Ash code">
## Ash Framework Guidelines

- Never use `authorize?: false` unless explicitly told to do so
- Use regular actions before generic actions
- Never make "utility modules" that does what a generic action should do (they are just type-validated functions you can plug into other extensions)
- Never define functions on resources

### Resources

- Use `uuid_v7_primary_key :id` for new resources
- All business logic through Ash actions, not service modules
- Side effects in `after_action` hooks

### Changesets

- Pass `actor` to `for_create`/`for_update`, not to final `Ash.create`:
  ```elixir
  # Correct
  Resource |> Ash.Changeset.for_create(:action, %{}, actor: actor) |> Ash.create()
  ```

</important>

<important if="writing LiveView tests">
Use PhoenixTest when writing tests for LiveViews. See "phoenix-test" skill for guidance.
</important>
