# SPDX-License-Identifier: GPL-2.0-or-later
"""Check external build inputs without invoking a compiler or Git at play time."""
import hashlib
import json

from build import BINARIES, MODULES, PINS, targets
from prep import child, require


def media_sources(build, target):
    code = build / ("free-"+target) / "engine" / "code"
    return [code/"game"/"bg_misc.c", *sorted((code/"cgame").glob("cg_*.c"))]


def fingerprint(lab, build, mode, renderer):
    files = []
    for target in targets(mode, renderer):
        root = build / (mode+"-"+target) / "out" / "RelWithDebInfo"
        files += [root/name for name in BINARIES] + [build/(target+".dll")]
    if mode != "classic":
        files.extend(lab/"io-build"/"Debug"/"baseq3"/"vm"/name for name in MODULES)
    if mode == "free":
        files.extend(media_sources(build, targets(mode, renderer)[0]))
        files.extend(build/"relay"/"maps"/name for name in ("relay.bsp", "relay.aas"))
    hashes = {}
    for path in files:
        require(path.resolve(strict=True) == path and path.is_file() and path.stat().st_nlink == 1,
                "Unexpected external build file.")
        with path.open("rb") as stream:
            hashes[path.relative_to(lab).as_posix()] = hashlib.file_digest(stream, "sha256").hexdigest()
    return {"revision": PINS["ioq3"][1], "mode": mode, "renderer": renderer, "files": hashes}


def publish_selector(lab, session, mode, renderer):
    key = mode+"-"+renderer
    contents = fingerprint(lab, session, mode, renderer)
    with (session/(key+".json")).open("x", encoding="utf-8", newline="\n") as f:
        json.dump(contents, f, sort_keys=True, indent=2)
    temp = session / (key+".txt")
    temp.write_text(session.name, encoding="ascii")
    temp.replace(child(session.parent, temp.name))


def check_build(lab, build, mode, renderer):
    manifest = child(build, mode+"-"+renderer+".json")
    expected = json.loads(manifest.read_text(encoding="utf-8"))
    require(expected == fingerprint(lab, build, mode, renderer), "Local build changed. Rebuild before play.")
