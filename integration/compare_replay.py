# SPDX-License-Identifier: GPL-2.0-or-later
"""Compare completed Classic native command replays against the first run."""
import argparse
import json
from pathlib import Path
import struct
import sys

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "tools"))
from compare import compare
from prep import child, external, require

SCHEMAS = {
    "cmd": ("tick number time pitch yaw roll buttons weapon forward right up", ""),
    "state": ("tick submitted time type flags timer x y z vx vy vz ground weapon weaponstate "
              "weaponTime health armor score hits damage damageEvent eventseq event0 event1 "
              "ammo1 ammo2 legs torso", "x y z vx vy vz"),
    "trace": ("tick allsolid startsolid fraction x y z nx ny nz flags entity", "fraction x y z nx ny nz"),
    "scene": ("tick time x y z fovx fovy", "x y z fovx fovy"),
}
SCHEMAS["predict"] = SCHEMAS["trace"]


def rows(path, shape):
    with path.open("rb") as stream:
        while block := stream.read(16384 * shape.size):
            yield from shape.iter_unpack(block)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("count", type=int)
    count = parser.parse_args().count
    root = child(external("QUADRAY_RUNS"), "classic-native")
    runs = []
    for path in root.glob("arena-*"):
        require(path.resolve() == path, "Unexpected session link.")
        if (path/"complete").exists() and (path/"trial.json").is_file():
            info = json.loads(child(path, "trial.json").read_text())
            if info["count"] == count:
                runs.append(path)
    require(len(runs) >= 2, "Run at least two completed replays of the requested length.")
    runs.sort(key=lambda d: d.stat().st_ctime_ns)
    for candidate in runs[1:]:
        print("Comparing", runs[0].name, candidate.name)
        for key, (schema, floats) in SCHEMAS.items():
            fields = tuple(schema.split())
            layout = struct.Struct("<"+"I"*len(fields))
            paths = [child(d, key+".bin") for d in (runs[0], candidate)]
            result = compare(*(rows(p, layout) for p in paths), fields, frozenset(floats.split()))
            if result.first is not None:
                print(key, "first differing record", result.first.index)
                return 1
            require(result.rows > 0 and (key not in ("cmd", "state") or result.rows == count),
                    "Unexpected number of records.")
            print(key, result.rows, "equal")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
