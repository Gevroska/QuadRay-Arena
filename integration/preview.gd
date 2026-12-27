# SPDX-License-Identifier: GPL-2.0-or-later
extends RefCounted

const MAX_BYTES := 512 * 1024
const MAX_SIDE := 1024

# The menu lends immutable bytes for this call and owns the returned CPU image.
# A missing, unsupported or malformed preview leaves the menu's fallback in place.
static func decode(data: PackedByteArray) -> Image:
    if data.size() > MAX_BYTES: return null
    return _decode(data, false)

# Only the appearance catalog supplies larger model textures.
static func decode_paint(data: PackedByteArray) -> Image:
    if data.size() > 2 * 1024 * 1024: return null
    return _decode(data, true)

static func _decode(data: PackedByteArray, allow_runs: bool) -> Image:
    if data.size() < 18: return null
    if data[0] != 0xff or data[1] != 0xd8:
        return _tga(data, allow_runs)
    var size := _jpeg_size(data)
    if size == Vector2i.ZERO:
        return null
    var image := Image.new()
    if image.load_jpg_from_buffer(data) != OK or image.get_size() != size:
        return null
    return image if image.get_format() == Image.FORMAT_RGB8 else null

static func _valid_size(w: int, h: int) -> bool:
    return w > 0 and h > 0 and w <= MAX_SIDE and h <= MAX_SIDE

# TGA true-color RLE. Each packet contributes 1 to 128 complete pixels.
# Never read past the packet or grow beyond the checked dimensions.
static func _runs(data: PackedByteArray, stride: int, pixels: PackedByteArray) -> int:
    var pos := 18
    var dest := 0
    while dest < pixels.size():
        if pos >= data.size(): return -1
        var token := data[pos]
        pos += 1
        var length := ((token & 127) + 1) * stride
        if length > pixels.size() - dest: return -1
        var step := length if token < 128 else stride
        if step > data.size() - pos: return -1
        for i in length:
            pixels[dest + i] = data[pos + i % step]
        pos += step
        dest += length
    return pos

static func _tga(data: PackedByteArray, allow_runs: bool) -> Image:
    var compressed := allow_runs and data[2] == 10
    if data[0] != 0 or data[1] != 0 or (data[2] != 2 and not compressed) or data[16] not in [24, 32]:
        return null
    var w := data.decode_u16(12)
    var h := data.decode_u16(14)
    var stride := data[16] >> 3
    var flags := data[17]
    var attributes := flags & 15
    if not _valid_size(w, h) or (flags & 0xc0) != 0:
        return null
    if attributes != 0 and not (stride == 4 and attributes == 8):
        return null
    var end := 18 + w * h * stride
    var pixels := PackedByteArray()
    if compressed:
        pixels.resize(end - 18)
        end = _runs(data, stride, pixels)
        if end < 0: return null
    if data.size() != end:
        # Accept a TGA 2.0 footer and an optional fixed extension directly
        # after the pixels. No developer area or tables may be referenced.
        var footer := data.size() - 26
        if footer != end and footer != end + 495: return null
        if data.decode_u32(footer + 4) != 0 or data[-1] != 0: return null
        if data.slice(footer + 8, footer + 25) != "TRUEVISION-XFILE.".to_ascii_buffer(): return null
        var extension := data.decode_u32(footer)
        if footer == end:
            if extension != 0: return null
        elif (extension != end or data.decode_u16(end) != 495 or data.decode_u64(end + 482) != 0
                or data.decode_u32(end + 490) != 0 or data[end + 494] != 0):
            return null
    if not compressed: pixels = data.slice(18, end)
    for i in range(0, pixels.size(), stride):
        var blue := pixels[i]
        pixels[i] = pixels[i + 2]
        pixels[i + 2] = blue
    var format := Image.FORMAT_RGB8 if stride == 3 else Image.FORMAT_RGBA8
    var image := Image.create_from_data(w, h, false, format, pixels)
    if (flags & 0x10) != 0:
        image.flip_x()
    if (flags & 0x20) == 0:
        image.flip_y()
    return image

