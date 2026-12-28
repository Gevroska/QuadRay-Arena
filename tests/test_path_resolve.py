# SPDX-License-Identifier: GPL-2.0-or-later
"""Path resolve descriptor checks and independent synthetic CPU expectations.

These tests inspect shader source. They do not execute GLSL or measure image quality.
"""
from dataclasses import dataclass, replace
from math import floor
from pathlib import Path
import re
import unittest


SOURCE = Path(__file__).resolve().parents[1] / "integration"


def shader(name: str) -> str:
    source = (SOURCE / f"{name}.glsl").read_text(encoding="utf-8")
    return re.sub(r"//[^\n]*|/\*.*?\*/", " ", source, flags=re.S)


MOTION = shader("motion")
TEMPORAL = shader("path_temporal")
SPATIAL = shader("path_spatial")
HOST = (SOURCE / "path_resolve.gd").read_text(encoding="utf-8")


def descriptors(source: str) -> list[tuple[int, str, str]]:
    """Read sampled inputs and storage outputs independently of declaration order."""
    result = []
    for layout, kind, name in re.findall(
            r"layout\s*\(([^)]*)\)\s*uniform\s+(sampler2D|writeonly\s+image2D)\s+(\w+)\s*;", source):
        fields = {field.strip() for field in re.sub(r"\s*=\s*", "=", layout).split(",")}
        binding, = (int(f[8:]) for f in fields if f.startswith("binding="))
        fields.remove("set=0")
        fields.remove(f"binding={binding}")
        if kind == "sampler2D":
            fields.add(kind)
        fmt, = fields
        result.append((binding, fmt, name))
    return sorted(result)


def constants(source: str) -> dict[str, float]:
    return {name: float(value) for name, value in re.findall(
        r"\bconst\s+float\s+(\w+)\s*=\s*([\d.eE+-]+)\s*;", source)}


LIMITS = constants(TEMPORAL)


@dataclass(frozen=True)
class Guide:
    depth: float
    normal: tuple[float, float, float] = (0, 0, 1)
    roughness: float = .5
    diffuse: tuple[float, float, float] = (.5, .5, .5)
    emissive: bool = False


WALL = Guide(8)
SKY = Guide(0, (0, 0, 0), 0, (0, 0, 0))


def ratio(center: float, neighbor: float) -> float:
    return (center + LIMITS["DIFFUSE_FLOOR"]) / (neighbor + LIMITS["DIFFUSE_FLOOR"])


def transport(value: float, center: float, neighbor: float, roughness: float) -> float:
    """Single channel, with the smaller of the two linear roughness values."""
    t = min(1., max(0., (roughness - .10) / .30))
    scale = t * t * (3 - 2 * t)
    midpoint = (center + neighbor) / 2
    return value * ratio(midpoint + scale * (center - midpoint),
                         midpoint + scale * (neighbor - midpoint))


def compatible(target: Guide, other: Guide) -> bool:
    if target.depth == 0 or other.depth == 0:
        return target == other == SKY
    if target.emissive or other.emissive:
        return False
    tolerance = max(LIMITS["DEPTH_FLOOR"], LIMITS["DEPTH_SCALE"] * target.depth)
    return (abs(target.depth - other.depth) <= tolerance
            and sum(a * b for a, b in zip(target.normal, other.normal)) >= LIMITS["NORMAL_MIN"]
            and abs(target.roughness - other.roughness) <= LIMITS["ROUGHNESS_LIMIT"]
            and all(abs(a - b) <= LIMITS["ALBEDO_LIMIT"] and .5 <= ratio(a, b) <= 2
                    for a, b in zip(target.diffuse, other.diffuse)))


def taps(pixel: tuple[int, int], motion: tuple[float, float],
         current: tuple[float, float], previous: tuple[float, float]) -> dict[tuple[int, int], float]:
    # Undo the current raster offset at the sample center, then project into the old raster.
    center = [p + .5 - jitter for p, jitter in zip(pixel, current)]
    x, y = [c + delta + jitter - .5 for c, delta, jitter in zip(center, motion, previous)]
    weights = {}
    for i in (floor(x), floor(x) + 1):
        for j in (floor(y), floor(y) + 1):
            weight = (1 - abs(x - i)) * (1 - abs(y - j))
            if weight > 0:
                weights[i, j] = weight
    return weights


