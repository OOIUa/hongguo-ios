#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-only
"""Exercise AVQueuePlayer on macOS with one bundled movie. --self-test checks only the local server."""
import argparse
import contextlib
import http.client
import http.server
import os
from pathlib import Path
import re
import subprocess
import sys
import tempfile
import threading

TV = Path(__file__).resolve().parents[1]
MEDIA = TV.parent / "Sources/Media"
MOVIE = (TV / "Resources/DemoWide.mp4").read_bytes()
# The bundled fast-start movie is 20 seconds long. Its first 75% covers about
# 14 seconds, enough to start even with a 12-second preferred buffer.
CUT = len(MOVIE) * 3 // 4


class RangeHandler(http.server.BaseHTTPRequestHandler):
    def log_message(self, *_):
        pass

    def do_HEAD(self):
        self.serve(False)

    def do_GET(self):
        self.serve(True)

    def serve(self, body):
        if self.path != "/clip.mp4":
            self.send_error(404)
            return
        size = len(MOVIE)
        header = self.headers.get("Range")
        start, stop = 0, size
        if header is not None:
            m = re.fullmatch(r"bytes=(\d{0,15})-(\d{0,15})", header.strip())
            if not m or not (m[1] or m[2]):
                start = size
            elif m[1]:
                start = int(m[1])
                stop = min(size, int(m[2]) + 1) if m[2] else size
            else:
                start = max(0, size - int(m[2]))
            if start >= stop:
                self.send_response(416)
                self.send_header("Content-Range", f"bytes */{size}")
                self.send_header("Content-Length", "0")
                self.end_headers()
                return
        self.send_response(206 if header else 200)
        self.send_header("Content-Type", "video/mp4")
        self.send_header("Cache-Control", "no-store")
        self.send_header("Accept-Ranges", "bytes")
        self.send_header("Content-Length", str(stop - start))
        if header:
            self.send_header("Content-Range", f"bytes {start}-{stop - 1}/{size}")
        self.end_headers()
        if not body:
            return
        try:
            if start < CUT:
                self.wfile.write(MOVIE[start:min(stop, CUT)])
            if stop > CUT:
                self.server.blocked.set()
                if not self.server.release.wait(55):
                    return
                self.wfile.write(MOVIE[max(start, CUT):stop])
                self.server.delivered.set()
        except (ConnectionError, TimeoutError):
            pass  # AVPlayer may cancel and open a different range.


@contextlib.contextmanager
def movie_server():
    with http.server.ThreadingHTTPServer(("127.0.0.1", 0), RangeHandler) as server:
        server.blocked = threading.Event()
        server.release = threading.Event()
        server.delivered = threading.Event()
        thread = threading.Thread(target=server.serve_forever, daemon=True)
        thread.start()
        try:
            yield server
        finally:
            server.release.set()
            server.shutdown()
            thread.join()


def self_test():
    with movie_server() as server:
        def fetch(method="GET", byte_range=None, url="/clip.mp4"):
            c = http.client.HTTPConnection(*server.server_address, timeout=5)
            try:
                c.request(method, url, headers={"Range": byte_range} if byte_range else {})
                r = c.getresponse()
                return r.status, r.headers, r.read()
            finally:
                c.close()

        status, fields, data = fetch("HEAD")
        assert status == 200 and not data and int(fields["Content-Length"]) == len(MOVIE)
        assert fetch(url="/other")[0] == 404
        assert fetch(byte_range="bytes=0-1")[2] == MOVIE[:2]
        for value in ("bytes=10-1", "bytes=-0", "bytes=0-1,3-5", f"bytes={len(MOVIE)}-"):
            assert fetch(byte_range=value)[0] == 416
        assert not server.blocked.is_set()
        pending = []
        worker = threading.Thread(target=lambda: pending.append(fetch(byte_range=f"bytes={CUT-1}-")))
        worker.start()
        assert server.blocked.wait(3) and not pending and not server.delivered.is_set()
        server.release.set()
        worker.join(5)
        status, fields, data = pending[0]
        assert status == 206 and data == MOVIE[CUT-1:]
        assert fields["Content-Range"] == f"bytes {CUT-1}-{len(MOVIE)-1}/{len(MOVIE)}"
        assert server.delivered.wait(2)
        assert fetch(byte_range="bytes=-32")[2] == MOVIE[-32:]
        assert fetch()[2] == MOVIE
    print("PASS  Loopback byte ranges, starvation gate and refill (HTTP only)")


def exercise(binary, mode):
    with movie_server() as server:
        proc = subprocess.Popen([binary, str(server.server_port), mode], stdout=subprocess.PIPE, text=True)
        # Bound the whole playback process even if AVFoundation stops sending events.
        timeout = threading.Timer(65, proc.kill)
        timeout.start()
        released = False
        try:
            for line in proc.stdout:
                if line.strip() == "REFILL":
                    if not server.blocked.wait(2):
                        print("INCONCLUSIVE  No request reached the network gate")
                        return 2
                    released = True
                    server.release.set()
                else:
                    print(line, end="", flush=True)
            result = proc.wait()
        finally:
            timeout.cancel()
            if proc.poll() is None:
                proc.kill()
                proc.wait()
        if result:
            return 2 if result == 2 else 1
        if not released or not server.delivered.is_set():
            print("INCONCLUSIVE  Refill was not delivered")
            return 2
        print("PASS ", mode)
        return 0


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--self-test", action="store_true", help="check HTTP behavior only, including on Linux")
    args = parser.parse_args()
    if sys.flags.optimize:
        sys.exit("Run without Python optimization so HTTP checks are enabled")
    self_test()
    if args.self_test:
        return 0
    if sys.platform != "darwin":
        sys.exit("macOS and Xcode are required for the AVFoundation playback checks")
    with tempfile.TemporaryDirectory(prefix="tv-stall-") as tmp:
        binary = Path(tmp) / "stall"
        subprocess.run(["xcrun", "--sdk", "macosx", "swiftc", "-swift-version", "5", "-parse-as-library",
                        MEDIA / "PlaybackBufferPolicy.swift", MEDIA / "ProgressivePlayback.swift",
                        TV / "Tests/StallSmoke.swift", "-o", binary, "-framework", "AVFoundation",
                        "-framework", "CoreMedia", "-framework", "UniformTypeIdentifiers"],
                       env=dict(os.environ, MACOSX_DEPLOYMENT_TARGET="13.0"), check=True)
        results = [exercise(binary, mode) for mode in ("automatic", "manual")]
        return 1 if 1 in results else max(results)


if __name__ == "__main__":
    sys.exit(main())
