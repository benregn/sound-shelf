defmodule SoundShelf.ChapterRemuxControl do
  @moduledoc """
  A test-owned ffmpeg wrapper that intercepts chapter remux invocations.

  The wrapper is a shell script masquerading as ffmpeg. Every invocation
  that is not a chapter remux is forwarded to the real ffmpeg unchanged.
  A remux — the invocation carrying the ffmetadata format — is controlled
  instead: `fail` exits nonzero so no candidate is ever produced, `strip`
  produces the candidate without its chapters, so the verification finds a
  chapterless product.
  """

  @doc "Writes the control for one mode into the directory and returns its path."
  def write(root, mode) do
    path = Path.join(root, "chapter-control-ffmpeg-#{mode}")
    ffmpeg = System.find_executable("ffmpeg")

    action =
      case mode do
        "fail" ->
          "exit 3"

        "strip" ->
          """
          '#{ffmpeg}' "$@" || exit $?
          for output in "$@"; do :; done
          stripped="$output.stripped"
          case "$output" in
            *.m4a) muxer=ipod ;;
            *) muxer=mp3 ;;
          esac
          '#{ffmpeg}' -nostdin -v error -y -protocol_whitelist file -i "$output" -map 0 -c copy -map_chapters -1 -f "$muxer" "$stripped"
          mv "$stripped" "$output"
          """
      end

    File.write!(path, """
    #!/bin/sh
    remux=no
    for arg in "$@"; do
      if [ "$arg" = "ffmetadata" ]; then remux=yes; fi
    done
    if [ "$remux" = "yes" ]; then
      #{action}
      exit 0
    fi
    exec '#{ffmpeg}' "$@"
    """)

    File.chmod!(path, 0o700)
    path
  end
end
