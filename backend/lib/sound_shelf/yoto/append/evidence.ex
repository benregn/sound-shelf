defmodule SoundShelf.Yoto.Append.Evidence do
  @moduledoc """
  Pure marked-append verification evidence.

  The persisted suffix digest covers ordered `[chapter_key, chapter_title,
  track_key, track_title, track_reference]` tuples. Provider-derived numerics
  and injected display/default fields are outside the witness; order, keys,
  both titles and stable references are inside it.
  """

  alias SoundShelf.Yoto.Append.Projection

  @doc "The compact digest of one ordered suffix witness."
  @spec suffix_digest([[String.t()]]) :: String.t()
  def suffix_digest(witness) when is_list(witness) do
    :sha256
    |> :crypto.hash(:erlang.term_to_binary(witness))
    |> Base.encode16(case: :lower)
  end

  @doc """
  Classifies one canonical card against complete marked-append evidence.

  The original prefix length is not persisted separately. It is recovered by
  finding the unique prefix whose projection digest is the persisted pre-write
  digest; no such prefix means the prefix changed or the evidence is
  incomplete. An empty remaining suffix is `not_applied`, an exact complete
  suffix is `applied`, and every partial, reordered, extra or conflicting
  shape is inconclusive.
  """
  @spec classify_marked(map(), map()) :: :applied | :not_applied | :inconclusive
  def classify_marked(card, append) when is_map(card) and is_map(append) do
    with {:ok, projection} <- Projection.extract(card),
         {:ok, suffix_count} <- suffix_count(append.claim_suffix_count),
         true <- complete_evidence?(append),
         chapters = Projection.chapters(projection),
         {:ok, prefix_count} <- matching_prefix_count(projection, chapters, append.claim_digest) do
      suffix = Enum.drop(chapters, prefix_count)

      cond do
        suffix == [] ->
          :not_applied

        length(suffix) != suffix_count ->
          :inconclusive

        witness_matches?(suffix, append.claim_suffix_digest) ->
          :applied

        true ->
          :inconclusive
      end
    else
      _incomplete_or_changed -> :inconclusive
    end
  end

  def classify_marked(_card, _append), do: :inconclusive

  defp suffix_count(count) when is_integer(count) and count in 1..100, do: {:ok, count}
  defp suffix_count(_count), do: :error

  defp complete_evidence?(append) do
    is_binary(append.claim_digest) and is_binary(append.claim_suffix_digest) and
      byte_size(append.claim_suffix_digest) == 64
  end

  # Prefixes are bounded by the playlist track ceiling. A digest match must
  # be unique; duplicate empty chapters could otherwise make the evidence
  # ambiguous rather than proof of either outcome.
  defp matching_prefix_count(projection, chapters, expected_digest) do
    matches =
      Enum.filter(
        0..length(chapters),
        &(prefix_digest(Enum.take(chapters, &1), projection) == expected_digest)
      )

    case matches do
      [count] -> {:ok, count}
      _none_or_ambiguous -> :error
    end
  end

  defp prefix_digest(prefix_chapters, projection) do
    projection
    |> put_in(["content", "chapters"], prefix_chapters)
    |> Projection.digest()
  end

  defp witness_matches?(suffix, expected_digest) do
    case witness(suffix) do
      {:ok, witness} -> suffix_digest(witness) == expected_digest
      :error -> false
    end
  end

  defp witness(chapters) do
    result =
      Enum.reduce_while(chapters, {:ok, []}, fn chapter, {:ok, witness} ->
        case chapter_witness(chapter) do
          {:ok, entry} -> {:cont, {:ok, [entry | witness]}}
          :error -> {:halt, :error}
        end
      end)

    with {:ok, witness} <- result do
      {:ok, Enum.reverse(witness)}
    end
  end

  defp chapter_witness(chapter) when is_map(chapter) do
    with chapter_key when is_binary(chapter_key) <- Map.get(chapter, "key"),
         chapter_title when is_binary(chapter_title) <- Map.get(chapter, "title"),
         [track] <- Map.get(chapter, "tracks"),
         track_key when is_binary(track_key) <- Map.get(track, "key"),
         track_title when is_binary(track_title) <- Map.get(track, "title"),
         reference when is_binary(reference) <- Map.get(track, "trackUrl"),
         "audio" <- Map.get(track, "type") do
      {:ok, [chapter_key, chapter_title, track_key, track_title, reference]}
    else
      _incomplete_or_foreign -> :error
    end
  end

  defp chapter_witness(_chapter), do: :error
end
