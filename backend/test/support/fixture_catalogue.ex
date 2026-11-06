defmodule SoundShelf.FixtureCatalogue do
  @moduledoc """
  Per-BEAM in-memory catalogue of generated fixture input bytes.

  On the first request for a recipe the catalogue generates the input once
  inside a private scratch directory, retains the immutable binary, and
  answers every later request for the same recipe with those bytes. Callers
  write their own copies outside the catalogue, so disk copies never queue
  behind one another and a caller can mutate or delete its copy without
  affecting anyone else's.

  Misses are serialized: at most one fixture generation runs at a time per
  instance. Entries are keyed by the complete recipe term — the same resolved
  description the generator turns into the FFmpeg invocation — so two
  different outputs can never alias. The catalogue never exposes its scratch
  path and a failed generation stores nothing, so a later request retries.

  A fetch's generator receives the path of a freshly created private file it
  must produce and returns `:ok` on success. The suite-wide instance uses the
  built-in FFmpeg recipe generator; tests can inject deterministic
  generators through the `:generate` option. When `FIXTURE_RECEIPT_LOG` is
  set, every request, generation attempt, store and copy is appended to that
  file as one JSON object per line.
  """

  use GenServer

  alias SoundShelf.Audio.Runner

  @call_timeout to_timeout(minute: 2)
  @generate_timeout to_timeout(second: 60)
  @scratch_attempts 5

  # -- client API ----------------------------------------------------------

  @doc """
  Starts a catalogue instance.

  Options: `:name` (default the module name; pass `nil` for an anonymous
  instance) and `:scratch_parent` (default `backend/tmp`).
  """
  def start_link(opts \\ []) do
    {name, init_opts} = Keyword.pop(opts, :name, __MODULE__)
    server_opts = if name == nil, do: [], else: [name: name]
    GenServer.start_link(__MODULE__, init_opts, server_opts)
  end

  @doc """
  Returns `{:ok, bytes}` for the recipe, generating them on the first miss.

  Options: `:server` (default the suite instance), `:generate` (a
  `fn path -> :ok | {:error, reason} end` override; default generates the
  recipe through FFmpeg), `:generate_timeout` (lifetime bound of one
  generation, default sixty seconds — a generator that overruns it is
  killed, its OS child reaped, and the miss reported as an error so the
  queue behind it proceeds), and `:timeout` (default two minutes: how long
  this caller waits while queued behind the serialized misses).
  """
  def fetch(recipe, opts \\ []) do
    server = Keyword.get(opts, :server, __MODULE__)
    timeout = Keyword.get(opts, :timeout, @call_timeout)
    GenServer.call(server, {:fetch, recipe, opts}, timeout)
  end

  @doc "Like `fetch/2` but returns the bytes or raises on failure."
  def fetch!(recipe, opts \\ []) do
    case fetch(recipe, opts) do
      {:ok, bytes} ->
        bytes

      {:error, reason} ->
        raise "fixture generation failed for #{inspect(recipe)}: #{inspect(reason)}"
    end
  end

  @doc "Request/generation counters for tests and diagnostics."
  def stats(server \\ __MODULE__) do
    GenServer.call(server, :stats, @call_timeout)
  end

  # -- instrumentation -----------------------------------------------------

  @doc false
  # Appends one JSON line to `FIXTURE_RECEIPT_LOG` when that variable is set.
  # Receipt failures are ignored: instrumentation must never break a test.
  def receipt(event) when is_map(event) do
    case System.get_env("FIXTURE_RECEIPT_LOG") do
      nil ->
        :ok

      "" ->
        :ok

      path ->
        entry =
          Map.merge(event, %{
            monotonic_us: System.convert_time_unit(System.monotonic_time(), :native, :microsecond),
            wall: DateTime.to_iso8601(DateTime.utc_now(:millisecond)),
            pid: inspect(self())
          })

        File.write(path, Jason.encode!(entry) <> "\n", [:append])
        :ok
    end
  end

  # -- recipe -> command ----------------------------------------------------

  @doc false
  # The FFmpeg argument list that produces one lavfi recipe at `path`. The
  # recipe map is the catalogue key and the single source of this command.
  def recipe_args(recipe, path) do
    [
      "-nostdin",
      "-v",
      "error",
      "-f",
      "lavfi",
      "-i",
      Map.fetch!(recipe, :input)
    ] ++ Map.fetch!(recipe, :args) ++ [path]
  end

  # -- server ----------------------------------------------------------------

  @impl GenServer
  def init(opts) do
    Process.flag(:trap_exit, true)

    parent = Keyword.get(opts, :scratch_parent, default_scratch_parent())

    case create_scratch(parent, opts[:scratch_name]) do
      {:ok, scratch} ->
        {:ok, new_state(scratch)}

      {:error, reason} ->
        {:stop, {:scratch_unavailable, parent, reason}}
    end
  end

  # The VM may halt without ever running terminate/2, so a fresh owned
  # scratch also registers an at_exit sweep. Only `scratch` — a directory
  # this init proved it created — is ever removed, here and in terminate/2.
  # The at_exit registry only exists once the Elixir application is up;
  # without it (a bare erl peer, an escript), cleanup falls back to
  # terminate/2.
  defp new_state(scratch) do
    if Process.whereis(:elixir_config) do
      System.at_exit(fn _status -> File.rm_rf(scratch) end)
    end

    %{
      scratch: scratch,
      ffmpeg: System.find_executable("ffmpeg"),
      entries: %{},
      requests: 0,
      hits: 0,
      attempts: 0,
      generated: 0,
      retained_bytes: 0
    }
  end

  @impl GenServer
  def handle_call({:fetch, recipe, opts}, _from, state) do
    case state.entries do
      %{^recipe => bytes} ->
        receipt(%{event: "cache", result: "hit", recipe: recipe})
        {:reply, {:ok, bytes}, %{state | requests: state.requests + 1, hits: state.hits + 1}}

      _other ->
        receipt(%{event: "cache", result: "miss", recipe: recipe})

        case generate(recipe, opts, state) do
          {:ok, bytes, elapsed_us} ->
            state = %{
              state
              | requests: state.requests + 1,
                attempts: state.attempts + 1,
                generated: state.generated + 1,
                retained_bytes: state.retained_bytes + byte_size(bytes),
                entries: Map.put(state.entries, recipe, bytes)
            }

            receipt(%{
              event: "generate",
              result: "ok",
              recipe: recipe,
              elapsed_us: elapsed_us,
              bytes: byte_size(bytes)
            })

            receipt(%{
              event: "stored",
              recipe: recipe,
              entries: map_size(state.entries),
              retained_bytes: state.retained_bytes
            })

            {:reply, {:ok, bytes}, state}

          {:error, reason, elapsed_us} ->
            receipt(%{
              event: "generate",
              result: "error",
              recipe: recipe,
              elapsed_us: elapsed_us,
              error: inspect(reason)
            })

            {:reply, {:error, reason}, %{state | requests: state.requests + 1, attempts: state.attempts + 1}}
        end
    end
  end

  def handle_call(:stats, _from, state) do
    {:reply,
     %{
       scratch: state.scratch,
       requests: state.requests,
       hits: state.hits,
       attempts: state.attempts,
       generated: state.generated,
       entries: map_size(state.entries),
       retained_bytes: state.retained_bytes
     }, state}
  end

  @impl GenServer
  def terminate(_reason, state) do
    File.rm_rf(state.scratch)
    :ok
  end

  # Exclusively creates a fresh private scratch directory. The generated name
  # carries the OS pid, so two BEAMs cannot pick the same name; the exclusive
  # mkdir rejects anything that already exists — file, directory or symlink —
  # instead of adopting it, and a collision simply retries a new name. Only a
  # directory this function created is returned, so cleanup can never sweep
  # another instance's (or another VM's) root.
  defp create_scratch(parent, explicit_name) do
    File.mkdir_p(parent)
    attempts = if explicit_name, do: [explicit_name], else: scratch_names()

    Enum.reduce_while(attempts, {:error, :eexist}, fn name, _acc ->
      candidate = Path.join(parent, name)

      case File.mkdir(candidate) do
        :ok ->
          File.chmod!(candidate, 0o700)
          {:halt, {:ok, candidate}}

        {:error, :eexist} ->
          {:cont, {:error, :eexist}}

        {:error, reason} ->
          {:halt, {:error, reason}}
      end
    end)
  end

  defp scratch_names do
    partition = System.get_env("MIX_TEST_PARTITION") || "0"

    for _attempt <- 1..@scratch_attempts do
      "fixture-catalogue-#{partition}-#{System.pid()}-#{System.unique_integer([:positive])}"
    end
  end

  # The generator writes exactly `path`. A miss runs inside the server, which
  # serializes generations: a later request queues in the mailbox and becomes
  # a hit once this generation publishes. The actual work happens in a
  # monitored child with a finite lifetime, so one stuck generator can delay
  # — never indefinitely block — the whole catalogue, and its OS child is
  # reaped (Audio.Runner TERM/KILLs ffmpeg when its caller dies).
  defp generate(recipe, opts, state) do
    extension = if is_map(recipe), do: Map.get(recipe, :extension)
    suffix = if extension in [nil, ""], do: "", else: ".#{extension}"
    path = Path.join(state.scratch, "gen-#{System.unique_integer([:positive])}#{suffix}")
    started = System.monotonic_time()
    timeout = Keyword.get(opts, :generate_timeout, @generate_timeout)

    generator =
      opts[:generate] || (&ffmpeg_generate(state.ffmpeg, recipe, timeout, &1))

    outcome = generate_bounded(generator, path, timeout)
    File.rm(path)

    elapsed_us =
      System.convert_time_unit(System.monotonic_time() - started, :native, :microsecond)

    case outcome do
      {:ok, bytes} -> {:ok, bytes, elapsed_us}
      {:error, reason} -> {:error, reason, elapsed_us}
    end
  end

  defp generate_bounded(generator, path, timeout) do
    server = self()

    {pid, ref} =
      spawn_monitor(fn -> send(server, {self(), generator |> run(path) |> resolve(path)}) end)

    receive do
      {^pid, outcome} ->
        Process.demonitor(ref, [:flush])
        outcome

      {:DOWN, ^ref, :process, ^pid, reason} ->
        {:error, {:generator_crashed, reason}}
    after
      timeout ->
        Process.exit(pid, :kill)

        receive do
          {:DOWN, ^ref, :process, ^pid, _reason} -> :ok
        after
          5_000 -> :ok
        end

        {:error, :generation_timeout}
    end
  end

  defp run(generator, path) do
    generator.(path)
  rescue
    error -> {:error, {error.__struct__, Exception.message(error)}}
  catch
    kind, reason -> {:error, {kind, reason}}
  end

  defp resolve(:ok, path) do
    case File.read(path) do
      {:ok, bytes} -> {:ok, bytes}
      {:error, reason} -> {:error, {:generated_file_unreadable, reason}}
    end
  end

  defp resolve({:error, reason}, _path), do: {:error, reason}

  defp resolve(other, _path), do: {:error, {:unexpected_generator_result, other}}

  defp ffmpeg_generate(nil, _recipe, _timeout, _path), do: {:error, :ffmpeg_unavailable}

  defp ffmpeg_generate(executable, recipe, timeout, path) do
    case Runner.run(executable, recipe_args(recipe, path), timeout: timeout) do
      {:ok, _output} -> :ok
      {:error, reason} -> {:error, {:ffmpeg, reason}}
    end
  end

  defp default_scratch_parent do
    Path.expand("../../tmp", __DIR__)
  end
end
