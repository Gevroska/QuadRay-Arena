# SPDX-License-Identifier: GPL-2.0-or-later
"""Scene v1 byte layout, shader bindings and independent geometric expectations.

These synthetic CPU checks do not qualify GLSL compilation or GPU behavior.
"""
from pathlib import Path
from statistics import mean, pvariance
from struct import Struct, unpack_from
import math
import os
import re
import shutil
import subprocess
import tempfile
import unittest

from tools import prep


SOURCE = Path(__file__).resolve().parents[1] / "integration"
SCENE = (SOURCE / "path_scene.gd").read_text(encoding="utf-8")
SHADER = (SOURCE / "path_trace.glsl").read_text(encoding="utf-8")
VERTEX = Struct("<5fII3f")
MATERIAL = Struct("<8f4I")
LAYER_UV = Struct("<8f")
LIGHT = Struct("<8f")
CAMERA = Struct("<14f")
VIEW = Struct("<20fIIQ4f4I")
EYE = (0, 0, 0)
FORWARD = (1, 0, 0)
LEFT = (0, 1, 0)
UP = (0, 0, 1)
WHITE = 0xffffffff


def add(a, b):
    return tuple(x + y for x, y in zip(a, b))


def scale(a, k):
    return tuple(x * k for x in a)


def sub(a, b):
    return add(a, scale(b, -1))


def dot(a, b):
    return sum(x * y for x, y in zip(a, b))


def cross(a, b):
    x, y, z = a
    u, v, w = b
    return y * w - z * v, z * u - x * w, x * v - y * u


def unit(a):
    return scale(a, 1 / math.sqrt(dot(a, a)))


def ray(x, y, jitter=(0, 0), size=(64, 64)):
    u, v = (2 * (pixel + .5 - offset) / n - 1
            for pixel, offset, n in zip((x, y), jitter, size))
    return unit(sub(sub(FORWARD, scale(LEFT, u)), scale(UP, v)))


def layer_coordinates(vertices, weights, record, seconds):
    """Interpolate cover and background UVs using the reference table indexing."""
    values = LAYER_UV.unpack(record)
    ds, dt, sx, sy, amplitude, phase, hz, offset = values
    elapsed = seconds - offset
    cover = background = (0, 0)
    for (x, y, z, s, t), weight in zip(vertices, weights):
        cover = add(cover, scale((s, t), weight))
        modified = []
        for value, speed, position, factor in ((s, ds, x + z, sx), (t, dt, y, sy)):
            cycle = position / 1024 + phase + elapsed * hz
            index = int(cycle * 1024) & 1023
            wave = amplitude * math.sin(math.tau * index / 1023)
            modified.append((value + (speed * elapsed) % 1 + wave) * factor)
        background = add(background, scale(modified, weight))
    return cover, background if any(values) else cover


