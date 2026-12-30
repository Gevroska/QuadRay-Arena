# SPDX-License-Identifier: GPL-2.0-or-later
"""Path resolve descriptor checks and independent synthetic CPU expectations.

These tests inspect shader source. They do not execute GLSL or measure image quality.
"""
from collections.abc import Iterable, Iterator
from dataclasses import dataclass, replace
from math import floor, hypot, inf, isfinite, log2, nan, sqrt
from pathlib import Path
from random import Random
import re
from statistics import geometric_mean
from struct import Struct
import unittest


SOURCE = Path(__file__).resolve().parents[1] / "integration"


def shader(name: str) -> str:
    source = (SOURCE / f"{name}.glsl").read_text(encoding="utf-8")
    return re.sub(r"//[^\n]*|/\*.*?\*/", " ", source, flags=re.S)


MOTION = shader("motion")
TEMPORAL = shader("path_temporal")
SPATIAL = shader("path_spatial")
METER = shader("path_exposure")
HOST = (SOURCE / "path_resolve.gd").read_text(encoding="utf-8")
PRESENTER = (SOURCE / "path_present.gd").read_text(encoding="utf-8")
VIEW = (SOURCE / "path_view.gd").read_text(encoding="utf-8")


def descriptors(source: str) -> list[tuple[int, str, str]]:
    """Read sampled inputs and storage outputs independently of declaration order."""
    result = []
    for layout, kind, name in re.findall(
            r"layout\s*\(([^)]*)\)\s*uniform\s+(u?sampler2D|writeonly\s+image2D)\s+(\w+)\s*;", source):
        fields = {field.strip() for field in re.sub(r"\s*=\s*", "=", layout).split(",")}
        binding, = (int(f[8:]) for f in fields if f.startswith("binding="))
        fields.remove("set=0")
        fields.remove(f"binding={binding}")
        if kind in ("sampler2D", "usampler2D"):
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
    moving: bool = False


WALL = Guide(8)
SKY = Guide(0, (0, 0, 0), 0, (0, 0, 0))
PHASES = [(x / 16, y / 18) for x, y in ((0, -3), (-4, 3), (4, -7), (-6, -1),
                                         (2, 5), (-2, -5), (6, 1), (-7, 7))]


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
    if not all(current.moving == guide.moving and compatible(predicted, guide) for guide, _ in history):
        return 1
    return min(int(LIMITS["MAX_HISTORY"]), 1 + min(count for _, count in history))


def texture_history(center: Guide, samples: list[tuple[float, Guide, float, float]],
                    *, partial: bool = True, motion: tuple[float, float] = (0., 0.),
                    support: list[tuple[Guide, float, float, float]] | None = None,
                    current: float = 0., center_age: float | None = None) -> tuple[float, float] | None:
    """Flat-wall fixture. Each tap carries weight, guides, red radiance and age."""
    if any(g.moving != center.moving or not isfinite(v) or v < 0 or not 1 <= age <= 16
           for _, g, v, age in samples):
        return None
    kept = [tap for tap in samples if compatible(center, tap[1])]
    coverage = sum(w for w, *_ in kept)
    limit = 16
    correction = 1.
    if len(kept) != len(samples):
        if (not partial or hypot(*motion) > .5 or center.moving or center.emissive or center.roughness < .4
                or coverage < .5 or center.depth <= 0):
            return None
        for _, g, _, _ in samples:
            if (not abs(g.depth / center.depth - 1) <= .0001 or g.normal != center.normal
                    or g.roughness != center.roughness or g.emissive
                    or not all(isfinite(b) and b >= 0 for b in g.diffuse)):
                return None
        for channel, a in enumerate(center.diffuse):
            predicted = sum(w * transport(g.diffuse[channel], a, g.diffuse[channel], center.roughness)
                            for w, g, _, _ in kept) / coverage
            if abs(predicted - a) > .02 * a:
                return None
            if channel == 0 and a > 0:
                correction = a / predicted
        limit = 4
        if hypot(*motion):
            # Valid current hits under the entire old footprint, including
            # discarded taps. Missing motion or depth support is a rejection.
            if not support or len(support) != len(samples):
                return None
            for guide, dx, dy, target in support:
                if (guide.moving or guide.emissive or guide.normal != center.normal
                        or guide.roughness != center.roughness
                        or not all(isfinite(b) and b >= 0 for b in guide.diffuse)
                        or not abs(guide.depth / center.depth - 1) <= .0001
                        or not abs(target / guide.depth - 1) <= .0001
                        or not hypot(dx - motion[0], dy - motion[1]) <= .002 * hypot(*motion)):
                    return None
            limit = 2
    value = sum(w * transport(v, center.diffuse[0], g.diffuse[0], center.roughness)
                for w, g, v, _ in kept) / coverage
    if limit == 2:
        value *= correction
        if abs(value - current) > .125 * (value + current) + .01:
            return None
    age = min(age for _, _, _, age in kept)
    if (limit == 16 and center_age is not None and not hypot(*motion) and center.depth > 0 and not center.moving
            and center.roughness >= .4 and all(g.normal == center.normal and g.roughness == center.roughness
                and abs(g.depth - center.depth) <= .0001 * center.depth for _, g, _, _ in kept)):
        age = min(center_age, coverage / sum(w / count for w, _, _, count in kept))
    return value, min(limit, 1 + age)


def tiled_wall(partial: bool, noise: float,
               motion: tuple[float, float] = (0., 0.)) -> tuple[float, float, float]:
    """Return reset rate, relative lighting RMS and frame-to-frame lighting RMS."""
    pixels = [(x, y) for x in range(8) for y in range(8)]
    rng = Random(23)
    last = {}
    resets = error = change = 0.
    for frame in range(40):
        jitter = PHASES[frame % 8]
        previous = PHASES[(frame - 1) % 8]
        # Bilinear sampling in linear light. The seam between repeating
        # tiles crosses the dark grout. Wrap the screen patch as well.
        offset = (motion[0] * frame, motion[1] * frame)
        guides = {}
        raw = {}
        for p in pixels:
            a = sum(w * (.055 if x % 4 == 0 or y % 4 == 0 else .30)
                    for (x, y), w in taps(p, offset, jitter, (0, 0)).items())
            guides[p] = replace(WALL, diffuse=(a,) * 3)
            raw[p] = a * rng.uniform(1 - noise, 1 + noise)
        current = {}
        for p, guide in guides.items():
            a = guide.diffuse[0]
            value, age = raw[p], 1
            if last:
                weights = taps(p, motion, jitter, previous)
                samples = [(w, *last[x % 8, y % 8]) for (x, y), w in weights.items()]
                support = [(guides[x % 8, y % 8], *motion, WALL.depth) for x, y in weights]
                projected = texture_history(guide, samples, partial=partial and p in weights,
                                            motion=motion, support=support, current=value, center_age=last[p][2])
                if projected:
                    old, count = projected
                    patch = [((p[0] + x) % 8, (p[1] + y) % 8) for x in (-1, 0, 1) for y in (-1, 0, 1)]
                    local = [raw[q] * ratio(a, guides[q].diffuse[0]) for q in patch
                             if compatible(guide, guides[q])]
                    mean = sum(local) / len(local)
                    radius = 2 * sqrt(sum((v - mean)**2 for v in local) / len(local)) + .125 * mean + .01
                    if abs(old - mean) <= 2 * radius:
                        clipped = max(0., mean - radius, min(mean + radius, old))
                        value = (value + (count - 1) * clipped) / count
                        age = count
            current[p] = guide, value, age
            if frame >= 8:
                resets += age == 1
                error += (value / a - 1)**2
                change += (value / a - last[p][1] / last[p][0].diffuse[0])**2
        last = current
    total = 32 * len(pixels)
    return resets / total, sqrt(error / total), sqrt(change / total)


def plane_support(now: dict[tuple[int, int], Guide], old: dict[tuple[int, int], Guide],
                  shift: tuple[float, float], *, motion: tuple[float, float] = (0, 0),
                  flow: dict[tuple[int, int], tuple[float, float, float]] | None = None,
                  expected: float | None = None) -> bool:
    """Flow contains (dx, dy, expected depth) for valid support pixels only."""
    center = now[0, 0]
    target = center.depth if expected is None else expected
    speed = hypot(*motion)
    if (not speed <= .5 or not 0 < max(map(abs, shift)) < 1 or not isfinite(target) or center.depth <= 0
            or abs(target / center.depth - 1) > .0001):
        return False

    def supported(sample: Guide, reference: float) -> bool:
        return (sample.moving == center.moving and sample.roughness >= .40
                and abs(sample.depth / reference - 1) <= .03
                and compatible(center, replace(sample, depth=center.depth)))

    def coherent(key: tuple[int, int]) -> bool:
        if not speed:
            return True
        if not flow or key not in flow:
            return False
        dx, dy, prior = flow[key]
        z = now[key].depth
        return (abs(prior / z - 1) <= .0001
                and hypot(dx*z - motion[0]*center.depth, dy*z - motion[1]*center.depth) <= .002*speed*z)

    gradient = [0., 0.]
    for axis, step in enumerate(((1, 0), (0, 1))):
        if not speed and shift[axis] == 0:
            continue
        pair = [(-step[0], -step[1]), step]
        if not all(supported(now.get(key, SKY), center.depth) and coherent(key) for key in pair):
            return False
        lo, hi = [1 / now[key].depth for key in pair]
        if abs(center.depth * (hi + lo) / 2 - 1) > .0001:
            return False
        gradient[axis] = (hi - lo) / 2
    if abs(sum(v*g for v, g in zip(motion, gradient))) > .001*speed*hypot(*gradient):
        return False
    for x, y in taps((0, 0), (0, 0), (0, 0), shift):
        here, before = now.get((x, y), SKY), old.get((x, y), SKY)
        if not supported(here, center.depth) or not supported(before, target):
            return False
        if x and y and (not coherent((x, y)) or abs(1 / here.depth - 1 / center.depth
                        - x * gradient[0] - y * gradient[1]) * center.depth > .0001):
            return False
        predicted = 1 / target + center.depth / target * (
            (x - shift[0]) * gradient[0] + (y - shift[1]) * gradient[1])
        if abs(1 / before.depth - predicted) * target > .0001:
            return False
    return True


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


