defmodule SoundShelf.Yoto.Append.CandidateTest do
  @moduledoc """
  Controlled-fixture coverage of the write candidate: refusals on streams,
  untrustworthy measurements, unsupported shapes and invalid transcode
  results, and the assembled evidence of a buildable candidate.
  """

  use ExUnit.Case, async: true

  alias SoundShelf.Yoto.Append.Candidate

  @valid_media %{
    transcoded_sha256: "ZCLKqoOhYCsXwwANZyIoaKSPHO8np9ohLD36dtGfjQE",
    duration: 59.5,
    fileSize: 1_536_000,
    channels: "stereo",
    format: "aac"
  }

  defp track(overrides) do
    Map.merge(
      %{
        "channels" => "mono",
        "duration" => 60,
        "fileSize" => 480_000,
        "format" => "opus",
        "key" => "01",
        "overlayLabel" => "1",
        "title" => "A track",
        "trackUrl" => "yoto:#gGjBUzB6qONorFiFFe9QXV1iZmbp65-5ty6hCzIA_LQ",
        "type" => "audio",
        "display" => nil,
        "ambient" => nil
      },
      overrides
    )
  end

  defp track_without(member) do
    base = track(%{})
    Map.delete(base, member)
  end

  defp chapter(key, tracks) do
    %{
      "key" => key,
      "title" => "Chapter " <> key,
      "tracks" => tracks,
      "display" => %{"icon16x16" => nil},
      "duration" => 60,
      "fileSize" => 480_000,
      "availableFrom" => nil,
      "ambient" => nil
    }
  end

  defp card(chapters) do
    %{
      "cardId" => "hyR7v",
      "title" => "Bedtime Stories",
      "content" => %{
        "chapters" => chapters,
        "playbackType" => "linear",
        "config" => %{"resumeTimeout" => 2_592_000}
      },
      "metadata" => %{
        "cover" => %{"imageL" => "https://card-content.example.test/cover"},
        "media" => %{"duration" => 60, "fileSize" => 480_000}
      },
      "userId" => "auth0|owner"
    }
  end

  describe "build/3 success" do
    test "assembles the payload, the chapter identity and the verification digest" do
      card = card([chapter("01", [track(%{})]), chapter("02", [track(%{"key" => "01"})])])

      assert {:ok, candidate} = Candidate.build(card, @valid_media, "The Book")

      assert candidate.chapter_key == "03"
      assert candidate.track_reference == "yoto:#" <> @valid_media.transcoded_sha256
      assert byte_size(candidate.digest) == 64

      payload = candidate.payload
      assert payload["cardId"] == "hyR7v"
      assert payload["title"] == "Bedtime Stories"
      assert Enum.map(payload["content"]["chapters"], & &1["key"]) == ["01", "02", "03"]

      [new_track] = List.last(payload["content"]["chapters"])["tracks"]
      assert new_track["trackUrl"] == candidate.track_reference
      assert new_track["duration"] == 59.5
      assert new_track["fileSize"] == 1_536_000

      # The preserved projection is the digest basis: two original chapters.
      assert [_one, _two] = candidate.projection["content"]["chapters"]
    end

    test "an empty playlist accepts its first chapter" do
      empty_card = card([])
      assert {:ok, candidate} = Candidate.build(empty_card, @valid_media, "The Book")
      assert candidate.chapter_key == "01"
      assert Enum.map(candidate.payload["content"]["chapters"], & &1["key"]) == ["01"]
    end
  end

  describe "build_many/2" do
    test "builds ordered noncolliding suffix chapters and digest witness entries" do
      parts = [
        %{title: "Introduction", media: @valid_media},
        %{title: "Chapter 1", media: @valid_media}
      ]

      original_card = card([chapter("01", [track(%{})])])
      assert {:ok, candidate} = Candidate.build_many(original_card, parts)

      chapters = candidate.payload["content"]["chapters"]
      suffix_chapters = Enum.drop(chapters, 1)
      assert Enum.map(chapters, & &1["key"]) == ["01", "02", "03"]
      assert Enum.map(suffix_chapters, & &1["title"]) == ["Introduction", "Chapter 1"]
      assert [_introduction, _first_chapter] = candidate.suffix
      assert byte_size(candidate.digest) == 64

      assert Enum.all?(suffix_chapters, fn chapter ->
               [track] = chapter["tracks"]

               track["key"] == "01" and
                 track["trackUrl"] == "yoto:#" <> @valid_media.transcoded_sha256
             end)
    end

    test "repeated transcode URLs count once per occurrence for duration capacity" do
      fitting_media = %{@valid_media | duration: 1_799}
      fitting = for index <- 1..10, do: %{title: "Chapter #{index}", media: fitting_media}
      over = fitting ++ [%{title: "Chapter 11", media: fitting_media}]

      assert {:ok, _candidate} = [] |> card() |> Candidate.build_many(fitting)
      assert {:error, :target_full} = [] |> card() |> Candidate.build_many(over)
    end

    test "repeated transcode URLs count once per occurrence for byte capacity" do
      fitting_media = %{@valid_media | fileSize: 100_000_000}
      fitting = for index <- 1..5, do: %{title: "Chapter #{index}", media: fitting_media}
      over = fitting ++ [%{title: "Chapter 6", media: fitting_media}]

      assert {:ok, _candidate} = [] |> card() |> Candidate.build_many(fitting)
      assert {:error, :target_full} = [] |> card() |> Candidate.build_many(over)
    end
  end

  describe "build/3 refusals" do
    test "stream and non-stable references refuse as shape" do
      card = card([chapter("01", [track(%{"trackUrl" => "https://stream.example.test/x"})])])

      assert {:error, :target_shape} = Candidate.build(card, @valid_media, "The Book")
    end

    test "missing and untrustworthy measurements refuse" do
      untrustworthy = [
        track(%{"duration" => nil}),
        track(%{"duration" => 0}),
        track_without("fileSize"),
        track(%{"fileSize" => 0})
      ]

      for invalid <- untrustworthy do
        card = card([chapter("01", [invalid])])
        assert {:error, :target_unmeasurable} = Candidate.build(card, @valid_media, "The Book")
      end
    end

    test "existing tracks over the per-track byte ceiling refuse as unsupported" do
      over_bytes = card([chapter("01", [track(%{"fileSize" => 100_000_001})])])
      assert {:error, :target_unsupported} = Candidate.build(over_bytes, @valid_media, "The Book")
    end

    test "a full destination refuses as full" do
      chapters =
        for index <- 1..100, do: chapter("key-#{index}", [track(%{})])

      full_count = card(chapters)

      assert {:error, :target_full} = Candidate.build(full_count, @valid_media, "The Book")

      # Five tracks of integral 3599s already total 18_000 conservative
      # seconds (3,600 each), so nothing more fits the aggregate ceiling.
      long_tracks = for index <- 1..5, do: track(%{"duration" => 3_599, "key" => "0#{index}"})
      full_duration = card([chapter("01", long_tracks)])
      assert {:error, :target_full} = Candidate.build(full_duration, @valid_media, "The Book")
    end

    test "invalid transcode results refuse before any candidate exists" do
      invalid_media = [
        %{@valid_media | duration: 0},
        %{@valid_media | duration: nil},
        %{@valid_media | fileSize: 100_000_001},
        %{@valid_media | fileSize: 0},
        %{@valid_media | transcoded_sha256: "not a hash"},
        %{@valid_media | transcoded_sha256: nil},
        %{@valid_media | channels: nil},
        %{@valid_media | format: nil},
        Map.delete(@valid_media, :duration)
      ]

      empty_card = card([])

      for media <- invalid_media do
        assert {:error, :invalid_media} = Candidate.build(empty_card, media, "The Book")
      end
    end

    test "durations at and beyond one hour build a candidate" do
      empty_card = card([])

      for duration <- [3_600, 3_600.5, 7_200] do
        assert {:ok, candidate} =
                 Candidate.build(empty_card, %{@valid_media | duration: duration}, "The Book")

        [new_track] = List.last(candidate.payload["content"]["chapters"])["tracks"]
        assert new_track["duration"] == duration
      end
    end

    test "malformed inputs never build" do
      assert {:error, :invalid_media} = Candidate.build(%{}, nil, "The Book")
      assert {:error, :target_shape} = Candidate.build(%{}, @valid_media, "The Book")
    end
  end
end
