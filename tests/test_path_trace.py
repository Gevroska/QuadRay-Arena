# SPDX-License-Identifier: GPL-2.0-or-later
"""Scene v1 byte layout, shader bindings and independent geometric expectations.

These synthetic CPU checks do not qualify GLSL compilation or GPU behavior.
"""
from pathlib import Path
from struct import Struct, unpack_from
import math
import re
import unittest


SOURCE = Path(__file__).resolve().parents[1] / "integration"
SCENE = (SOURCE / "path_scene.gd").read_text(encoding="utf-8")
SHADER = (SOURCE / "path_trace.glsl").read_text(encoding="utf-8")
VERTEX = Struct("<5fII3f")
MATERIAL = Struct("<8f4I")
LIGHT = Struct("<8f")
CAMERA = Struct("<14f")
VIEW = Struct("<20fIIQ4f")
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


def square(x, y, z, radius, material=0):
    vertices = [VERTEX.pack(x, y + (u * 2 - 1) * radius, z + (v * 2 - 1) * radius,
                            u, v, material, WHITE, 0, 0, 0)
                for u, v in [(0, 0), (1, 0), (1, 1), (0, 1)]]
    return b"".join(vertices[i] for i in [0, 1, 2, 0, 2, 3])


def nearest(mesh, origin, direction, limit=math.inf, transparent=(), minimum=.001):
    """Two-sided ray against the actual packed fixture, world triangles first."""
    best = None
    for i in range(len(mesh) // (3 * VERTEX.size)):
        a, b, c = [VERTEX.unpack_from(mesh, (3 * i + j) * VERTEX.size) for j in range(3)]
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
                         .1, .2, .3, 0, 2, 1, frame, 1, 32, 0, 0)
        self.assertEqual(len(view), 112)
        self.assertEqual(unpack_from("<2f", view, 96), (1, 32))
        self.assertEqual(unpack_from("<4I", view, 80), (2, 1, 99, 1 << 30))
        self.assertIn("pc.encode_u64(88,frame_id)", SCENE)
        self.assertIn("view.counts.w", SHADER)

    def test_primary_clips_forward_distance_only(self):
        mesh = square(.9, 0, 0, 2) + square(8, 0, 0, 10)
        direction = ray(56, 32)
        scale_z = dot(direction, FORWARD)
        self.assertLess(nearest(mesh, EYE, direction)[0], 2)
        hit = nearest(mesh, EYE, direction, 9 / scale_z, minimum=1 / scale_z)
        self.assertAlmostEqual(hit[3] * scale_z, 8)
        self.assertIsNone(nearest(mesh, EYE, direction, 7 / scale_z, minimum=1 / scale_z))
        self.assertIn("bounce == 0 ? view.planes.xy / dot(ray,view.forward_tan_y.xyz)", SHADER)

    def test_output_order_format_and_every_miss(self):
        expected = [("rgba16f", "radiance"), ("r32f", "depth"), ("rgba16f", "normals"),
                    ("rgba16f", "diffuse"), ("rgba16f", "specular"), ("r32f", "hit_distance"),
                    ("rgba32ui", "primary")]
        outputs = re.findall(r"binding=(\d+), (\w+)\) uniform writeonly u?image2D (\w+);", SHADER)
        self.assertEqual(outputs, [(str(i), fmt, name) for i, (fmt, name) in enumerate(expected, 6)])
        self.assertIn("for image: RID in [" + ",".join(name for _, name in expected) + "]", SCENE)
        miss = SHADER.split("void sky_guides")[1].split("void main")[0]
        for fmt, name in expected:
            kind = {"rgba16f": "HDR", "r32f": "SCALAR", "rgba32ui": "IDS"}[fmt]
            self.assertIn(f"{name} = _output({kind})", SCENE)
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
        self.assertIn("distance_to_light-BIAS, true", SHADER)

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
        self.assertIn("throughput * (s.emission + direct_light", SHADER)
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

    def test_temporal_consumers_can_reject_stale_resources(self):
        for name, result in [("generation", "int"), ("frame_id", "int"),
                             ("capacity", "int"), ("extent", "Vector2i")]:
            self.assertIn(f"func {name}() -> {result}:", SCENE)
        self.assertIn("return _last_frame if last_error.is_empty() else 0", SCENE)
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