def connected(steps: list[tuple[Guide, ...]], center: Guide = WALL) -> bool:
    """Each step contains any side cells touched by a diagonal, then the destination."""
    reference = center
    for cells in steps:
        if not all(guide.moving == center.moving and compatible(reference, guide) for guide in cells):
            return False
        reference = replace(center, depth=cells[-1].depth)
    return True


def meter_grid(width: int, height: int) -> Iterator[tuple[int, int]]:
    """Map the 64 by 32 cell centers to texels using exact integer arithmetic."""
    for row in range(32):
        for column in range(64):
            yield (2 * column + 1) * width // 128, (2 * row + 1) * height // 64


def meter_guide(pixel: tuple[int, int], color_size: tuple[int, int],
                jitter: tuple[float, float]) -> tuple[int, int]:
    """Find the sampled color texel's primary hit on a 720p guide."""
    guide_size = (1280, 720)
    if color_size == guide_size:
        return pixel
    x, y = (floor((p + .5) * size / extent + delta)
            for p, size, extent, delta in zip(pixel, guide_size, color_size, jitter))
    return min(1279, max(0, x)), min(719, max(0, y))


@dataclass(frozen=True)
class Exposure:
    stops: float = 0.
    measured: bool = False

    def update(self, samples: Iterable[tuple[float, float]], seconds: float = 0.) -> "Exposure":
        levels = [min(1., max(1 / 4096, luma)) for depth, luma in samples
                  if depth > 0 and isfinite(depth) and isfinite(luma)]
        if len(levels) < 128:
            return self
        target = min(6., max(-2.5, log2(.021 / geometric_mean(levels))))
        if not self.measured:
            return Exposure(target, True)
        dt = min(.1, max(0., seconds))
        return Exposure(min(self.stops + 2 * dt, max(self.stops - 3 * dt, target)), True)


