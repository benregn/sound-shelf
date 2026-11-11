defmodule SoundShelf.Storage.SourceTest do
  use ExUnit.Case, async: true

  alias SoundShelf.Storage.CandidateAttempt
  alias SoundShelf.Storage.Source
  alias SoundShelf.Storage.SourceAttempt

  defmodule Foreign do
    defstruct [:audiobook_id, :storage_directory, :source_path]
  end

  @fields %{
    audiobook_id: "01900000-0000-7000-8000-000000000001",
    storage_directory: "A. Writer/The Long Book",
    source_path: "A. Writer/The Long Book/.source-01900000-0000-7000-8000-000000000002/source.mp3"
  }

  describe "schema-derived structs" do
    test "the definition schemas derive the lifecycle struct fields" do
      assert Enum.sort(Map.keys(Source.__struct__()) -- [:__struct__]) ==
               [:audiobook_id, :source_path, :storage_directory]

      assert Enum.sort(Map.keys(SourceAttempt.__struct__()) -- [:__struct__]) ==
               [:absolute_directory, :audiobook_id, :source_directory, :storage_directory]

      assert Enum.sort(Map.keys(CandidateAttempt.__struct__()) -- [:__struct__]) ==
               [:attempt_directory, :candidate_path, :candidate_reference, :source]
    end

    test "the candidate attempt typespec keeps the nested source type" do
      {:ok, types} = Code.Typespec.fetch_types(CandidateAttempt)

      {:type, {:t, {:type, _line, :map, fields}, _variables}} =
        Enum.find(types, &match?({:type, {:t, _definition, _vars}}, &1))

      source_type =
        Enum.find_value(fields, fn
          {:type, _line, :map_field_exact, [{:atom, _key_line, :source}, type]} -> type
          _other_field -> nil
        end)

      assert source_type ==
               {:remote_type, 0, [{:atom, 0, SoundShelf.Storage.Source}, {:atom, 0, :t}, []]}
    end

    test "every declared field is enforced except the optional candidate path" do
      assert_raise ArgumentError, fn -> struct!(SourceAttempt, %{}) end

      attempt = %CandidateAttempt{
        source: struct(Source, @fields),
        attempt_directory: "A. Writer/The Long Book/.attempt-01900000-0000-7000-8000-000000000003",
        candidate_reference: "A. Writer/The Long Book/.attempt-01900000-0000-7000-8000-000000000003/candidate.mp3"
      }

      assert attempt.candidate_path == nil
    end
  end

  describe "cast/1" do
    test "answers the typed reference of a valid struct" do
      reference = struct(Source, @fields)

      assert {:ok, ^reference} = Source.cast(reference)
      assert %Source{} = reference
    end

    test "refuses anything but the typed struct with string values" do
      for reference <- [
            # a plain map of the same fields is not the reference
            @fields,
            # an extra value on a plain map
            Map.put(@fields, :extra, "boom"),
            # a struct tag on a map with extra keys
            @fields |> Map.merge(%{__struct__: Source, extra: "boom"}),
            # a missing value
            Source |> struct(@fields) |> Map.delete(:source_path),
            # a value that is not a string
            struct(Source, %{@fields | storage_directory: 42}),
            # no source
            struct(Source, %{@fields | source_path: nil}),
            # another struct
            struct(Foreign, @fields),
            # string keys are not the struct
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
