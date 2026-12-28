# SPDX-License-Identifier: GPL-2.0-or-later
extends SceneTree

# Synthetic capability reports only. Run as a standalone headless script.
const Model := preload("res://dlss_model.gd")
const VERSION := "310.9.16"
const GPU := "NVIDIA GeForce RTX 4070 Ti SUPER"
const INPUT := Vector2i(1280, 720)
const QHD := Vector2i(2560, 1440)
const UHD := Vector2i(3840, 2160)
const REPORT := ["F", "K", "M", "D", "L", "K", "Z", "M2", "k", ""]

static func _presets(target: Vector2i) -> bool:
    var supported := PackedStringArray(REPORT)
    var scaled := "M" if target == QHD else "L"
    var sr := Model.evaluate("sr", GPU, INPUT, target, VERSION, supported)
    var rr := Model.evaluate("RR", GPU, INPUT, target, VERSION, supported)
    if sr.choices != PackedStringArray(["K", "L", "M"]) or sr.requested != scaled: return false
    if rr.choices != PackedStringArray(["D", "F"]) or rr.requested != "F": return false
    if supported != PackedStringArray(REPORT): return false
    for result: Dictionary in [sr, rr]:
        if result.effective != "unconfirmed" or result.preferred != "": return false
        if result.reason.is_empty() or result.descriptions.size() != result.choices.size(): return false
        for letter: String in result.choices:
            if not result.descriptions[letter].contains("RTX"): return false
            var feature := "sr" if letter in sr.choices else "rr"
            var chosen := Model.evaluate(feature, GPU, INPUT, target, VERSION, supported, true, letter)
            if chosen.requested != letter or chosen.effective != "unconfirmed": return false
            if letter == result.requested:
                if not chosen.reason.begins_with("Matches Auto."): return false
            elif not chosen.reason.begins_with("Auto suggests %s." % result.requested):
                return false
            var auto := Model.evaluate(feature, GPU, INPUT, target, VERSION, supported, false, letter)
            if auto.requested != result.requested or auto.preferred != letter: return false
    for gpu: String in ["GeForce RTX 2080 Ti", "NVIDIA GeForce RTX 3060 Laptop GPU"]:
        if Model.evaluate("SR", gpu, INPUT, target, VERSION, supported).requested != "K": return false
        if Model.evaluate("rr", gpu, INPUT, target, VERSION, supported).requested != "F": return false
    return Model.evaluate("sr", "rtx 5090", INPUT, target, VERSION, supported).requested == scaled

static func _changes() -> bool:
    var sr := PackedStringArray(["K", "M"])
    var rr := PackedStringArray(["D"])
    var changed := Model.evaluate("sr", GPU, INPUT, QHD, VERSION, sr, true, "K", "M")
    if changed.requested != "K" or changed.effective != "M": return false
    var lost := Model.evaluate("sr", GPU, INPUT, QHD, VERSION, sr, true, "L", "L")
    if lost.preferred != "L" or lost.requested != "M" or lost.effective != "unconfirmed": return false
    if not lost.reason.contains("unavailable"): return false
    var custom := Model.evaluate("sr", GPU, INPUT, QHD, VERSION, PackedStringArray(["K", "L"]), true, "L")
    if custom.requested != "L" or not custom.reason.contains("Auto suggests K."): return false
    if custom.reason.contains("Using K"): return false
    var blank := Model.evaluate("sr", GPU, INPUT, QHD, VERSION, sr, true)
    if blank.requested != "M" or not blank.reason.contains("Choose"): return false
    if Model.evaluate("sr", GPU, INPUT, UHD, VERSION, sr).requested != "K": return false
    var limited := PackedStringArray(["L", "M"])
    if Model.evaluate("sr", "RTX 3070", INPUT, QHD, VERSION, limited).requested != "M": return false
    if Model.evaluate("sr", "RTX 3070", INPUT, UHD, VERSION, limited).requested != "L": return false
    var fallback := Model.evaluate("rr", GPU, INPUT, UHD, VERSION, rr, true, "F", "K")
    if fallback.requested != "D" or fallback.effective != "unconfirmed": return false
    rr.append("F")
    var restored := Model.evaluate("rr", GPU, INPUT, UHD, VERSION, rr, true, fallback.preferred, "F")
    return restored.requested == "F" and restored.effective == "F" and fallback.choices.size() == 1

static func _denied(feature: String, gpu: String, source: Vector2i, target: Vector2i,
        version: String, letters: Array) -> bool:
    var result := Model.evaluate(feature, gpu, source, target, version, PackedStringArray(letters),
        true, "K", "K")
    return (result.requested.is_empty() and result.preferred == "K" and result.effective == "unconfirmed"
        and result.choices.is_empty() and result.descriptions.is_empty() and not result.reason.is_empty())

static func _denials() -> bool:
    for gpu: String in ["", "Radeon RX 7900", "NOT RTX 4090", "RTX 40900", "Quadro RTX 5000",
            "NVIDIA RTX 4000 Ada Generation", "NVIDIA GeForce RTX 4060 fake"]:
        if not _denied("sr", gpu, INPUT, QHD, VERSION, REPORT): return false
    for version: String in ["", "310.9.1", "310.9.16-preview"]:
        if not _denied("sr", GPU, INPUT, QHD, version, REPORT): return false
    for source: Vector2i in [Vector2i.ZERO, Vector2i(1280, 721), Vector2i(1920, 1080)]:
        if not _denied("sr", GPU, source, UHD, VERSION, REPORT): return false
    return (_denied("sr", GPU, INPUT, Vector2i(3840, 1440), VERSION, REPORT)
        and _denied("off", GPU, INPUT, UHD, VERSION, REPORT)
        and _denied("sr", GPU, INPUT, QHD, VERSION, [])
        and _denied("sr", GPU, INPUT, QHD, VERSION, ["D", "F", "K ", "m", "Z"])
        and _denied("rr", GPU, INPUT, UHD, VERSION, ["K", "L", "M"]))

static func self_check() -> bool:
    return _presets(QHD) and _presets(UHD) and _changes() and _denials()

func _initialize() -> void:
    var ok := self_check()
    print("QR_DLSS_MODEL_OK" if ok else "QR_DLSS_MODEL_FAILED")
    quit(0 if ok else 2)