def history_age(current: Guide, expected_depth: float, history: list[tuple[Guide, int]],
                *, valid: bool = True, reset: bool = False) -> int:
    """Sample count before radiance clipping for slow, non-specular fixtures."""
    if reset or not valid or (current.depth == 0) != (expected_depth == 0):
        return 1
    predicted = replace(current, depth=expected_depth)
    if not all(compatible(predicted, guide) for guide, _ in history):
        return 1
    return min(int(LIMITS["MAX_HISTORY"]), 1 + min(count for _, count in history))


def limit_peak(rgb: tuple[float, float, float], neighbors: list[tuple[Guide, float]],
               center: Guide = WALL) -> tuple[float, ...]:
    """Neutral diffuse guides with scalar neighbor radiance."""
    peaks = [transport(peak, center.diffuse[0], guide.diffuse[0], min(center.roughness, guide.roughness))
             for guide, peak in neighbors if compatible(center, guide)]
    if len(peaks) < LIMITS["FIREFLY_SUPPORT"]:
        return rgb
    ceiling = LIMITS["FIREFLY_GAIN"] * max(peaks) + LIMITS["FIREFLY_FLOOR"]
    if max(rgb) <= ceiling:
        return rgb
    return tuple(value / max(rgb) * ceiling for value in rgb)


def connected(steps: list[tuple[Guide, ...]]) -> bool:
    """Each step contains any side cells touched by a diagonal, then the destination."""
    reference = WALL
    for cells in steps:
        if not all(compatible(reference, guide) for guide in cells):
            return False
        reference = replace(WALL, depth=cells[-1].depth)
    return True


