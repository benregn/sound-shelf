defmodule SoundShelf.TestTmp do
  use Tmp

  def base_dir, do: System.get_env("SOUND_SHELF_TEST_TMP") || System.tmp_dir()

  def with_dir(function), do: dir(function, base_dir: base_dir())
end
