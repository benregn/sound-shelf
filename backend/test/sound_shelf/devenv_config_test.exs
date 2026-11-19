defmodule SoundShelf.DevenvConfigTest do
  use ExUnit.Case, async: false

  @runtime_config Path.expand("../../config/runtime.exs", __DIR__)

  setup do
    variables =
      ~w(SOUND_SHELF_STORAGE_ROOT SOUND_SHELF_DEV_STORAGE_ROOT SOUND_SHELF_DEV_UPLOAD_ROOT PLUG_TMPDIR DATABASE_URL SECRET_KEY_BASE PHX_HOST)

    original = Map.new(variables, &{&1, System.get_env(&1)})

    System.delete_env("SOUND_SHELF_STORAGE_ROOT")
    System.put_env("SOUND_SHELF_DEV_STORAGE_ROOT", "/private/devenv-test/media")
    System.put_env("SOUND_SHELF_DEV_UPLOAD_ROOT", "/private/devenv-test/uploads")
    System.delete_env("PLUG_TMPDIR")

    on_exit(fn ->
      Enum.each(original, fn
        {key, nil} -> System.delete_env(key)
        {key, value} -> System.put_env(key, value)
      end)
    end)
  end

  test "development uses devenv media and upload defaults" do
    config = Config.Reader.read!(@runtime_config, env: :dev, target: :host)

    assert get_in(config, [:sound_shelf, SoundShelf.Storage, :root]) ==
             "/private/devenv-test/media"

    assert System.get_env("PLUG_TMPDIR") == "/private/devenv-test/uploads"
  end

  test "tests do not inherit development storage defaults" do
    config = Config.Reader.read!(@runtime_config, env: :test, target: :host)
    refute get_in(config, [:sound_shelf, SoundShelf.Storage, :root])
    refute System.get_env("PLUG_TMPDIR") == "/private/devenv-test/uploads"
  end

  test "production still requires explicit upload and storage roots" do
    assert_raise RuntimeError, "PLUG_TMPDIR is required in production", fn ->
      Config.Reader.read!(@runtime_config, env: :prod, target: :host)
    end

    System.put_env("PLUG_TMPDIR", "/private/custom/uploads")

    assert_raise RuntimeError, "SOUND_SHELF_STORAGE_ROOT is required in production", fn ->
      Config.Reader.read!(@runtime_config, env: :prod, target: :host)
    end
  end

  test "production disables automatic database query logging" do
    System.put_env("SOUND_SHELF_STORAGE_ROOT", "/private/custom/media")
    System.put_env("PLUG_TMPDIR", "/private/custom/uploads")
    System.put_env("DATABASE_URL", "ecto://postgres:postgres@localhost/sound_shelf")
    System.put_env("SECRET_KEY_BASE", String.duplicate("a", 64))
    System.put_env("PHX_HOST", "example.test")

    config = Config.Reader.read!(@runtime_config, env: :prod, target: :host)

    assert get_in(config, [:sound_shelf, SoundShelf.Repo, :log]) == false
  end

  test "explicit storage and upload settings take precedence" do
    System.put_env("SOUND_SHELF_STORAGE_ROOT", "/private/custom/media")
    System.put_env("PLUG_TMPDIR", "/private/custom/uploads")
    config = Config.Reader.read!(@runtime_config, env: :dev, target: :host)
    assert get_in(config, [:sound_shelf, SoundShelf.Storage, :root]) == "/private/custom/media"
    assert System.get_env("PLUG_TMPDIR") == "/private/custom/uploads"
  end
end
