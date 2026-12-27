# SPDX-License-Identifier: GPL-2.0-or-later
extends SubViewport

# Menu-only presentation. Every resource belongs to this selection, on the
# main thread. Each mesh holds two keyframes. Tags follow the same clocks.
const Model := preload("res://pose_mesh.gd")
const Config := preload("res://pose_config.gd")
const Preview := preload("res://preview.gd")
const AXES := Basis(Vector3.BACK, Vector3.RIGHT, Vector3.UP)
const JOINTS := ["tag_torso", "tag_head"]
const MAX_PAINT := 16

var _body := Node3D.new()
var _models: Array[Dictionary] = []
var _parts: Array[MeshInstance3D] = []
var _materials: Array[Array] = []
var _clips: Array[Dictionary] = []
var _pairs: Array[Vector2i] = []
var _joins: Array[Array] = []
var _elapsed := 0.0

func _init() -> void:
    size = Vector2i(640, 640)
    transparent_bg = true
    own_world_3d = true
    gui_disable_input = true
    render_target_update_mode = SubViewport.UPDATE_DISABLED
    add_child(_body)

func _paint(key: String, names: PackedStringArray, read: Callable, cache: Dictionary) -> Material:
    var stem := key.get_basename()
    var slot := names.find(key)
    if slot < 0: slot = names.find(stem + ".tga")
    if slot < 0: slot = names.find(stem + ".jpg")
    if slot < 0: slot = names.find("*" + stem)
    if slot < 0: return null
    if cache.has(slot): return cache[slot]
    if cache.size() >= MAX_PAINT: return null
    var image := Preview.decode_paint(read.call(8 + slot))
    if image == null: return null
    var paint := StandardMaterial3D.new()
    paint.albedo_texture = ImageTexture.create_from_image(image)
    paint.cull_mode = BaseMaterial3D.CULL_DISABLED
    paint.roughness = 0.78
    cache[slot] = paint
    return paint

# Call once after adding the viewport. The borrowed reader accepts a part
# number only. Discard this viewport on any failure, including missing art.
func prepare(model: String, read: Callable) -> bool:
    if not _models.is_empty() or not read.is_valid(): return false
    var table: PackedByteArray = read.call(7)
    if table.is_empty() or table.size() > 10240: return false
    var names := table.get_string_from_ascii().split("\n", false)
    if names.size() > 128: return false
    var cache := {}
    for part in 3:
        var data := Model.parse(read.call(part))
        if data.is_empty(): return false
        var skin := Config.skin(read.call(4 + part), model, data.surfaces)
        var paints := []
        for surface in data.surfaces:
            var key: String = skin.get(surface.name, "")
            if key.is_empty(): return false
            if names.has("!" + key.get_basename()):
                paints.append(null)
                continue
            var paint := _paint(key, names, read, cache)
            if paint == null: return false
            paints.append(paint)
        if paints.count(null) == paints.size(): return false
        _materials.append(paints)
        _models.append(data)
        _pairs.append(Vector2i(-1, -1))
        _joins.append([])
        var mesh := MeshInstance3D.new()
        _parts.append(mesh)
        _body.add_child(mesh)
    var clips := Config.idle(read.call(3), _models[0].frames, _models[1].frames)
    if clips.is_empty(): return false
    _clips.append(clips.lower)
    _clips.append(clips.upper)
    if not advance(0.0): return false
    var bounds := _parts[0].get_aabb()
    for part in [1, 2]:
        bounds = bounds.merge(_parts[part].transform * _parts[part].get_aabb())
    var span := maxf(bounds.size.z, Vector2(bounds.size.x, bounds.size.y).length()) * 1.16
    if span < 1.0 or span > 256.0: return false
    var camera := Camera3D.new()
    camera.projection = Camera3D.PROJECTION_ORTHOGONAL
    camera.size = span
    camera.position = Vector3(0, bounds.get_center().z, 200)
    camera.far = 600
    add_child(camera)
    var room := Environment.new()
    room.ambient_light_source = Environment.AMBIENT_SOURCE_COLOR
    room.ambient_light_color = Color(0.46, 0.49, 0.57)
    camera.environment = room
    _light(Vector3(-32, -40, 0), Color("ffeddb"), 1.4)
    _light(Vector3(-15, 135, 0), Color("9dcfff"), 2.1)
    render_target_update_mode = SubViewport.UPDATE_ALWAYS
    return true

func _light(angles: Vector3, color: Color, energy: float) -> void:
    var lamp := DirectionalLight3D.new()
    lamp.rotation_degrees = angles
    lamp.light_color = color
    lamp.light_energy = energy
    add_child(lamp)

func _shape(sample: Dictionary) -> Array:
    var arrays := []
    arrays.resize(Mesh.ARRAY_MAX)
    arrays[Mesh.ARRAY_VERTEX] = sample.vertices
    arrays[Mesh.ARRAY_NORMAL] = sample.normals
    return arrays

func _segment(part: int, pair: Vector2i) -> bool:
    if pair == _pairs[part]: return true
    var source := _models[part]
    var first := Model.sample(source, pair.x)
    var last := first if pair.x == pair.y else Model.sample(source, pair.y)
    if first.is_empty() or last.is_empty(): return false
    if part < 2:
        var joint: String = JOINTS[part]
        if not first.tags.has(joint) or not last.tags.has(joint): return false
        _joins[part] = [first.tags[joint], last.tags[joint]]
    var mesh := ArrayMesh.new()
    mesh.blend_shape_mode = Mesh.BLEND_SHAPE_MODE_NORMALIZED
    if pair.x != pair.y: mesh.add_blend_shape("Next")
    for i in source.surfaces.size():
        if _materials[part][i] == null: continue
        var surface: Dictionary = source.surfaces[i]
        var arrays := _shape(first.surfaces[i])
        arrays[Mesh.ARRAY_TEX_UV] = surface.uv
        arrays[Mesh.ARRAY_INDEX] = surface.indices
        var shapes: Array[Array] = []
        if pair.x != pair.y: shapes.append(_shape(last.surfaces[i]))
        mesh.add_surface_from_arrays(Mesh.PRIMITIVE_TRIANGLES, arrays, shapes)
        mesh.surface_set_material(mesh.get_surface_count() - 1, _materials[part][i])
    _parts[part].mesh = mesh
    _pairs[part] = pair
    return true

func advance(delta: float) -> bool:
    _elapsed += delta
    _body.basis = Basis(Vector3.UP, 0.32 + _elapsed * 0.48) * AXES
    var pose := Transform3D.IDENTITY
    for part in 3:
        var key := Config.at_time(_clips[part], _elapsed) if part < 2 else Vector3.ZERO
        var pair := Vector2i(int(key.x), int(key.y))
        if not _segment(part, pair): return false
        if pair.x != pair.y: _parts[part].set_blend_shape_value(0, key.z)
        _parts[part].transform = pose
        if part < 2:
            var a: Transform3D = _joins[part][0]
            pose = pose * a.interpolate_with(_joins[part][1], key.z)
    return true
