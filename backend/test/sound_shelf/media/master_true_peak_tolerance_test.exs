defmodule SoundShelf.Media.MasterTruePeakToleranceTest do
  use ExUnit.Case, async: true

  import SoundShelf.MasterHelpers
  alias SoundShelf.Media
  alias SoundShelf.MediaFixtures

  # Sixteen real twelve-second media preparations are serial inside this one
  # matrix test; under the full suite's parallel FFmpeg load they exceed the
  # one-minute default even though each individual operation is healthy.
  @moduletag timeout: 180_000

  setup {SoundShelf.TmpCase, :setup_tmp_dir}

  test "prepared and published MP3 and AAC use the inclusive true-peak tolerance", %{
    tmp_dir: root
  } do
    metadata = %{title: "The Long Book", author: "A. Writer"}

    for {extension, fixture} <- [
          {"mp3", MediaFixtures.mono_mp3(root)},
          {"m4a", MediaFixtures.mono_m4a(root)}
        ] do
      storage_root = Path.join(root, "storage-#{extension}")
      reference = stage!(storage_root, fixture, "book.#{extension}")
      assert {:ok, baseline} = Media.prepare_source(reference, metadata, root: storage_root)
      publish_master!(storage_root, reference, metadata.title, baseline)

      for {peak, accepted?} <- [
            {"-1.00", true},
            {"-0.99", true},
            {"-0.95", true},
            {"-0.94", false}
          ] do
        log = Path.join(root, "#{extension}-#{peak}.log")
        # Run the real decode and replace only its reported input_tp; all other
        # measurements, progress, diagnostics, metadata and checks remain real.
        snippet = """
        '#{System.find_executable("ffmpeg")}' "$@" > '#{log}.report'
        status=$?
        sed 's/"input_tp"[[:space:]]*:[[:space:]]*"[^"]*"/"input_tp" : "#{peak}"/' '#{log}.report'
        exit $status
        """

        {executable, _encoded} = candidate_wrapper(root, log, snippet, extension)
        opts = [root: storage_root, executable: executable]

        for result <- [
              Media.prepare_source(reference, metadata, opts),
              Media.verify_published_master(reference, metadata, opts)
            ] do
          if accepted? do
            assert {:ok, verified} = result
            assert verified.true_peak == String.to_float(peak)
          else
            assert {:error, :true_peak_too_high} = result
          end
        end
      end
    end
  end
end
