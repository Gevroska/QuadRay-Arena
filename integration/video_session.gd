# SPDX-License-Identifier: GPL-2.0-or-later
extends RefCounted

# Owner thread only. No gameplay clock, timers, callbacks or input packets.
# The host supplies monotonic milliseconds and owns focus and page transitions.
const Display := preload("res://display.gd")
const Profile := preload("res://profile.gd")
const TIMEOUT_MS := 15000
const SETTLE_MS := 2000

var platform: RefCounted
var bank := Profile.new()
var current := Display.DEFAULTS.duplicate()
var trial: Dictionary = {}
var message := ""
var writable := false
var _deadline := 0
var _settle := 0
var _trial_screens: Array = []
var _checking := false
var _restore_pending := false
var _retry_safe := false
var _topology: Array = []
var _next_scan := 0
var _started := false
var _focused := true
var _suspended := false
var _release_due := false

func _init(adapter: RefCounted) -> void:
    platform = adapter

func _release() -> bool:
    return not platform.has_method("release") or platform.release()

func shutdown() -> bool:
    _started = false
    _checking = false
    _suspended = false
    trial = {}
    _trial_screens = []
    return _release()

# A rejected campaign handoff leaves this window alive. Retry the release
# through poll, even in the background. Return to a checked safe window on
# focus without imposing the old timing on a possibly different monitor.
func prepare_handoff() -> bool:
    if _suspended or _restore_pending: return false
    if shutdown(): return true
    _started = true
    _suspended = true
    _release_due = true
    _retry_safe = true
    _next_scan = 0
    return false

# Focus callbacks can run inside a mode change. Defer native calls to poll
# and remember even a loss followed by regain within a single frame.
func focus_changed(focused: bool, now: int) -> void:
    _focused = focused
    if not _started: return
    if not focused and (trial.get("hz", 0) > 0 or current.get("hz", 0) > 0):
        _suspended = true
        _release_due = true
    if _suspended: _next_scan = now

func open(folder: String, safe_start: bool, now: int) -> void:
    _started = true
    _topology = platform.screens().duplicate(true)
    _next_scan = now + SETTLE_MS
    writable = bank.open_display(folder) == OK
    if not writable: message = "Unreadable display settings. Restore a backup before saving."
    elif bank.recovered: message = "Recovered an earlier display setting."
    if safe_start:
        _safe(now)
    elif writable and not bank._current.is_empty():
        if not _apply(bank.settings, now): _safe(now)
    elif writable and platform.has_method("initial_sync"):
        # An unrelated first edit must preserve the startup swapchain policy.
        current.sync = platform.initial_sync()

func _apply(values: Dictionary, now: int) -> bool:
    if not Display.supports(values, platform.screens()): return false
    if not _focused and values.get("hz", 0) > 0:
        current = values.duplicate()
        focus_changed(false, now)
        return true
    if not platform.apply(values): return false
    current = values.duplicate()
    _topology = platform.screens().duplicate(true)
    _settle = now + SETTLE_MS
    _checking = true
    if not _focused: focus_changed(false, now)
    return true

func _safe(now: int) -> void:
    _checking = false
    _retry_safe = true
    if _release() and _apply(Display.safe(platform.screens()), now):
        _retry_safe = false
        if writable: message = "Using safe video settings. Preview and keep to save a replacement."
    else:
        _defer_restore(now)

func _defer_restore(now: int) -> void:
    _restore_pending = true
    _checking = false
    _next_scan = now + 1000
    message = "Waiting for a display to restore. Restart with --safe-video if needed."

func _restore(now: int) -> void:
    if _suspended: return
    var live: Array = platform.screens()
    if not Display.valid_screens(live):
        _release()
        _defer_restore(now)
        return
    _topology = live.duplicate(true)
    _next_scan = now + SETTLE_MS
    if _retry_safe or not _apply(current, now): _safe(now)

func available() -> bool:
    return writable and not _restore_pending and not _suspended

