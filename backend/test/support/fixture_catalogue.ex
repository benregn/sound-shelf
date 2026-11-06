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

  @call_timeout to_timeout(minute: 2)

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
  recipe through FFmpeg), and `:timeout` (default two minutes: enough to
  queue behind the suite's serialized misses, not infinite).
  """
  def fetch(recipe, opts \\ []) do
    server = Keyword.get(opts, :server, __MODULE__)
    timeout = Keyword.get(opts, :timeout, @call_timeout)
    GenServer.call(server, {:fetch, recipe, opts[:generate]}, timeout)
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
    parent = Keyword.get(opts, :scratch_parent, default_scratch_parent())
    partition = System.get_env("MIX_TEST_PARTITION") || "0"
    unique = System.unique_integer([:positive])
    scratch = Path.join(parent, "fixture-catalogue-#{partition}-#{unique}")
    File.mkdir_p!(scratch)
    File.chmod!(scratch, 0o700)

    {:ok,
     %{
       scratch: scratch,
       ffmpeg: System.find_executable("ffmpeg"),
       entries: %{},
       requests: 0,
       hits: 0,
       attempts: 0,
       generated: 0,
       retained_bytes: 0
     }}
  end

  @impl GenServer
  def handle_call({:fetch, recipe, generator}, _from, state) do
    case state.entries do
      %{^recipe => bytes} ->
        receipt(%{event: "cache", result: "hit", recipe: recipe})
        {:reply, {:ok, bytes}, %{state | requests: state.requests + 1, hits: state.hits + 1}}

      _other ->
        receipt(%{event: "cache", result: "miss", recipe: recipe})

        case generate(recipe, generator, state) do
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

  # The generator writes exactly `path`. A miss runs inside the server, which
  # serializes generations: a later request queues in the mailbox and becomes
  # a hit once this generation publishes.
  defp generate(recipe, generator, state) do
    extension = if is_map(recipe), do: Map.get(recipe, :extension)
    suffix = if extension in [nil, ""], do: "", else: ".#{extension}"
    path = Path.join(state.scratch, "gen-#{state.requests}#{suffix}")
    started = System.monotonic_time()
    generator = generator || (&ffmpeg_generate(state.ffmpeg, recipe, &1))
    outcome = generator |> run(path) |> resolve(path)
    File.rm(path)

    elapsed_us =
      System.convert_time_unit(System.monotonic_time() - started, :native, :microsecond)

    case outcome do
      {:ok, bytes} -> {:ok, bytes, elapsed_us}
      {:error, reason} -> {:error, reason, elapsed_us}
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

  defp ffmpeg_generate(nil, _recipe, _path), do: {:error, :ffmpeg_unavailable}

  defp ffmpeg_generate(executable, recipe, path) do
    case System.cmd(executable, recipe_args(recipe, path), stderr_to_stdout: true) do
      {_output, 0} -> :ok
      {output, status} -> {:error, {:command_failed, status, output}}
    end
  end

  defp default_scratch_parent do
    Path.expand("../../tmp", __DIR__)
  end
end
