defmodule SoundShelf.Media.Metadata do
  @moduledoc """
  Internal metadata-tag contract machinery for the media namespace.

  This module owns caller metadata validation, the exact title/author/series/
  source-url precedence rules, the supported source tags the encode preserves,
  and the tag comparisons verification applies. It is not part of the public
  media facade.
  """

  # The metadata keys a caller may supply. `title` and `author` are required;
  # `series` and `source_url` are the library's own optional field names. Any
  # other key is rejected instead of being silently ignored.
  @metadata_keys [:title, :author, :series, :source_url]
  # The source tags the candidate preserves explicitly. Each one was proven
  # to survive in both the MP3 and the AAC/M4A container.
  @preserved_tags ["album", "comment", "date", "genre", "composer"]
  # The order the tags are written in and compared in.
  @tag_order ["title", "artist"] ++ @preserved_tags
  @max_label_length 512

  # The metadata contract is exact. The entered `title` and `author` are
  # required, the library's own `series` and `source_url` are optional, and
  # any other key is rejected instead of being silently ignored.
  def metadata(%{} = supplied) do
    case Map.keys(supplied) -- @metadata_keys do
      [] -> build_metadata(supplied)
      _unknown -> {:error, :invalid_metadata}
    end
  end

  def metadata(_supplied), do: {:error, :invalid_metadata}

  defp build_metadata(supplied) do
    with {:ok, title} <- required_label(supplied, :title),
         {:ok, author} <- required_label(supplied, :author),
         {:ok, series} <- optional_label(supplied, :series),
         {:ok, source_url} <- optional_label(supplied, :source_url) do
      {:ok, %{title: title, author: author, series: series, source_url: source_url}}
    end
  end

  defp required_label(supplied, key) do
    case Map.fetch(supplied, key) do
      {:ok, value} -> label(value)
      :error -> {:error, :invalid_metadata}
    end
  end

  # An absent optional value and an explicit `nil` both mean "not supplied".
  defp optional_label(supplied, key) do
    case Map.fetch(supplied, key) do
      {:ok, nil} -> {:ok, nil}
      {:ok, value} -> label(value)
      :error -> {:ok, nil}
    end
  end

  defp label(value) when is_binary(value) do
    trimmed = String.trim(value)

    if trimmed != "" and String.length(trimmed) <= @max_label_length do
      {:ok, trimmed}
    else
      {:error, :invalid_metadata}
    end
  end

  defp label(_value), do: {:error, :invalid_metadata}

  # The tags the candidate has to carry. The entered title and author always
  # win. A supplied series overrides the source album and a supplied source
  # URL overrides the source comment; every other supported source tag is
  # preserved as it is. A tag neither the source nor the caller supplies is
  # absent from the contract, so the candidate must not carry it either.
  def expected_tags(source_tags, metadata) do
    Enum.flat_map(@tag_order, fn tag ->
      case expected_tag(tag, source_tags, metadata) do
        nil -> []
        value -> [{tag, value}]
      end
    end)
  end

  defp expected_tag("title", _source_tags, metadata), do: metadata.title

  defp expected_tag("artist", _source_tags, metadata), do: metadata.author

  defp expected_tag("album", source_tags, metadata) do
    metadata.series || source_tags["album"]
  end

  defp expected_tag("comment", source_tags, metadata) do
    metadata.source_url || source_tags["comment"]
  end

  defp expected_tag(tag, source_tags, _metadata), do: source_tags[tag]

  # The candidate and the published master must carry exactly the expected
  # tags: the entered title and author, the supplied optional values and every
  # supported source tag. A dropped supported tag fails here.
  def check_tags(tags, expected_tags) do
    expected = Map.new(expected_tags)

    if Enum.all?(@tag_order, fn tag -> Map.get(tags, tag) == Map.get(expected, tag) end) do
      :ok
    else
      {:error, :metadata_mismatch}
    end
  end

  # The supported tags are copied global metadata: the candidate must carry
  # exactly the master's values for the proven keys, in both directions.
  def check_remuxed_tags(candidate_tags, master_tags) do
    if Enum.all?(@tag_order, fn tag ->
         Map.get(candidate_tags, tag) == Map.get(master_tags, tag)
       end) do
      :ok
    else
      {:error, :metadata_mismatch}
    end
  end
end