static func _be16(data: PackedByteArray, pos: int) -> int:
    return (data[pos] << 8) | data[pos + 1]

# Walk segments by length, never by searching metadata for a frame marker.
# Only one baseline frame with a single interleaved color scan is supported.
static func _jpeg_size(data: PackedByteArray) -> Vector2i:
    if data[-2] != 0xff or data[-1] != 0xd9:
        return Vector2i.ZERO
    var pos := 2
    var size := Vector2i.ZERO
    var components: Array[int] = []
    var restart_interval := 0
    var max_h := 0
    var max_v := 0
    var blocks := 0
    while pos < data.size() - 2:
        if data[pos] != 0xff:
            return Vector2i.ZERO
        while pos < data.size() and data[pos] == 0xff:
            pos += 1
        if pos + 3 > data.size():
            return Vector2i.ZERO
        var marker := data[pos]
        pos += 1
        var length := _be16(data, pos)
        if length < 2 or pos + length > data.size() - 2:
            return Vector2i.ZERO
        if marker == 0xc0:
            if length != 17 or size != Vector2i.ZERO or data[pos + 2] != 8 or data[pos + 7] != 3:
                return Vector2i.ZERO
            size = Vector2i(_be16(data, pos + 5), _be16(data, pos + 3))
            if not _valid_size(size.x, size.y):
                return Vector2i.ZERO
            for i in range(pos + 8, pos + 17, 3):
                var horizontal := data[i + 1] >> 4
                var vertical := data[i + 1] & 15
                if data[i] in components or data[i + 2] > 3:
                    return Vector2i.ZERO
                if horizontal < 1 or horizontal > 4 or vertical < 1 or vertical > 4:
                    return Vector2i.ZERO
                components.append(data[i])
                max_h = maxi(max_h, horizontal)
                max_v = maxi(max_v, vertical)
                blocks += horizontal * vertical
            if blocks > 10:
                return Vector2i.ZERO
        elif marker == 0xda:
            if length != 12 or components.size() != 3 or data[pos + 2] != 3:
                return Vector2i.ZERO
            for i in range(pos + 3, pos + 9, 2):
                if data[i] not in components or (data[i + 1] & 0xee) != 0:
                    return Vector2i.ZERO
                components.erase(data[i])
            if data[pos + 9] != 0 or data[pos + 10] != 63 or data[pos + 11] != 0:
                return Vector2i.ZERO
            var units := ceili(size.x / (8.0 * max_h)) * ceili(size.y / (8.0 * max_v))
            var restarts := 0
            if restart_interval > 0:
                restarts = floori(float(units - 1) / restart_interval)
            # Every block needs at least one DC bit and one AC bit.
            if (data.size() - 2 - pos - length) * 4 < units * blocks:
                return Vector2i.ZERO
            return size if _scan_complete(data, pos + length, restarts) else Vector2i.ZERO
        elif marker == 0xdd:
            if length != 4:
                return Vector2i.ZERO
            restart_interval = _be16(data, pos + 2)
        elif marker == 0xc4 or marker == 0xdb:
            if length < (20 if marker == 0xc4 else 67):
                return Vector2i.ZERO
        elif marker != 0xfe and not (marker >= 0xe0 and marker <= 0xef):
            return Vector2i.ZERO
        pos += length
    return Vector2i.ZERO

# Godot handles entropy decoding. Only byte stuffing and ordered restart
# markers may interrupt the scan before the final end-of-image marker.
static func _scan_complete(data: PackedByteArray, pos: int, restarts: int) -> bool:
    var next := 0xd0
    var start := pos
    while pos < data.size():
        pos = data.find(0xff, pos)
        if pos < 0:
            return false
        var prefix := pos
        while pos < data.size() and data[pos] == 0xff:
            pos += 1
        if pos == data.size():
            return false
        var marker := data[pos]
        pos += 1
        if marker == 0 and pos == prefix + 2:
            continue
        if prefix == start:
            return false
        if marker == 0xd9:
            return pos == data.size() and restarts == 0
        if restarts == 0 or marker != next:
            return false
        restarts -= 1
        next = 0xd0 if next == 0xd7 else next + 1
        start = pos
    return false
