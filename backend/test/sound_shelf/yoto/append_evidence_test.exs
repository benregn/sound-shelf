defmodule SoundShelf.Yoto.AppendEvidenceTest do
  @moduledoc """
  Pure classification of marked append evidence: exact application, exact
  absence and the partial or contradictory shapes that must stay unconfirmed.
  """

  use ExUnit.Case, async: true

  alias SoundShelf.Yoto.Append.Evidence
  alias SoundShelf.Yoto.Append.Projection

  test "exact absence, exact application, partial and changed suffixes" do
    append = evidence_append()
    unchanged = target_card()
    applied = apply_suffix(unchanged, suffix_chapters())

    assert Evidence.classify_marked(unchanged, append) == :not_applied
    assert Evidence.classify_marked(applied, append) == :applied

    partial = apply_suffix(unchanged, [hd(suffix_chapters())])
    assert Evidence.classify_marked(partial, append) == :inconclusive

    wrong_title =
      apply_suffix(
        unchanged,
        List.update_at(
          suffix_chapters(),
          0,
          &put_in(&1, ["tracks", Access.at(0), "title"], "Changed")
        )
      )

    assert Evidence.classify_marked(wrong_title, append) == :inconclusive

    applied_card = apply_suffix(unchanged, suffix_chapters())

    changed_prefix =
      put_in(applied_card, ["content", "chapters", Access.at(0), "title"], "Edited")

    assert Evidence.classify_marked(changed_prefix, append) == :inconclusive
  end

  test "a conflicting extra chapter is inconclusive" do
    append = evidence_append()

    conflicting =
      apply_suffix(target_card(), suffix_chapters() ++ [chapter("99", "Extra", "yoto:#extra")])

    assert Evidence.classify_marked(conflicting, append) == :inconclusive
  end

  defp evidence_append do
    witness = [
      ["02", "Introduction", "01", "Introduction", "yoto:#aaa"],
      ["03", "Chapter 1", "01", "Chapter 1", "yoto:#bbb"]
    ]

    {:ok, projection} = Projection.extract(target_card())

    %{
      claim_digest: Projection.digest(projection),
      claim_suffix_count: 2,
      claim_suffix_digest: Evidence.suffix_digest(witness)
    }
  end

  defp apply_suffix(card, suffix) do
    put_in(card, ["content", "chapters"], card["content"]["chapters"] ++ suffix)
  end

  defp suffix_chapters do
    [
      chapter("02", "Introduction", "yoto:#aaa"),
      chapter("03", "Chapter 1", "yoto:#bbb")
    ]
  end

  defp target_card do
    %{
      "title" => "Target",
      "content" => %{
        "chapters" => [chapter("01", "Existing", "yoto:#existing")],
        "playbackType" => "linear"
      },
      "metadata" => %{"media" => %{"duration" => 10, "fileSize" => 100}}
    }
  end

  defp chapter(key, title, reference) do
    %{
      "key" => key,
      "title" => title,
      "tracks" => [
        %{
          "key" => "01",
          "title" => title,
          "trackUrl" => reference,
          "type" => "audio",
          "duration" => 10,
          "fileSize" => 100
        }
      ],
      "display" => nil,
      "duration" => 10,
      "fileSize" => 100
    }
  end
end
