"""Check real playback with libmpv: python3 player_check.py LIBMPV PATH [PATH ...]."""

import ctypes as c
from pathlib import Path
import sys
import time


lib = c.CDLL(sys.argv[1])
for name, result, arguments in [
    ("mpv_create", c.c_void_p, []),
    ("mpv_initialize", c.c_int, [c.c_void_p]),
    ("mpv_set_option_string", c.c_int, [c.c_void_p, c.c_char_p, c.c_char_p]),
    ("mpv_set_property_string", c.c_int, [c.c_void_p, c.c_char_p, c.c_char_p]),
    ("mpv_get_property_string", c.c_void_p, [c.c_void_p, c.c_char_p]),
    ("mpv_command", c.c_int, [c.c_void_p, c.POINTER(c.c_char_p)]),
    ("mpv_wait_event", c.c_void_p, [c.c_void_p, c.c_double]),
    ("mpv_free", None, [c.c_void_p]),
    ("mpv_terminate_destroy", None, [c.c_void_p]),
]:
    function = getattr(lib, name)
    function.restype, function.argtypes = result, arguments


def verify(path):
    player = lib.mpv_create()
    assert player

    def prop(name, default=""):
        address = lib.mpv_get_property_string(player, name.encode())
        if not address:
            return default
        value = c.string_at(address).decode()
        lib.mpv_free(address)
        return value

    def await_value(name, matches, default=""):
        deadline = time.monotonic() + 5
        while time.monotonic() < deadline:
            value = prop(name, default)
            if matches(value):
                return value
            lib.mpv_wait_event(player, 0.05)
        raise AssertionError((path, name, prop(name, default)))

    try:
        for key, value in [(b"config", b"no"), (b"video", b"no"), (b"ao", b"null"), (b"pause", b"yes")]:
            assert lib.mpv_set_option_string(player, key, value) == 0
        assert lib.mpv_initialize(player) == 0
        args = (c.c_char_p * 3)(b"loadfile", str(path.resolve()).encode(), None)
        assert lib.mpv_command(player, args) == 0
        assert await_value("chapters", lambda v: v == "2") == "2"
        titles = [prop(f"chapter-list/{i}/title") for i in range(2)]
        assert titles == ["Chapter 1", "Chapter 2"], titles
        first = float(prop("chapter-list/0/time", "nan"))
        expected = 5.123 if path.name.startswith("late-") and path.suffix == ".mp3" else 0
        # A player may report the MP3's start relative to encoder delay.
        assert abs(first - expected) < 0.1, (path, first)
        assert lib.mpv_set_property_string(player, b"pause", b"no") == 0
        opening = await_value("time-pos", lambda v: 0.1 < float(v) < 2, "0")
        assert lib.mpv_set_property_string(player, b"chapter", b"1") == 0
        landed = await_value("time-pos", lambda v: abs(float(v) - 13.456) < 0.35, "0")
        print(path.name, prop("mpv-version"), titles, "first:", first, "opening:", opening, "second seek:", landed)
    finally:
        lib.mpv_terminate_destroy(player)


for argument in sys.argv[2:]:
    verify(Path(argument))
