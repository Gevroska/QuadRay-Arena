# SPDX-License-Identifier: GPL-2.0-or-later
extends SceneTree

const MeshReader := preload("res://pose_mesh.gd")
const TAGS := 220
const BODY := 668
const FIN := BODY + 260
var failed := false

func _initialize() -> void:
    var data := _fixture()
    var good := _check_pose(data)
    var bad := _check_rejections(data)
    if good and bad and not failed:
        print("QR_POSE_MESH_OK")
        quit(0)
    else:
        quit(1)

func _check(condition: bool, label: String) -> void:
    if not condition:
        failed = true
        push_error("Pose mesh check failed: " + label)

func _text(data: PackedByteArray, pos: int, value: String) -> void:
    for c in value.to_ascii_buffer():
        data[pos] = c
        pos += 1
    data[pos] = 0

func _ints(data: PackedByteArray, pos: int, values: Array) -> void:
    for value in values:
        data.encode_s32(pos, value)
        pos += 4

# Two separate triangles, each with its own local offsets and two frames.
# Exercise both shader orderings and a rotated, translated attachment.
func _fixture() -> PackedByteArray:
    var data := PackedByteArray()
    data.resize(FIN + 260)
    data.fill(0)
    _text(data, 0, "IDP3")
    data.encode_s32(4, 15)
    _text(data, 8, "rig")
    _ints(data, 76, [2, 2, 2, 0, 108, TAGS, BODY, data.size()])
    for frame in 2:
        for i in 3:
            data.encode_float(108 + 56 * frame + i * 4, -10.0)
            data.encode_float(120 + 56 * frame + i * 4, 10.0)
        data.encode_float(144 + 56 * frame, 18.0)
        for socket in 2:
            var pos := TAGS + (2 * frame + socket) * 112
            _text(data, pos, "TAG_Hub" if socket == 0 else "tag_fin")
            data.encode_float(pos + 64, 3.5 + frame)
            data.encode_float(pos + 68, -1.0)
            data.encode_float(pos + 72, 2.0 + socket)
            data.encode_float(pos + 80, 1.0)
            data.encode_float(pos + 88, -1.0)
            data.encode_float(pos + 108, 1.0)
    for part in 2:
        var base := BODY if part == 0 else FIN
        var faces := 108 if part == 0 else 176
        var shader := 120 if part == 0 else 108
        _text(data, base, "IDP3")
        _text(data, base + 4, "BoDY_2" if part == 0 else "Fin_1")
        _ints(data, base + 72, [2, 1, 3, 1, faces, shader, 188, 212, 260])
        _text(data, base + shader, "metal")
        _ints(data, base + faces, [2, 0, 1])
        data.encode_float(base + 196, -0.5)
        data.encode_float(base + 200, 1.25)
        for frame in 2:
            var pos := base + 212 + frame * 24
            data.encode_s16(pos, -96 + frame * 64)
            data.encode_s16(pos + 2, 32)
            data.encode_s16(pos + 4, 128 + part * 64)
            data.encode_s16(pos + 8, 64)
            data.encode_u16(pos + 14, 0x0040)
            data.encode_s16(pos + 18, 64)
            data.encode_u16(pos + 22, 0x4040)
    return data

