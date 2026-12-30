# SPDX-License-Identifier: GPL-2.0-or-later
extends RefCounted

# Main thread only. Borrow packets and the synchronous fetch callback during
# update(). Submit immutable pack and actors snapshots only on success. A
# published pack never changes, even when later frames reuse its atlas.
const Atlas := preload("res://world_atlas.gd")

var pack := Atlas.new()
var actors := PackedByteArray()
# Called on first publication as (generation, slot, image_id, size). Return
# null for scalar roughness, a perceptual R8 PackedByteArray, or for ordinary
# opaque bases a dictionary with "roughness" and "metallic" R8 arrays.
# Optional "normal_xy" adds two interleaved bytes per texel (+U, +V).
var roughness_source := Callable()
# Same response format with a fifth argument, the opaque shader use ID.
# When set, only tagged slots participate. Legacy lookups never see tags.
var material_use_source := Callable()
var revision := 0
var last_error := ""

var _generation := 0
var _slots: Dictionary[Vector4i, int] = {}
# Retain a one-shot map packet for retries until the first successful build.
# After that, pack.world owns the vertices and we only need the prefix.
var _source := PackedByteArray()

func clear() -> void:
    # Keep revision monotonic across transport restarts.
    pack = Atlas.new()
    actors = PackedByteArray()
    last_error = ""
    _generation = 0
    _slots.clear()
    _source = PackedByteArray()

func _fail(reason: String) -> bool:
    last_error = reason
    return false

# Preserve every bit of the source record, including surface lighting flags.
static func _key(data: PackedByteArray, p: int) -> Vector4i:
    return Vector4i(data.decode_s32(p), data.decode_s32(p + 4),
            data.decode_s32(p + 8), data.decode_s32(p + 12))

# Atlas validation has already checked that all three corners agree and
# reference a valid local slot. Only touch the material words in this copy.
static func _rebase(data: PackedByteArray, start: int, base: int, indices: PackedInt32Array) -> void:
    for p in range(start + 20, data.size(), 120):
        var index := base + indices[data.decode_u32(p)]
        data.encode_u32(p, index)
        data.encode_u32(p + 40, index)
        data.encode_u32(p + 80, index)

func update(generation: int, packet: PackedByteArray, moving: PackedByteArray,
        fetch: Callable) -> bool:
    actors = PackedByteArray()
    last_error = ""
    if generation <= 0 or generation < _generation:
        return _fail("stale_generation")
    # Validation failure empties an Atlas, so never validate through pack.
    var candidate := Atlas.new()
    if generation > _generation:
        if not candidate._validate(packet, generation):
            return _fail(candidate.last_error)
        clear()
        _generation = generation
        _source = packet.duplicate()
    elif not packet.is_empty():
        return _fail("repeated_world")

    var slots := _slots
    var indices := PackedInt32Array()
    if not moving.is_empty():
        if not candidate._validate(moving, generation, true):
            return _fail(candidate.last_error)
        var count := moving.decode_u32(16)
        if indices.resize(count) != OK:
            return _fail("actor_indices")
        for i in count:
            var key := _key(moving, 32 + i * 16)
            if not slots.has(key):
                if slots.size() >= Atlas.MAX_MATERIALS:
                    return _fail("actor_capacity")
                # Stage additions only on a cache miss. A failed fetch must
                # not publish indices pointing outside the previous atlas.
                if slots.size() == _slots.size():
                    slots = _slots.duplicate()
                slots[key] = slots.size()
            indices[i] = slots[key]

    if pack.atlas != null and slots.size() == _slots.size():
        if not moving.is_empty():
            actors = moving.slice(Atlas.PREFIX)
            if actors.size() != moving.size() - Atlas.PREFIX:
                actors = PackedByteArray()
                return _fail("actor_size")
            if ClassDB.class_exists(&"QRActorPacketV1"):
                var remapped: Variant = ClassDB.class_call_static(&"QRActorPacketV1", &"rebase",
                        actors, indices, _source.decode_u32(16))
                if not remapped is PackedByteArray or remapped.size() != actors.size():
                    actors = PackedByteArray()
                    return _fail("actor_indices")
                actors = remapped
            else:
                _rebase(actors, 0, _source.decode_u32(16), indices)
        return true

    var world := _source
    if pack.atlas != null:
        world = _source.duplicate()
        world.append_array(pack.world)
    # Reuse this frame's geometry. Atlas.build_pair adds the static base
    # after we convert the local table to persistent actor slots.
    var merged := moving.duplicate()
    if not merged.is_empty():
        # Older actor inputs have no visibility flags. Rebuild the union as
        # v3 so retained flagged materials survive a later legacy frame.
        merged.encode_u32(4, Atlas.ACTOR_VERSION)
        merged.encode_u32(16, slots.size())
        for key in slots:
            var p := 32 + slots[key] * 16
            for word in 4:
                merged.encode_s32(p + word * 4, key[word])
        _rebase(merged, Atlas.PREFIX, 0, indices)
    # Actor additions reuse the static vertices aligned on first publication.
    if not candidate.build_pair(world, merged, generation, fetch, pack.packed_tiles,
            roughness_source, material_use_source):
        return _fail(candidate.last_error)

    _source = world.slice(0, Atlas.prefix(world))
    _slots = slots
    actors = candidate.actors
    candidate.actors = PackedByteArray()
    pack = candidate
    revision += 1
    return true
