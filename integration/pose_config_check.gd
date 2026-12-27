# SPDX-License-Identifier: GPL-2.0-or-later
extends SceneTree

const Config := preload("res://pose_config.gd")
var failed := false

func _initialize() -> void:
    var animations := _animations()
    var skins := _skins()
    if animations and skins and not failed:
        print("QR_POSE_CONFIG_OK")
        quit(0)
    else:
        quit(1)

func _check(condition: bool, label: String) -> void:
    if not condition:
        failed = true
        push_error("Pose configuration check failed: " + label)

func _table(stand: String, idle: String) -> PackedByteArray:
    var rows := PackedStringArray()
    for i in 25:
        rows.append("0 1 0 10")
    rows[6] = "3 1 0 10"
    rows[11] = stand
    rows[13] = "17 1 0 10"
    rows[22] = idle
    var header := "// example\r\nfootsteps boot\nsex n\nHEADOFFSET 0 -1 0\nfixedlegs\nfixedtorso\n"
    return (header + "/* 0 1\n0 10 */ " + "\r\n".join(rows)).to_ascii_buffer()

func _animations() -> bool:
    var stand := "7\t-4 2 4.0 // reversed upper body"
    var idle := "20 /* gap */ 5 2 2"
    var data := _table(stand, idle)
    var copy := data.duplicate()
    var clips := Config.idle(data, 11, 11)
    _check(data == copy and clips.has("lower") and clips.has("upper"), "two clips and immutable input")
    if failed:
        return false
    var lower: Dictionary = clips.lower
    var upper: Dictionary = clips.upper
    _check(Config.at_time(lower, 0) == Vector3(6, 7, 0), "model-local leg start")
    _check(Config.at_time(lower, 0.25) == Vector3(6, 7, 0.5), "intro blend")
    _check(Config.at_time(lower, 2.25) == Vector3(10, 9, 0.5), "tail seam")
    _check(Config.at_time(lower, 2.5) == Vector3(9, 10, 0), "first repeat")
    _check(Config.at_time(lower, 1000002.75) == Vector3(9, 10, 0.5), "long elapsed time")
    _check(Config.at_time(upper, 0.125) == Vector3(10, 9, 0.5), "reverse start")
    _check(Config.at_time(upper, 0.875) == Vector3(7, 8, 0.5), "reverse seam")
    _check(Config.at_time(upper, 1.125) == Vector3(8, 7, 0.5), "reverse tail")
    for seconds in [-1.0, INF, NAN]:
        _check(Config.at_time(upper, seconds) == Vector3(10, 9, 0), "reset time")
    clips = Config.idle(_table("7 4 0 1", "20 -5 5 1"), 11, 11)
    _check(Config.at_time(clips.upper, 3.75) == Vector3(10, 10, 0), "hold final frame")
    _check(Config.at_time(clips.upper, 100) == Vector3(10, 10, 0), "no loop")
    _check(Config.at_time(clips.lower, 4.25) == Vector3(6, 10, 0.25), "full reverse loop")
    clips = Config.idle(_table("0 1 1 15", "14 1 0 10"), 1, 1)
    _check(Config.at_time(clips.lower, 0.5) == Vector3.ZERO, "single frame")
    _check(Config.idle(data, 10, 11).is_empty(), "lower overflow")
    _check(Config.idle(data, 11, 10).is_empty(), "upper overflow")
    _check(Config.idle(data.slice(0, 100), 11, 11).is_empty(), "truncated table")
    for row in ["0 1 0", "7 0 0 1", "7 2 -1 1", "7 2 3 1", "7 2 1 nan", "7 2 1 0",
            "7 2 1 -1", "7 2 1 12345", "7 2 1 2 x", "9999999999999999999 1 0 1"]:
        _check(Config.idle(_table(row, idle), 11, 11).is_empty(), "invalid torso row")
    _check(Config.idle(_table(stand, "13 1 0 2"), 11, 11).is_empty(), "negative local index")
    data.append_array("/*".to_ascii_buffer())
    _check(Config.idle(data, 11, 11).is_empty(), "unterminated comment")
    return true

func _skins() -> bool:
    var text := "TAG_head,models/players/unit/hat.tga\nTag_Torso,\n"
    text += " Plate_2 , " + "MODELS/PLAYERS/Unit/Body.TGA".replace("/", "\\") + " // base\n"
    text += "/*\nignored,models/players/unit/a.tga\n*/arm,models/players/unit/Paint-2\n"
    text += "plate_2,models/players/unit/replaced.jpg\n"
    text += "eye,models/players/unit/Visor.JPG"
    var expected := {"plate_2": "body.tga", "arm": "paint-2", "eye": "visor.jpg"}
    var data := text.to_ascii_buffer()
    _check(Config.skin(data, "unit") == expected, "skin case, comments, tags and duplicates")
    _check(Config.skin(data, "../unit").is_empty(), "unsafe model")
    var grouped := "face,models/players/group/unit/paint.jpg\n"
    grouped += "bad,models/players/../unit/paint.jpg\nwrong,models/players/group/other/paint.jpg"
    _check(Config.skin(grouped.to_ascii_buffer(), "unit") == {"face": "paint.jpg"}, "grouped model")
    var meshes := [{"name": "rim"}, {"name": "hub"}]
    var tagged := "rim_x,models/players/group/unit/a.tga\nhub_x,models/players/group/unit/b.tga"
    _check(Config.skin(tagged.to_ascii_buffer(), "unit", meshes) == {"rim":"a.tga", "hub":"b.tga"},
            "complete grouped skin")
    var mixed := tagged.replace("hub_x", "hub_y").to_ascii_buffer()
    _check(not Config.skin(mixed, "unit", meshes).has("rim"), "mixed suffixes")
    _check(not Config.skin(tagged.to_ascii_buffer(), "unit", [meshes[0]]).has("rim"), "partial table")
    var bad := "x,models/players/unit2/a.tga\ny,models/players/other/b.jpg\n"
    for path in ["../a.tga", "sub/file", "file\\bad", ".tga", "bad..jpg", "", "a:tga", "a,b"]:
        bad += "bad,models/players/unit/" + path + "\n"
    _check(Config.skin((bad + text).to_ascii_buffer(), "unit") == expected, "unsafe entries")
    data.append(0)
    _check(Config.skin(data, "unit").is_empty(), "embedded null")
    var padding := ("//" + " ".repeat(253) + "\n").repeat(256)
    var padded := padding.to_ascii_buffer()
    padded.append_array(_table("7 4 0 1", "20 5 2 2"))
    _check(Config.idle(padded, 11, 11).is_empty(), "oversized animation")
    _check(Config.skin((padding + text).to_ascii_buffer(), "unit").is_empty(), "oversized skin")
    return true
