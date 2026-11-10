defmodule SoundShelf.Storage.SourceTest do
  use ExUnit.Case, async: true

  alias SoundShelf.Storage.Source

  @fields %{
    audiobook_id: "01900000-0000-7000-8000-000000000001",
    storage_directory: "A. Writer/The Long Book",
    source_path: "A. Writer/The Long Book/.source-01900000-0000-7000-8000-000000000002/source.mp3"
  }

  describe "cast/1" do
    test "answers the canonical fields of an exact three-key map" do
      assert {:ok, fields} = Source.cast(@fields)

      assert fields == @fields
      refute is_struct(fields)
    end

    test "checks keys only; the values are the caller's rule" do
      assert {:ok, fields} = Source.cast(%{@fields | source_path: nil})
      assert fields.source_path == nil
    end

    test "refuses anything but the exact three-key map" do
      for reference <- [
            # an extra key
            Map.put(@fields, :extra, "boom"),
            # a missing key
            Map.delete(@fields, :source_path),
            # a struct tag stays an extra key
            Map.put(@fields, :__struct__, SoundShelf.Storage.Source),
            # string keys are not the atom keys
            Map.new(@fields, fn {key, value} -> {Atom.to_string(key), value} end),
            # not a map at all
            @fields.source_path,
            nil,
            []
          ] do
        assert Source.cast(reference) == :error
      end
    end
  end
end
