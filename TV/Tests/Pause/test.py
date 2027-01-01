#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-only
"""Exercise PlayerSession scheduling and the real Swift queues with fake I/O."""
import argparse
import os
import re
import shutil
import subprocess
import tempfile
from pathlib import Path

CASES = [
    "toggle", "remote", "wait-resume", "remote-wait", "toggle-roll", "remote-roll",
    "toggle-fill", "remote-fill", "stall", "sleep", "temporary", "background", "thermal",
    "later-stall", "later-sleep", "resume-blip", "later-background", "thermal-recover",
    "old-item", "interruption", "repeated", "disabled", "dual-roll", "zero-wait"
]
METHODS = [
    "usesSystemControls", "playbackRequested", "pauseTemporarily", "resumeIfUnchanged",
    "refreshPlaybackState", "resumePlaybackIntent", "toggle", "pause", "pauseForSleepTimer",
    "setSceneActive", "enhancementThermalChanged", "exportingItems"
]
OPTIONAL = ["pausedPreloadID", "canPreloadWhilePaused", "pausePlayback", "keepsPausedPreload"]
MEDIA = ["EpisodeBuffer", "EnhancementMode", "EnhancementQueue", "PlaybackBufferPolicy"]


def extract(session):
    def method(name, optional=False):
        match = re.search(r"^    (?:private )?(?:var|func) " + name + r"\b[^\n]*", session, re.M)
        if not match:
            if optional:
                return ""
            raise SystemExit(f"Missing PlayerSession declaration {name}")
        # A stored property, a single-line method, or a block at class scope.
        if "{" not in match[0] or match[0].rstrip().endswith("}"):
            return match[0]
        return session[match.start():session.index("\n    }", match.end()) + len("\n    }")]

    # Keep the scheduling code, handoff, pause policy and export completions together.
    region = session[session.index("    private func shouldStreamNext("):
                     session.index("    var currentPlaybackPosition:")]
    declarations = [method(n) for n in METHODS]
    declarations += [method(n, True) for n in OPTIONAL if not re.search(r"(?:var|func) " + n + r"\b", region)]
    # Older PlayerSession has no separate interruption route.
    if not re.search(r"func pausePlayback\(", session):
        declarations.append("private func pausePlayback(allowPreload: Bool) { pause() }")
    # Test the tvOS branches on a machine without the tvOS SDK.
    return "\n".join(declarations + [region]).replace("os(tvOS)", "TEST_TV")


def main():
    cli = argparse.ArgumentParser(description=__doc__)
    cli.add_argument("project", type=Path, nargs="?", default=Path.cwd(), help="project root")
    cli.add_argument("--swiftc", type=Path, help="Swift compiler, defaults to swiftc on PATH")
    cli.add_argument("--case", choices=CASES, help="run only one case")
    args = cli.parse_args()
    swiftc = args.swiftc or shutil.which("swiftc")
    if not swiftc:
        cli.error("Swift compiler not found. Use --swiftc /path/to/swiftc")
    swiftc = Path(swiftc).absolute()
    here = Path(__file__).resolve().parent
    sources = args.project.resolve() / "Sources"
    session = (sources / "UI/PlayerSession.swift").read_text()
    support = (here / "Harness.swift").read_text()
    with tempfile.TemporaryDirectory() as tmp:
        d = Path(tmp)
        (d / "Regression.swift").write_text(support.replace("// METHODS", extract(session)))
        env = dict(os.environ, HOME=tmp, TMPDIR=tmp, SWIFT_MODULECACHE_PATH=str(d / "swiftcache"))
        if os.uname().sysname == "Linux":
            lib = swiftc.parent.parent / "lib"
            env["LD_LIBRARY_PATH"] = f'{lib}/swift/linux:{lib}:' + env.get("LD_LIBRARY_PATH", "")
        subprocess.run([swiftc, "-swift-version", "5", "-parse-as-library", "-DTEST_TV",
                        *[sources / "Media" / (n + ".swift") for n in MEDIA],
                        d / "Regression.swift", "-o", d / "regression"], env=env, check=True)
        failed = []
        for case in [args.case] if args.case else CASES:
            proc = subprocess.run([d / "regression", case], cwd=d, env=env, timeout=8)
            if proc.returncode:
                failed.append(case)
        if failed:
            raise SystemExit("Failed: " + ", ".join(failed))


if __name__ == "__main__":
    main()