func begin(values: Dictionary, now: int) -> void:
    if not trial.is_empty() or _restore_pending or _suspended or not _focused: return
    if not writable:
        message = "Display settings unavailable. Check your save folder."
        return
    var live: Array = platform.screens()
    if not Display.supports(values, live):
        message = "That size or monitor is unavailable. Choose a different setting."
        return
    # Copy before applying. Some backends can issue focus events inside apply.
    trial = values.duplicate()
    _trial_screens = live.duplicate(true)
    _deadline = now + TIMEOUT_MS
    _settle = now + SETTLE_MS
    _checking = false
    if not platform.apply(trial):
        cancel(now, "The display rejected this setting. Restored the previous one.")
    elif trial.get("hz", 0) > 0 or current.get("hz", 0) > 0:
        # A confirmed switch changes the live timing and may shift monitor
        # origins. Compare subsequent polls with the post-switch snapshot.
        var after: Array = platform.screens()
        if (after.size() != live.size() or not Display.supports(trial, after)
                or Display.index(trial, after) != Display.index(trial, live)):
            cancel(now, "The display changed. Restored the previous settings.")
        else:
            _trial_screens = after.duplicate(true)

func seconds(now: int) -> int:
    return maxi(0, ceili(float(_deadline - now) / 1000.0))

func cancel(now: int, reason := "Restored the previous display settings.") -> void:
    if trial.is_empty(): return
    trial = {}
    _trial_screens = []
    message = reason
    _restore(now)

# Never reapply a kept exclusive override to a different ordinal or over
# a changed desktop timing when the application returns to the foreground.
func _can_resume() -> bool:
    if current.get("hz", 0) == 0: return true
    var live: Array = platform.screens()
    var i := Display.index(current, live)
    if i < 0 or live.size() != _topology.size() or Display.index(current, _topology) != i:
        return false
    return (live[i].primary == _topology[i].primary and live[i].size == _topology[i].size
            and live[i].hz == _topology[i].hz)

# Return true if a visible panel needs a new draft rather than a countdown.
func poll(now: int) -> bool:
    if _suspended:
        var changed := not trial.is_empty()
        if changed: cancel(now, "Focus lost. Changes reverted.")
        if _release_due:
            if now < _next_scan: return changed
            if not _release():
                _next_scan = now + 1000
                message = "Waiting to restore the previous desktop mode."
                return true
            _release_due = false
        if not _focused: return changed
        _suspended = false
        _restore_pending = true
        if _can_resume(): _restore(now)
        else: _safe(now)
        return true
    if _started and platform.has_method("settle_window"):
        platform.settle_window(Engine.get_process_frames())
    if not trial.is_empty():
        if now >= _deadline:
            cancel(now, "Time expired. Restored the previous display settings.")
            return true
        if now >= _settle:
            if not _matches_trial():
                cancel(now, "The display changed. Restored the previous settings.")
                return true
            _settle = now + 250
    elif _checking:
        if now < _settle: return false
        _checking = false
        if not platform.matches(current):
            if current != Display.safe(platform.screens()):
                _safe(now)
            else:
                _defer_restore(now)
            return true
        if _restore_pending:
            _restore_pending = false
            message = "Display restored. Check the settings before making changes."
            return true
    elif _started and now >= _next_scan:
        _next_scan = now + SETTLE_MS
        var live: Array = platform.screens()
        if _restore_pending:
            if Display.valid_screens(live):
                _restore(now)
            else:
                _release()
            return false
        if live != _topology:
            _topology = live.duplicate(true)
            message = "Available displays changed. Review your selection."
            if not Display.supports(current, live) or not platform.matches(current):
                # Do not impose an old lease over a user's external change.
                if current.get("hz", 0) > 0: _safe(now)
                else: _restore(now)
            return true
    return false

func _matches_trial() -> bool:
    return _focused and not _suspended and platform.screens() == _trial_screens and platform.matches(trial)

func keep(now: int) -> void:
    if trial.is_empty() or poll(now): return
    if not _matches_trial():
        cancel(now, "Could not verify the display. Changes reverted.")
        return
    bank.settings = trial.duplicate()
    if bank.save() != OK:
        cancel(now, "Could not save the display. Changes reverted.")
        return
    current = trial
    _topology = _trial_screens
    trial = {}
    _trial_screens = []
    message = "Video settings saved."
