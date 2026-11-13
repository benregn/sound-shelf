defmodule SoundShelf.Library.AudiobookLogTest do
  @moduledoc """
  Log-capturing audiobook tests.

  `capture_log` mutes the default `:logger` handler and receives every log
  message in the VM while it runs, so these tests run serially
  (`async: false`) in their own module: a capture inside an async module
  would see other tests' messages and hide their output. Non-capturing
  audiobook tests stay in `SoundShelf.Library.AudiobookTest`.
  """

  use SoundShelf.DataCase, async: false

  import ExUnit.CaptureLog

  alias SoundShelf.Library
  alias SoundShelf.Library.Audiobook
  alias SoundShelf.Library.ImportWorker

  describe "accept_hls/1" do
    test "an active import job for the same identity refuses the acceptance" do
      reservation = reservation()

      {:ok, _existing} =
        %{"audiobook_id" => reservation.audiobook_id} |> ImportWorker.new() |> Oban.insert()

      log =
        capture_log(fn ->
          assert {:error, error} =
                   Library.accept_hls(
                     %{
                       title: "The Long Book",
                       author: "A. Writer",
                       playlist_url: "https://media.example.com/book/playlist.m3u8"
                     },
                     private_arguments: %{reservation: reservation}
                   )

          assert %Ash.Error.Invalid{} = error
          assert invalid_inputs(error) == [:id]
        end)

      refute Repo.get(Audiobook, reservation.audiobook_id)
      refute log =~ reservation.storage_directory
    end
  end

  # A reservation has the shape of a reserved identity, but names no
  # directory on disk.
  defp reservation do
    directory = "A. Writer/The Long Book #{System.unique_integer([:positive])}"

    %{audiobook_id: Ash.UUIDv7.generate(), storage_directory: directory}
  end

  defp invalid_inputs(%Ash.Error.Invalid{errors: errors}) do
    Enum.map(errors, fn
      %Ash.Error.Changes.Required{field: field} -> field
      %Ash.Error.Changes.InvalidAttribute{field: field} -> field
      %Ash.Error.Changes.InvalidArgument{field: field} -> field
      %Ash.Error.Invalid.NoSuchInput{input: input} -> input
      other -> other
    end)
  end
end
