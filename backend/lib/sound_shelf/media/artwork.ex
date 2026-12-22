defmodule SoundShelf.Media.Artwork do
  @moduledoc """
  Internal attached-artwork contract machinery for the media namespace.

  This module owns the supported JPEG/PNG artwork expectation, supplied-cover
  validation, payload digests, verification comparisons and the safe warning
  for unsupported artwork. It is not part of the public media facade.
  """

  alias SoundShelf.Audio
  alias SoundShelf.Media.FFmpeg

  # The attached image codecs the candidate preserves. Only the JPEG and PNG
  # cases are proven by the generated fixtures, so any other attached picture
  # takes the unsupported path and produces a separate warning instead of an
  # unproven copy.
  @supported_image_codecs ["mjpeg", "png"]
  # The safe warning a source with an unsupported attached picture produces.
  @unsupported_artwork_warning "attached artwork uses an unsupported image codec and was not preserved"

  # The source's attached picture decides what the candidate has to carry. A
  # single JPEG or PNG picture is supported: its payload is measured, so the
  # candidate can be compared with it. Any other picture is a genuine
  # unsupported case: it is not mapped into the candidate and it produces a
  # separate warning instead of an unproven copy.
  def expected_artwork(source, media, opts) do
    case Keyword.get(opts, :supplied_cover) do
      nil -> artwork_expectation(source, media, opts)
      path -> supplied_artwork(path, opts)
    end
  end

  def supplied_artwork(path, opts) do
    with {:ok, %File.Stat{type: :regular}} <- File.lstat(path),
         codec when codec in ["mjpeg", "png"] <- image_codec(Path.extname(path)),
         {:ok, digest} <- artwork_digest(path, "image2", opts) do
      {:ok, %{status: :supplied, digest: digest, codec: codec}}
    else
      _invalid -> {:error, :invalid_artwork}
    end
  end

  defp image_codec(".jpg"), do: "mjpeg"
  defp image_codec(".jpeg"), do: "mjpeg"
  defp image_codec(".png"), do: "png"
  defp image_codec(_extension), do: nil

  defp artwork_expectation(source, media, opts) do
    case media.artwork do
      [artwork] -> supported_artwork(source, artwork, media, opts)
      [] -> {:ok, %{status: :none, digest: nil}}
      _multiple -> {:ok, %{status: :unsupported, digest: nil}}
    end
  end

  defp supported_artwork(source, artwork, media, opts) do
    if supported_image?(artwork) do
      measured_artwork(source, artwork, media, opts)
    else
      {:ok, %{status: :unsupported, digest: nil}}
    end
  end

  defp measured_artwork(source, artwork, media, opts) do
    with {:ok, digest} <- artwork_digest(source, media.container, opts) do
      {:ok, %{status: :supported, digest: digest, codec: artwork["codec_name"]}}
    end
  end

  defp supported_image?(artwork), do: artwork["codec_name"] in @supported_image_codecs

  # The safe warning an unsupported attached picture produces. It is a
  # technical observation about the artwork only: it never changes the audio
  # result and it never replaces a failed supported-picture check.
  def artwork_warning(%{status: :unsupported}), do: @unsupported_artwork_warning
  def artwork_warning(_artwork), do: nil

  # The candidate and the published master have to carry the supported
  # picture: the same presence, the same `attached_pic` disposition and the
  # same payload. A dropped or replaced picture fails here, before the source
  # may be cleaned up.
  def check_artwork(media, path, context, opts) do
    case context.expected_artwork.status do
      status when status in [:supported, :supplied] ->
        check_supported_artwork(media, path, context, opts)

      _other ->
        :ok
    end
  end

  defp check_supported_artwork(media, path, context, opts) do
    # The probe lists only the attached pictures, so one entry means exactly
    # one picture with the `attached_pic` disposition.
    with [%{"codec_name" => codec}] <- media.artwork,
         {:ok, digest} <- artwork_digest(path, context.demuxer, opts) do
      if codec == context.expected_artwork.codec and
           digest == context.expected_artwork.digest do
        :ok
      else
        {:error, :artwork_mismatch}
      end
    else
      {:error, reason} -> {:error, reason}
      _other -> {:error, :artwork_mismatch}
    end
  end

  # The preservation expectation of one input file's own attached artwork:
  # none when it carries no picture, the codec and payload digest when it
  # carries exactly one, and the unverifiable case when it carries several —
  # a remux comparison can never prove several pictures preserved. The input
  # payload is measured once, so the remuxed output is compared against it
  # without measuring the input again.
  def preservation_expectation(media, path, demuxer, opts) do
    case media.artwork do
      [] -> {:ok, :none}
      [artwork] -> one_artwork_expectation(artwork, path, demuxer, opts)
      _multiple -> {:ok, :other}
    end
  end

  defp one_artwork_expectation(artwork, path, demuxer, opts) do
    with {:ok, digest} <- artwork_digest(path, demuxer, opts) do
      {:ok, %{codec: artwork["codec_name"], digest: digest}}
    end
  end

  # The remuxed output has to carry the input's attached picture unchanged:
  # the same presence, the same codec and the same payload digest. A dropped,
  # replaced or multiplied picture fails here.
  def check_preserved_artwork(media, path, expectation, demuxer, opts) do
    case {expectation, media.artwork} do
      {:none, []} ->
        :ok

      {%{codec: codec, digest: expected}, [output]} ->
        if output["codec_name"] == codec do
          check_preserved_digest(path, expected, demuxer, opts)
        else
          {:error, :artwork_mismatch}
        end

      _unexpected ->
        {:error, :artwork_mismatch}
    end
  end

  defp check_preserved_digest(path, expected, demuxer, opts) do
    with {:ok, digest} <- artwork_digest(path, demuxer, opts) do
      if digest == expected, do: :ok, else: {:error, :artwork_mismatch}
    end
  end

  # The payload of the attached picture is measured with the MD5 muxer, so
  # the source and the candidate are compared without writing a file.
  defp artwork_digest(path, demuxer, opts) do
    with {:ok, executable} <- FFmpeg.executable(opts),
         {:ok, output} <-
           Audio.run(executable, digest_arguments(path, demuxer), FFmpeg.runner_options(opts)),
         {:ok, digest} <- parse_digest(output.stdout) do
      {:ok, digest}
    else
      {:error, reason} -> {:error, reason}
      _other -> {:error, :invalid_artwork}
    end
  end

  defp digest_arguments(path, demuxer) do
    [
      "-hide_banner",
      "-nostdin",
      "-v",
      "error"
    ] ++
      FFmpeg.input_arguments(demuxer, path) ++
      [
        "-map",
        "0:v:0",
        "-c",
        "copy",
        "-f",
        "md5",
        "-"
      ]
  end

  defp parse_digest(stdout) do
    line =
      stdout
      |> String.split("\n", trim: true)
      |> Enum.find(&String.starts_with?(&1, "MD5="))

    case line do
      nil -> {:error, :invalid_artwork}
      digest -> parse_digest_hash(String.replace_prefix(digest, "MD5=", ""))
    end
  end

  defp parse_digest_hash(digest) do
    if Regex.match?(~r/^[0-9a-f]{32}$/, digest) do
      {:ok, digest}
    else
      {:error, :invalid_artwork}
    end
  end
end