def light_strata(count, base=0):
    """Return each candidate's offset, population and random slot count."""
    extent = max(count, 8)
    span = 1 << ((count - 1) // 8).bit_length()
    for i in range(min(count, 8)):
        first = i * extent // 8
        yield base + first, (i + 1) * extent // 8 - first, span


def fold_slot(slot, width, span):
    if slot >= width:
        slot -= width
    return slot, span // 2 if slot < span - width else span


def scramble(word):
    word &= 0xffffffff
    word = ((word ^ (word >> 16)) * 0x7feb352d) & 0xffffffff
    word = ((word ^ (word >> 15)) * 0x846ca68b) & 0xffffffff
    return word ^ (word >> 16)


def sample_lights(strata, importance, visible_response, key):
    """Replicate the shader reservoir with supplied proxy and true scalar responses."""
    if not strata:
        return 0.0
    if len(strata) == 1:
        return visible_response[strata[0][0]]
    total = chosen_weight = response = 0.0
    forced = key & 127
    for i, (first, width, span) in enumerate(strata):
        word = scramble(key + i * 0x9e3779b9)
        slot, mass = fold_slot(word & (span - 1), width, span)
        weight = mass * importance[first + slot]
        total += weight
        if forced == i or (forced >= len(strata) and (word >> 9) * total < weight * (1 << 23)):
            response = mass * visible_response[first + slot]
            chosen_weight = weight
    weighted_pdf = chosen_weight / total if total else 0
    return response / ((1 - len(strata) / 128) * weighted_pdf + 1 / 128)


def local_terms(dynamic_count, importance, response, key, dynamic_samples=1, direct_samples=1):
    """Sample map and dynamic lights from one local array. The sun is separate."""
    lamps = list(light_strata(len(importance) - dynamic_count, dynamic_count))
    moving = list(light_strata(dynamic_count))
    draws = min(dynamic_samples, 1) if dynamic_count == 1 else dynamic_samples
    effects = [sample_lights(moving, importance, response, scramble(key ^ 0x85ebca6b ^ (i * 0xc2b2ae35)))
               for i in range(draws)]
    fixed = [sample_lights(lamps, importance, response, key if not i else scramble(key ^ (i * 0x27d4eb2d)))
             for i in range(direct_samples)]
    return (sum(fixed) / direct_samples if direct_samples else 0, sum(effects) / draws if draws else 0)


def emitter_mean(half_width, source_x=-2):
    """Integrate the direct red radiance over the square, independent of sampling PDFs."""
    cells = 32
    step = 2 * half_width / cells
    centers = [(i + .5) * step - half_width for i in range(cells)]
    gap = 8 - 1 / 64 - source_x
    alpha_sq = .7 ** 4

    def smith(cosine):
        tangent_sq = 1 / cosine ** 2 - 1
        return 2 / (1 + math.sqrt(1 + alpha_sq * tangent_sq))

    # Mirror symmetry in both image axes reduces the 16x16 mean to one quadrant.
    total = 0.0
    for y in range(32, 40):
        for x in range(32, 40):
            view = scale(ray(x, y), -1)
            _, wall_y, wall_z = scale(view, 8 / view[0])
            nv = -view[0]
            for u in centers:
                for v in centers:
                    offset = (-gap, u - wall_y, v - wall_z)
                    light = unit(offset)
                    nl = -light[0]
                    halfway = unit(add(light, view))
                    nh_sq = halfway[0] ** 2
                    ggx = alpha_sq / (math.pi * (1 - nh_sq + alpha_sq * nh_sq) ** 2)
                    fresnel = .04 + .96 * (1 - dot(view, halfway)) ** 5
                    specular = fresnel * ggx * smith(nv) * smith(nl) / (4 * nv * nl)
                    brdf = (1 - fresnel) / math.pi + specular
                    # Parallel planes give equal receiver and emitter cosines.
                    total += 16 * brdf * nl ** 2 * step ** 2 / dot(offset, offset)
    return total / (8 * 8)


def indirect_mean(cells: int) -> tuple[float, float, float]:
    """Integrate camera -> white receiver -> tinted square -> spotlight at the central ray."""
    # The ray starts at the biased receiver and hits the actual second plane.
    # Only the segment to the light starts at the biased second plane.
    gap = 16 - 1 / 64
    light_x = 8 - 1 / 64
    # At tangent 6 the inner cone radius (0.9 * 6 * light_x) exceeds
    # the corner radius (24 * sqrt(2)). The receiver is behind the light.
    step = 24 / cells
    centers = [(i + .5) * step for i in range(cells)]

    def brdf(nv: float, nl: float, vl: float) -> tuple[float, float]:
        # At roughness one, GGX D = 1/pi and Smith G1(c) = 2c/(1+c).
        # Return the coefficient of albedo and the untinted specular term.
        vh = math.sqrt((1 + vl) / 2)
        fresnel = .04 + .96 * (1 - vh) ** 5
        return (1 - fresnel) / math.pi, fresnel / (math.pi * (1 + nv) * (1 + nl))

    diffuse = specular = 0.0
    for y in centers:
        for z in centers:
            radial_sq = y * y + z * z
            distance_sq = gap * gap + radial_sq
            light_sq = light_x * light_x + radial_sq
            cosine = gap / math.sqrt(distance_sq)
            light_cosine = light_x / math.sqrt(light_sq)
            view_light = (gap * light_x + radial_sq) / math.sqrt(distance_sq * light_sq)
            receiver = sum(brdf(1, cosine, cosine))
            matte, gloss = brdf(cosine, light_cosine, view_light)
            # Convert area to projected solid angle between parallel planes.
            geometry = cosine ** 2 / distance_sq
            weight = receiver * geometry * light_cosine * 256 / light_sq
            diffuse += weight * matte
            specular += weight * gloss
    area = 4 * step ** 2  # Four identical quadrants.
    return (area * (diffuse + specular), area * (.25 * diffuse + specular),
            area * (.05 * diffuse + specular))


def square(x, y, z, radius, material=0):
    vertices = [VERTEX.pack(x, y + (u * 2 - 1) * radius, z + (v * 2 - 1) * radius,
                            u, v, material, WHITE, 0, 0, 0)
                for u, v in [(0, 0), (1, 0), (1, 1), (0, 1)]]
    return b"".join(vertices[i] for i in [0, 1, 2, 0, 2, 3])


def nearest(mesh, origin, direction, limit=math.inf, transparent=(), minimum=.001,
            *, world_count=0, materials=(), skip_mask=0, target=None):
    """Two-sided ray against the actual packed fixture, world triangles first."""
    best = None
    for i in range(len(mesh) // (3 * VERTEX.size)):
        a, b, c = [VERTEX.unpack_from(mesh, (3 * i + j) * VERTEX.size) for j in range(3)]
        if materials and i < world_count and i != target and MATERIAL.unpack(materials[a[5]])[-3] & 0x4000:
            continue
        if skip_mask and i >= world_count and i != target:
            if MATERIAL.unpack(materials[a[5]])[-4] & skip_mask:
                continue
        if a[5] in transparent:
            continue
        edge1 = sub(b[:3], a[:3])
        edge2 = sub(c[:3], a[:3])
        p = cross(direction, edge2)
        det = dot(edge1, p)
        if abs(det) < 1e-8:
            continue
        rel = sub(origin, a[:3])
        q = cross(rel, edge1)
        u, v = dot(rel, p) / det, dot(direction, q) / det
        t = dot(edge2, q) / det
        if u < 0 or v < 0 or u + v > 1 or not minimum <= t < limit:
            continue
        best = i, u, v, t
        limit = t
    return best


class PathTraceTests(unittest.TestCase):
    @unittest.skipUnless(os.environ.get("QUADRAY_GODOT") and os.environ.get("QUADRAY_LAB"),
                         "External Godot and lab required")
    def test_render_inputs_headless(self):
        names = ("path_camera", "world_atlas", "path_materials", "path_targets", "path_view")
        with tempfile.TemporaryDirectory(dir=prep.external("QUADRAY_LAB"), prefix="view-") as tmp:
            work = Path(tmp)
            (work / "AppData" / "Local").mkdir(parents=True)
            env = dict(os.environ, TEMP=tmp, TMP=tmp, TMPDIR=tmp, USERPROFILE=tmp, HOME=tmp,
                       APPDATA=tmp, LOCALAPPDATA=tmp, XDG_DATA_HOME=tmp, XDG_CONFIG_HOME=tmp,
                       XDG_CACHE_HOME=tmp)
            (work / "project.godot").write_text("config_version=5\n", encoding="ascii")
            for script in (*names, *(name + "_check" for name in names), "path_present", "world_trace",
                           "path_resolve", "path_scene", "motion_pass", "reconstruction_images",
                           "reconstruction_images_check"):
                shutil.copyfile(SOURCE / (script + ".gd"), work / (script + ".gd"))
            for name in names:
                with self.subTest(script=name):
                    log = work / (name + ".log")
                    run = subprocess.run([env["QUADRAY_GODOT"], "--headless", "--disable-crash-handler",
                                          "--path", work, "--script", name + "_check.gd", "--log-file", log],
                                         cwd=work, env=env, capture_output=True, timeout=60)
                    output = log.read_text(encoding="utf-8").splitlines()
                    self.assertEqual(run.returncode, 0)
                    self.assertFalse(any("ERROR:" in line for line in output))
                    self.assertEqual(output.count("QR_" + name.upper() + "_OK"), 1)

    def test_emitter_sampling_contract(self):
        self.assertIn("_source_buffer = emitters", SCENE)
        self.assertIn("_uniform(13, RenderingDevice.UNIFORM_TYPE_STORAGE_BUFFER, sources)", SCENE)
        self.assertIn("binding=13, std430) readonly buffer Emitters", SHADER)
        self.assertIn("visible.id != id", SHADER)
        self.assertNotIn("hit.id < view.counts.x", SHADER)
        self.assertIn("emitter_words[0] + uint(view.planes.z)", SHADER)
        self.assertIn("uint count = emitter_count()", SHADER)
        self.assertIn("0.5 * float(emitter_count()) * abs(dot(edge_cross,direction))", SHADER)
        self.assertIn("planes.x, planes.y, sources.size(),", SCENE)
        self.assertIn("_source_buffer, _source_offset, ids.size(), ids", SCENE)
        self.assertIn("emission *= bsdf_term / (hit.distance*hit.distance + bsdf_term)", SHADER)
        self.assertIn("competing ? pdf * projected : 0.0", SHADER)
        self.assertIn("float scale = projected / (d2 + bsdf_term)", SHADER)
        # Uniform selection, then uniform area. Subdividing an emitter into
        # equal triangles preserves its solid-angle density at the same point.
        for pieces in (1, 2, 1024):
            for cosine in (-1.0, 0.0001, 0.75):
                area = 8.0 / pieces
                distance_sq = 36.0
                projected = pieces * area * abs(cosine)
                light_pdf = distance_sq / projected
                self.assertAlmostEqual(light_pdf, 4.5 / abs(cosine))
                for bsdf_pdf in (0.0, 0.125, 1024.0):
                    scale = projected / (distance_sq + bsdf_pdf * projected)
                    self.assertAlmostEqual(scale * light_pdf + bsdf_pdf * scale, 1.0)

    def test_emitter_radiance_reference(self):
        probe = (SOURCE / "path_check.gd").read_text(encoding="utf-8")
        for size, half_width in (("SMALL", 1), ("LARGE", 8)):
            for prefix, source_x in (("EMITTER", -2), ("FAR", -22)):
                with self.subTest(half_width=half_width, source_x=source_x):
                    match = re.search(rf"const {prefix}_{size}_MEAN := ([0-9.]+)", probe)
                    self.assertIsNotNone(match)
                    expected = float(match[1])
                    # Only midpoint discretization and rounding affect the CPU reference.
                    self.assertAlmostEqual(emitter_mean(half_width, source_x), expected, delta=.001 * expected)

    def test_indirect_radiance_reference(self):
        probe = (SOURCE / "path_check.gd").read_text(encoding="utf-8")
        match = re.search(r"const GI_REFERENCE := Vector3\(([^)]+)\)", probe)
        self.assertIsNotNone(match)
        expected = tuple(map(float, match[1].split(",")))
        grids = [indirect_mean(cells) for cells in (32, 64, 128)]
        for channel, reference, (coarse, medium, fine) in zip("RGB", expected, zip(*grids), strict=True):
            with self.subTest(channel=channel):
                # Halving the midpoint spacing quarters the leading error.
                self.assertAlmostEqual((coarse - medium) / (medium - fine), 4, delta=.01)
                extrapolated = fine + (fine - medium) / 3
                self.assertAlmostEqual(extrapolated, reference, delta=1e-9)

    def test_packed_records_and_full_width_sequence(self):
        for name, fmt in (("VERTEX", VERTEX), ("MATERIAL", MATERIAL), ("LIGHT", LIGHT)):
            self.assertIn(f"const {name}_BYTES := {fmt.size}", SCENE)
        camera = CAMERA.pack(*EYE, *FORWARD, *LEFT, *UP, 1.5, .75)
        self.assertEqual(len(camera), 56)
        self.assertEqual(unpack_from("<2f", camera, 48), (1.5, .75))
        material = MATERIAL.pack(1, .5, .5, .25, 1, 2, 3, .75, 4, 5, 6, 7)
        self.assertEqual(unpack_from("<4I", material, 32), (4, 5, 6, 7))
        self.assertEqual(unpack_from("<f", material, 28), (.75,))
        frame = (1 << 62) + 99
        view = VIEW.pack(*EYE, 1.5, *FORWARD, .75, *LEFT, -.5, *UP, .25,
                         .1, .2, .3, 0, 2, 1, frame, 1, 32, 0, 0, 1, 0, 0, 0)
        self.assertEqual(len(view), 128)
        self.assertEqual(unpack_from("<4I", view, 112), (1, 0, 0, 0))
        self.assertRegex(SHADER, r"vec4 planes;.*\s+uvec4 groups;")
        self.assertIn("sources.size(), sun_count]).to_byte_array())\n"
                      "    pc.append_array(PackedInt32Array([dynamic_count, int(range_lights), int(raster_sky),\n"
                      "            int(skip_mirror_guide)]).to_byte_array())", SCENE)
        self.assertRegex(SHADER, r"if \(REFLECTION_DEPTH > 0 && \(s.mirror \|\| view.groups.w == 0u\) &&\s+"
                                 r"!s.absorber && dot\(reflection,s.geometric\) > 0.0\)")
        self.assertEqual(unpack_from("<2f", view, 96), (1, 32))
        self.assertEqual(unpack_from("<4I", view, 80), (2, 1, 99, 1 << 30))
        self.assertIn("pc.encode_u64(88,frame_id)", SCENE)
        self.assertIn("view.counts.w", SHADER)

    def test_layer_uv_binding(self):
        self.assertIn("LIMIT_MAX_STORAGE_BUFFERS_PER_SHADER_STAGE) >= 6", SCENE)
        self.assertIn(f"const UV_BYTES := {LAYER_UV.size}", SCENE)
        self.assertIn("_uv_buffer = transforms", SCENE)
        bindings = " ".join(SCENE.split())
        self.assertIn("_bind_outputs(group, _surfaces, _atlas, _uv_buffer, "
                      "moving_vertices, _source_buffer, _tlas)", bindings)
        self.assertIn("_bind_outputs(images, surfaces, atlas, transforms, "
                      "moving_vertices, _source_buffer, _tlas)", bindings)
        self.assertIn("_bind_outputs(images, _surfaces, _atlas, _uv_buffer, vertices, sources, next[3])", bindings)
        self.assertIn("_uniform(14, RenderingDevice.UNIFORM_TYPE_STORAGE_BUFFER, transforms)", SCENE)
        self.assertIn("if not _update_uv(time_ms): return false", SCENE)
        self.assertIn("binding=14, std430) readonly buffer Transforms { LayerUV transforms[];", SHADER)

    def test_layer_uv_shared_sampling(self):
        self.assertIn("vec2 whole = floor(spatial) + phase", SHADER)
        self.assertIn("sin(slot * (2.0 * PI / 1023.0))", SHADER)
        color = SHADER.split("vec4 surface_color(")[1].split("struct Hit")[0]
        transform = color.index("if (layered || (m.rect.y & 0x40000000u) != 0u)")
        self.assertLess(transform, color.index("transforms[a.material]"))
        self.assertLess(color.index("transforms[a.material]"), color.index("if (layered)"))
        self.assertLess(color.index("if (layered)"), color.index("atlas_layer(st,m.rect >> 16u,"))
        self.assertIn("uv.wave.w != 0.0", color)
        self.assertIn("delta - floorf(delta)", SCENE)
        self.assertIn("vec2 scroll = uv.scroll_scale.xy", color)
        for axis, vertex in zip("xyz", "abc"):
            self.assertIn(f"w.{axis} * background_uv({vertex},uv,scroll,phase)", color)
        self.assertIn("atlas_layer(base,m.rect,", color)
        self.assertIn("atlas_layer(st,m.rect >> 16u,", color)
        self.assertIn("surface_color(a,b,c,visible.weights,m).rgb", SHADER)
        self.assertIn("vec3 color = surface_color(a,b,c,w,m).rgb", SHADER)
        self.assertIn("imageStore(diffuse, p, vec4(diffuse_color(s)*(1.0-f0),filterable))", SHADER)

    def test_layer_uv_negative_time_and_vertex_interpolation(self):
        vertices = [(0, 0, 0, .125, .375), (128, 0, 128, .625, .125), (0, -256, 0, .875, .625)]
        weights = (.5, .25, .25)
        seconds = .75
        record = LAYER_UV.pack(.5, -.25, .5, 1.5, .25, 1279 / 2048, .5, 2)
        cover, base = layer_coordinates(vertices, weights, record, seconds)
        self.assertEqual(cover, (.4375, .375))
        self.assertEqual(layer_coordinates(vertices, weights, bytes(LAYER_UV.size), seconds), (cover, cover))
        # At -1.25 seconds, scroll wraps to (.375, .3125). Phase is -0.5
        # table slots. Only B.s (255.5) and C.t (-256.5) contribute a wave.
        self.assertAlmostEqual(base[0], .40625 + .03125 * math.sin(math.tau * 255 / 1023))
        self.assertAlmostEqual(base[1], 1.03125 + .09375 * math.sin(math.tau * 768 / 1023))

    def test_layer_wrap_before_float_rounding(self):
        vertices = [(0, 0, 0, .25, .75)] * 3
        record = LAYER_UV.pack(-.1, 0, .5, 1, 0, 0, 0, 0)
        cover, base = layer_coordinates(vertices, (.5, .25, .25), record, 10.0)
        self.assertEqual(cover, (.25, .75))
        self.assertAlmostEqual(base[0], .625)
        self.assertEqual(base[1], .75)

    def test_primary_clips_forward_distance_only(self):
        mesh = square(.9, 0, 0, 2) + square(8, 0, 0, 10)
        direction = ray(56, 32)
        scale_z = dot(direction, FORWARD)
        self.assertLess(nearest(mesh, EYE, direction)[0], 2)
        hit = nearest(mesh, EYE, direction, 9 / scale_z, minimum=1 / scale_z)
        self.assertAlmostEqual(hit[3] * scale_z, 8)
        self.assertIsNone(nearest(mesh, EYE, direction, 7 / scale_z, minimum=1 / scale_z))
        self.assertIn("vec2 bounds = view.planes.xy / dot(ray,view.forward_tan_y.xyz);", SHADER)

    def test_output_order_format_and_every_miss(self):
        expected = [("rgba16f", "radiance"), ("r32f", "depth"), ("rgba16f", "normals"),
                    ("rgba16f", "diffuse"), ("rgba16f", "specular"), ("r32f", "hit_distance"),
                    ("rgba32ui", "primary")]
        outputs = re.findall(r"binding=(\d+), (\w+)\) uniform writeonly u?image2D (\w+);", SHADER)
        extra = ("diffuse_light", "specular_light", "emission_light")
        self.assertEqual(outputs, [(str(i), fmt, name) for i, (fmt, name) in enumerate(expected, 6)]
                         + [(str(i), "rgba16f", name) for i, name in enumerate(extra, 15)])
        allocation = SCENE.split("func _make_outputs(")[1].split("func _use_outputs(")[0]
        kinds = {"rgba16f": "HDR", "r32f": "SCALAR", "rgba32ui": "IDS"}
        self.assertIn("var formats := [" + ", ".join(kinds[fmt] for fmt, _ in expected) + "]", allocation)
        self.assertIn("var image := _output(size, format_id)", allocation)
        self.assertIn("group.append(image)", allocation)
        self.assertIn("_uniform(uniforms.size(), RenderingDevice.UNIFORM_TYPE_IMAGE, image)", allocation)
        assigned = SCENE.split("func _use_outputs(")[1].split("func resize_outputs(")[0]
        for index, (_, name) in enumerate(expected):
            self.assertIn(f"{name} = group[{index}]", assigned)
        self.assertIn("if _split_lighting: formats.append_array([HDR, HDR, HDR])", allocation)
        self.assertIn("for format_id in formats:", allocation)
        self.assertIn("_bindings = group[-1]", assigned)
        for index, name in enumerate(extra, len(expected)):
            self.assertIn(f"{name} = group[{index}] if _split_lighting else RID()", assigned)
            self.assertIn("imageStore(" + name, SHADER.split("void main()")[1])
        miss = SHADER.split("void sky_guides")[1].split("void main")[0]
        for _, name in expected:
            if name != "radiance":
                self.assertIn("imageStore(" + name, miss)
        self.assertIn("uvec4(SKY,0u,0u,0u)", miss)
        self.assertIn("floatBitsToUint(hit.weights.yz)", SHADER)

    def test_jitter_axis_depth_and_dynamic_hit_reconstruction(self):
        self.assertEqual(ray(32, 32, (.5, .5)), FORWARD)
        direction = ray(35, 38, (-.25, .375))
        self.assertLess(direction[1], 0)
        self.assertLess(direction[2], 0)
        world = square(8, 0, 0, 10)
        mesh = world + square(4, 0, 0, 2)
        i, u, v, t = nearest(mesh, EYE, direction)
        self.assertIn(i, (2, 3))
        self.assertGreater(t, 4)
        self.assertAlmostEqual(t * dot(direction, FORWARD), 4)
        position = EYE
        for j, w in enumerate((1 - u - v, u, v)):
            vertex = VERTEX.unpack_from(mesh, (3 * i + j) * VERTEX.size)[:3]
            position = add(position, scale(vertex, w))
        for actual, expected in zip(position, scale(direction, t)):
            self.assertAlmostEqual(actual, expected)
        self.assertIn("vec2(p)+0.5-jitter", SHADER)
        self.assertIn("hit.distance * dot(ray,view.forward_tan_y.xyz)", SHADER)
        self.assertIn("_instance(_moving_blas,world_count)", SCENE)

    def test_off_camera_moving_shadow_and_alpha_cutout(self):
        world = square(8, 0, 0, 10)
        blocker = square(-2, 4, 0, 1, material=1)
        light = LIGHT.pack(-12, 8, 0, 0, 256, 256, 256, 0)
        origin = (8 - 1/64, 0, 0)
        delta = sub(LIGHT.unpack(light)[:3], origin)
        direction = unit(delta)
        distance = math.sqrt(dot(delta, delta))
        self.assertIsNone(nearest(blocker, EYE, FORWARD))
        self.assertIsNone(nearest(world, origin, direction, distance))
        self.assertIsNotNone(nearest(world + blocker, origin, direction, distance))
        self.assertIsNone(nearest(world + blocker, origin, direction, distance, transparent=(1,)))
        self.assertIsNone(nearest(world + square(-22, 12, 0, 1), origin, direction, distance))
        self.assertIn("geometry.flags = 0", SCENE)
        self.assertLess(SHADER.index("color.a < m.tint_cutoff.a"), SHADER.index("rayQueryConfirmIntersectionEXT"))
        self.assertIn("distance_to_light-BIAS, skip_mask, SKY, true", SHADER)

    def test_inverse_cutout_complements_ge_after_filtered_vertex_tint(self):
        query = SHADER.split("Hit trace_scene(")[1].split("struct Surface")[0]
        compare = "m.tint_cutoff.a < 0.0 ? color.a >= 0.5 : color.a < m.tint_cutoff.a"
        self.assertLess(query.index("vec4 color = surface_color("), query.index(compare))
        self.assertLess(query.index(compare), query.index("rayQueryConfirmIntersectionEXT"))
        self.assertIn("return color * (a.tint*w.x + b.tint*w.y + c.tint*w.z)", SHADER)
        self.assertIn("atlas_layer(base,m.rect,(m.rect.z & 0x80000000u) != 0u,m.tint_cutoff.a > 0.0)", SHADER)
        # Match the GPU fixture's straight red/white gradient and central ray.
        # The raster probe uses the same product on the third sample.
        for alpha, left, right, lt in ((0, 255, 255, True), (.5, 255, 255, False),
                                      (180/255, 181, 181, False), (.75, 128, 192, True)):
            filtered = alpha * (left + right) / (2 * 255)
            self.assertEqual(filtered < .5, lt)
            self.assertEqual(filtered >= .5, not lt)
        self.assertLess(180/255 * 181/255, 128/255)

    def test_only_selected_eye_light_ignores_camera_hidden_blockers(self):
        selection = SHADER.split("float choose_light(")[1].split("vec3 light_group(")[0]
        group = SHADER.split("vec3 light_group(")[1].split("vec3 direct_light(")[0]
        self.assertIn("out uint selected_index", selection)
        self.assertIn("Light candidate = lights[first+slot];", selection)
        self.assertRegex(selection, r"selected = candidate;\s+selected_index = first\+slot;")
        self.assertIn("choose_light(s,origin,base,count,key,source,selected_index)", group)
        self.assertIn("uint skip_mask = NO_SHADOW;", group)
        self.assertIn("if (selected_index + 1u == uint(view.sky.w)) skip_mask |= CAMERA_HIDDEN;", group)
        self.assertIn("var eye_end := lights.size() - sun_count * LIGHT_BYTES", SCENE)
        self.assertIn("pc.encode_float(76, float(eye_end / LIGHT_BYTES))", SCENE)
        # Two lights may be colocated. Only the tagged index sees through the
        # local actor. A real blocker still blocks both lights.
        origin = (8, .25, 0)
        direction = (-1, 0, 0)
        actor = square(2, 0, 0, 2, material=1)
        wall = square(4, 0, 0, 2)
        materials = [MATERIAL.pack(1, 1, 1, 0, 0, 0, 0, .7, x, 0, 1, 1) for x in (0, 1 << 30)]
        # With 32 dynamic points, one map point, the eye and a final sun,
        # only absolute index 33 (the penultimate record) gets the exception.
        for eye, selected, lit in ((0, 0, False), (1, 0, True), (2, 0, False), (2, 1, True),
                                   (34, 1, False), (34, 32, False), (34, 33, True), (34, 34, False)):
            mask = 1 << 31
            if selected + 1 == eye:
                mask |= 1 << 30
            options = dict(limit=8 - 1/64, materials=materials, skip_mask=mask)
            self.assertEqual(nearest(actor, origin, direction, **options) is None, lit)
            self.assertIsNotNone(nearest(wall + actor, origin, direction, world_count=2, **options))

    def test_dynamic_visibility_masks_by_ray(self):
        hidden, unshadowed = 1 << 30, 1 << 31
        self.assertIn("const uint CAMERA_HIDDEN = 0x40000000u;", SHADER)
        self.assertIn("const uint NO_SHADOW = 0x80000000u;", SHADER)
        query = SHADER.split("Hit trace_scene(")[1].split("struct Surface")[0]
        self.assertIn("any_hit ? gl_RayFlagsTerminateOnFirstHitEXT : gl_RayFlagsNoneEXT", query)
        self.assertLess(query.index("id >= view.counts.x && id != target && (m.rect.x & skip_mask) != 0u"),
                        query.index("if (m.tint_cutoff.a != 0.0)"))
        self.assertIn("bounds.x, bounds.y, CAMERA_HIDDEN, SKY, false", SHADER)
        self.assertIn("trace_scene(origin, ray, 0.001, MAX_DISTANCE, 0u, SKY, false)", SHADER)
        self.assertIn("trace_scene(origin, reflection, 0.001, MAX_DISTANCE, 0u, SKY, false)", SHADER)
        # A moving square in front of a static wall. Sample off the diagonal
        # so each hit has a unique triangle ID. Preserve the atlas offset.
        mesh = square(8, 0, 0, 2) + square(4, 0, 0, 2, material=1)
        for flags, camera, shadow in ((0, 2, 2), (hidden, 0, 2), (unshadowed, 2, 0),
                                      (hidden | unshadowed, 0, 0)):
            records = [MATERIAL.pack(1, 1, 1, 0, 0, 0, 0, .7, x, 0, 1, 1)
                       for x in (0, flags | 9)]
            self.assertEqual(MATERIAL.unpack(records[1])[-4] & 0x3fff, 9)
            for mask, expected in ((hidden, camera), (unshadowed, shadow), (0, 2)):
                with self.subTest(flags=flags, mask=mask):
                    hit = nearest(mesh, (0, .25, 0), FORWARD, world_count=2, materials=records, skip_mask=mask)
                    self.assertEqual(hit[0], expected)

    def test_no_shadow_target_is_per_face_and_still_alpha_tested(self):
        direct = SHADER.split("vec3 direct_emitter(")[1].split("vec3 direct_sun(")[0]
        self.assertIn("trace_scene(origin, wi, 0.001, MAX_DISTANCE, NO_SHADOW, id, false)", direct)
        # A closer face uses the target's material. Only the sampled ID may
        # survive the mask. A separate solid blocker still wins regardless of order.
        materials = [MATERIAL.pack(1, 1, 1, .5, 1, 0, 0, .7, 0xc0000000, 0, 1, 1),
                     MATERIAL.pack(1, 1, 1, 0, 0, 0, 0, .7, 0, 0, 1, 1)]
        emitters = square(6, 0, 0, 2) + square(4, 0, 0, 2)
        blocker = square(5, 0, 0, 2, material=1)
        options = dict(materials=materials, skip_mask=1 << 31, target=0)
        origin = (0, .25, 0)
        self.assertEqual(nearest(emitters, origin, FORWARD, **options)[0], 0)
        self.assertIsNone(nearest(emitters, origin, FORWARD, transparent=(0,), **options))
        self.assertEqual(nearest(emitters + blocker, origin, FORWARD, **options)[0], 4)
        self.assertEqual(nearest(blocker + emitters, origin, FORWARD, world_count=2,
                                 materials=materials, skip_mask=1 << 31, target=2)[0], 0)
        self.assertIsNone(nearest(emitters, origin, FORWARD, materials=materials, skip_mask=1 << 31))

    def test_additive_sampling_uses_quantized_mass(self):
        self.assertIn("uint ticket = random_word() >> 8;", SHADER)
        self.assertIn("16777216.0 / float(last-first)", SHADER)
        self.assertIn("id = emitter_words[2u + 2u*extra + word % count];", SHADER)
        self.assertIn("0.5 * inverse_probability * abs(dot(cross(ab,ac),wi))", SHADER)
        # Exact ticket counts keep even extremely weak sources reachable.
        tickets = 1 << 24
        for powers in ((0, 0, 0), (1, 3), (0, 1e15, 1e-8, 0, 1)):
            total, count = sum(powers), len(powers)
            bounds = [0]
            for i in range(1, count + 1):
                share = sum(powers[:i]) / total if total else i / count
                bounds.append(round(tickets * (7 * share + i / count) / 8))
            self.assertEqual(bounds[-1], tickets)
            estimate = 0.0
            for i, power in enumerate(powers):
                width = bounds[i + 1] - bounds[i]
                self.assertGreater(width, 0)
                estimate += (width / tickets) * (power * tickets / width)
            self.assertAlmostEqual(estimate / max(total, 1), total / max(total, 1))

    def test_additive_light_is_visible_only_to_its_own_area_sample(self):
        self.assertIn("const uint LIGHT_ONLY = 0x4000u;", SHADER)
        self.assertIn("if (id != target && (m.rect.y & LIGHT_ONLY) != 0u) continue;", SHADER)
        # Reuse the same tile at two distances. The nearer additive face
        # neither hides a farther emitter nor replaces the wall behind both.
        materials = [MATERIAL.pack(1, 1, 1, 0, 1, .5, 0, .7, 0, 0x4002, 1, 1),
                     MATERIAL.pack(1, 1, 1, 0, 0, 0, 0, .7, 0, 0, 1, 1)]
        layers = square(6, 0, 0, 2) + square(4, 0, 0, 2)
        wall = square(8, 0, 0, 2, material=1)
        blocker = square(5, 0, 0, 2, material=1)
        options = dict(world_count=6, materials=materials)
        origin = (0, .25, 0)
        self.assertIsNone(nearest(layers, origin, FORWARD, **options))
        self.assertEqual(nearest(layers + wall, origin, FORWARD, **options)[0], 4)
        for mask in (0, 1 << 30, 1 << 31):
            self.assertIsNone(nearest(layers, origin, FORWARD, skip_mask=mask, **options))
            for target in (0, 2):
                ray = dict(options, target=target, skip_mask=mask)
                self.assertEqual(nearest(layers + wall, origin, FORWARD, **ray)[0], target)
                self.assertEqual(nearest(layers + blocker, origin, FORWARD, **ray)[0], 4 if target == 0 else 2)

    def test_emitter_balance_requires_a_competing_bsdf_path(self):
        query = SHADER.split("Hit trace_scene(")[1].split("struct Surface")[0]
        direct = SHADER.split("vec3 direct_emitter(")[1].split("vec3 direct_sun(")[0]
        self.assertEqual(direct.count("trace_scene("), 1)
        self.assertIn("float first_skipped = limit;", query)
        self.assertIn("if (skipped && target == SKY) continue;", query)
        distance = query.index("first_skipped = min(first_skipped, rayQueryGetIntersectionTEXT(query, false))")
        self.assertLess(query.index("color.a < m.tint_cutoff.a"), distance)
        self.assertLess(distance, query.index("rayQueryConfirmIntersectionEXT"))
        self.assertIn("competing = continuation && (m.rect.y & LIGHT_ONLY) == 0u && "
                      "visible.first_skipped >= visible.distance", " ".join(direct.split()))
        # Independently trace both sampling strategies. The direct sample
        # must account for all radiance if a BSDF ray cannot reach the emitter.
        origin = (0, .25, 0)
        emitter = square(6, 0, 0, 2)
        materials = [MATERIAL.pack(1, 1, 1, 0, 1, 0, 0, .7, 0, 0, 1, 1),
                     MATERIAL.pack(1, 1, 1, .5, 0, 0, 0, .7, 1 << 31, 0, 1, 1)]
        for positions, cutout, expected in (((4,), (), 1), ((4, 7), (), 1), ((7, 4), (), 1),
                                             ((7,), (), .75), ((4,), (1,), .75), ((), (), .75)):
            with self.subTest(positions=positions, cutout=cutout):
                mesh = emitter + b"".join(square(x, 0, 0, 2, material=1) for x in positions)
                visible = nearest(mesh, origin, FORWARD, transparent=cutout, world_count=2,
                                  materials=materials, skip_mask=1 << 31, target=0)
                self.assertEqual(visible[0], 0)
                bsdf = nearest(mesh, origin, FORWARD, transparent=cutout)
                light_pdf = visible[3] ** 2 / 16  # Two triangles of area eight at normal incidence.
                bsdf_pdf = .75 if bsdf[0] == visible[0] else 0
                self.assertAlmostEqual(light_pdf / (light_pdf + bsdf_pdf), expected)

    def test_sun_is_separate_from_local_sampling_at_every_bounce(self):
        self.assertIn("pc.encode_u32(84,lights.size()/LIGHT_BYTES - sun_count)", SCENE)
        self.assertIn("planes.x, planes.y, sources.size(), sun_count", SCENE)
        direct = SHADER.split("vec3 direct_sun(")[1].split("void write_guides(")[0]
        self.assertIn("uint count = view.counts.y;", SHADER)
        self.assertIn("Light sun = lights[view.counts.y];", direct)
        self.assertIn("vec3 wi = sun.center_radius.xyz;", direct)
        self.assertIn("vec3 bsdf = scatter(s,wo,wi,pdf,spec);", direct)
        self.assertIn("return bsdf * sun.intensity.rgb;", direct)
        self.assertNotRegex(direct, r"choose_light|random|falloff|previous_pdf")
        loop = SHADER.split("for (int bounce =")[1].rsplit("if (!continuation) break;", 1)[0]
        sun = loop.split("if (DIRECT_SAMPLES > 0 && view.planes.w == 1.0) {")[1]
        self.assertIn("vec3 sun = direct_sun(s,origin,wo,spec);", sun)
        self.assertIn("result += throughput * sun;", sun)
        self.assertIn("trace_scene(origin, wi, 0.001, MAX_DISTANCE, NO_SHADOW, SKY, false)", direct)
        self.assertIn("if (!sky_aperture(visible.id)) return vec3(0.0);", direct)

    def test_sun_requires_nearest_accepted_sky_face(self):
        flag = 1 << 31
        # A clamped tile alone does not make a surface sky.
        materials = [MATERIAL.pack(1, 1, 1, 0, 0, 0, 0, .7, 0, 0, flag | 3, h)
                     for h in (5, flag | 5)]
        aperture = square(-12, 0, 0, 4, material=1)
        wall = square(-2, 0, 0, 2)
        origin = (8 - 1/64, .25, 0)
        direction = (-1, 0, 0)
        cases = {
            "miss": (b"", (), False),
            "open": (aperture, (), True),
            "blocked": (aperture + wall, (), False),
            "reordered": (wall + aperture, (), False),
            "cutout": (aperture + wall, (0,), True),
            "cutout without sky": (wall, (0,), False),
            "behind": (square(-22, 0, 0, 2) + aperture, (), True),
        }
        for case, (mesh, cutout, lit) in cases.items():
            hit = nearest(mesh, origin, direction, transparent=cutout)
            visible = False
            if hit is not None:
                index = VERTEX.unpack_from(mesh, hit[0] * 3 * VERTEX.size)[5]
                width, height = MATERIAL.unpack(materials[index])[-2:]
                self.assertEqual((width & (flag - 1), height & (flag - 1)), (3, 5))
                visible = bool(height & flag)
            self.assertEqual(visible, lit, case)
        self.assertIn("if (id == SKY) return false;", SHADER)
        self.assertIn("materials[material].rect.w & 0x80000000u", SHADER)
        self.assertLess(SHADER.index("packed_rect & 0x3fffu"), SHADER.index("vec2(r.zw)"))
        self.assertRegex(SHADER, r"if \(hit.id == SKY \|\| sky_aperture\(hit.id\)\) \{\s+"
                                 r"sky_guides\(p\);")
        self.assertIn("result = view.groups.z != 0u ? vec3(0.0) : view.sky.rgb;", SHADER)
        self.assertIn("result += throughput * view.sky.rgb;", SHADER.split("void main()")[0])
        self.assertIn("if (view.groups.w == 0u && !sky_aperture(reflected.id)) length_spec = reflected.distance;", SHADER)

    def test_path_sampling_keeps_single_guides_and_linear_average(self):
        main = SHADER.split("void main()")[1]
        self.assertEqual(main.count("write_guides("), 1)
        self.assertLess(main.index("write_guides("), main.index("path < PATH_SAMPLES"))
        self.assertIn("layout(constant_id = 1) const int PATH_SAMPLES = 1;", SHADER)
        self.assertIn("seed = scramble(key ^ (uint(path) << 30))", main)
        self.assertLess(main.index("result /= float(PATH_SAMPLES)"), main.index("clamp(result"))
        self.assertIn("path_samples not in [1, 2, 4]", SCENE)
        self.assertIn("samples.constant_id = 1", SCENE)
        self.assertIn("samples.value = path_samples", SCENE)
        self.assertIn("compute_pipeline_create(shader, [limit, samples, reflections, shadows, gi, effects, emission, direct])", SCENE)

    def test_effects_specializations(self):
        for slot, name, setting, default in [(2, "reflections", "reflection_depth", 4),
                                            (3, "shadows", "shadow_samples", 1),
                                            (4, "gi", "gi_depth", 3),
                                            (5, "effects", "dynamic_samples", 1),
                                            (6, "emission", "emissive_samples", 1),
                                            (7, "direct", "direct_samples", 1)]:
            self.assertIn(f"{setting}: int = {default}", SCENE)
            self.assertIn(f"layout(constant_id = {slot}) const int {setting.upper()} = {default};", SHADER)
            self.assertIn(f"{name}.constant_id = {slot}", SCENE)
            self.assertIn(f"{name}.value = {setting}", SCENE)
        self.assertIn("reflection_depth < 0 or reflection_depth > 4", SCENE)
        self.assertIn("shadow_samples not in [0, 1, 2, 4]", SCENE)
        self.assertIn("gi_depth < 0 or gi_depth > 3", SCENE)
        self.assertIn("dynamic_samples not in [0, 1, 2, 4]", SCENE)
        self.assertIn("emissive_samples not in [0, 1, 2, 4]", SCENE)
        self.assertIn("direct_samples not in [0, 1, 2, 4]", SCENE)
        self.assertIn("reflection_depth,shadow_samples,gi_depth,dynamic_samples,emissive_samples,direct_samples):", SCENE)

    def test_emissive_samples_preserve_other_draws_and_visible_sources(self):
        path = SHADER.split("vec3 trace_path(")[1].split("void main()")[0]
        self.assertIn("SHADOW_SAMPLES > 0 && EMISSIVE_SAMPLES > 0", path)
        self.assertIn("if (EMISSIVE_SAMPLES == 0 && !camera_chain) s.emission = vec3(0.0);", path)
        self.assertLess(path.index("camera_chain = false;"), path.index("sample_direction("))
        self.assertLess(path.index("direct_light("), path.index("uint area_start = seed;"))
        inner, rest = path.split("for (int j = 0; j < samples; ++j)")[1].split("seed = area_resume;")
        self.assertEqual(inner.count("direct_emitter("), 2)
        self.assertEqual(inner.count(" direct += area / float(samples)"), 2)
        self.assertEqual(inner.count("primary_gloss += spec / float(samples)"), 2)
        self.assertIn("if (j == 0) area_resume = seed;", inner)
        self.assertIn("if (i == 0) resume = seed;", rest)
        self.assertIn("direct_sun(", rest)
        # Repeated light estimates compete with one BSDF continuation.
        # Averaging the light terms must leave their combined weights at unity.
        for light, bsdf in ((1.0, 2.0), (0.25, 16.0), (1e-5, 0.001)):
            for draws in (1, 2, 4):
                weights = [light / (light + bsdf) / draws] * draws
                self.assertAlmostEqual(sum(weights) + bsdf / (light + bsdf), 1.0)


    def test_diffuse_cap_keeps_direct_light_mirrors_and_glossy_paths(self):
        path = SHADER.split("vec3 trace_path(")[1].split("void main()")[0]
        self.assertIn("int reflections = primary_mirror ? 1 : 0;", path)
        self.assertIn("int diffuse_events = 0;", path)
        self.assertIn("bool matte = diffuse_events < GI_DEPTH && s.metallic < 1.0;", path)
        self.assertIn("bool continuation = remaining > 0 && (glossy || matte);", path)
        mirror = path.split("if (s.mirror) {")[1].split("continue;")[0]
        self.assertIn("++reflections;", mirror)
        self.assertNotIn("diffuse_events", mirror)
        stop = path.index("if (!continuation) break;")
        for sample in ("direct_light(", "direct_emitter(", "direct_sun("):
            self.assertLess(path.index(sample), stop)
        self.assertLess(stop, path.index("sample_direction("))
        self.assertIn("continuation && glossy && (matte || s.metallic == 1.0) "
                      "&& SHADOW_SAMPLES > 0 && EMISSIVE_SAMPLES > 0", " ".join(path.split()))
        self.assertIn("if (!emitter_mis) s.emission = vec3(0.0);", path)
        self.assertIn("(random01() < SPECULAR_CHANCE || !matte) && glossy", SHADER)
        self.assertIn("else if (!matte) lobe = GGX_ONLY;", path)
        self.assertIn("pdf = lobe == GGX_ONLY ? ggx_pdf : SPECULAR_CHANCE*ggx_pdf;", SHADER)
        self.assertIn("REFLECTION_DEPTH - reflections < remaining || GI_DEPTH - diffuse_events < remaining", path)
        self.assertIn("if (specular_draw) ++reflections; else ++diffuse_events;", " ".join(path.split()))

    def test_independent_lobe_budgets_preserve_energy(self):
        # A one-direction cavity receives unit direct light at each vertex.
        # Compare the estimator over all draws with the sum of legal paths.
        matte, glossy = .61, .09
        chance = float(re.search(r"SPECULAR_CHANCE = ([0-9.]+)", SHADER)[1])

        def estimate(left, gi, reflections):
            if not left or not (gi or reflections):
                return 1.0
            if not gi:
                return 1 + glossy * estimate(left - 1, gi, reflections - 1)
            if not reflections:
                return 1 + matte * estimate(left - 1, gi - 1, reflections)
            mixed = min(gi, reflections) >= left
            d = matte + glossy if mixed else matte / (1 - chance)
            g = matte + glossy if mixed else glossy / chance
            return (1 + (1 - chance) * d * estimate(left - 1, gi - 1, reflections)
                    + chance * g * estimate(left - 1, gi, reflections - 1))

        for left in range(4):
            for gi in range(4):
                for reflections in range(5):
                    expected = sum(math.comb(d + g, d) * matte**d * glossy**g
                                   for d in range(gi + 1) for g in range(reflections + 1)
                                   if d + g <= left)
                    self.assertAlmostEqual(estimate(left, gi, reflections), expected,
                                           msg=(left, gi, reflections))

    def test_extra_draws_leave_continuation_stream_intact(self):
        path, main = SHADER.split("vec3 trace_path(")[1].split("void main()")
        self.assertIn("trace_path(s,origin,ray,hit.id >= view.counts.x,primary_mirror,lighting)", main)
        self.assertIn("moving_primary && bounce == 0 ? 4 / PATH_SAMPLES : 1", path)
        self.assertIn("if (i != 0) seed = scramble(start ^", path)
        self.assertLess(path.index("direct_emitter("), path.index("if (i == 0) resume = seed"))
        self.assertLess(path.index("seed = resume"), path.index("sample_direction("))
        self.assertIn("result += direct / float(draws)", path)

    def test_sun_normal_incidence_reference(self):
        # White receiver under black sky. At normal incidence the Smith factors
        # are one, Fresnel is F0 and GGX has peak 1 / (pi * roughness^4).
        f0, roughness = .04, .7
        brdf = ((1 - f0) + f0 / (4 * roughness**4)) / math.pi
        expected = scale((1, 0, 0), brdf)
        probe = (SOURCE / "path_check.gd").read_text(encoding="utf-8")
        value = re.search(r"const SUN_RED := ([0-9.]+)", probe)
        self.assertIsNotNone(value)
        self.assertAlmostEqual(float(value[1]), expected[0], delta=1e-8)
        self.assertEqual(expected[1:], (0, 0))

    def test_rough_texel_reflections_and_guides(self):
        self.assertIn("float luminance = dot(s.color,vec3(0.2126,0.7152,0.0722));", SHADER)
        self.assertIn("mix(1.0,smoothstep(0.0,0.18,luminance),s.roughness)", SHADER)
        self.assertIn("gloss = specular_visibility(s)*f*d*g/(4.0*nv);", SHADER)
        self.assertIn("return (1.0-f)*diffuse_color(s)*(nl/PI) + gloss;", SHADER)
        self.assertIn("s.absorber ? vec3(0.0) : specular_visibility(s)*f0", SHADER)

        luma = (.2126, .7152, .0722)

        def visibility(color, roughness):
            x = min(dot(color, luma) / .18, 1)
            return 1 - roughness * (1 - x*x*(3 - 2*x))

        # Preserve calibrated neutral panels, saturated red and the GI reflector.
        for color in [(1, 1, 1), (.18,)*3, (1, 0, 0), (1, .25, .05)]:
            for roughness in (0, .7, 1):
                self.assertAlmostEqual(visibility(color, roughness), 1)
        self.assertEqual(visibility((0, 0, 0), 0), 1)

        # White irradiance 2 at normal incidence. Compare a rough dark red
        # texel at fixed exposure using the presenter's display curve.
        def display(color, weight):
            linear = [2 * (.96*c + weight * .01/.7**4) / math.pi for c in color]
            return [255 * (1.055 * (x/(1+x))**(1/2.4) - .055) for x in linear]

        red = (.14, .024, .007)
        before = display(red, 1)
        after = display(red, visibility(red, .7))
        self.assertLess(dot(after, luma), dot(before, luma))
        self.assertGreater(after[0] - after[2], before[0] - before[2])
        self.assertTrue(all(a > b for a, b in zip(after, display(red, 0))))
        # Dark neutral detail must retain channel equality and increasing output.
        previous = 0
        for i in range(19):
            gray = (i / 100,)*3
            r, g, b = display(gray, visibility(gray, .7))
            self.assertEqual(r, g)
            self.assertEqual(r, b)
            self.assertGreater(r, previous)
            previous = r

    def test_metallic_transport_and_guides(self):
        self.assertIn("texelFetch(atlas, origin + uv, 0);", SHADER)
        self.assertIn("return vec4(m.emission_roughness.a,0.0,0.0,0.0);", SHADER)
        self.assertIn("const uint METALLIC_TILE = 0x4000u;", SHADER)
        self.assertIn("if ((m.rect.w & METALLIC_TILE) == 0u || m.tint_cutoff.a != 0.0) response.g = 0.0;", SHADER)
        self.assertIn("const METALLIC_TILE := 0x4000", SCENE)
        self.assertIn("(height & METALLIC_TILE) and (not (width & ROUGHNESS_TILE) or data.decode_float(p+12) != 0.0)", SCENE)
        atlas = (SOURCE / "world_atlas.gd").read_text(encoding="utf-8")
        self.assertIn("const METALLIC_TILE := 0x4000", atlas)
        self.assertIn("materials.decode_u32(i * 48 + 44) & ~(METALLIC_TILE | NORMAL_TILE)", atlas)
        self.assertIn("if response.has_metallic: h |= METALLIC_TILE", atlas)
        self.assertIn("return mix(vec3(0.04),s.color,s.metallic);", SHADER)
        self.assertIn("return mix(visibility,1.0,s.metallic);", SHADER)
        self.assertIn("return (1.0-s.metallic)*s.color;", SHADER)
        self.assertIn("return (1.0-f)*diffuse_color(s)*pdf;", SHADER)
        self.assertIn("return (1.0-f)*diffuse_color(s)*(nl/PI);", SHADER)
        self.assertIn("scatter(s,wo,wi,s.metallic == 1.0 ? GGX_ONLY : MIXED,pdf,mixture_pdf,gloss)", SHADER)
        self.assertIn("float filterable = s.mirror || s.unlit || s.metallic > 0.0", SHADER)
        self.assertIn("if (s.unlit || s.mirror || s.metallic > 0.0", SHADER)
        self.assertEqual(SHADER.count("vec3 f0 = reflectance(s);"), 2)

        # Unit sky, normal view. Integrate the projected microfacet BRDF
        # over outgoing cosine and azimuth, independently of the GPU sampler.
        probe = (SOURCE / "path_contrast_check.gd").read_text(encoding="utf-8")
        sample = re.search(r"const EXPECTED := Vector3\(([0-9.,]+)\)", probe)
        self.assertIsNotNone(sample)
        expected = tuple(map(float, sample[1].split(",")))
        self.assertEqual(len(expected), 3)
        a2 = (128 / 255)**4
        steps = 4096
        base = tuple(((byte / 255 + .055) / 1.055)**2.4 for byte in (128, 48, 16))
        x = sum(c * w for c, w in zip(base, (.2126, .7152, .0722))) / .18
        self.assertLess(x, 1)
        visibility = 1 - (128 / 255) * (1 - x*x*(3 - 2*x))
        self.assertIn(f"const DIELECTRIC_VISIBILITY := {visibility:.6f}", probe)
        for f0, reference in zip(base, expected):
            total = 0
            for i in range(steps):
                nl = (i + .5) / steps
                nh = math.sqrt((1 + nl) / 2)
                d = a2 / (math.pi * ((a2 - 1) * nh**2 + 1)**2)
                g = 2 * nl / (nl + math.sqrt(a2 + (1 - a2) * nl**2))
                f = f0 + (1 - f0) * (1 - nh)**5
                total += 2 * math.pi * d * g * f / 4
            self.assertAlmostEqual(total / steps, reference, delta=1e-6)

    def test_reflection_and_multiple_bounces_reach_hidden_emitter(self):
        front = square(8, 0, 0, 10)
        emitter = square(-4, 0, 0, 3, material=1)
        mesh = front + emitter
        origin = EYE
        direction = FORWARD
        distances = []
        for normal in [(-1, 0, 0), (1, 0, 0), (-1, 0, 0)]:
            i, _, _, t = nearest(mesh, origin, direction)
            distances.append((i // 2, t))
            origin = add(add(origin, scale(direction, t)), scale(normal, 1/64))
            direction = sub(direction, scale(normal, 2 * dot(direction, normal)))
        self.assertEqual(distances, [(0, 8), (1, 12 - 1/64), (0, 12 - 1/64)])
        self.assertGreaterEqual(int(re.search(r"MAX_BOUNCES = (\d+)", SHADER)[1]), 3)
        self.assertIn("throughput * (s.emission + local)", SHADER)
        self.assertIn("throughput *= weighted / pdf", SHADER)
        self.assertIn("trace_scene(origin, reflection", SHADER)

    def test_sphere_sampling_preserves_irradiance(self):
        # A uniformly bright disk in solid angle integrates to the same
        # on-axis irradiance as a point of equal intensity at its center.
        self.assertIn("falloff *= 2.0 / (1.0+cos_max)", SHADER)
        for radius in (.01, .5, 5, 9.99):
            distance = 10
            intensity = 72
            cos_max = math.sqrt(1 - (radius / distance) ** 2)
            weight = 2 / ((1 + cos_max) * distance ** 2)
            n = 64
            samples = [cos_max + (1 - cos_max) * (i + .5) / n for i in range(n)]
            estimate = sum(samples) * intensity * weight / n
            self.assertAlmostEqual(estimate, intensity / distance ** 2)

    def test_strata_cover_each_light_with_exact_inverse_proposal(self):
        self.assertIn("const MAX_LIGHTS := 4096", SCENE)
        self.assertIn("const uint LIMIT = 8u", SHADER)
        self.assertIn("slot < span-width ? 0.5 : 1.0", SHADER)
        layouts = set()
        for count in range(2, 4097):
            end = 0
            for first, width, span in light_strata(count):
                self.assertEqual(first, end)
                self.assertTrue(0 < width <= span <= 512)
                layouts.add((width, span))
                end += width
            self.assertEqual(end, count)
        for width, span in layouts:
            expected = [0.0] * width
            for raw in range(span):
                slot, mass = fold_slot(raw, width, span)
                expected[slot] += mass / span
            self.assertEqual(expected, [1.0] * width)

    def test_local_light_sampling_budget_and_sphere_support(self):
        selection = SHADER.split("float choose_light(")[1].split("vec3 light_group(")[0]
        group = SHADER.split("vec3 light_group(")[1].split("vec3 direct_light(")[0]
        direct = SHADER.split("vec3 direct_light(")[1].split("uint additive_emitter(")[0]
        self.assertIn("uint count = view.counts.y;", direct)
        self.assertLess(direct.index("if (count == 0u) return vec3(0.0)"),
                        direct.index("uint key = random_word()"))
        self.assertIn("uint moving = view.groups.x;", direct)
        self.assertEqual(direct.count("light_group("), 2)
        self.assertIn("result += light_group(s,origin,wo,moving,count-moving,fixture_key,spec);", direct)
        self.assertLess(direct.index("result /= float(samples)"),
                        direct.index("if (moving == 0u || DYNAMIC_SAMPLES == 0) return result;"))
        self.assertIn("effects += light_group(s,origin,wo,0u,moving,effect_key,spec);", direct)
        self.assertLess(group.index("if (count == 0u) return vec3(0.0)"), group.index("choose_light("))
        self.assertRegex(selection, r"if \(count == 1u\) \{\s+selected = lights\[base\];\s+"
                                    r"selected_index = base;\s+return 1.0;")
        self.assertNotIn("random", re.sub(r"//.*", "", selection))
        self.assertEqual(direct.count("random_word()"), 1)
        disabled = group.split("DIRECT_SAMPLES == 0 && selected_index >= view.groups.x")[1].split("vec3 wi =")[0]
        self.assertIn("(tag & SPOT) == 0u && r > 0.0", disabled)
        self.assertEqual(disabled.count("random_word()"), 2)
        self.assertEqual(group.count("random_word()"), 2)
        self.assertIn("return vec3(0.0);", disabled)
        self.assertNotIn("trace_scene(", disabled)
        self.assertIn("if (i == 0) fixture_resume = seed;", direct)
        self.assertLess(direct.index("seed = fixture_resume;"), direct.index("uint effect_key ="))
        self.assertEqual(group.count("trace_scene("), 1)
        self.assertNotIn("trace_scene(", selection + direct)
        self.assertIn("uint first = base + i*extent/LIMIT;", selection)
        self.assertIn("uint width = base + (i+1u)*extent/LIMIT - first;", selection)
        self.assertIn("strata = min(count,LIMIT)", selection)
        self.assertIn("float weight = mass * light_importance", selection)
        self.assertIn("uniform_slot >= strata && u*total < weight", selection)
        self.assertIn("chosen_weight / total", selection)
        self.assertIn("(1.0 - float(strata)/128.0) * weighted_pdf + 1.0/128.0", selection)
        self.assertIn("chosen_mass / probability", selection)
        self.assertIn("correction*falloff", group)
        # A sphere can illuminate this point despite a center below the horizon.
        self.assertIn("min(dot(s.normal,offset),dot(s.geometric,offset)) + r", SHADER)
        self.assertIn("if (d2 <= r*r) return peak / (r*r)", SHADER)
        self.assertIn("falloff = 4.0 / (r*r)", group)

    def test_local_group_boundaries(self):
        view = (SOURCE / "path_view.gd").read_text(encoding="utf-8")
        probe = (SOURCE / "world_trace.gd").read_text(encoding="utf-8")
        self.assertIn('"dynamic_count": counts & 0xffff', view)
        self.assertIn("lights.size() > packet.lights.size(), packet.dynamic_count, true, raster_sky,\n"
                      "            _route_mode != Images.RR and not _check_targets)", view)
        self.assertIn("frame.decode_u32(tail+8), counts & 0xffff)", probe)
        self.assertIn("exposed.size() > lights.size(), dynamic_count, true)", probe)
        self.assertIn("const MAX_DYNAMIC_LIGHTS := 32", SCENE)
        self.assertIn("range_lights: bool = false, raster_sky: bool = false, skip_mirror_guide := false)", SCENE)
        self.assertIn("view.groups.y != 0u && index < view.groups.x && source.center_radius.w == 0.0", SHADER)
        self.assertIn("inverse_area(source,index,d2)", SHADER)
        self.assertIn("inverse_area(source,selected_index,d2)", SHADER)
        self.assertIn("if not _valid_lights(lights, dynamic_count, eye_light):", SCENE)
        self.assertIn("local_count := data.size() / LIGHT_BYTES - _sun_count(data)", SCENE)
        self.assertIn("local_count > MAX_LIGHTS or dynamic_count < 0 or dynamic_count > MAX_DYNAMIC_LIGHTS", SCENE)
        self.assertIn("or dynamic_count > local_count - int(eye_light)", SCENE)
        self.assertIn("if p < dynamic_count * LIGHT_BYTES and kind != 0: return false", SCENE)
        for moving in (0, 1, 8, 9, 32):
            for lamps in (0, 1, 8, 9, 4096 - moving):
                with self.subTest(moving=moving, lamps=lamps):
                    # Walk all ranges in packet order. The terminal sun at
                    # index moving + lamps must never enter either reservoir.
                    end = 0
                    for base, count in ((0, moving), (moving, lamps)):
                        for first, width, span in light_strata(count, base):
                            self.assertEqual(first, end)
                            self.assertTrue(0 < width <= span <= 512)
                            end += width
                        self.assertEqual(end, base + count)
        self.assertEqual(local_terms(0, [], [], 0), (0, 0))
        self.assertEqual(local_terms(1, [0], [3], 0), (0, 3))
        self.assertEqual(local_terms(1, [0, 0], [3, 5], 0), (5, 3))

    def test_dynamic_budget_is_local_to_the_gameplay_light_prefix(self):
        before, tail = SHADER.split("vec3 direct_light(")
        direct, after = tail.split("uint additive_emitter(")
        self.assertEqual(before.count("DYNAMIC_SAMPLES"), 1)  # Declaration only.
        self.assertNotIn("DYNAMIC_SAMPLES", after)
        self.assertIn("moving == 1u && lights[0].center_radius.w == 0.0 ? 1 : DYNAMIC_SAMPLES", direct)
        self.assertIn("scramble(key ^ 0x85ebca6bu ^ (uint(i)*0xc2b2ae35u))", direct)
        self.assertLess(direct.index("uint resume = seed;"), direct.index("seed = effect_key ^"))
        self.assertLess(direct.index("effects += light_group("), direct.index("seed = resume;"))
        self.assertIn("return result + effects / float(draws);", direct)
        self.assertIn("vec3 local = direct_light(s,origin,wo,spec);", after)
        self.assertIn("s.emission + local", after)
        self.assertIn("direct_emitter(s,origin,wo,throughput,emitter_mis,true,spec)", after)

    def test_direct_quality_preserves_flashes_and_fixture_energy(self):
        # One visible fixture and one occluded fixture, plus a separate flash.
        samples = {n: [] for n in (0, 1, 2, 4)}
        for i in range(4096):
            key = scramble(i)
            for n, values in samples.items():
                lamps, flash = local_terms(1, [1] * 3, [5, 4, 0], key, direct_samples=n)
                self.assertEqual(flash, 5)
                values.append(lamps)
        self.assertEqual(max(samples[0]), 0)
        for n in (1, 2, 4):
            self.assertAlmostEqual(mean(samples[n]), 4, delta=.25)
            self.assertAlmostEqual(pvariance(samples[n]), 16 / n, delta=.5)

    def test_dynamic_light_quality_preserves_map_samples_and_mean(self):
        # Two equally likely flashes, one occluded. A map point and the
        # eye light share the independent trailing group in this fixture.
        samples = {n: [] for n in (0, 1, 2, 4)}
        for i in range(4096):
            key = scramble(i)
            fixed, _ = local_terms(0, [1, 1], [1, 3], key)
            for n, values in samples.items():
                lamps, effects = local_terms(2, [1] * 4, [4, 0, 1, 3], key, n)
                self.assertEqual(lamps, fixed)
                values.append(effects)
        self.assertEqual(max(samples[0]), 0)
        for n in (1, 2, 4):
            self.assertAlmostEqual(mean(samples[n]), 4, delta=.25)
            self.assertAlmostEqual(pvariance(samples[n]), 16 / n, delta=.5)
            self.assertEqual(local_terms(1, [1, 1], [4, 3], 0, n), (3, 4))
        self.assertEqual(local_terms(1, [1], [4], 0, 0), (0, 0))

    def test_one_frame_flash_avoids_pooled_dilution_and_variance(self):
        # Isolate a flash in one color channel. All 127 fixtures have
        # nonzero proxy weight in other channels but no response here.
        n = 16384
        proxy = [64] + [1] * 127
        flash = [4] + [0] * 127
        pooled = list(light_strata(len(proxy)))
        old, new = [], []
        for i in range(n):
            key = scramble(i)
            old.append(sample_lights(pooled, proxy, flash, key))
            lamps, moving = local_terms(1, proxy, flash, key)
            self.assertEqual(lamps, 0)
            new.append(moving)
        # Only one of the 16 slots in the first stratum carries the
        # flash, even before reservoir replacement and visibility.
        self.assertGreater(old.count(0), .90 * n)
        self.assertAlmostEqual(mean(old), 4, delta=.5)
        self.assertGreater(pvariance(old), 200)
        self.assertEqual(mean(new), 4)
        self.assertEqual(pvariance(new), 0)

    def test_map_samples_are_stable_with_dynamic_prefix(self):
        # Compare a nonconstant map channel with and without a dynamic
        # prefix for each key. Visibility differs from proxy importance.
        lamps = [int(i % 3 != 0) for i in range(127)]
        baseline = list(light_strata(len(lamps)))
        proxy = [1] * len(lamps)
        fixed_samples, moving_samples = [], []
        for i in range(4096):
            key = scramble(i)
            static = sample_lights(baseline, proxy, lamps, key)
            self.assertEqual(local_terms(0, proxy, lamps, key), (static, 0))
            fixed, moving = local_terms(2, [1, 1] + proxy, [4, 0] + lamps, key)
            self.assertEqual(fixed, static)
            fixed_samples.append(fixed)
            moving_samples.append(moving)
        self.assertAlmostEqual(mean(fixed_samples), sum(lamps), delta=3)
        self.assertAlmostEqual(mean(moving_samples), 4, delta=.25)

    def test_light_resampling_retains_visibility_and_reduces_sparse_variance(self):
        # Eight nearby lights in different rooms, two occluded. Other sources
        # are distant and blocked. Visibility is unknown during selection.
        count = 257
        proxy = [1 / 4096] * count
        response = [0.0] * count
        for i in range(8):
            proxy[32 * i + 5] = 1.0
            if i % 4:
                response[32 * i + 5] = 1.0
        strata = list(light_strata(count))
        n = 32768
        samples = [sample_lights(strata, proxy, response, scramble(i)) for i in range(n)]
        expected = sum(response)
        self.assertAlmostEqual(sum(samples) / n, expected, delta=.04 * expected)
        uniform_variance = count * sum(x*x for x in response) - expected**2
        self.assertLess(sum((x-expected)**2 for x in samples) / n, uniform_variance / 5)

    def test_defensive_selection_keeps_support_when_proxy_misses(self):
        # Integrate every forced slot. A zero proxy can still contribute,
        # even beside a strong light or when the entire reservoir is dark.
        strata = list(light_strata(3))
        for proxy in ([0, 0, 0], [1e12, 0, 0]):
            samples = [sample_lights(strata, proxy, [0, 2, 5], key) for key in range(128)]
            self.assertEqual(sum(samples) / 128, 7)

    def test_temporal_consumers_can_reject_stale_resources(self):
        for name, result in [("generation", "int"), ("frame_id", "int"),
                             ("capacity", "int"), ("extent", "Vector2i")]:
            self.assertIn(f"func {name}() -> {result}:", SCENE)
        self.assertIn("return _last_frame if last_error.is_empty() and not _awaiting_cast else 0", SCENE)
        self.assertLess(SCENE.index("_awaiting_cast = true"), SCENE.index("_use_outputs(staged, size)"))
        self.assertIn("_awaiting_cast = pending", SCENE)
        self.assertIn("_last_frame = frame_id\n    _awaiting_cast = false", SCENE)
        self.assertLess(SCENE.index("_rd.compute_list_end()"), SCENE.index("_last_frame = frame_id"))
        close = SCENE.split("func close()")[1].split("static func supported")[0]
        for field in ("_last_frame", "_generation", "_capacity", "world_count", "moving_count"):
            self.assertIn(f"{field} = 0", close)

    def test_resource_lifetime_and_fail_closed_conditions(self):
        for check in ("SUPPORTS_RAY_QUERY", "SUPPORTS_BUFFER_DEVICE_ADDRESS",
                      "SUPPORTS_RAYTRACING_PIPELINE", "QR_DENY", "generation != _generation",
                      "frame_id <= _last_frame", "material >= material_count",
                      "moving.size() > _capacity * TRIANGLE_BYTES", "_resources.reverse()",
                      "buffer_clear(moving_vertices,moving.size(),tail)"):
            self.assertIn(check, SCENE)
        self.assertNotIn("buffer_get_data", SCENE)
        self.assertNotIn(".sync()", SCENE)
        self.assertNotIn("sampler2D depth", SHADER)
        self.assertEqual(SHADER.count("uniform sampler2D"), 1)
        self.assertIn("rayQueryInitializeEXT(query, scene", SHADER)
        self.assertIn("if not moving.is_empty()", SCENE)
        self.assertNotIn("_own(atlas)", SCENE)


if __name__ == "__main__":
    unittest.main()