class PathResolveTests(unittest.TestCase):
    def test_motion_depth_producer(self):
        self.assertEqual(descriptors(MOTION), [
            (5, "rg16f", "motion"), (6, "r8", "validity"),
            (7, "r32f", "device_depth"), (8, "r32f", "previous_depth")])
        stores = re.findall(r"imageStore\s*\(\s*previous_depth\s*,\s*\w+\s*,\s*vec4\s*\(([^)]+)\)", MOTION)
        self.assertEqual(len(stores), 2)
        self.assertEqual(float(stores[0]), 0)
        self.assertEqual(stores[1].strip(), "old.w")
        self.assertRegex(MOTION, r"hit\.x\s*!=\s*0xffffffffu\s*\)\s*\{?\s*imageStore\s*\(\s*previous_depth")
        self.assertRegex(MOTION, r"pose\[\w+\]\.w\s*!=\s*1(?:\.0)?\s*\)\s*return\b")

    def test_temporal_descriptors(self):
        names = ["radiance", "depth", "normals", "diffuse", "motion", "validity", "expected_depth",
                 "previous_color", "previous_depth", "previous_normals", "previous_diffuse"]
        self.assertEqual(descriptors(TEMPORAL), [(i, "sampler2D", name) for i, name in enumerate(names)] + [
            (11, "rgba16f", "accumulated"), (12, "r32f", "saved_depth"),
            (13, "rgba16f", "saved_normals"), (14, "rgba16f", "saved_diffuse")])
        sources = re.search(r"func\s+_sources\b.*?return\s*\[([^]]+)\]", HOST, re.S)[1]
        self.assertEqual(re.findall(r"(_\w+)\.(\w+)", sources),
                         [("_scene", name) for name in names[:4]] +
                         [("_motion", name) for name in ("motion", "validity", "previous_depth")])

    def test_spatial_descriptors_and_dispatch(self):
        self.assertEqual(descriptors(SPATIAL), [
            (0, "sampler2D", "source_color"), (1, "sampler2D", "depth"),
            (2, "sampler2D", "normals"), (3, "sampler2D", "diffuse"), (4, "rgba16f", "filtered")])
        passes = re.findall(r"PackedInt32Array\s*\(\s*\[([\d,\s]+)\]", HOST)
        self.assertEqual([tuple(map(int, row.split(","))) for row in passes],
                         [(1, 0, 0, 0), (2, 0, 0, 0), (4, 1, 0, 0)])
        self.assertRegex(SPATIAL, r"pc\.last_pass\s*!=\s*0u\s*\?\s*1\.0\s*:")
        spatial = constants(SPATIAL)
        for key in ("DEPTH_FLOOR", "DEPTH_SCALE", "NORMAL_MIN", "ROUGHNESS_LIMIT",
                    "ALBEDO_LIMIT", "DIFFUSE_FLOOR"):
            self.assertEqual(spatial[key], LIMITS[key], key)

    def test_diffuse_helpers_and_tap_order(self):
        temporal, spatial = ("".join(source.split()) for source in (TEMPORAL, SPATIAL))
        for name in ("similar_diffuse", "at_center"):
            pattern = rf"{name}\([^{{}}]*\)\{{[^{{}}]*\}}"
            self.assertEqual(re.search(pattern, temporal)[0], re.search(pattern, spatial)[0])
        self.assertIn("vec3delta=abs(a-b);returnpeak(delta)<=ALBEDO_LIMIT"
                      "&&all(lessThanEqual(3.0*delta,a+b+vec3(2.0*DIFFUSE_FLOOR)));", temporal)
        self.assertIn("floatt=smoothstep(0.10,0.40,roughness);vec3mid=0.5*(a+b);"
                      "vec3ratio=(mix(mid,a,t)+vec3(DIFFUSE_FLOOR))/"
                      "(mix(mid,b,t)+vec3(DIFFUSE_FLOOR));returnrgb*ratio;", temporal)
        self.assertIn("&&similar_diffuse(a.rgb,other_a.rgb);", temporal)
        self.assertIn("&&similar_diffuse(a.rgb,albedo_depth_tile[center].rgb);", spatial)
        # Transform each history tap before interpolation and each neighbor
        # before computing either highlight support or spatial color weights.
        self.assertIn("rgb+=weight*at_center(tap.rgb,a.rgb,old_a.rgb,min(n.w,old_n.w));", temporal)
        self.assertIn("c=at_center(max(c,vec3(0.0)),a.rgb,other_a.rgb,min(n.w,other_n.w));"
                      "brightest=max(brightest,peak(c));sum+=c;", temporal)
        self.assertRegex(spatial, r"c=at_center\(c,a,b,min\(n.w,m.w\)\);[^{}]+color_edge=peak\(abs\(base.rgb-c\)")

    def test_absolute_and_relative_diffuse_edges(self):
        self.assertEqual(LIMITS["ALBEDO_LIMIT"], .08)
        self.assertEqual(LIMITS["DIFFUSE_FLOOR"], .01)
        # Only one channel changes. A bright channel must not mask a dark edge.
        for a, b, allowed in ((.5, .579, True), (.5, .581, False),
                              (0, .01, True), (0, .011, False), (.01, .07, False)):
            left = replace(WALL, diffuse=(.8, a, .4))
            right = replace(WALL, diffuse=(.8, b, .4))
            for center, tap in ((left, right), (right, left)):
                with self.subTest(center=center, tap=tap):
                    self.assertEqual(compatible(center, tap), allowed)
                    self.assertEqual(history_age(center, 8, [(tap, 5)]), 6 if allowed else 1)
        dark = replace(WALL, diffuse=(0, 0, 0))
        highlight = replace(WALL, diffuse=(.07, .07, .07))
        support = [(dark, .5)] * 4
        spark = (256, 64, 16)
        self.assertEqual(limit_peak(spark, support + [(highlight, 512)], dark), (4.25, 1.0625, .265625))
        # A nearby accepted tap contributes half its peak at this dark center.
        dim = replace(WALL, diffuse=(.01, .01, .01))
        self.assertEqual(limit_peak(spark, support + [(dim, 2)], dark), (8.25, 2.0625, .515625))

    def test_transport_bounds_and_glossy_bypass(self):
        for center, neighbor, factor in ((0, .01, .5), (.01, 0, 2)):
            for roughness in (0, .10):
                self.assertEqual(transport(64, center, neighbor, roughness), 64)
            for roughness in (.15, .25, .35):
                result = transport(64, center, neighbor, roughness)
                self.assertGreater(result, min(64, 64 * factor))
                self.assertLess(result, max(64, 64 * factor))
                self.assertAlmostEqual(transport(result, neighbor, center, roughness), 64)
            for roughness in (.40, 1):
                self.assertEqual(transport(64, center, neighbor, roughness), 64 * factor)
        for albedo in (0, .01, .5, 1):
            for roughness in (0, .25, 1):
                self.assertEqual(transport(64, albedo, albedo, roughness), 64)

    def test_jittered_stripes_keep_diffuse_contrast(self):
        # Periodic one-pixel vertical stripes under constant irradiance.
        # A half-pixel jitter change gives equal weight to opposite stripes.
        # The spatial [1,2,1] pass also gives them equal weight before edge
        # penalties. Wider passes land on the same stripe.
        albedo = (.10, .12)
        guides = [replace(WALL, diffuse=(a,) * 3) for a in albedo]
        self.assertTrue(compatible(*guides))
        raw = [3 * a for a in albedo]
        history = raw
        for age in range(2, 17):
            jitter = .25 if age % 2 else -.25
            accumulated = []
            for i, a in enumerate(albedo):
                weights = taps((8 + i, 8), (0, 0), (jitter, jitter), (-jitter, -jitter))
                projected = sum(w * transport(history[x % 2], a, albedo[x % 2], .5)
                                for (x, _), w in weights.items())
                accumulated.append((projected * (age - 1) + raw[i]) / age)
            history = accumulated
            resolved = [(history[i] + transport(history[1-i], a, albedo[1-i], .5)) / 2
                        for i, a in enumerate(albedo)]
            self.assertGreater(resolved[1] - resolved[0], .9 * (raw[1] - raw[0]))
            self.assertAlmostEqual(sum(resolved), sum(raw), delta=.001)

    def test_workgroups_and_push_layouts(self):
        for source, fields in (
            (TEMPORAL, ["vec2 previous_jitter_minus_current", "uint reset", "uint reserved"]),
            (SPATIAL, ["uint step_width", "uint last_pass", "uint reserved0", "uint reserved1"]),
        ):
            sizes = dict(re.findall(r"local_size_([xyz])\s*=\s*(\d+)", source))
            self.assertEqual({"z": "1", **sizes}, {"x": "8", "y": "8", "z": "1"})
            block = re.search(r"layout\s*\([^)]*push_constant[^)]*\)\s*uniform\s+\w+\s*\{([^}]+)\}", source)
            self.assertIsNotNone(block)
            self.assertEqual([" ".join(f.split()) for f in block[1].split(";") if f.strip()], fields)

    def test_jittered_bilinear_footprint(self):
        self.assertRegex(HOST, r"\b_jitter\s*-\s*jitter\b")
        self.assertRegex(TEMPORAL, r"\+\s*pc\.previous_jitter_minus_current\b")
        self.assertRegex(TEMPORAL, r"texelFetch\s*\(\s*motion\b")
        self.assertEqual(taps((0, 0), (0, 0), (.25, -.25), (.25, -.25)), {(0, 0): 1})
        weights = taps((8, 10), (1.5, -1), (.25, -.25), (0, .25))
        self.assertEqual(weights, {(9, 9): .375, (9, 10): .375, (10, 9): .125, (10, 10): .125})
        self.assertEqual(sum(weights.values()), 1)
        self.assertEqual(history_age(WALL, 8, [(WALL, n) for n in (6, 8, 3, 5)]), 4)
        # A single foreground tap invalidates even a mostly visible wall.
        history = [(WALL if p != (10, 10) else Guide(4), 6) for p in weights]
        self.assertEqual(history_age(WALL, 8, history), 1)

    def test_identity_reset_and_missing_actor_history(self):
        self.assertRegex(TEMPORAL, r"texelFetch\s*\(\s*validity\b")
        self.assertEqual(history_age(WALL, 8, [(WALL, 1)]), 2)
        self.assertEqual(history_age(WALL, 8, [(WALL, 16)]), 16)
        self.assertEqual(history_age(WALL, 8, [(WALL, 5)], reset=True), 1)
        self.assertEqual(history_age(WALL, 8, [(WALL, 5)], valid=False), 1)
        self.assertEqual(history_age(WALL, 0, [(SKY, 5)], valid=False), 1)

    def test_predicted_depth_and_disocclusion(self):
        self.assertRegex(TEMPORAL, r"(\w+)\s*=\s*texelFetch\s*\(\s*expected_depth\b[^;]*;"
                         r"[\s\S]*?matches\s*\(\s*\1\s*,[^;]*texelFetch\s*\(\s*previous_depth\b")
        # Forward camera motion makes the wall appear at 4 units now, 8 previously.
        near = Guide(4)
        self.assertEqual(history_age(near, 8, [(WALL, 5)]), 6)
        self.assertEqual(history_age(near, 8, [(near, 5)]), 1)
        self.assertEqual(history_age(near, 8, [(Guide(8.039), 5)]), 6)
        self.assertEqual(history_age(near, 8, [(Guide(8.041), 5)]), 1)
        self.assertEqual(history_age(SKY, 0, [(SKY, 5)]), 6)
        self.assertEqual(history_age(SKY, 0, [(WALL, 5)]), 1)
        self.assertEqual(history_age(WALL, 8, [(SKY, 5)]), 1)
        self.assertEqual(history_age(WALL, 0, [(SKY, 5)]), 1)

    def test_normal_roughness_and_color_edges(self):
        for guide in (replace(WALL, normal=(1, 0, 0)), replace(WALL, normal=(0, 0, -1)),
                      replace(WALL, roughness=.6), replace(WALL, diffuse=(.5, .5, .6))):
            with self.subTest(guide=guide):
                self.assertEqual(history_age(WALL, 8, [(guide, 5)]), 1)

    def test_isolated_primary_emitter(self):
        lamp = replace(WALL, emissive=True)
        self.assertIn("greaterThan(s.emission", shader("path_trace"))
        self.assertIn("other_a.a != 1.0", TEMPORAL)
        self.assertIn("albedo.a != 1.0", SPATIAL)
        self.assertFalse(compatible(lamp, WALL))
        self.assertFalse(compatible(WALL, lamp))
        self.assertFalse(compatible(lamp, lamp))
        self.assertEqual(history_age(lamp, 8, [(WALL, 9)]), 1)
        self.assertFalse(connected([(WALL,), (lamp,), (WALL,), (WALL,)]))

    def test_isolated_firefly_and_highlight_support(self):
        for key in ("FIREFLY_GAIN", "FIREFLY_FLOOR", "FIREFLY_SUPPORT"):
            self.assertGreaterEqual(len(re.findall(rf"\b{key}\b", TEMPORAL)), 2)
        spark = (256, 64, 16)
        support = [(WALL, .5)] * 4
        self.assertEqual(limit_peak(spark, support), (4.25, 1.0625, .265625))
        self.assertEqual(limit_peak(spark, support + [(WALL, 32)]), spark)
        # A bright background seen through a gap cannot influence the foreground estimate.
        self.assertEqual(limit_peak(spark, support + [(SKY, 512)]), limit_peak(spark, support))
        self.assertEqual(limit_peak(spark, support[:3] + [(SKY, 0)] * 5), spark)

    def test_spatial_taps_cannot_jump_cutouts(self):
        self.assertRegex(SPATIAL, r"!\s*connected\s*\([^)]*\)\s*\)\s*continue\b")
        # Matching endpoints on either side of a one-pixel fence would otherwise
        # exchange radiance. Test both direct and diagonal paths at every stride.
        fence = replace(WALL, diffuse=(.01, .01, .01))
        for width in (1, 2, 4):
            self.assertTrue(connected([(WALL,)] * width))
            for gap in (fence, SKY, Guide(4)):
                for i in range(width):
                    with self.subTest(width=width, gap=gap, index=i):
                        steps = [(WALL,)] * width
                        for crossing in ((gap,), (gap, WALL, WALL), (WALL, gap, WALL)):
                            steps[i] = crossing
                            self.assertFalse(connected(steps))
        # A continuous slope can change more than the per-step depth tolerance.
        slope = [(Guide(8 + i * .03),) for i in range(1, 5)]
        self.assertFalse(compatible(WALL, slope[-1][0]))
        self.assertTrue(connected(slope))


if __name__ == "__main__":
    unittest.main()
