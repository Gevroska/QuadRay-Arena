# SPDX-License-Identifier: GPL-2.0-or-later
"""Pin trusted local inputs outside the checkout. Never discover other installations."""
from pathlib import Path
import argparse
import hashlib
import json
import os
import sys
import zipfile

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "tools"))
from prep import child, external, require

SELECTOR = {"classic": "QUADRAY_DATA", "live": "QR_LIVE_ROOT"}
GAME = {"classic": "baseq3", "free": "relay", "live": "local47"}
MAP = {"classic": "q3dm1", "free": "relay", "live": "campgrounds"}


def roots(mode):
    lab = external("QUADRAY_LAB")
    runs = external("QUADRAY_RUNS")
    key = SELECTOR.get(mode)
    require(not any(os.environ.get(k) for k in SELECTOR.values() if k != key),
            "Unset unrelated game data selectors.")
    data = external(key) if key else None
    paths = [lab, runs] + ([data] if data else [])
    for i, a in enumerate(paths):
        for j, b in enumerate(paths):
            if i != j:
                require(not a.is_relative_to(b), "Use separate lab, run and input roots.")
        require(str(a).isascii() and not any(c in str(a) for c in '+;\r\n"'),
                "Use simple ASCII paths for the legacy engine.")
    return lab, runs, data


def packages(mode, data):
    base = child(data, "baseq3")
    external("INPUT", {"INPUT": str(base)})
    if mode == "classic":
        items = [base / f"pak{i}.pk3" for i in range(9)]
        require(set(data.iterdir()) == {base} and set(base.iterdir()) == set(items),
                "Use a clean Classic directory with only the nine official packages.")
    else:
        require(mode == "live", "Unknown input profile.")
        items = sorted(base.glob("*.pk3"), key=lambda f: f.name.lower())
        require(len(items) == 2, "Expected the supported two-archive Live layout.")
    for item in items:
        require(item.resolve(strict=True) == item and item.is_file() and item.stat().st_nlink == 1
                and str(item).isascii() and len(str(item)) < 240, "Unsupported input file.")
    return items


def hashes(items):
    result = {}
    for item in items:
        with item.open("rb") as stream:
            result[item.name] = hashlib.file_digest(stream, "sha256").hexdigest()
    return result


def verified(mode, data, runs):
    items = packages(mode, data)
    record = child(runs, mode+"-inputs.json")
    require(record.is_file(), "Run inputs.py for this mode first.")
    require(json.loads(record.read_text(encoding="utf-8")) == hashes(items),
            "Inputs changed. Review the installation before creating a new record.")
    return items


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("mode", choices=SELECTOR)
    mode = parser.parse_args().mode
    _, runs, data = roots(mode)
    items = packages(mode, data)
    record = child(runs, mode+"-inputs.json")
    require(not record.exists(), "A record already exists. Review it before changing inputs.")
    for item in items:
        with zipfile.ZipFile(item) as archive:
            require(archive.infolist() and archive.testzip() is None, "Damaged input.")
    digest = hashes(items)
    with record.open("x", encoding="utf-8", newline="\n") as stream:
        json.dump(digest, stream, indent=2)
    print("Local integrity record created. This does not authenticate the original files.")


if __name__ == "__main__":
    main()
