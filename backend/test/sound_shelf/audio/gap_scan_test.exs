defmodule SoundShelf.Audio.GapScanTest do
  use ExUnit.Case, async: true

  alias SoundShelf.Audio.GapScan
  alias SoundShelf.MediaFixtures

  setup {SoundShelf.TmpCase, :setup_tmp_dir}

  test "scan reports the ends of the planted quiet gaps in time order", %{tmp_dir: root} do
    path = MediaFixtures.gapped_mp3(root)

    assert {:ok, %GapScan.Result{suggestions: [first, second], total: 2, truncated: false}} =
             GapScan.scan(path)

    assert_in_delta first, 6.2, 0.3
    assert_in_delta second, 11.3, 0.3
  end

  test "scan reports a gap end that lands exactly on a whole second", %{tmp_dir: root} do
    # The detector prints a whole-second end as an integer — `silence_end: 4`
    # without a decimal point — which is legitimate output the scan must parse.
    path = MediaFixtures.whole_second_gap_m4a(root)

    assert {:ok, %GapScan.Result{suggestions: [end_of_gap], total: 1, truncated: false}} =
             GapScan.scan(path)

    assert_in_delta end_of_gap, 4.0, 0.3
  end

  test "scan excludes a gap end that no real audio follows", %{tmp_dir: root} do
    path = MediaFixtures.trailing_gap_mp3(root)

    assert {:ok, %GapScan.Result{suggestions: [], total: 0, truncated: false}} =
             GapScan.scan(path)
  end

  test "scan of an even tone reports no suggestions", %{tmp_dir: root} do
    path = MediaFixtures.mono_mp3(root)

    assert {:ok, %GapScan.Result{suggestions: [], total: 0, truncated: false}} =
             GapScan.scan(path)
  end

  test "scan keeps at most the bounded number of suggestions and reports truncation", %{
    tmp_dir: root
  } do
    path = MediaFixtures.gapped_mp3(root)

    assert {:ok, %GapScan.Result{suggestions: [_one], total: 2, truncated: true}} =
             GapScan.scan(path, max_suggestions: 1)
  end

  test "scan that runs out of its time budget reports timeout and no suggestions", %{
    tmp_dir: root
  } do
    path = MediaFixtures.gapped_mp3(root)

    assert {:error, :timeout} = GapScan.scan(path, timeout: 0)
  end

  test "scan rejects a path outside the supported formats", %{tmp_dir: root} do
    path = Path.join(root, "notes.wav")
    File.write!(path, "not media")

    assert {:error, :unsupported_format} = GapScan.scan(path)
  end

  test "scan rejects a file the probe cannot read as media", %{tmp_dir: root} do
    path = Path.join(root, "broken.mp3")
    File.write!(path, "this is not mp3 audio at all")

    assert {:error, reason} = GapScan.scan(path)
    assert is_atom(reason)
  end
end