class PathExposureTests(unittest.TestCase):
    def assert_source(self, source: str, *snippets: str):
        compact = "".join(source.split())
        for snippet in snippets:
            self.assertTrue("".join(snippet.split()) in compact, f"Missing source fragment: {snippet}")

    def test_meter_bindings_and_dispatch(self):
        self.assertEqual(descriptors(METER), [(0, "sampler2D", "lighting"),
                                              (2, "sampler2D", "linear_depth"),
                                              (4, "usampler2D", "primary"),
                                              (8, "sampler2D", "native_clean")])
        self.assert_source(METER,
            "layout(set=0, binding=1, std430) buffer Exposure { float stops; uint initialized; uint selected; };",
            "layout(push_constant, std430) uniform Frame { float seconds; uint first; vec2 jitter; uint expected; uint reserved; } frame;")
        self.assert_source(VIEW, "_present.meter(_camera.jitter)")
        self.assert_source(PRESENTER,
            "for image: RID in [color, depth, device_depth]",
            "storage.add_id(_exposure)",
            "storage.binding = 3 entries.append(storage)",
            "for image: RID in [primary, radiance, resolved, valid]: var item := RDUniform.new() "
            "item.binding = entries.size() item.uniform_type = RenderingDevice.UNIFORM_TYPE_SAMPLER_WITH_TEXTURE "
            "item.add_id(_nearest) item.add_id(image) entries.append(item)",
            "meter_storage.binding = 1 meter_storage.uniform_type = RenderingDevice.UNIFORM_TYPE_STORAGE_BUFFER "
            "meter_storage.add_id(_exposure)",
            "guide.binding = 2 guide.uniform_type = RenderingDevice.UNIFORM_TYPE_SAMPLER_WITH_TEXTURE "
            "guide.add_id(_nearest) guide.add_id(depth)",
            "_meter_set = rd.uniform_set_create([entries[0], meter_storage, guide, entries[4], fallback, completion], _meter_shader, 0)",
            "func meter(jitter: Vector2) -> bool:",
            "if not jitter.is_finite(): return _fail(\"meter_jitter\")",
            "params.resize(24)",
            "params.encode_float(0, clampf(float(now - _last_us) * 0.000001, 0.0, 0.1))",
            "params.encode_u32(4, int(_last_us == 0))",
            "params.encode_float(8, jitter.x)",
            "params.encode_float(12, jitter.y)",
            "_rd.compute_list_dispatch(list, 1, 1, 1)")

    def test_deferred_ticket_drives_both_consumers(self):
        fragment = (SOURCE / "path_present.frag").read_text(encoding="utf-8")
        self.assert_source(VIEW,
            "func deferred_contract() -> int: return 0",
            "if version == 0: return true",
            "_completion = _route_device.storage_buffer_create(4, PackedInt32Array([0]).to_byte_array())",
            "_ticket < 0xffffffff and _provider.recorded_deferred(_completion, _ticket)",
            "_ticket += 1 result = _provider.enqueue_deferred(",
            "else: result = _provider.evaluate(",
            "result.completion_word == _completion and result.completion_ticket == _ticket",
            "and (deferred or _provider.order_for_sampling(",
            "if (_completion.is_valid() or not desktop or raw_path")
        self.assert_source(PRESENTER,
            "fallback.binding = 8", "fallback.add_id(_linear)",
            "fallback.add_id(_clean if _ticket else color)",
            "completion.binding = 9", "completion.add_id(_completion if _ticket else _inactive)",
            "params.encode_u32(16, _ticket)", "offset.encode_u32(24, _ticket)")
        self.assert_source(METER,
            "layout(set=0, binding=9, std430) readonly buffer Completion { uint written; };",
            "bool fallback = frame.expected != 0u && written != frame.expected;",
            "if (fallback) rgb = texelFetch(native_clean,pixel,0).rgb; "
            "else rgb = texelFetch(lighting,pixel,0).rgb;")
        self.assertLess(METER.index("selected = fallback ? 0u : frame.expected;"),
                        METER.index("if (values[0].y < MIN_SURFACES) return;"))
        self.assert_source(fragment,
            "readonly buffer Exposure { float stops; uint initialized; uint selected; };",
            "return frame.expected != 0u && selected != frame.expected;",
            "if (use_fallback()) return texelFetch(native_clean, tap, 0).rgb;",
            "bool native_color = fallback || (frame.raw_path & 2u) == 0u;",
            "bool sr = !fallback && (frame.raw_path & 4u) != 0u;",
            "if (fallback) hdr = textureLod(native_clean, guide_uv, 0.0).rgb;")

    def test_deferred_output_reuse_and_sparse_meter(self):
        # Reuse a bright reconstructed image after a failed write. A pending
        # or old ticket must produce the exact clean meter and native grid.
        for size in ((1280, 720), (2560, 1440), (3840, 2160)):
            for mode in ("sr", "rr"):
                with self.subTest(size=size, mode=mode):
                    native = (1280, 720)
                    grid = list(meter_grid(*native))
                    self.assertEqual(len(grid), 2048)
                    prior = Exposure()
                    for ticket, word, hits in ((1, 1, 2048), (2, 1, 2048),
                                               (3, 0, 127), (4, 4, 127), (5, 0, 2048)):
                        use_output = word == ticket
                        selected = word if use_output else 0
                        pixels = list(meter_grid(*(size if use_output else native)))
                        brightness = .084 if selected == ticket else .00525
                        actual = prior.update([(8, brightness)] * hits, .1)
                        if hits < 128:
                            self.assertEqual(actual, prior)
                        if ticket in (2, 3, 5):
                            self.assertEqual(pixels, grid)
                            self.assertEqual(actual, prior.update([(8, .00525)] * hits, .1))
                            self.assertNotEqual(selected, ticket)
                        else:
                            self.assertEqual(selected, ticket)
                        prior = actual

    def test_meter_sampling_and_reduction(self):
        self.assert_source(METER,
            "layout(local_size_x=16, local_size_y=8) in;",
            "for (int y=0; y<4; ++y) for (int x=0; x<4; ++x)",
            "cell = vec2(gl_LocalInvocationID.xy) + vec2(16*x, 8*y);",
            "uv = (cell+0.5)/vec2(64,32);")
        self.assert_source(METER,
            "guide_size = textureSize(linear_depth, 0);",
            "color_size = fallback ? guide_size : textureSize(lighting, 0);",
            "pixel = ivec2(uv * vec2(color_size));",
            "guide = pixel; if (color_size != guide_size) { "
            "vec2 center = (vec2(pixel)+0.5)*vec2(guide_size)/vec2(color_size); "
            "guide = clamp(ivec2(floor(center+frame.jitter)), ivec2(0), guide_size-1); }",
            "texelFetch(linear_depth, guide, 0)",
            "if (!(z > 0.0) || isinf(z) || (texelFetch(primary, guide, 0).w & 1u) != 0u) continue;",
            "texelFetch(lighting, pixel, 0)",
            "luma = dot(rgb, vec3(0.2126, 0.7152, 0.0722));",
            "if (isnan(luma) || isinf(luma)) continue;",
            "sample_sum += vec2(log2(clamp(luma, 1.0 / 4096.0, 1.0)), 1.0);",
            "values[id] = sample_sum; barrier();",
            "for (uint stride=64u; stride>0u; stride>>=1u) { "
            "if (id < stride) values[id] += values[id+stride]; barrier(); }")

    def test_meter_reset_precedes_coverage_gate(self):
        self.assertEqual(constants(METER)["MIDDLE_GRAY"], .021)
        self.assertEqual(constants(METER)["MIN_SURFACES"], 128)
        self.assert_source(METER,
            "if (frame.first != 0u) { stops = 0.0; initialized = 0u; } "
            "if (values[0].y < MIN_SURFACES) return;",
            "target = clamp(log2(MIDDLE_GRAY) - values[0].x/values[0].y, -2.5, 6.0);",
            "if (initialized == 0u) stops = target; "
            "else stops += clamp(target-stops, -3.0*frame.seconds, 2.0*frame.seconds); "
            "initialized = 1u;")

    def test_grid_matches_reconstructed_color_to_primary_hits(self):
        # Only the first two grid rows hit geometry. Adjacent color texels
        # are bright sky, including those next to exact texel boundaries.
        for width, height, rows, stride in ((1280, 720, (11, 33), 20),
                                            (2560, 1440, (22, 67), 40),
                                            (3840, 2160, (33, 101), 60)):
            with self.subTest(width=width):
                pixels = list(meter_grid(width, height))
                guides = [meter_guide(p, (width, height), (-.3, .3)) for p in pixels]
                hit_x, hit_rows = (10, (11, 33)) if width == 1280 else (9, (11, 34))
                depths = [8 if y in hit_rows and x % 20 == hit_x else 0 for x, y in guides]
                self.assertEqual(len(depths), 2048)
                self.assertEqual(depths.count(8), 128)
                colors = (.00525 if y in rows and x % stride == stride // 2 else 100 for x, y in pixels)
                result = Exposure().update(zip(depths, colors, strict=True))
                self.assertAlmostEqual(result.stops, 2.)

    def test_jitter_crosses_reconstructed_texel_boundaries_only(self):
        self.assertEqual(meter_guide((10, 33), (1280, 720), (.5, .5)), (10, 33))
        # The second grid row lands a quarter or a sixth of a guide texel
        # below y=34. Its first column is the same distance above x=10.
        for size, pixel, offset in (((2560, 1440), (20, 67), .25),
                                    ((3840, 2160), (30, 101), 1 / 6)):
            with self.subTest(size=size):
                inside, outside = offset - .001, offset + .001
                self.assertEqual(meter_guide(pixel, size, (-inside, inside)), (10, 33))
                self.assertEqual(meter_guide(pixel, size, (-outside, outside)), (9, 34))
                self.assertEqual(meter_guide((0, 0), size, (-.5, -.5)), (0, 0))
                last = size[0] - 1, size[1] - 1
                self.assertEqual(meter_guide(last, size, (.5, .5)), (1279, 719))
        self.assertEqual(meter_guide((20, 67), (2560, 1440), (-.25, .25)), (10, 34))

    def test_coverage_counts_only_finite_hits_and_holds_prior_measurement(self):
        hits = [(8, .084)] * 127
        for invalid in ((0, 1), (-1, 1), (nan, 1), (inf, 1), (8, nan), (8, inf), (8, -inf)):
            with self.subTest(invalid=invalid):
                sparse = hits + [invalid] * (2048 - len(hits))
                initial = Exposure().update(sparse, .1)
                self.assertEqual(initial, Exposure(0., False))
                measured = initial.update(hits + [(8, .084)], 0.)
                self.assertTrue(measured.measured)
                self.assertAlmostEqual(measured.stops, -2.)
                self.assertEqual(measured.update(sparse, .1), measured)

    def test_clamp_each_sample_before_geometric_mean(self):
        mixed = [(8, -1), (8, 1000)] * 64
        self.assertAlmostEqual(Exposure().update(mixed).stops, log2(.021 * 64))
        self.assertEqual(Exposure().update([(8, 0)] * 128).stops, 6.)
        self.assertEqual(Exposure().update([(8, 1)] * 128).stops, -2.5)

    def test_adaptation_after_neutral_first_measurement(self):
        neutral = Exposure().update([(8, .021)] * 128)
        self.assertTrue(neutral.measured)
        self.assertAlmostEqual(neutral.stops, 0.)
        for seconds, decrease, increase in ((0, 0, 0), (.05, -.15, .10), (2., -.30, .20)):
            with self.subTest(seconds=seconds):
                self.assertAlmostEqual(neutral.update([(8, 1)] * 128, seconds).stops, decrease)
                self.assertAlmostEqual(neutral.update([(8, 0)] * 128, seconds).stops, increase)
        self.assertAlmostEqual(neutral.update([(8, .021 / 2**.05)] * 128, .1).stops, .05)


class PathResolveTests(unittest.TestCase):
    def test_unlit_pickup_uses_foreground_depth(self):
        source = (SOURCE / "path_present.frag").read_text(encoding="utf-8")
        compact = "".join(re.sub(r"//[^\n]*", "", source).split())
        foreground = compact.split("vec3foreground_rgb(", 1)[1].split("returnsum/weight", 1)[0]
        self.assertIn("if(!compatible_depth(center,tap,size,d,hit.x,moving,identity))continue;", foreground)
        self.assertIn("returnabs(d-distance_out)<=tolerance"
                      "||follows_plane(center,tap,size,distance_out,d,moving,identity);", compact)
        self.assertIn("moving_hit(hit.x)==moving&&((hit.w&1u)!=0u)==identity;", compact)
        self.assertIn("continues_at(a,z,d,moving,identity)", compact)
        self.assertIn("continues_at(b,d,z,moving,identity)", compact)

        # Both surfaces are unlit, with moving IDs. The far blue column
        # would contribute up to half of the foreground color before encoding.
        for shift in (-.375, .375, -.5):
            weights = taps((32, 32), (0., 0.), (0., 0.), (shift, .25))
            far = sum(w for (x, y), w in weights.items() if x != 32)
            self.assertEqual(far, abs(shift))
            # Constant-depth surfaces on either side cannot continue one plane.
            for center, other in ((4., 8.), (8., 4.)):
                self.assertGreater(abs(center - other), .005 * center)
                self.assertGreater(abs(center * (other + center) - 2 * other * center),
                                   .0002 * other * center)
            near = [weights[32, y] for y in (32, 33)]
            self.assertEqual([w / sum(near) for w in near], [.75, .25])

    def test_moving_faces_inside_depth_band(self):
        source = (SOURCE / "path_present.frag").read_text(encoding="utf-8")
        code = "".join(re.sub(r"//[^\n]*", "", source).split())
        self.assertIn("boolseam=moving&&texelFetch(primary,center,0).x!=triangle;", code)
        self.assertIn("seam?PLANE_ERROR*distance_out:depth_tolerance(distance_out)", code)
        self.assertIn("returnd>0.0&&compatible_depth(center,tap,size,d,hit.x,moving,identity);", code)
        self.assertIn("if(!compatible_depth(center,q,size,d,hit.x,moving,false))continue;", code)
        self.assertIn("if(moving&&any(notEqual(ids,uvec4(hit.x))))"
                      "mixed=mixed||any(greaterThan(abs(depths-distance_out),vec4(PLANE_ERROR*distance_out)));", code)
        error = constants(source)["PLANE_ERROR"]

        def blends(z, d, before, after, seam=True):
            if abs(d - z) <= (error if seam else .005) * z:
                return True
            # Reciprocal depths must form an arithmetic progression on both sides.
            return (abs(z / before + z / d - 2) <= error
                    and abs(d / z + d / after - 2) <= error)

        for z, d in ((8., 8.03), (8.03, 8.)):
            self.assertTrue(blends(z, d, z, d, seam=False))
            self.assertFalse(blends(z, d, z, d))
            before, after = 1 / (2 / z - 1 / d), 1 / (2 / d - 1 / z)
            self.assertTrue(blends(z, d, before, after))
            self.assertFalse(blends(z, d, before, d))
            self.assertFalse(blends(z, d, z, after))
            self.assertTrue(blends(z, z, d, d))

        # A horizontal step should drop the other face while preserving
        # the quarter-texel vertical interpolation on the selected face.
        for scale in (1, 2, 3):
            shift = .375 if scale == 1 else .5 - .5 / scale
            for dx in (-shift, shift):
                weights = taps((32, 32), (dx, .25), (0., 0.), (0., 0.))
                kept = [w for (x, y), w in weights.items()
                        if blends(8., 8. if x == 32 else 8.03, 8., 8.03)]
                self.assertAlmostEqual(sum(kept), 1 - shift)
                self.assertAlmostEqual(kept[1] / sum(kept), .25)

    def test_sr_reveal_does_not_mix_adjacent_invalid_faces(self):
        source = (SOURCE / "path_present.frag").read_text(encoding="utf-8")
        compact = "".join(re.sub(r"//[^\n]*", "", source).split())
        self.assertIn("if(!native_color&&sr&&moving&&distance_out>0.0&&texelFetch(motion_valid,center,0).r<0.5)"
                      "hdr=current_actor(guide_px,size,center,distance_out,hit.x);", compact)
        recovery = compact.split("vec3current_actor(", 1)[1].split("returnweight", 1)[0]
        self.assertIn("uvec4hit=texelFetch(primary,tap,0);if(hit.x!=triangle||", recovery)
        self.assertIn("texelFetch(motion_valid,tap,0).r>=0.5", recovery)
        self.assertIn("sum+=w*texelFetch(resolved_input,tap,0).rgb", recovery)

        # Two invalid opaque faces. The right face is bright and just 0.5% deeper.
        # The left face has a vertical gradient that must still interpolate.
        for scale in (2, 3):
            x = (640 * scale - 0.5) / scale - 0.5
            y = (360 * scale - 0.5) / scale - 0.5
            weights = taps((639, 359), (x - 639, y - 359), (0., 0.), (0., 0.))
            samples = [(w, i, 8. if i == 639 else 8.04, j - 359 if i == 639 else 4.)
                       for (i, j), w in weights.items()]

            def value(same_face):
                kept = [(w, c) for w, face, z, c in samples
                        if abs(z - 8.) <= .08 and (not same_face or face == 639)]
                return sum(w * c for w, c in kept) / sum(w for w, c in kept)

            self.assertGreater(value(False), 1.)
            self.assertAlmostEqual(value(True), y - 359)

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

    def test_sky_direction_excludes_world_origin_and_far_plane(self):
        # Frame two of the hardware fixture, horizontal coordinate at (8, 4).
        # Even with an exact inverse, rounding the two homogeneous points in
        # binary32 before subtracting them creates a false stationary velocity.
        scalar = Struct("<f")

        def f32(value):
            return scalar.unpack(scalar.pack(value))[0]

        x = f32((8.5 + .25) * 2 / 33 - 1)
        eye = 65536
        w = .5 + .5 / 16384
        a = f32(eye - x)
        b = f32(eye * w - x)
        old_x = -(b - f32(a * w)) / (1 - w)
        self.assertGreater(abs(old_x - x) * 16.5, .01)
        code = "".join(MOTION.split())
        self.assertIn("returnmat3(clip[0].xyw,clip[1].xyw,clip[2].xyw);", code)
        self.assertIn("current=sky_projection(current_clip);", code)
        self.assertIn("prior=sky_projection(previous_clip);", code)
        self.assertIn("if(current!=prior)projected=prior*(inverse(current)*projected);", code)
        self.assertNotIn("inverse(current_clip)", code)

    def test_in_range_far_hit_reserves_depth_one_for_sky(self):
        scalar = Struct("<f")
        z = (1 - 1 / 16383) * 16384 / 16383
        self.assertLess(z, 1)
        self.assertEqual(scalar.unpack(scalar.pack(z))[0], 1)
        limit = scalar.unpack(Struct("<I").pack(0x3f7fffff))[0]
        self.assertEqual(limit, 1 - 2**-24)
        code = "".join(MOTION.split())
        # A translated camera can round a real primary hit above W.
        a = scalar.unpack(scalar.pack(16384 / 16383))[0]
        offset = scalar.unpack(scalar.pack(49134 * a - a))[0]
        self.assertGreater(scalar.unpack(scalar.pack(-32751 * a + offset))[0], 16383)
        clipped = code.index("clip.w<=0.0)return;")
        store = code.index("imageStore(device_depth,px,vec4(clamp(z,0.0,uintBitsToFloat(0x3f7fffffu))))")
        self.assertLess(code.index("imageStore(device_depth,px,vec4(1))"), clipped)
        self.assertLess(clipped, store)
        self.assertLess(store, code.index("if(reset!=0u||clip.z<0.0||clip.z>clip.w)return;"))
        self.assertIn("if(old.z<0||old.z>old.w)return;", code)

    def test_temporal_descriptors(self):
        names = ["radiance", "depth", "normals", "diffuse", "motion", "validity", "expected_depth",
                 "primary", "previous_color", "previous_depth", "previous_normals", "previous_diffuse"]
        inputs = [(i, "usampler2D" if name == "primary" else "sampler2D", name)
                  for i, name in enumerate(names)]
        self.assertEqual(descriptors(TEMPORAL), inputs + [
            (12, "rgba16f", "accumulated"), (13, "r32f", "saved_depth"),
            (14, "rgba16f", "saved_normals"), (15, "rgba16f", "saved_diffuse")])
        sources = re.search(r"func\s+_sources\b.*?return\s*\[([^]]+)\]", HOST, re.S)[1]
        self.assertEqual(re.findall(r"(_\w+)\.(\w+)", sources),
                         [("_scene", name) for name in names[:4]] +
                         [("_motion", name) for name in ("motion", "validity", "previous_depth")] +
                         [("_scene", "primary")])
        self.assertIn("params.encode_u32(12, _scene.world_count)", HOST)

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
                      "floatvalue=peak(c);runner_up=max(runner_up,min(brightest,value));", temporal)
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

    def test_spatial_texture_weight_protects_dark_channels(self):
        code = re.sub(r"\s+", "", SPATIAL)
        self.assertIn("if(min(n.w,m.w)>=0.40&&(adjacent||wide_trust>0.0))", code)
        self.assertIn("wide_trust=albedo_depth_tile[center].w>0.0?1.0-smoothstep(2.0,4.0,age):0.0", code)
        self.assertIn("floattrust=1.0;if(!adjacent){", code)
        self.assertIn("contrast=peak(abs(base.rgb-c)/(base.rgb+c+vec3(0.04)))", code)
        self.assertIn("trust=wide_trust*(1.0-smoothstep(0.30,0.80,contrast))", code)
        self.assertIn("smoothstep(vec3(DIFFUSE_FLOOR),vec3(4.0*DIFFUSE_FLOOR),min(a,b))", code)
        self.assertIn("cost=mix(cost,vec3(8.0),trust*support)", code)
        self.assertIn("peak(cost*texture_edge*texture_edge)", code)

        def weight(a, b, step=1, roughness=.40, age=4, world=True, contrast=0.):
            # Relative weight for a valid tap, before normal and color terms.
            def ramp(t):
                t = min(1., max(0., t))
                return t * t * (3 - 2 * t)

            trust = 1.
            if step > 1:
                trust = (1 - ramp((age - 2.) / 2.)) * (1 - ramp((contrast - .30) / .50)) if world else 0.

            def penalty(x, y):
                cost = 64.
                if roughness >= .40:
                    cost -= 56 * trust * ramp((min(x, y) - .01) / .03)
                return cost * ((x - y) / (x + y + .04)) ** 2

            return 2 ** -max(penalty(x, y) for x, y in zip(a, b))

        for low, high, cost in ((.001, .010, 64), (.01, .02, 64), (.025, .04, 36),
                                (.04, .07, 8), (.09, .16, 8)):
            a, b = (.125, low, .05), (.125, high, .05)
            edge = (high - low) / (low + high + .04)
            self.assertAlmostEqual(weight(a, b), 2 ** (-cost * edge ** 2))
            self.assertEqual(weight(a, b), weight(b, a))
            for step, roughness in ((1, .399), (2, .40), (4, 1.)):
                self.assertAlmostEqual(weight(a, b, step, roughness), 2 ** (-64 * edge ** 2))
            for step in (2, 4):
                for age, contrast, trust in ((1, .30, 1.), (2, 0., 1.), (3, .30, .5),
                                             (2, .55, .5), (3, .55, .25), (1, .80, 0.), (4, 0., 0.)):
                    expected = 64 - (64 - cost) * trust
                    self.assertAlmostEqual(weight(a, b, step, age=age, contrast=contrast),
                                           2 ** (-expected * edge ** 2))
                self.assertAlmostEqual(weight(a, b, step, age=1, world=False), 2 ** (-64 * edge ** 2))
                self.assertAlmostEqual(weight(a, b, step, .399, age=1), 2 ** (-64 * edge ** 2))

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
            (TEMPORAL, ["vec2 previous_jitter_minus_current", "uint reset", "uint world_count"]),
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

    def test_jittered_wall_history_weights_only_valid_stationary_taps(self):
        code = "".join(TEMPORAL.split())
        self.assertIn("age=min(age,tap.a);inverse_age+=weight/tap.a;", code)
        self.assertIn("if(q==p)center_age=tap.a;", code)
        self.assertIn("boolstationary=flat_world&&delta==vec2(0.0);", code)
        self.assertIn("stationary=stationary&&old_n==n;", code)
        self.assertIn("age=1.0;}}elseif(stationary&&age<center_age&&(flat_world||check_plane"
                      "||jitter_plane(p,size,old,z,target,n,a,delta,false))){"
                      "age=min(center_age,max(age,coverage/inverse_age));}", code)
        weights = taps((0, 0), (0, 0), (-.25, -.25), (0, 0))
        samples = [(w, WALL, .125, 1 if p == (1, 1) else 8) for p, w in weights.items()]
        self.assertAlmostEqual(texture_history(WALL, samples, center_age=8)[1], 1 + 128 / 23)
        self.assertEqual(texture_history(WALL, samples, motion=(.25, 0), center_age=8)[1], 2)
        for guide in (replace(WALL, depth=8.01), replace(WALL, roughness=.49)):
            changed = samples[:-1] + [(1/16, guide, .125, 1)]
            self.assertEqual(texture_history(WALL, changed, center_age=8)[1], 2)
        for guide in (Guide(7), replace(WALL, moving=True)):
            self.assertIsNone(texture_history(WALL, samples[:-1] + [(1/16, guide, .125, 1)]))

    def test_local_reset_does_not_spread_noise_across_a_static_wall(self):
        # Wrap a uniform patch. One pixel loses correspondence every fourth
        # frame. +/-5% lighting stays inside even the narrowest variance box.
        def measure(weighted):
            rng = Random(23)
            n = 12
            last = {(x, y): (1., 16.) for x in range(n) for y in range(n)}
            error = change = 0.
            count = 0
            for frame in range(80):
                weights = taps((0, 0), (0, 0), PHASES[frame % 8], PHASES[(frame - 1) % 8])
                current = {}
                for (x, y), (before, center_age) in last.items():
                    samples = [(w, WALL, *last[(x+dx) % n, (y+dy) % n]) for (dx, dy), w in weights.items()]
                    old, age = texture_history(WALL, samples, center_age=center_age)
                    if not weighted:
                        age = min(16, 1 + min(a for *_, a in samples))
                    if x == y == 0 and frame % 4 == 0:
                        age = 1
                    value = old + (rng.uniform(.95, 1.05) - old) / age
                    current[x, y] = value, age
                    # Measure outside the reset pixel and its immediate neighbors.
                    if frame >= 16 and max(min(x, n-x), min(y, n-y)) >= 2:
                        error += (value - 1)**2
                        change += (value - before)**2
                        count += 1
                last = current
            return sqrt(error/count), sqrt(change/count)

        baseline = measure(False)
        filtered = measure(True)
        for new, old in zip(filtered, baseline):
            self.assertLess(new, .7 * old)

    def test_jittered_texture_keeps_matching_light_only(self):
        code = "".join(TEMPORAL.split())
        self.assertEqual([LIMITS[k] for k in ("MIN_TEXTURE_WEIGHT", "MAX_TEXTURE_BIAS")], [.5, .02])
        for check in ("tag==1.0&&z>0.0&&length(delta)<=PLANE_MAX_MOTION&&n.w>=PLANE_ROUGHNESS",
                      "flat_world=flat_world&&old_n==n&&abs(d-target)<=PLANE_ERROR*target",
                      "if(!valid_guides(d,old_n,old_a))returnfalse;",
                      "if(flat_world&&!similar_diffuse(a.rgb,old_a.rgb)){texture_edge=true;continue;}",
                      "coverage+=weight;projected_diffuse+=weight*at_center(old_a.rgb,a.rgb,old_a.rgb,min(n.w,old_n.w))",
                      "if(!flat_world||check_plane||coverage<MIN_TEXTURE_WEIGHT)returnfalse;",
                      "abs(projected_diffuse-expected),MAX_TEXTURE_BIAS*expected",
                      "rgb/=coverage;if(delta==vec2(0.0)){age=min(age,3.0);"):
            self.assertIn(check, code)
        edge = replace(WALL, diffuse=(.05,) * 3)
        samples = [(.375, WALL, .4, 8), (.125, WALL, .8, 6), (.5, edge, 100., 1)]
        value, age = texture_history(WALL, samples)
        self.assertAlmostEqual(value, .5)
        self.assertEqual(age, 4)
        self.assertIsNone(texture_history(WALL, samples, motion=(.001, 0.)))
        self.assertIsNone(texture_history(WALL, [(.499, WALL, .4, 8), (.501, edge, .5, 6)]))
        # A near-black green channel fails the unit-light bound even when
        # the ordinary albedo test accepts both red and green.
        center = replace(WALL, diffuse=(.5, .01, .5))
        dark = replace(WALL, diffuse=(.5, .001, .5))
        self.assertTrue(compatible(center, dark))
        self.assertIsNone(texture_history(center, [(.75, dark, .4, 6), (.25, edge, .5, 1)]))

    def test_partial_texture_never_salvages_geometry_or_invalid_taps(self):
        edge = replace(WALL, diffuse=(.05,) * 3)
        for candidate in (edge, WALL):
            for bad in (replace(candidate, moving=True), replace(candidate, emissive=True),
                        replace(candidate, depth=7.98), replace(candidate, normal=(.1, 0, .995)),
                        replace(candidate, roughness=.49), replace(candidate, diffuse=(nan,) * 3), SKY):
                samples = [(.75, WALL, .4, 8), (.24, edge, .5, 6), (.01, bad, .4, 3)]
                with self.subTest(bad=bad):
                    self.assertIsNone(texture_history(WALL, samples))
                    self.assertIsNone(texture_history(WALL, samples[::-1]))
        for kwargs in (dict(moving=True), dict(roughness=.39), dict(emissive=True)):
            center = replace(WALL, **kwargs)
            self.assertIsNone(texture_history(center, [(.75, center, .4, 6), (.25, replace(edge, **kwargs), .5, 1)]))
        for value, age in ((nan, 2), (inf, 1), (.5, 0), (.5, 17)):
            self.assertIsNone(texture_history(WALL, [(.75, WALL, .4, 8), (.25, edge, value, age)]))

    def test_repeating_texture_under_native_jitter_and_noise(self):
        baseline = tiled_wall(False, .25)
        filtered = tiled_wall(True, .25)
        self.assertGreater(baseline[0], .75)
        self.assertLess(filtered[0], .55)
        self.assertLess(filtered[1], .9 * baseline[1])
        self.assertLess(filtered[2], .9 * baseline[2])
        # Re-evaluate without noise to catch loss of actual texture contrast.
        _, error, change = tiled_wall(True, 0.)
        self.assertLess(error, .003)
        self.assertLess(change, .004)

    def test_partial_texture_pan_requires_flat_world_flow(self):
        code = "".join(TEMPORAL.split())
        for check in ("if (!flat_flow(p,base,f,delta,z,n)) return false;",
                      "texelFetch(primary,q,0).x >= pc.world_count",
                      "a.a != 1.0 || texelFetch(normals,q,0) != n",
                      "abs(texelFetch(expected_depth,q,0).r-d) <= PLANE_ERROR*d",
                      "length(texelFetch(motion,q,0).rg-delta) <= PLANE_FLOW_ERROR*length(delta)",
                      "abs(rgb-current),0.125*(rgb+current)+vec3(0.01)))) return false; age = 1.0;"):
            self.assertIn("".join(check.split()), code)
        edge = replace(WALL, diffuse=(.05,) * 3)
        samples = [(.75, WALL, .4, 8), (.25, edge, 100., 6)]
        flow = [(WALL, .25, 0., 8.), (edge, .25, 0., 8.)]

        def pan(support=flow, current=.41, old=samples, dx=.25):
            return texture_history(WALL, old, motion=(dx, 0.), support=support, current=current)

        value, age = pan()
        self.assertAlmostEqual(value, .4)
        self.assertEqual(age, 2)
        for current in (0., .25, .6, 100.):
            self.assertIsNone(pan(current=current))
        self.assertIsNone(pan(flow[:1]))
        self.assertIsNone(pan([(WALL, .501, 0., 8.)] * 2, dx=.501))
        for bad in (replace(edge, moving=True), replace(edge, emissive=True),
                    replace(edge, roughness=.49), replace(edge, normal=(.1, 0, .995)),
                    replace(edge, depth=7.98), replace(edge, diffuse=(nan,) * 3), SKY):
            self.assertIsNone(pan([flow[0], (bad, .25, 0., bad.depth)]))
            self.assertIsNone(pan(old=[samples[0], (.25, bad, .4, 6)]))
        for dx, dy, target in ((.251, 0., 8.), (.25, .001, 8.), (.25, 0., 7.98),
                               (nan, 0., 8.), (.25, 0., inf)):
            self.assertIsNone(pan([flow[0], (edge, dx, dy, target)]))

    def test_repeating_texture_during_camera_pan(self):
        for motion in ((.25, 0.), (.125, .25)):
            baseline = tiled_wall(False, .25, motion)
            filtered = tiled_wall(True, .25, motion)
            self.assertLess(filtered[0], .75 * baseline[0])
            self.assertLess(filtered[1], .92 * baseline[1])
            self.assertLess(filtered[2], .90 * baseline[2])
            _, error, change = tiled_wall(True, 0., motion)
            self.assertLess(error, .003)
            self.assertLess(change, .004)

    def test_vertical_jitter_on_receding_plane(self):
        code = "".join(TEMPORAL.split())
        self.assertEqual([LIMITS[k] for k in ("PLANE_LIMIT", "PLANE_ERROR", "PLANE_ROUGHNESS")],
                         [.03, .0001, .40])
        for check in ("delta!=vec2(0.0)", "abs(target-z)>PLANE_ERROR*z",
                      "abs(front+back)>2.0*PLANE_ERROR", "abs(target/d-predicted)<=PLANE_ERROR",
                      "!jitter_plane(p,size,old,z,target,n,a,delta,tag==2.0)", "abs(offset),2.0*radius"):
            self.assertIn(check, code)
        now = {(0, y): Guide(8 / (1 + .016 * (y + .25)), roughness=.45) for y in (-1, 0, 1)}
        old = {(0, y): Guide(8 / (1 + .016 * y), roughness=.45) for y in (0, 1)}
        center = now[0, 0]
        self.assertTrue(compatible(center, old[0, 0]))
        self.assertFalse(compatible(center, old[0, 1]))
        self.assertTrue(plane_support(now, old, (0, .25)))
        self.assertFalse(plane_support(now, old, (0, .25), motion=(0, .001)))
        self.assertFalse(plane_support(now, old, (0, .25), expected=8))
        self.assertFalse(plane_support(now, old, (0, 0)))
        self.assertFalse(plane_support(now, old, (0, 1)))
        steep = {(0, y): Guide(8 / (1 + .04 * (y + .25))) for y in (-1, 0, 1)}
        steep_old = {(0, y): Guide(8 / (1 + .04 * y)) for y in (0, 1)}
        self.assertFalse(plane_support(steep, steep_old, (0, .25)))
        # A quarter of the old lower row, then equal weights at age two.
        self.assertEqual((.125 + .75 * .125 + .25 * .140625) / 2, .126953125)
        for key in old:
            for bad in (SKY, Guide(8.12), Guide(7.98), Guide(nan), Guide(inf), Guide(-1),
                        replace(old[key], roughness=.39), replace(old[key], emissive=True),
                        replace(old[key], normal=(1, 0, 0)), replace(old[key], diffuse=(.6, .5, .5))):
                with self.subTest(key=key, bad=bad):
                    self.assertFalse(plane_support(now, old | {key: bad}, (0, .25)))
        for gap in (SKY, Guide(8), replace(now[0, -1], emissive=True)):
            self.assertFalse(plane_support(now | {(0, -1): gap}, old, (0, .25)))
        self.assertFalse(plane_support({(0, y): now[0, y] for y in (0, 1)}, old, (0, .25)))

    def test_traced_slope_motion_and_reveal(self):
        # Intersect the native 64x64 view rays with X - Z/2 = intercept.
        # A step along Y leaves the plane unchanged. The panel alone
        # vetoes the left patch on frame four, even inside the 3% bound.
        phases = [(0, -1/6), (-1/4, 1/6), (1/4, -7/18), (-3/8, -1/18), (1/8, 5/18)]
        half = Struct("<e")
        for frame, (prior, phase) in enumerate(zip(phases, phases[1:]), 2):
            for row in range(30, 34):
                def patch(jitter, intercept=8):
                    return {(x, y): Guide(intercept / (1 + (row + y - 31.5 - jitter[1]) / 64))
                            for x in (-1, 0, 1) for y in (-1, 0, 1)}

                now, old = patch(phase), patch(prior)
                center = now[0, 0]
                # The producer stores each unjittered vector in RG16F.
                translation = -32 * .0625 if frame == 3 else 0
                flow = {q: (half.unpack(half.pack(translation / guide.depth))[0], 0, guide.depth)
                        for q, guide in now.items()}
                dx = flow[0, 0][0]
                shift = (dx + prior[0] - phase[0], prior[1] - phase[1])
                footprint = taps((0, 0), (dx, 0), phase, prior)
                self.assertEqual(len(footprint), 4)
                self.assertTrue(any(not compatible(center, old[q]) for q in footprint))
                self.assertTrue(plane_support(now, old, shift))
                self.assertTrue(plane_support(now, old, shift, motion=(dx, 0), flow=flow))
                if frame == 3:
                    self.assertFalse(plane_support(now, old, shift, motion=(dx, 0)))
                if frame == 4:
                    panel = patch(prior, 7.88)
                    for x, y in footprint:
                        z = panel[x, y].depth
                        self.assertLess(abs(z / center.depth - 1), LIMITS["PLANE_LIMIT"])
                        for column in (19, 20):
                            left = .0625 - (column + x - 31.5 - prior[0]) * z / 32
                            up = -(row + y - 31.5 - prior[1]) * z / 32
                            self.assertLess(max(abs(left - 3), abs(up)), 1.25)
                    self.assertFalse(plane_support(now, panel, shift))

    def test_subpixel_translation_requires_coherent_flow(self):
        code = "".join(TEMPORAL.split())
        self.assertEqual([LIMITS[k] for k in ("PLANE_MAX_MOTION", "PLANE_FLOW_ERROR", "PLANE_TANGENT_ERROR")],
                         [.5, .002, .001])
        for check in ("length(delta)>PLANE_MAX_MOTION", "texelFetch(validity,q,0).r>0.5",
                      "abs(target-d)<=PLANE_ERROR*d", "length(v-delta*(z/d))<=PLANE_FLOW_ERROR*length(delta)",
                      "abs(dot(gradient,delta))>PLANE_TANGENT_ERROR*length(gradient)*length(delta)",
                      "dir[axis]==0&&delta==vec2(0.0)", "!support(p+dir,z,n,a,delta,moving,corner)"):
            self.assertIn(check, code)
        now = {(x, y): Guide(8 / (1 + .016 * (y + .25))) for x in (-1, 0, 1) for y in (-1, 0, 1)}
        old = {(x, y): Guide(8 / (1 + .016 * y)) for x, y in now}
        flow = {q: (2 / g.depth, 0., g.depth) for q, g in now.items()}
        dx = flow[0, 0][0]
        shift = (dx, .25)
        self.assertTrue(plane_support(now, old, shift, motion=(dx, 0), flow=flow))
        for q in ((-1, 0), (1, 0), (0, -1), (0, 1), (1, 1)):
            partial = flow.copy()
            vx, vy, z = partial.pop(q)
            self.assertFalse(plane_support(now, old, shift, motion=(dx, 0), flow=partial))
            for bad in ((-vx, vy, z), (vx, vy, z * 1.001), (vx, nan, z), (vx, vy, inf)):
                self.assertFalse(plane_support(now, old, shift, motion=(dx, 0), flow=flow | {q: bad}))
        # Even when jitter cancels horizontal motion, require horizontal support.
        self.assertTrue(plane_support(now, old, (0, .25), motion=(dx, 0), flow=flow))
        self.assertFalse(plane_support(now | {(-1, 0): SKY}, old, (0, .25), motion=(dx, 0), flow=flow))
        for q in taps((0, 0), (dx, 0), (0, 0), (0, .25)):
            for bad in (SKY, Guide(7.98), replace(old[q], roughness=.39), replace(old[q], emissive=True)):
                self.assertFalse(plane_support(now, old | {q: bad}, shift, motion=(dx, 0), flow=flow))
        # Coherent fields that cross contours or exceed the speed bound.
        for tx, ty in ((2, .008), (5, 0)):
            field = {q: (tx / g.depth, ty / g.depth, g.depth) for q, g in now.items()}
            vx, vy, _ = field[0, 0]
            self.assertFalse(plane_support(now, old, (vx, .25 + vy), motion=(vx, vy), flow=field))

    def test_slope_probe_independent_projected_depth(self):
        probe = (SOURCE / "path_check.gd").read_text(encoding="utf-8")
        contrast = probe.split("func _contrast_probe()", 1)[1]
        helper = (SOURCE / "path_contrast_check.gd").read_text(encoding="utf-8")
        self.assertIn("source.check_jitter(rd, vectors, target)", contrast)
        self.assertIn("source.check_halton(rd, PHASES, vectors, target)", contrast)
        jitter = helper.split("func check_jitter(", 1)[1].split("func check_halton(", 1)[0]
        halton = helper.split("func check_halton(", 1)[1].split("func check_frames(", 1)[0]
        self.assertIn("vectors.previous_depth = _contrast_input(distance, Scene.SCALAR)", contrast)
        self.assertIn("vectors.previous_depth", contrast.split("var inputs: Array[RID] = [", 1)[1].split("]", 1)[0])
        self.assertIn("rd.texture_update(vectors.previous_depth, 0, projected)", jitter)
        self.assertIn("rd.texture_update(vectors.previous_depth, 0, depth_image.get_data())", halton)
        # Probe x=129, row 32. The bad projection at x=128 is outside
        # the previous bilinear footprint and passes ordinary depth tolerance.
        now = {(x, y): Guide(8 / (1 + .016 * (y + .25))) for x in (-1, 0, 1) for y in (-1, 0, 1)}
        old = {(x, y): Guide(8 / (1 + .016 * y)) for x, y in now}
        flow = {q: (2 / g.depth, 0., g.depth) for q, g in now.items()}
        dx = flow[0, 0][0]
        self.assertNotIn((-1, 0), taps((0, 0), (dx, 0), (0, 0), (0, .25)))
        self.assertTrue(compatible(now[-1, 0], Guide(8)))
        self.assertTrue(plane_support(now, old, (dx, .25), motion=(dx, 0), flow=flow))
        flow[-1, 0] = (dx, 0., 8.)
        self.assertFalse(plane_support(now, old, (dx, .25), motion=(dx, 0), flow=flow))

    def test_motion_along_diagonal_depth_contour(self):
        # A slope in both axes can retain history even without jitter.
        # Translation along (1, -2) leaves 2*x + y, hence depth, unchanged.
        plane = {(x, y): Guide(8 / (1 + .008 * (2*x + y))) for x in (-1, 0, 1) for y in (-1, 0, 1)}
        for direction in (-1, 1):
            velocity = (direction / 8, -direction / 4)
            flow = {q: (direction / g.depth, -2 * direction / g.depth, g.depth) for q, g in plane.items()}
            footprint = taps((0, 0), velocity, (0, 0), (0, 0))
            self.assertTrue(any(not compatible(WALL, plane[q]) for q in footprint))
            self.assertTrue(plane_support(plane, plane, velocity, motion=velocity, flow=flow))
            self.assertFalse(plane_support(plane, plane, velocity, motion=velocity, flow=flow, expected=8.01))
            # A uniform image-space shift is incoherent on this slope.
            uniform = {q: (*velocity, g.depth) for q, g in plane.items()}
            self.assertFalse(plane_support(plane, plane, velocity, motion=velocity, flow=uniform))

    def test_diagonal_plane_checks_every_corner(self):
        positions = [(x, y) for x in (-1, 0, 1) for y in (-1, 0, 1)]
        now = {(x, y): Guide(8 / (1 + .006 * x - .012 * y)) for x, y in positions}
        for sx, sy in ((.25, -.5), (-.25, .5), (-.5, -.25), (.5, .25)):
            old = {(x, y): Guide(8 / (1 + .006 * (x - sx) - .012 * (y - sy)))
                   for x, y in positions}
            self.assertTrue(plane_support(now, old, (sx, sy)))
            for key in taps((0, 0), (0, 0), (0, 0), (sx, sy)):
                self.assertFalse(plane_support(now, old | {key: SKY}, (sx, sy)))
                if key != (0, 0):
                    self.assertFalse(plane_support(now | {key: SKY}, old, (sx, sy)))
            corner = (1 if sx > 0 else -1, 1 if sy > 0 else -1)
            self.assertFalse(plane_support(now | {corner: Guide(8.01)}, old, (sx, sy)))

    def test_identity_reset_and_missing_actor_history(self):
        self.assertRegex(TEMPORAL, r"texelFetch\s*\(\s*validity\b")
        self.assertEqual(history_age(WALL, 8, [(WALL, 1)]), 2)
        self.assertEqual(history_age(WALL, 8, [(WALL, 16)]), 16)
        self.assertEqual(history_age(WALL, 8, [(WALL, 5)], reset=True), 1)
        self.assertEqual(history_age(WALL, 8, [(WALL, 5)], valid=False), 1)
        self.assertEqual(history_age(WALL, 0, [(SKY, 5)], valid=False), 1)

    def test_moving_seams_and_continuous_flow(self):
        # Current-frame evidence only. A shared triangle can have strong
        # perspective variation and its index can be reassigned next frame.
        def seam(a, v, b, same=(False, False)):
            if not v[2]:
                return any(q[2] and not own for q, own in zip((a, b), same))
            if any(not q[2] and not own for q, own in zip((a, b), same)):
                return True
            for axis, center in enumerate(v):
                limit = .005 * center if axis == 2 else .25 + .002*abs(center)
                gap = max(abs(q[axis]-center) if not own else 0
                          for q, own in zip((a, b), same))
                residual = abs(a[axis] + b[axis] - 2*center)
                if gap > limit and (not a[2] or not b[2] or residual > limit):
                    return True
            return False

        base = (.25, 0., 1.)
        self.assertFalse(seam(base, base, base))
        for jump in ((-1., 0., 1.), (.25, .75, 1.), (.25, 0., 1.015625), (0., 0., 0.)):
            self.assertTrue(seam(base, base, jump))
            self.assertTrue(seam(jump, base, base))
            self.assertTrue(seam(base, jump, base))
            self.assertFalse(seam(base, base, jump, (True, True)))
        self.assertFalse(seam(base, base, (.5, .25, 1.004)))
        # Cover affine motion, half-float quantization and a projected ratio
        # changing faster than the ordinary depth threshold across each tap.
        fp16 = Struct("<e")
        for speed in (-768., -3.1, 0., 4.3, 257.):
            for slope in (-2., -.5, .5, 2.):
                line = [(fp16.unpack(fp16.pack(speed + i*slope))[0], -i*slope, 1+i*.012)
                        for i in (-1, 0, 1)]
                self.assertFalse(seam(*line))
        code = "".join(TEMPORAL.split())
        self.assertIn("actor_axis(p,size,ivec2(1,0),z,id,flow)", code)
        self.assertIn("actor_axis(p,size,ivec2(0,1),z,id,flow)", code)
        self.assertIn("gap=min(gap,abs(da+db));", code)
        self.assertIn("if(pc.reset!=0u||tag==3.0)returnfalse;", code)
        self.assertIn("if(old_a.a!=tag)returnfalse;", code)
        self.assertIn("albedo.a!=1.0&&albedo.a!=2.0", "".join(SPATIAL.split()))


    def test_diagonal_pickup_rejects_stale_highlight(self):
        # A rotating pickup has moved its bright face away. Another moving
        # surface touches it at a single corner, with matching guides. That
        # one bright sample expands the variance box enough to pass history.
        center = .125
        prior = 1.
        def resolved(values, reset):
            mean = sum(values) / len(values)
            variance = sum((x-mean)**2 for x in values) / len(values)
            radius = 2*sqrt(variance) + .125*mean + .01
            if reset or abs(prior-mean) > 2*radius:
                return center
            return (7*min(prior, mean+radius) + center) / 8

        samples = [center]*8 + [1.]
        self.assertGreater(resolved(samples, False), .7)
        self.assertEqual(resolved(samples[:-1], False), center)
        code = "".join(TEMPORAL.split())
        axes = [(int(x), int(y)) for x, y in re.findall(
            r"actor_axis\(p,size,ivec2\((-?\d+),(-?\d+)\),z,id,flow\)", code)]
        # A two-pixel jump with a stationary opposite tap exceeds both
        # the absolute threshold and the affine-flow residual threshold.
        for corner in ((1, 1), (-1, 1), (1, -1), (-1, -1)):
            velocity = {corner: 2.}
            reject = any(abs(velocity.get((x, y), 0.) + velocity.get((-x, -y), 0.)) > .25
                         for x, y in axes)
            self.assertEqual(resolved(samples, reject), center, corner)
        self.assertIn("actor_axis(p,size,ivec2(1,-1),z,id,flow))tag=3.0;", code)
        # An absent opposite sample must not borrow a different row or
        # column at the screen boundary to cancel a real discontinuity.
        self.assertIn("if(any(lessThan(l,ivec2(0)))||any(greaterThanEqual(l,size)))l=p;", code)
        self.assertIn("if(any(lessThan(r,ivec2(0)))||any(greaterThanEqual(r,size)))r=p;", code)

    def test_actor_reveal_within_ordinary_depth_band(self):
        code = "".join(TEMPORAL.split())
        self.assertIn("uvec4hit=texelFetch(primary,p,0);uintid=hit.x;", code)
        self.assertIn("floattag=a.a==1.0&&id>=pc.world_count&&id!=0xffffffffu?2.0:a.a;", code)
        self.assertIn("imageStore(saved_diffuse,p,sane?vec4(a.rgb,tag):vec4(0.0));", code)
        self.assertIn("old_a=texelFetch(previous_diffuse,q,0);if(old_a.a!=tag)returnfalse;old_a.a=a.a;", code)
        brush = Guide(7.98, moving=True)
        self.assertTrue(compatible(WALL, brush))
        self.assertEqual(history_age(brush, brush.depth, [(WALL, 3)]), 1)
        self.assertEqual(history_age(brush, brush.depth, [(brush, 3)]), 4)
        self.assertEqual(history_age(brush, brush.depth, [(brush, 3)], reset=True), 1)
        # Frame two of the traced probe. Reconstruct the old brush footprint
        # from the ray intersections, including the partially covered column.
        for column, coverage in ((23, 1.), (18, .25), (8, 0.)):
            weights = taps((column, 32), (0, 0), (-.25, 1/6), (0, -1/6))
            samples = []
            total = 0.
            for (x, y), weight in weights.items():
                left = (31.5 - x) * brush.depth / 32
                up = (31.5 - y - 1/6) * brush.depth / 32
                covered = max(abs(left - 2), abs(up)) <= 1.25
                samples.append((brush if covered else WALL, 1))
                total += weight * covered
            self.assertAlmostEqual(total, coverage)
            self.assertEqual(history_age(WALL, 8, samples), 1 if coverage else 2)
        # Frame three at x=18. The adjacent wall kept the dim first
        # frame. Its longer history must not accelerate the reveal.
        weights = taps((18, 32), (0, 0), PHASES[2], PHASES[1])
        samples = [(w, WALL, .95, 2) if x == 17 else (w, WALL, 1., 1)
                   for (x, _), w in weights.items()]
        old, age = texture_history(WALL, samples, center_age=1)
        self.assertEqual(age, 2)
        self.assertAlmostEqual(old + (1 - old) / age, .9875)

    def test_actor_class_precedes_slope_recovery(self):
        for moving in (False, True):
            now = {(0, y): Guide(8 / (1 + .016 * (y + .25)), moving=moving) for y in (-1, 0, 1)}
            old = {(0, y): Guide(8 / (1 + .016 * y), moving=moving) for y in (0, 1)}
            self.assertTrue(plane_support(now, old, (0, .25)))
            old[0, 1] = replace(old[0, 1], moving=not moving)
            self.assertFalse(plane_support(now, old, (0, .25)))

    def test_current_slope_support_cannot_cross_a_moving_brush(self):
        # A flush brush differs only by class. Test the footprint corner
        # and both sides of each slope, including taps outside old coverage.
        for moving in (False, True):
            now = {(x, y): Guide(8 / (1 + .016 * (y + .25)), moving=moving)
                   for x in (-1, 0, 1) for y in (-1, 0, 1)}
            old = {(x, y): Guide(8 / (1 + .016 * y), moving=moving) for x, y in now}
            self.assertFalse(compatible(now[0, 0], old[0, 1]))
            for translation in (0., 2.):
                flow = {q: (translation / g.depth, 0., g.depth) for q, g in now.items()}
                motion = (flow[0, 0][0], 0.)
                shift = (motion[0] or .25, .25)
                self.assertTrue(plane_support(now, old, shift, motion=motion, flow=flow))
                for q in ((-1, 0), (1, 0), (0, -1), (0, 1), (1, 1)):
                    mixed = now | {q: replace(now[q], moving=not moving)}
                    with self.subTest(moving=moving, motion=motion, q=q):
                        self.assertFalse(plane_support(mixed, old, shift, motion=motion, flow=flow))
        code = "".join(TEMPORAL.split())
        support = code.split("boolsupport(")[1].split("booljitter_plane(")[0]
        self.assertIn("uintid=texelFetch(primary,q,0).x;"
                      "if(id==0xffffffffu||(id>=pc.world_count)!=moving)returnfalse;", support)
        for offset in ("+unit", "-unit", "+dir"):
            self.assertIn(f"!support(p{offset},z,n,a,delta,moving,", code)

    def test_predicted_depth_and_disocclusion(self):
        self.assertRegex(TEMPORAL, r"(\w+)\s*=\s*texelFetch\s*\(\s*expected_depth\b[^;]*;"
                         r"[\s\S]*?(\w+)\s*=\s*texelFetch\s*\(\s*previous_depth\b[^;]*;"
                         r"[\s\S]*?matches\s*\(\s*\1\s*,\s*n\s*,\s*a\s*,\s*\2\s*,")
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

    def test_isolated_neighbor_cannot_keep_stale_lighting(self):
        # Flat stationary patch, age one before a lighting change. Independently
        # test each sample against every other sample in the same footprint.
        def resolve(values, bound_neighbors=True):
            samples = []
            for i, value in enumerate(values):
                others = [(WALL, v) for j, v in enumerate(values) if j != i]
                limited = limit_peak((value,) * 3, others)[0]
                samples.append(limited if i == 0 or bound_neighbors else value)
            mean = sum(samples) / len(samples)
            variance = sum((x - mean)**2 for x in samples) / len(samples)
            radius = 2*sqrt(variance) + .125*mean + .01
            prior = 8.
            if abs(prior - mean) > 2*radius:
                return samples[0], 1
            clipped = min(mean + radius, max(mean - radius, prior))
            return (samples[0] + clipped) / 2, 2

        single = [.125]*8 + [64.]
        self.assertEqual(resolve(single, False), (4.0625, 2))
        self.assertEqual(resolve(single), (.125, 1))
        self.assertEqual(resolve(single[::-1]), (1.25, 1))
        pair = [.125]*7 + [64., 64.]
        self.assertEqual(resolve(pair), (4.0625, 2))
        self.assertEqual(resolve(pair[::-1]), (36., 2))
        # Three supporting samples remain insufficient at a silhouette.
        self.assertEqual(resolve([.125]*3 + [64.]), (4.0625, 2))
        code = "".join(TEMPORAL.split())
        self.assertIn("strongest=c;c=previous;brightest=value;}sum+=c;squares+=c*c;", code)
        self.assertIn("floattap_ceiling=FIREFLY_GAIN*max(peak(current),runner_up)+FIREFLY_FLOOR;"
                      "if(count>=FIREFLY_SUPPORT&&brightest>tap_ceiling)strongest*=tap_ceiling/brightest;"
                      "sum+=strongest;squares+=strongest*strongest;vec3mean=", code)

    def test_spatial_taps_follow_current_history_class(self):
        # The private diffuse alpha is the class, even where ordinary
        # material and depth checks alone would admit the other surface.
        self.assertIn("[source, _scene.depth, _scene.normals, tagged]", HOST)
        self.assertIn("for bank in [a, b]:", HOST)
        self.assertEqual(HOST.count("bank[3]))"), 3)
        self.assertIn("var first := 3 * _write", HOST)
        self.assertIn("(a.w < 0.0) == (albedo_depth_tile[center].w < 0.0)", SPATIAL)
        self.assertIn("else if (albedo.a == 2.0) a.w = -a.w;", SPATIAL)
        self.assertIn("abs(albedo_depth_tile[opposite].w)", SPATIAL)
        self.assertEqual(SPATIAL.count("abs(albedo_depth_tile[i].w)"), 2)
        actor = replace(WALL, depth=7.99, moving=True)
        for center, obstacle in ((WALL, actor), (actor, WALL)):
            self.assertTrue(compatible(center, obstacle))
            for width in (1, 2, 4):
                self.assertTrue(connected([(center,)] * width, center))
                for i in range(width):
                    for cells in ((obstacle,), (obstacle, center, center),
                                  (center, obstacle, center), (center, center, obstacle)):
                        steps = [(center,)] * width
                        steps[i] = cells
                        self.assertFalse(connected(steps, center))

    def test_spatial_first_step_reuses_only_shared_edges(self):
        code = "".join(SPATIAL.split())
        # Recover the cached offsets and direction gates from the shader.
        offsets = {"-1": -1, "+1": 1, "-SIDE": -16, "+SIDE": 16}
        self.assertIn("constintSIDE=16;", code)
        sides = [offsets[key] for key in re.findall(
            r"compatible\(center,center([+-](?:1|SIDE)),center_z,adjacent\)", code)]
        gates = re.findall(r"dir\.([xy])([<>])0&&!sides\.([xyzw])", code)
        self.assertEqual(len(sides), 4)
        self.assertEqual(len(gates), 4)
        self.assertIn("floatcenter_z=abs(albedo_depth_tile[center].w);booladjacent=stride==1;", code)
        self.assertIn("booldiagonal=dir.x!=0&&dir.y!=0;intoffset=dir.x+dir.y*SIDE;", code)
        self.assertIn("inti=center+offset;if(diagonal&&!compatible(center,i,center_z,stride==1))", code)
        self.assertIn("for(intk=1;k<stride;++k){floatz=abs(albedo_depth_tile[i].w);", code)
        self.assertIn("if(diagonal&&(!compatible(center,i+dir.x,z,false)"
                      "||!compatible(center,i+dir.y*SIDE,z,false)))returnfalse;", code)
        self.assertIn("i+=offset;if(!compatible(center,i,z,false))", code)
        self.assertIn("if(q==p||any(lessThan(q,ivec2(0)))||any(greaterThanEqual(q,size)))continue;"
                      "if(!connected(center,dir,stride,center_z,sides))continue;", code)

        # Compare (previous depth cell, tested cell) in order. Equal lists
        # admit exactly the same cutouts, slopes and moving surface classes.
        for width in (1, 2, 4):
            checks = len(sides)
            for y in (-1, 0, 1):
                for x in (-1, 0, 1):
                    if not (x or y):
                        continue
                    step = x + 16*y
                    cells = (x, 16*y, step) if x and y else (step,)
                    original = [(k*step, k*step+d) for k in range(width) for d in cells]
                    cached = [(0, sides["xyzw".index(channel)]) for axis, sign, channel in gates
                              if (x if axis == "x" else y) == (-1 if sign == "<" else 1)]
                    remaining = [(0, step)] if x and y else []
                    for k in range(1, width):
                        remaining.extend((k*step, k*step+d) for d in cells)
                    self.assertEqual(cached + remaining, original, (width, x, y))
                    checks += len(remaining)
            self.assertEqual(checks, 16*width - 8)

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
