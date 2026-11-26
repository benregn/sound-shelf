defmodule SoundShelf.TestTmp do
  @moduledoc """
  Allocates scoped test directories under `SOUND_SHELF_TEST_TMP` or the system temp root.

  Directory creation and cleanup are managed by `Tmp`.
  """

  use Tmp

  @doc "Returns the configured test temp root, falling back to the system temp directory."
  def base_dir, do: System.get_env("SOUND_SHELF_TEST_TMP") || System.tmp_dir()

  @doc "Runs `function` with a managed temporary directory under `base_dir/0`."
  def with_dir(function), do: dir(function, base_dir: base_dir())
end