func _check_pose(data: PackedByteArray) -> bool:
    var original := data.duplicate()
    var model := MeshReader.parse(original)
    if model.is_empty() or model.frames != 2 or model.surfaces.size() != 2:
        return false
    _check(data == original, "immutable input")
    original.clear()
    _check(model.surfaces[0].name == "body" and model.surfaces[1].name == "fin", "skin names")
    for part in model.surfaces:
        _check(part.indices == PackedInt32Array([2, 0, 1]), "triangle order")
        _check(part.uv.size() == 3 and part.uv[1] == Vector2(-0.5, 1.25), "wrapping UVs")
    for frame in [1, 0, 1]:
        var pose := MeshReader.sample(model, frame)
        if pose.is_empty() or pose.tags.size() != 2 or pose.surfaces.size() != 2:
            return false
        var hub: Transform3D = pose.tags.tag_hub
        _check(hub.origin == Vector3(3.5 + frame, -1, 2), "tag frame")
        _check(hub.basis * Vector3.RIGHT == Vector3.UP, "tag first axis")
        _check(hub.basis * Vector3.UP == Vector3.LEFT, "tag second axis")
        _check(pose.tags.tag_fin.origin.z == 3.0, "tag stride")
        for i in 2:
            var vertices: PackedVector3Array = pose.surfaces[i].vertices
            var normals: PackedVector3Array = pose.surfaces[i].normals
            _check(vertices.size() == 3 and normals.size() == 3, "one frame")
            _check(vertices[0] == Vector3(-1.5 + frame, 0.5, 2 + i), "signed game units")
            _check(normals[0] == Vector3(0, 0, 1), "pole")
            _check(normals[1].is_equal_approx(Vector3(0.999981, 0, -0.00615995)), "polar byte")
            _check(normals[2].is_equal_approx(Vector3(-0.00615983, 0.999962, -0.00615995)), "azimuth byte")
            vertices.clear()
    var plain := data.duplicate()
    _ints(plain, 80, [0])
    _ints(plain, 96, [0])
    _ints(plain, BODY + 76, [0])
    _ints(plain, BODY + 92, [0])
    _text(plain, BODY + 4, "Body_0")
    _text(plain, FIN + 4, "Fin_3")
    var untagged := MeshReader.parse(plain)
    if untagged.is_empty():
        return false
    _check(untagged.surfaces[0].name == "body" and untagged.surfaces[1].name == "fin_3", "LOD suffixes")
    var sample := MeshReader.sample(untagged, 0)
    _check(not sample.is_empty() and sample.tags.is_empty(), "no tags or embedded shader")
    _check(MeshReader.sample({}, 0).is_empty(), "empty model")
    _check(MeshReader.sample(model, -1).is_empty() and MeshReader.sample(model, 2).is_empty(), "frame range")
    model.surfaces[1]._xyz = PackedByteArray()
    _check(MeshReader.sample(model, 0).is_empty(), "missing frame data")
    return true

func _check_rejections(data: PackedByteArray) -> bool:
    for length in data.size():
        var truncated := data.slice(0, length)
        if length >= 108:
            truncated.encode_s32(104, length)
        _check(MeshReader.parse(truncated).is_empty(), "truncation at %d" % length)
    for patch in [
        [0, 0], [4, 14], [76, 0], [76, 1025], [80, -1], [80, 17], [84, 0], [84, 33],
        [92, 0], [96, 216], [100, 0x7fffffff], [104, 0], [108, 0x7fc00000],
        [TAGS + 224 + 64, 0x7f800000], [TAGS + 80, 0], [TAGS + 104, 0x7fc00000],
        [BODY, 0], [BODY + 4, 0], [BODY + 72, 1], [BODY + 76, -1], [BODY + 80, 4097],
        [BODY + 84, 8193], [BODY + 88, -4], [BODY + 92, 112], [BODY + 96, 187],
        [BODY + 100, 208], [BODY + 104, 0], [BODY + 108, 3], [BODY + 116, -1],
        [FIN + 100, 216], [FIN + 104, 0x7fffffff], [FIN + 208, 0x7f800000],
    ]:
        var broken := data.duplicate()
        broken.encode_s32(patch[0], patch[1])
        _check(MeshReader.parse(broken).is_empty(), "invalid field at %d" % patch[0])
    var joint := data.duplicate()
    joint.encode_float(TAGS + 224 + 80, -1.0)
    _check(MeshReader.parse(joint).is_empty(), "reflected second frame")
    joint = data.duplicate()
    joint.encode_float(TAGS + 224 + 76, 0.12)
    _check(MeshReader.parse(joint).is_empty(), "sheared second frame")
    var duplicate := data.duplicate()
    _text(duplicate, TAGS + 112, "tag_hub")
    _check(MeshReader.parse(duplicate).is_empty(), "duplicate tag after folding")
    var malformed := data.duplicate()
    for i in 64:
        malformed[FIN + 4 + i] = 65
    _check(MeshReader.parse(malformed).is_empty(), "unterminated surface name")
    return true
