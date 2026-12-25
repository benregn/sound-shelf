defmodule SoundShelf.Yoto.Append.ProjectionTest do
  @moduledoc """
  Controlled-fixture coverage of the writable projection, the capacity oracle
  at its exact boundaries, and the verification digest.
  """

  use ExUnit.Case, async: true

  alias SoundShelf.Yoto.Append.Projection

  @track_ref "yoto:#gGjBUzB6qONorFiFFe9QXV1iZmbp65-5ty6hCzIA_LQ"
  @track_ref_b "yoto:#-XOjNwjVpTMSzUShQAMUhoy-vvObpweGPknscCZIRrg"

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
        "trackUrl" => @track_ref,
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
        "media" => %{"duration" => 60, "fileSize" => 480_000},
        "authors" => ["An Author"],
        "narrators" => ["A Narrator"],
        "description" => "A playlist.",
        "abridged" => false
      },
      "userId" => "auth0|owner",
      "createdAt" => "2026-12-21T19:53:05.879Z",
      "updatedAt" => "2026-12-21T19:53:06.028Z"
    }
  end

  defp one_chapter_card do
    card([chapter("01", [track(%{})])])
  end

  defp extract(chapters) do
    chapters
    |> card()
    |> Projection.extract()
  end

  defp media(overrides) do
    Map.merge(
      %{
        transcoded_sha256: "newhash",
        duration: 59.5,
        fileSize: 1_536_000,
        channels: "stereo",
        format: "aac"
      },
      overrides
    )
  end

  describe "extract/1" do
    test "projects title, content and metadata without provider-managed fields" do
      assert {:ok, projection} = extract([chapter("01", [track(%{})])])

      assert projection["title"] == "Bedtime Stories"
      assert projection["content"]["playbackType"] == "linear"
      assert projection["content"]["config"] == %{"resumeTimeout" => 2_592_000}
      assert [_one] = projection["content"]["chapters"]

      assert projection["metadata"]["cover"] == %{
               "imageL" => "https://card-content.example.test/cover"
             }

      refute Map.has_key?(projection, "userId")
      refute Map.has_key?(projection, "cardId")
      refute Map.has_key?(projection, "createdAt")
    end

    test "drops unmanaged content keys but passes chapter, track and metadata fields through" do
      base_chapter = chapter("01", [track(%{"unfamiliarTrackField" => "kept"})])
      chapter_with_extras = Map.put(base_chapter, "unfamiliarChapterField", %{"nested" => true})

      card =
        one_chapter_card()
        |> put_in(["content", "chapters"], [chapter_with_extras])
        |> put_in(["content", "editSettings"], %{"editKeys" => false})
        |> put_in(["content", "activity"], "yoto_Player")
        |> put_in(["metadata", "unfamiliarMetadataField"], "kept")

      assert {:ok, projection} = Projection.extract(card)

      refute Map.has_key?(projection["content"], "editSettings")
      refute Map.has_key?(projection["content"], "activity")

      [chapter] = projection["content"]["chapters"]
      assert chapter["unfamiliarChapterField"] == %{"nested" => true}
      assert hd(chapter["tracks"])["unfamiliarTrackField"] == "kept"
      assert projection["metadata"]["unfamiliarMetadataField"] == "kept"
    end

    test "refuses missing, blank and overlong titles" do
      for title <- [nil, "", "   ", String.duplicate("x", 141), 42] do
        card = put_in(one_chapter_card(), ["title"], title)
        assert {:error, :target_shape} = Projection.extract(card)
      end
    end

    test "refuses missing or malformed content, chapters, tracks and metadata" do
      assert {:error, :target_shape} = Projection.extract(%{})
      assert {:error, :target_shape} = Projection.extract(%{"title" => "T"})

      malformed = [
        put_in(one_chapter_card(), ["content"], nil),
        put_in(one_chapter_card(), ["content", "chapters"], nil),
        put_in(one_chapter_card(), ["content", "chapters"], %{}),
        put_in(one_chapter_card(), ["content", "chapters"], ["not-a-map"]),
        put_in(one_chapter_card(), ["content", "chapters", Access.at(0), "tracks"], nil),
        put_in(one_chapter_card(), ["content", "chapters", Access.at(0), "tracks"], ["not-a-map"]),
        put_in(one_chapter_card(), ["metadata"], nil),
        put_in(one_chapter_card(), ["metadata"], [])
      ]

      for card <- malformed do
        assert {:error, :target_shape} = Projection.extract(card)
      end
    end

    test "refuses chapters without a tracks list but accepts empty track lists" do
      base_chapter = chapter("01", [])
      chapter_without_tracks = Map.delete(base_chapter, "tracks")

      no_tracks_key =
        put_in(one_chapter_card(), ["content", "chapters"], [chapter_without_tracks])

      assert {:error, :target_shape} = Projection.extract(no_tracks_key)

      assert {:ok, _projection} = extract([base_chapter])
    end

    test "refuses stream and missing track references" do
      for url <- [nil, "", "https://stream.example.test/radio", "yoto:missing-hash", 42] do
        stream_track = track(%{"trackUrl" => url})
        assert {:error, :target_shape} = extract([chapter("01", [stream_track])])
      end
    end
  end

  describe "measure/1" do
    test "an empty playlist measures zero" do
      {:ok, projection} = extract([])

      assert {:ok, %{occurrences: 0, duration: 0, bytes: 0}} = Projection.measure(projection)
    end

    test "counts every occurrence of a repeated reference independently" do
      repeated = track(%{"duration" => 2, "fileSize" => 9_306})

      chapters = [
        chapter("01", [track(%{"duration" => 372, "fileSize" => 2_981_055}), repeated]),
        chapter("02", [repeated])
      ]

      {:ok, projection} = extract(chapters)

      assert {:ok, measurement} = Projection.measure(projection)
      assert measurement.occurrences == 3
      # 372+1 and twice 2+1 conservative seconds; bytes per occurrence.
      assert measurement.duration == 373 + 3 + 3
      assert measurement.bytes == 2_981_055 + 9_306 + 9_306
    end

    test "integral durations contribute their conservative upper bound" do
      {:ok, projection} = extract([chapter("01", [track(%{"duration" => 1})])])
      assert {:ok, %{duration: 2}} = Projection.measure(projection)
    end

    test "non-integral durations measure as-is" do
      {:ok, projection} = extract([chapter("01", [track(%{"duration" => 59.5})])])
      assert {:ok, %{duration: 59.5}} = Projection.measure(projection)
    end

    test "missing, zero, negative and malformed measurements refuse" do
      invalid_tracks = [
        track_without("duration"),
        track(%{"duration" => 0}),
        track(%{"duration" => -3}),
        track(%{"duration" => "60"}),
        track(%{"duration" => nil}),
        track_without("fileSize"),
        track(%{"fileSize" => 0}),
        track(%{"fileSize" => 480_000.5}),
        track(%{"fileSize" => nil})
      ]

      for invalid <- invalid_tracks do
        {:ok, projection} = extract([chapter("01", [invalid])])
        assert {:error, :target_unmeasurable} = Projection.measure(projection)
      end
    end

    test "an over-hour existing track measures as duration plus one and stays supported" do
      # There is no per-track duration ceiling: an integral 3660 contributes
      # its 3661 conservative seconds and the target remains a valid one.
      {:ok, projection} = extract([chapter("01", [track(%{"duration" => 3_660})])])
      assert {:ok, measurement} = Projection.measure(projection)
      assert measurement.duration == 3_661
    end

    test "huge finite durations saturate to the over-capacity sentinel without overflowing" do
      # Two 1.0e308 tracks would overflow to infinity in float addition; the
      # bounded capacity arithmetic never adds them.
      huge = track(%{"duration" => 1.0e308})
      {:ok, projection} = extract([chapter("01", [huge, %{huge | "key" => "02"}])])
      assert {:ok, measurement} = Projection.measure(projection)
      assert measurement.duration == 18_001
      assert measurement.occurrences == 2
    end

    test "existing track byte ceilings are inclusive" do
      {:ok, projection} = extract([chapter("01", [track(%{"fileSize" => 100_000_000})])])
      assert {:ok, _measurement} = Projection.measure(projection)

      {:ok, projection} = extract([chapter("01", [track(%{"fileSize" => 100_000_001})])])
      assert {:error, :target_unsupported} = Projection.measure(projection)
    end

    test "more than one hundred existing occurrences are unsupported" do
      chapters = for index <- 1..101, do: chapter("key-#{index}", [track(%{})])
      {:ok, projection} = extract(chapters)
      assert {:error, :target_unsupported} = Projection.measure(projection)
    end
  end

  describe "fits?/3" do
    test "the track-count ceiling is inclusive at exactly one hundred" do
      measurement = %{occurrences: 99, duration: 0, bytes: 0}
      assert :ok = Projection.fits?(measurement, 10, 1_000)

      measurement = %{occurrences: 100, duration: 0, bytes: 0}
      assert {:error, :target_full} = Projection.fits?(measurement, 10, 1_000)
    end

    test "the playlist duration ceiling is inclusive at exactly 18000 conservative seconds" do
      # 17_989 existing conservative seconds plus integral 10 new (11 conservative) is exactly 18_000.
      measurement = %{occurrences: 1, duration: 17_989, bytes: 0}
      assert :ok = Projection.fits?(measurement, 10, 1_000)

      measurement = %{occurrences: 1, duration: 17_990, bytes: 0}
      assert {:error, :target_full} = Projection.fits?(measurement, 10, 1_000)
    end

    test "the playlist byte ceiling is inclusive at exactly 500000000 bytes" do
      measurement = %{occurrences: 1, duration: 0, bytes: 500_000_000 - 1_536_000}
      assert :ok = Projection.fits?(measurement, 10, 1_536_000)

      measurement = %{occurrences: 1, duration: 0, bytes: 500_000_000 - 1_536_000 + 1}
      assert {:error, :target_full} = Projection.fits?(measurement, 10, 1_536_000)
    end

    test "one limit at a time refuses while the others fit" do
      full_count = %{occurrences: 100, duration: 0, bytes: 0}
      full_duration = %{occurrences: 1, duration: 18_000, bytes: 0}
      full_bytes = %{occurrences: 1, duration: 0, bytes: 500_000_000}

      assert {:error, :target_full} = Projection.fits?(full_count, 1, 1)
      assert {:error, :target_full} = Projection.fits?(full_duration, 1, 1)
      assert {:error, :target_full} = Projection.fits?(full_bytes, 1, 1)

      fits_all = %{occurrences: 99, duration: 17_000, bytes: 499_000_000}
      assert :ok = Projection.fits?(fits_all, 1, 1)
    end

    test "the new occurrence applies the same conservative integral upper bound" do
      measurement = %{occurrences: 1, duration: 17_989, bytes: 0}
      # Non-integral 9.5 new seconds measure as-is: 17_989 + 9.5 < 18_000.
      assert :ok = Projection.fits?(measurement, 9.5, 1)
      # Integral 10 new seconds contribute 11 conservative: exactly 18_000.
      assert :ok = Projection.fits?(measurement, 10, 1)
      # Integral 11 new seconds contribute 12 conservative: over.
      assert {:error, :target_full} = Projection.fits?(measurement, 11, 1)
    end

    test "a huge finite returned float refuses without overflowing the capacity arithmetic" do
      # 1.0e308 is positive and finite, so it is valid media — but no playlist
      # fits it, and the mixed addition that would raise is never attempted.
      measurement = %{occurrences: 1, duration: 1.5, bytes: 0}
      assert {:error, :target_full} = Projection.fits?(measurement, 1.0e308, 1)

      huge_integer = Integer.pow(10, 400)
      assert {:error, :target_full} = Projection.fits?(measurement, huge_integer, 1)
    end
  end

  describe "chapter_key/1" do
    test "empty playlists start at 01" do
      assert Projection.chapter_key([]) == "01"
    end

    test "appends one above the highest numeric key, zero-padded" do
      assert Projection.chapter_key(["01", "02"]) == "03"
      assert Projection.chapter_key(["09", "10"]) == "11"
    end

    test "gaps do not reuse lower keys" do
      assert Projection.chapter_key(["01", "03"]) == "04"
    end

    test "keys at and above one hundred are not zero-padded" do
      assert Projection.chapter_key(["99"]) == "100"
      assert Projection.chapter_key(["100", "101"]) == "102"
    end

    test "non-numeric keys never base the choice but still collide" do
      assert Projection.chapter_key(["abc"]) == "01"
      assert Projection.chapter_key(["01", "abc", "02"]) == "03"
    end

    test "collisions scan upward" do
      assert Projection.chapter_key(["x", "01"]) == "02"
      assert Projection.chapter_key(["01", "02"]) == "03"
    end
  end

  describe "digest/1" do
    test "is stable for the same projection" do
      {:ok, projection} = extract([chapter("01", [track(%{})])])
      assert Projection.digest(projection) == Projection.digest(projection)
      assert byte_size(Projection.digest(projection)) == 64
    end

    test "ignores duration, fileSize and metadata media differences" do
      {:ok, projection} = extract([chapter("01", [track(%{})])])

      numeric_track = track(%{"duration" => 1, "fileSize" => 1})

      base_chapter = chapter("01", [numeric_track])

      numeric_chapter =
        base_chapter
        |> Map.put("duration", 2)
        |> Map.put("fileSize", 2)

      changed =
        projection
        |> put_in(["content", "chapters"], [numeric_chapter])
        |> put_in(["metadata", "media"], %{"duration" => 9_999, "fileSize" => 9_999})

      assert Projection.digest(changed) == Projection.digest(projection)
    end

    test "changes with references, titles, order and settings" do
      {:ok, projection} = extract([chapter("01", [track(%{})])])
      digest = Projection.digest(projection)

      by_reference =
        put_in(projection, ["content", "chapters"], [
          chapter("01", [track(%{"trackUrl" => @track_ref_b})])
        ])

      by_title = Map.put(projection, "title", "Other Stories")
      by_config = put_in(projection, ["content", "config"], %{})

      by_order =
        put_in(projection, ["content", "chapters"], [
          chapter("02", [track(%{"key" => "01"})]),
          chapter("01", [track(%{"key" => "01"})])
        ])

      for changed <- [by_reference, by_title, by_config, by_order] do
        assert Projection.digest(changed) != digest
      end
    end
  end

  describe "build_payload/3" do
    test "carries only the writable envelope with the new chapter at the end" do
      chapters = [chapter("01", [track(%{})]), chapter("02", [track(%{"key" => "01"})])]
      {:ok, projection} = extract(chapters)
      addition = Projection.new_chapter("03", "The Book", media(%{}))

      payload = Projection.build_payload(projection, "hyR7v", addition)

      assert payload |> Map.keys() |> Enum.sort() == ["cardId", "content", "metadata", "title"]
      assert payload["cardId"] == "hyR7v"
      assert payload["title"] == "Bedtime Stories"
      assert Enum.map(payload["content"]["chapters"], & &1["key"]) == ["01", "02", "03"]
      assert List.last(payload["content"]["chapters"]) == addition
      refute Map.has_key?(payload, "userId")
      refute Map.has_key?(payload, "deleted")
    end

    test "recomputes media over unique track references" do
      repeated = track(%{"duration" => 2, "fileSize" => 9_306, "trackUrl" => @track_ref_b})

      chapters = [
        chapter("01", [track(%{"duration" => 372, "fileSize" => 2_981_055}), repeated]),
        chapter("02", [repeated])
      ]

      {:ok, projection} = extract(chapters)

      addition =
        Projection.new_chapter("03", "The Book", media(%{duration: 3, fileSize: 15_142}))

      payload = Projection.build_payload(projection, "hyR7v", addition)

      # Unique references: the 372s track, the repeated 2s track once, the new 3s track.
      assert payload["metadata"]["media"] == %{
               "duration" => 372 + 2 + 3,
               "fileSize" => 2_981_055 + 9_306 + 15_142
             }
    end
  end

  describe "new_chapter/3" do
    test "mirrors the proven provider round-trip shape" do
      chapter = Projection.new_chapter("03", "The Book", media(%{transcoded_sha256: "abc123"}))

      assert chapter["key"] == "03"
      assert chapter["title"] == "The Book"
      assert chapter["display"] == %{"icon16x16" => nil}
      assert chapter["availableFrom"] == nil
      assert chapter["ambient"] == nil

      assert [track] = chapter["tracks"]
      assert track["trackUrl"] == "yoto:#abc123"
      assert track["overlayLabel"] == "1"
      assert track["type"] == "audio"
      assert track["key"] == "01"
      assert Map.has_key?(track, "display")
      assert Map.has_key?(track, "ambient")
    end
  end

  describe "extract_prefix/2" do
    test "keeps exactly the first count chapters" do
      chapters = [chapter("01", [track(%{})]), chapter("02", [track(%{"key" => "01"})])]
      original = card(chapters)
      {:ok, projection} = Projection.extract(original)

      addition = Projection.new_chapter("03", "B", media(%{}))
      after_append = put_in(original, ["content", "chapters"], chapters ++ [addition])

      assert {:ok, prefix} = Projection.extract_prefix(after_append, 2)
      assert Projection.digest(prefix) == Projection.digest(projection)
    end

    test "fewer chapters than the original count is a shape failure" do
      original = card([chapter("01", [track(%{})])])

      assert {:error, :target_shape} = Projection.extract_prefix(original, 2)
    end

    test "a structurally broken re-read fails extraction" do
      assert {:error, :target_shape} = Projection.extract_prefix(%{}, 0)
    end
  end
end
