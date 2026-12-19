# Disposable only. From backend/ with a private test DB:
# NEW_WORK_DIR must be an absolute path under a real directory with no symlink
# components (e.g. the worktree's scratch/; macOS /tmp is a symlink).
# MIX_ENV=test MIX_TEST_PARTITION=_chapter215_seek mix ash.setup --quiet
# MIX_ENV=test MIX_TEST_PARTITION=_chapter215_seek mix run ../scripts/spikes/chapter-helper/seek.exs INPUT_MP3 NEW_WORK_DIR

defmodule ChapterSeekSpike do
  @moduledoc false
  import Plug.Conn
  alias SoundShelf.Library

  def init(opts), do: opts

  def call(%{method: "GET", path_info: []} = conn, opts) do
    conn
    |> put_resp_content_type("text/html")
    |> send_resp(200, ~s"""
    <!doctype html>
    <meta charset="utf-8">
    <title>Disposable chapter seek spike</title>
    <audio controls preload="metadata" src="/books/#{opts[:id]}/preview"></audio>
    <button disabled>Play from two minutes before the end</button>
    <pre aria-live="polite">Waiting for metadata</pre>
    <script>
    const audio = document.querySelector('audio');
    const button = document.querySelector('button');
    const status = document.querySelector('pre');
    let target;
    function ready() {
      button.disabled = !Number.isFinite(audio.duration) || audio.duration < 240;
      status.textContent = `Duration: ${audio.duration.toFixed(3)} s`;
    }
    audio.addEventListener('loadedmetadata', ready);
    if (audio.readyState >= 1) ready();
    button.onclick = () => {
      target = audio.duration - 120;
      audio.currentTime = target;
      audio.play().catch(error => status.textContent = error.message);
    };
    audio.addEventListener('timeupdate', () => {
      if (!audio.seeking && !audio.paused && audio.currentTime > target + 1 && audio.currentTime < target + 5) {
        audio.pause();
        status.textContent = `PASS: sought to ${target.toFixed(3)} s and played to ${audio.currentTime.toFixed(3)} s`;
      }
    });
    </script>
    """)
  end

  def call(%{method: method, path_info: ["books", id, "preview"]} = conn, opts)
      when method in ["GET", "HEAD"] do
    with {:ok, %{outcome: :available, path: path, media_type: type}} <-
           Library.master_download(id, private_arguments: %{storage_root: opts[:root]}),
         {:ok, %{size: size}} when size > 0 <- File.stat(path) do
      conn =
        conn
        |> put_resp_header("content-type", type)
        |> put_resp_header("accept-ranges", "bytes")
        |> put_resp_header("cache-control", "no-store")

      case single_range(get_req_header(conn, "range"), size) do
        :full ->
          send_file(conn, 200, path)

        {:ok, first, last} ->
          conn
          |> put_resp_header("content-range", "bytes #{first}-#{last}/#{size}")
          |> send_file(206, path, first, last - first + 1)

        :invalid ->
          conn
          |> put_resp_header("content-range", "bytes */#{size}")
          |> send_resp(416, "")
      end
    else
      _unavailable -> send_resp(conn, 404, "No owned ready master")
    end
  end

  def call(conn, _opts), do: send_resp(conn, 404, "Not found")

  defp single_range([], _size), do: :full

  defp single_range(["bytes=" <> range], size) when byte_size(range) <= 42 do
    case Regex.run(~r/\A(\d*)-(\d*)\z/, range, capture: :all_but_first) do
      ["", suffix] when suffix != "" ->
        length = String.to_integer(suffix)
        if length > 0, do: {:ok, max(0, size - length), size - 1}, else: :invalid

      [start, finish] when start != "" ->
        first = String.to_integer(start)
        last = if finish == "", do: size - 1, else: min(String.to_integer(finish), size - 1)
        if first <= last, do: {:ok, first, last}, else: :invalid

      _other ->
        :invalid
    end
  end

  defp single_range(_header, _size), do: :invalid
end

alias Ecto.Adapters.SQL.Sandbox
alias SoundShelf.{Library, Repo, Storage}

true = Mix.env() == :test and System.get_env("MIX_TEST_PARTITION") == "_chapter215_seek"
[input, work] = System.argv()
work = Path.expand(work)
File.mkdir!(work)
File.chmod!(work, 0o700)
copy = Path.join(work, "copy.mp3")
File.cp!(input, copy)
root = Path.join(work, "storage")
labels = %{author: "Spike fixture", title: "Disposable MP3"}
:ok = Sandbox.checkout(Repo, timeout: :infinity, ownership_timeout: :infinity)
:ok = Sandbox.mode(Repo, {:shared, self()})

{:ok, staged} = Storage.stage_upload(%{path: copy, filename: "copy.mp3"}, labels, root: root)
{:ok, attempt} = Storage.allocate_candidate_attempt(staged, root: root)
File.cp!(copy, attempt.candidate_path)
File.chmod!(attempt.candidate_path, 0o600)
{:ok, %{master_path: master_path}} = Storage.publish_master(attempt, labels.title, root: root)
{:ok, book} = Library.accept_upload(labels, private_arguments: %{staged_source: staged})
{:ok, ready} = Library.mark_ready(book, %{}, private_arguments: %{master_path: master_path})

{:ok, _server} =
  Bandit.start_link(
    plug: {ChapterSeekSpike, root: root, id: ready.id},
    ip: {127, 0, 0, 1},
    port: 4215
  )

IO.puts("Seek spike ready: http://127.0.0.1:4215/ (master ID #{ready.id})")
Process.sleep(:infinity)
