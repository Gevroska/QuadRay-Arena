# SPDX-License-Identifier: GPL-2.0-or-later
extends SceneTree

const Preview := preload("res://preview.gd")
var failed := false

func _initialize() -> void:
    var tga_ok := _check_tga()
    var jpeg_ok := _check_jpeg()
    if tga_ok and jpeg_ok and not failed:
        print("QR_PREVIEW_OK")
        quit(0)
    else:
        quit(1)

func _check(condition: bool, label: String) -> void:
    if not condition:
        failed = true
        push_error("Arena preview check failed: " + label)

func _reject(data: PackedByteArray, label: String) -> void:
    _check(Preview.decode(data) == null, label)

func _changed(data: PackedByteArray, offset: int, value: int, label: String) -> void:
    var changed := data.duplicate()
    changed[offset] = value
    _reject(changed, label)

func _tga(depth: int, origin: int) -> PackedByteArray:
    var data := PackedByteArray()
    data.resize(18)
    data.fill(0)
    data[2] = 2
    data[12] = 2
    data[14] = 2
    data[16] = depth
    data[17] = origin | (8 if depth == 32 else 0)
    for i in 4:
        data.append_array(PackedByteArray([10 + i, 20 + i, 30 + i]))
        if depth == 32:
            data.append(40 + i)
    return data

func _check_tga() -> bool:
    var orders := [[2, 3, 0, 1], [3, 2, 1, 0], [0, 1, 2, 3], [1, 0, 3, 2]]
    for depth in [24, 32]:
        for origin in 4:
            var data := _tga(depth, origin << 4)
            var original := data.duplicate()
            var image := Preview.decode(data)
            var expected := PackedByteArray()
            for i in orders[origin]:
                expected.append_array(PackedByteArray([30 + i, 20 + i, 10 + i]))
                if depth == 32:
                    expected.append(40 + i)
            _check(image != null and image.get_size() == Vector2i(2, 2)
                    and image.get_data() == expected and data == original, "TGA orientation and channels")
    var tga := _tga(24, 0)
    for n in tga.size():
        _reject(tga.slice(0, n), "truncated TGA")
    _changed(tga, 0, 1, "TGA image ID")
    _changed(tga, 1, 1, "TGA color map")
    _changed(tga, 2, 10, "compressed TGA")
    _changed(tga, 12, 0, "empty TGA")
    _changed(tga, 16, 16, "TGA depth")
    _changed(tga, 17, 8, "invalid TGA alpha")
    _changed(tga, 17, 64, "interleaved TGA")
    var runs := tga.slice(0, 18)
    runs[2] = 10
    runs.append_array(PackedByteArray([129, 1, 2, 3, 1, 4, 5, 6, 7, 8, 9]))
    _reject(runs, "RLE limited to model paint")
    var decoded := Preview.decode_paint(runs)
    _check(decoded != null and decoded.get_data() ==
            PackedByteArray([6, 5, 4, 9, 8, 7, 3, 2, 1, 3, 2, 1]), "mixed TGA packets")
    for n in runs.size():
        _check(Preview.decode_paint(runs.slice(0, n)) == null, "truncated TGA packet")
    runs[18] = 132
    _check(Preview.decode_paint(runs) == null, "oversized TGA run")
    var paint := tga.duplicate()
    paint.encode_u16(12, 512)
    paint.encode_u16(14, 512)
    paint.resize(18 + 512 * 512 * 3)
    _reject(paint, "portrait budget")
    _check(Preview.decode_paint(paint) != null, "model paint budget")
    paint.encode_u16(12, 1024)
    paint.encode_u16(14, 1024)
    paint.resize(18 + 1024 * 1024 * 3)
    _check(Preview.decode_paint(paint) == null, "oversized model paint")
    var large := tga.duplicate()
    large.encode_u16(12, 1024)
    large.resize(18 + 1024 * 2 * 3)
    _check(Preview.decode(large) != null, "maximum TGA width")
    large.encode_u16(12, 1025)
    large.resize(18 + 1025 * 2 * 3)
    _reject(large, "excessive TGA width")
    tga.append_array(PackedByteArray([0, 0, 0, 0, 0, 0, 0, 0]))
    tga.append_array("TRUEVISION-XFILE.".to_ascii_buffer())
    tga.append(0)
    _check(Preview.decode(tga) != null, "TGA footer")
    _changed(tga, -1, 1, "invalid TGA footer")
    var end := tga.size() - 26
    var extended := tga.slice(0, end)
    extended.resize(end + 495)
    extended.encode_u16(end, 495)
    extended.append_array(tga.slice(end))
    extended.encode_u32(end + 495, end)
    _check(Preview.decode_paint(extended) != null, "TGA extension")
    for offset in [0, 482, 486, 490, 494, 495, 499]:
        _changed(extended, end + offset, 1, "invalid TGA extension")
    return true

func _marker(jpg: PackedByteArray, code: int) -> int:
    for i in range(1, jpg.size() - 13):
        if jpg[i - 1] == 0xff and jpg[i] == code:
            return i
    return -1

func _check_jpeg() -> bool:
    var source := Image.create_empty(32, 16, false, Image.FORMAT_RGB8)
    source.fill(Color.RED)
    var jpg := source.save_jpg_to_buffer(0.9)
    var image := Preview.decode(jpg)
    _check(image != null and image.get_size() == source.get_size()
            and image.get_pixel(0, 0).r > 0.9, "baseline JPEG")
    var frame := _marker(jpg, 0xc0)
    var scan := _marker(jpg, 0xda)
    if frame < 1 or scan < 1:
        _check(false, "generated JPEG markers")
        return false
    for n in jpg.size():
        _reject(jpg.slice(0, n), "truncated JPEG")
    _changed(jpg, 0, 0, "JPEG start")
    _changed(jpg, frame, 0xc2, "progressive frame")
    _changed(jpg, frame + 1, 0xff, "overlong frame")
    _changed(jpg, frame + 2, 0, "zero frame length")
    _changed(jpg, frame + 3, 12, "frame precision")
    _changed(jpg, frame + 4, 4, "excessive height")
    _changed(jpg, frame + 6, 4, "excessive width")
    _changed(jpg, frame + 7, 0, "zero width")
    _changed(jpg, frame + 8, 1, "component count")
    _changed(jpg, scan + 2, 1, "invalid scan length")
    _changed(jpg, scan + 4, jpg[scan + 6], "duplicate scan component")
    var eoi := PackedByteArray([0xff, 0xd9])
    _reject(jpg.slice(0, scan + 13) + eoi, "empty scan")
    _reject(jpg + eoi, "trailing JPEG data")
    _reject(jpg.slice(0, -2) + PackedByteArray([0xff, 0xd0]) + eoi, "unexpected restart")
    # Fill legal comment segments to the cap, including marker-like metadata.
    var padded := jpg.slice(0, 2)
    var remaining := 512 * 1024 - jpg.size()
    while remaining > 0:
        var length := mini(65535, remaining - 2)
        padded.append_array(PackedByteArray([0xff, 0xfe, length >> 8, length & 255, 0xff, 0xc0]))
        padded.resize(padded.size() + length - 4)
        remaining -= length + 2
    padded.append_array(jpg.slice(2))
    _check(Preview.decode(padded) != null, "maximum JPEG byte count")
    padded.insert(2, 0xff)
    _reject(padded, "excessive byte count")
    return true
