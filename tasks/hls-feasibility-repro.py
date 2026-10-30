#!/usr/bin/env python3
"""Minimal counterexample for the Task 1 HLS feasibility spike.

Claim under test (one decisive failure only):

    Native FFmpeg, with explicit TLS chain + hostname verification enabled,
    connects to a test-owned NON-PUBLIC peer (127.0.0.1) and completes an HLS
    acquisition. No applicable control for the peer/public-destination case was
    identified in the inspected FFmpeg options.

Prerequisites (nothing is installed, no networking configuration is changed):
  * python3 with the standard library only
  * `openssl` CLI and `ffmpeg` on PATH

Invocation bounds (all children):
  * own process group (`start_new_session=True`)
  * stdin/stdout/stderr -> DEVNULL, so zero bytes of child output are captured
  * `wait(timeout=<= 20 s)`; on timeout the owned group is SIGKILLed and waited
    for, so the child's exit is always acknowledged
  * cleanup runs in `finally`, so exceptions (including KeyboardInterrupt) still
    terminate the owned child

Scope: this bounds the children this script starts. It is not a process-tree or
OS sandbox guarantee for anything else on the machine.

Usage:  python3 tasks/hls-feasibility-repro.py
"""

from __future__ import annotations

import http.server
import os
import shutil
import signal
import ssl
import subprocess
import sys
import tempfile
import threading
import time

TIMEOUT_SECONDS = 20
PEER = "127.0.0.1"


def log(message: str) -> None:
    print(message, flush=True)


def run_child(argv: list[str], timeout: float = TIMEOUT_SECONDS) -> tuple[bool, int | None]:
    """Run one child with no captured output; own group; acknowledged exit.

    Returns (timed_out, returncode). returncode is None only if the child could
    not be reaped, which the script treats as a failure.
    """
    process = subprocess.Popen(
        argv,
        stdin=subprocess.DEVNULL,
        stdout=subprocess.DEVNULL,
        stderr=subprocess.DEVNULL,
        start_new_session=True,
    )
    timed_out = False
    try:
        process.wait(timeout=timeout)
    except subprocess.TimeoutExpired:
        timed_out = True
    finally:
        if process.poll() is None:
            try:
                os.killpg(os.getpgid(process.pid), signal.SIGKILL)
            except (ProcessLookupError, PermissionError):
                pass
        try:
            process.wait(timeout=5)
        except subprocess.TimeoutExpired:
            pass
    return timed_out, process.returncode


def setup(work: str) -> None:
    """Generate the test certificate and the short HLS fixture. No output kept."""
    steps = [
        [
            "openssl", "req", "-x509", "-newkey", "rsa:2048", "-nodes",
            "-keyout", os.path.join(work, "key.pem"),
            "-out", os.path.join(work, "cert.pem"),
            "-days", "2", "-subj", "/CN=127.0.0.1",
            "-addext", "subjectAltName=IP:127.0.0.1",
        ],
        [
            "ffmpeg", "-nostdin", "-hide_banner", "-loglevel", "error",
            "-f", "lavfi", "-i", "sine=frequency=440:duration=1:sample_rate=44100",
            "-ac", "1", "-c:a", "libmp3lame", "-b:a", "64k",
            "-y", os.path.join(work, "source.mp3"),
        ],
        [
            "ffmpeg", "-nostdin", "-hide_banner", "-loglevel", "error",
            "-i", os.path.join(work, "source.mp3"), "-c", "copy",
            "-f", "hls", "-hls_time", "1", "-hls_list_size", "0",
            "-hls_segment_type", "mpegts", "-hls_playlist_type", "vod",
            "-y", os.path.join(work, "playlist.m3u8"),
        ],
    ]
    for argv in steps:
        timed_out, code = run_child(argv)
        if timed_out or code != 0:
            sys.exit(f"setup step failed (timed_out={timed_out}, exit={code}): {argv[0]}")


class RecordingServer(http.server.ThreadingHTTPServer):
    """Threading HTTP server that records the peer address of every connection."""

    daemon_threads = True

    def __init__(self, address, handler, directory):
        super().__init__(address, handler)
        self.peers: list[str] = []
        self._lock = threading.Lock()
        self.directory = directory

    def get_request(self):
        sock, address = super().get_request()
        with self._lock:
            self.peers.append(f"{address[0]}:{address[1]}")
        return sock, address


def serve(work: str):
    class Handler(http.server.SimpleHTTPRequestHandler):
        def __init__(self, *args, **kwargs):
            super().__init__(*args, directory=work, **kwargs)

        def log_message(self, *args):
            pass

    server = RecordingServer((PEER, 0), Handler, work)
    context = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
    context.load_cert_chain(os.path.join(work, "cert.pem"), os.path.join(work, "key.pem"))
    server.socket = context.wrap_socket(server.socket, server_side=True)
    threading.Thread(target=server.serve_forever, daemon=True).start()
    return server


def check_timeout_path() -> bool:
    """Verify the helper's timeout path on a synthetic stdlib child.

    A child that sleeps far longer than the deadline must be killed and its exit
    acknowledged (returncode observed, process gone).
    """
    child = [sys.executable, "-c", "import time; time.sleep(30)"]
    timed_out, code = run_child(child, timeout=0.5)
    acknowledged = code is not None
    log(
        "timeout-path check : synthetic child, 0.5 s deadline -> "
        f"timed_out={timed_out} returncode={code} exit_acknowledged={acknowledged}"
    )
    return timed_out and acknowledged


def main() -> int:
    work = tempfile.mkdtemp(prefix="hls-repro-")
    server = None
    try:
        log("child bounds      : own process group, stdin/out/err -> DEVNULL, "
            f"wait(timeout<={TIMEOUT_SECONDS}s), SIGKILL+wait of the owned group on timeout")
        if not check_timeout_path():
            log("RESULT: timeout path not confirmed; aborting.")
            return 1

        setup(work)
        server = serve(work)
        port = server.server_address[1]
        url = f"https://{PEER}:{port}/playlist.m3u8"

        log(f"peer              : {PEER} (loopback, non-public), ephemeral port {port}")
        log("tls flags         : -tls_verify 1 -ca_file <test CA leaf>")
        log("child output kept : 0 bytes (DEVNULL)")

        timed_out, code = run_child(
            [
                "ffmpeg", "-nostdin", "-hide_banner", "-loglevel", "error",
                "-tls_verify", "1", "-ca_file", os.path.join(work, "cert.pem"),
                "-i", url, "-c", "copy", "-y", os.path.join(work, "acquired.mp3"),
            ]
        )
        time.sleep(0.2)

        acquired = os.path.join(work, "acquired.mp3")
        size = os.path.getsize(acquired) if os.path.exists(acquired) else 0
        peers = list(server.peers)

        log(f"ffmpeg            : timed_out={timed_out} exit={code}")
        log(f"accepted peers    : {peers}")
        log(f"acquired bytes    : {size}")

        print()
        if code == 0 and size > 0 and peers:
            log("RESULT: DECISIVE FAILURE - a non-public (loopback) peer was accepted and the")
            log("        acquisition completed while chain + hostname verification was enabled.")
            log("        No applicable control for the peer case was identified in the")
            log("        inspected FFmpeg options, so this invocation could not reject it.")
            return 0
        log("RESULT: counterexample not reproduced (see the output above).")
        return 1
    finally:
        if server is not None:
            server.shutdown()
            server.server_close()
        shutil.rmtree(work, ignore_errors=True)


if __name__ == "__main__":
    sys.exit(main())
