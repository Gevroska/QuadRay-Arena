# QuadRay Arena offline integration

This is the playable Windows x64 prototype. Its [source license](NOTICE.md) is GPL-2.0-or-later. Build tools, game installations and generated files stay outside this checkout. Use the standalone player for desktop checks or the Python harness for development. Opening this directory directly in the Godot editor cannot start a match and may generate unwanted project files.

See [native scene rendering](../docs/scene.md) for the desktop path, separate reconstruction tests, current limits and optional GPU probe.

## Build from a clean checkout

Use PowerShell 7, Python 3.12 or newer with Tk, Git, CMake, Ninja, MSYS2 UCRT64 GCC and G++ with zlib, and the stock Godot 4.8 stable console executable. Follow [the setup guide](../docs/setup.md) for the editor hash and toolchain. Use a short, local ASCII path for each directory. Keep all roots separate and outside repositories and synchronized folders. The runtime examples below assume the repository root as the working directory. Supply existing directories when prompted.

```powershell
$env:QUADRAY_LAB = Read-Host 'External build lab'
$env:QUADRAY_GODOT = Read-Host 'Godot console executable under the lab'
$env:QUADRAY_RUNS = Read-Host 'Private writable sessions directory'
$env:QUADRAY_DATA = $null
$env:QR_LIVE_ROOT = $null
python -B tools/prep.py reference
if ($LASTEXITCODE) { throw 'Reference build failed' }
python -B integration/build.py --mode free --renderer native
if ($LASTEXITCODE) { throw 'Native build failed' }
python -B integration/play.py free
```

The reference step fetches the pinned ioquake3 repository and builds the local QVMs. The Free build fetches the pinned id source for BSPC. Both revisions are in [pins.json](../tools/pins.json). The build uses Git archives of those revisions. It compiles the modified engine, generates the GDExtension header from the local editor and builds the receiver. Free creates its own training court, navigation mesh, player, effects, HUD and bot. It needs no game installation, account, commercial package or prior Classic session.

For **all three profiles and both renderers**, leave game variables unset and run the following after building the reference.

```powershell
python -B integration/build.py
if ($LASTEXITCODE) { throw 'Integration build failed' }
python -B integration/menu.py
```

To build a subset, use `--mode free`, `--mode classic` or `--mode live` and optionally `--renderer native` or `--renderer comparison`. The default job count is four. Each build uses a new directory in the lab. Only completed builds update the relevant selectors. Keep the external build, source files, navigation output and reference QVMs in place. The hash checks detect changed local inputs. They cannot establish trust in an untrusted build. The development harness requires Python, the built files and Godot at play time. Git and compilers are only needed during setup and builds.

## Standalone desktop candidate

Use the native builds above. Put the official Godot 4.8 stable export templates archive `Godot_v4.8-stable_export_templates.tpz` at the lab root. The builder checks its SHA-256 and uses the Windows x64 release template. Leave the game input variables unset. Prepare an empty private installation directory outside the lab and a separate writable, private, unsynced folder for player state.

```powershell
$env:QUADRAY_DESKTOP = Read-Host 'Empty installation directory'
$env:QUADRAY_STATE = Read-Host 'Existing private state directory'
python -B integration/desktop.py
if ($LASTEXITCODE) { throw 'Player build failed' }
& (Join-Path $env:QUADRAY_DESKTOP 'QuadRay Arena.exe')
```

Use `--free-only` on the builder for an isolated Free installation. Building needs the external tools. The finished player uses the compiled Windows launcher, Godot release template, packed project and local runtime. Open **QuadRay Arena.exe** directly. Without a state variable it asks for a local parent folder and uses its **QuadRay State** subfolder. Choose the same private location on subsequent launches. Do not select a synchronized, shared or source directory. Use one instance per state folder. Keep the installation and input files stable while playing.

The launcher verifies the files paired with the executable and writes private startup diagnostics. The Godot menu starts a separate offline simulation after checking the selected runtime. On first launch, choose a profile. For Free, select **Check content** to verify the included files. For Classic or Live, select **Choose folder** and open the trusted, authorized installation root containing the supported `baseq3` layout. Choose **Set up controls** after verification. **Skip to menu** leaves the selection unsaved. You can reopen **Content** from the main menu.

An ordinary launch checks the last saved player's content automatically. If that check fails, you can retry, locate the installation again or switch profiles. Restore the player if its own files are missing or damaged. A newly chosen folder stays in memory until a match starts successfully. The player validates archive structure, lengths and CRCs before first use, then pins the file hashes after a successful connection and, for campaign play, verification of the full bot roster. Hash checks detect changes and cannot authenticate the original content. The checks reject unsupported archive layouts. Preserve the private state folder for settings and recovery. No game data is part of the player build.

In Classic, open **Players**, select a slot and choose **Model and skin**. Use the arrows, mouse wheel or page controls to browse the local catalog. Apply saves the appearance for that slot independently of the name draft. Choose **Mode default** to clear it. A missing portrait does not prevent selection. Pause on a choice to see a rotating, animated model. If the preview cannot assemble the whole player, it keeps the portrait or a placeholder. The menu uses a single color texture per surface. Lighting, layered effects and team colors can differ in a match.

**Credits** on the main menu lists the project, engine and library contributors and identifies the local license files. Back returns to the same mode and graphics choice.

To record an offline match, press Escape and choose **Record**. Play resumes. Pause again and choose **Stop recording** to save the clip, or leave the match to finish it automatically. Allow time for the first full snapshot before stopping. Each match can save one recording. If a save fails, check storage space and keep the private session folder for recovery.

Open **Demos** on the main menu for the selected mode. Select a UTC timestamp and choose **Play demo**. Escape returns to the list. The browser shows up to 256 recent recordings. It uses the current Windows account, the private state folder and compatible local game content. Recordings can include player names and in-game messages. Keep the whole folder private. The demo data is unencrypted. Only recordings saved through this player have the local receipt used for playback.

Press **Space** to pause or resume a demo. **Up** and **Down** change speed from ¼× to 4×. **Left** and **Right** seek five seconds. **Home** or **F5** restarts playback. **Tab** toggles the controls display. Each seek reloads the recording and rebuilds playback from the start, preserving your speed and pause selection. Longer seeks can take time. Escape cancels loading. Seeking beyond the recording returns to the list.

In a paused Classic skirmish, choose **Bots** to change the lineup. Reserve open slots when setting up the match or remove a bot to make room. Choose a bot, skill and, in team games, side before selecting **Add bot**. To remove a bot, select its numbered row and confirm with **Remove bot**. Keep at least one bot and, when playing on a team, at least one opponent. Each request resumes play. Open **Bots** again to check the result. Restart restores the starting lineup.

In a paused Classic Team Deathmatch or Capture the Flag skirmish, choose **Team orders** when a friendly bot is playing. Orders address the whole team. You can ask bots to follow, camp or report, claim leadership or step down. Team Deathmatch adds roaming. Capture the Flag adds base defense and flag retrieval. Escape returns without sending anything. Choosing an order resumes the match. The game module decides how bots respond.

Once an offline match has paused, choose **Controls** to edit the current player’s bindings. Apply saves them for that player and updates this match. Cancel discards the draft. Both return to the match menu. Resume when you are ready to play. If the pause ends while editing, the game discards unsaved changes.

In a Classic skirmish, press Escape and wait for **Match paused**. The bottom row shows your current side. Choose **Spectate** to watch, **Play** to join a free-for-all or duel, or **Join Red** or **Join Blue** in a team game. A request resumes play. The game may delay or refuse a switch, and leaving a duel can count as a loss. Reopen the menu to check your side. Restart uses the original lineup.

Escape opens the menu and requests a pause in an offline match. Wait for **Match paused** before stepping away. If the engine declines or withdraws the pause, the menu says play continues. The same rule applies while confirming an action. The Local server panel shows the arena and match limits. Campaign includes the scheduled opponents and skill level. Skirmish includes the bot count, slots and team rules. Quick matches show launch settings. Resume returns control, Restart reloads the arena, and Leave returns to the preceding selection screen. The native renderer still requires Vulkan and a hidden simulation graphics context. Hardware ray shadows remain experimental. Play starts one fixed bot match per profile. Choose Campaign in Classic for single-player progression. Select a stage and skill in the campaign menu. Training unlocks the first four stages. Win all four to advance to the next tier. Reopening Campaign selects the last unfinished arena you played or the first open arena you still need to win. Your last difficulty stays selected. Results show the standings and awards from the game module. Restart, Leave and Quit ask for confirmation during play. A failed write offers a retry. Keep the game open until the result is saved. If recovery is impossible, Alt+F4 offers a separate confirmation to discard the unsaved result. The full campaign run, complete settings and release qualification remain open.

To start a Classic career over, open **Campaign → Reset progress** after any saved match. Check the slot and player name. **Keep progress** is selected by default. Choose **Reset progress** again to clear all ranks, unlocks and awards across the five skills for that slot and content version. Training reopens at skill one. Other careers, your name and your settings stay intact. The menu provides no undo.

In Classic Campaign and Skirmish, select an arena and click its thumbnail or press P for a larger preview. Press Escape to return. Previews come from the verified local installation. Missing artwork leaves the arena playable. The automated catalog checks require an image for every entry.

On a new profile folder, use **Start test** to check mouse aim and the movement and attack controls for the displayed mode. Fire at the orange targets. Press Escape to release the mouse, then adjust sensitivity and vertical inversion. **Review setup** keeps your aim changes in a draft. Apply or skip audio to continue to Video. Check the monitor, display mode, frame limit and vertical sync. Preview a change and choose **Keep** to save it, or return to Setup without previewing. Choose **Apply** in Setup to save your aiming preferences. **Skip to menu** leaves the folder without a new profile or preferences. The welcome page can return until you save a player, controls, a named setup, or settings for gameplay, audio or video.

Open **Setup → Console** or press the backtick key in Setup to inspect or edit the current draft. Type `help` for commands, `list` for settings or `bindlist` for the player's controls. New players see the default bindings. Try `cg_fov 103`, `sensitivity 3.5` or `s_volume 0.18`. Use `reset cg_fov` to restore one default. Tab completes names. Up and Down recall successful commands from this session. Choose **Done** to return your edits to Setup, then **Apply** to save. Escape discards the console draft.

Use `bindactions` to see control names. Try `bind J +attack` to assign a second fire key or `unbind J` to free it. Use `bind J` to check the assignment. A new binding uses the first free slot. Specify `primary` or `alternate` to choose one. If a key or slot is already in use, check the slot labels in `bindlist` before replacing it with a command such as `bind J +attack alternate replace`. Enter `savebinds` to keep control changes for future matches or `discardbinds` to undo unsaved changes before choosing **Done**.

To keep several setups, enter `writeconfig duel` to save a private copy of the current draft. This saves the copy immediately, even if you leave with Escape. Use `configs` to see your copies and `exec duel` to load one into the draft. Choose **Done** and **Apply** to use it in a match. To overwrite or remove a copy, use `writeconfig duel replace` or `deleteconfig duel confirm`. Each player slot in each mode has room for 16 copies. These contain the settings shown by `list`. The console cannot run external files.

Open **Setup → Calibrate** to repeat the test with the selected player's primary and alternate bindings. **Use in Setup** updates the two aiming choices in your draft. Cancel keeps the earlier draft. This is a flat aiming preview. Use a match to judge aiming with the actual field of view and weapons.

Choose **Setup** for the current player and mode. Tab or the up and down arrows move between settings. Use left and right to adjust values, hold Shift for larger steps or use the mouse buttons and wheel. **Restore defaults** changes the draft. **Apply** saves it for the next match. Escape cancels. If a save fails, the draft remains available for another attempt. Settings use separate private saves and can recover the preceding values if the newest copy is damaged. If neither copy is readable, matches use defaults and Setup preserves both files. Restore a backup or choose another slot.

Use **Zoom sensitivity** in Setup to adjust both mouse axes when zoomed. At 100% the original zoom response is unchanged. For example, 75% reduces zoomed mouse movement by a quarter and leaves ordinary aiming unchanged. The console accepts `zoom_sensitivity 75`.

Open **Setup → HUD & effects** to select a crosshair style, health coloring, target names, timer, feedback indicators, team overlay, teammate markers, network graph and railgun colors. You can also reduce gore or hide ejected casings. Effects already disabled by the selected mode stay disabled. **Show crosshair** on the main Setup page overrides the selected style. **Done** or Escape returns to the same draft. Choose **Apply** on Setup to save it.

Older setup files load with defaults for the extra controls. Applying saves the expanded settings to the alternate bank. Older players may reject this format, so keep a private backup before returning to an earlier build.

Open **Setup → Audio** to choose System default or a named output and set master volume for every player. **Test stereo** sends a short, quiet pulse to the left channel, then the right. It uses the effects level shown in Setup, including pending edits. **Apply audio** saves the device and master level separately. To save a change to the player's effects level, also choose **Apply** in Setup. Both levels affect the next match. A zero value on either slider mutes the check and match effects. Music is still disabled.

After changing devices, use **Refresh devices**. If the saved device disappears or changes name, reconnect it or choose another output before starting a match. To change the output during a match, leave the arena first. If both audio saves are unreadable, matches use muted effects until you restore a backup.

In **Setup → Video**, choose a monitor, display mode, frame limit and vertical sync. Borderless (the default) and Exclusive both use the Windows desktop dimensions in fullscreen. Exclusive requests Godot's exclusive fullscreen mode. Windowed offers client sizes that fit the work area. Windows controls the refresh rate. At match start, the desktop renderer fits a 16:9 scene to the window, from 960 × 540 up to 3840 × 2160. Changing the window size during play scales the existing image. Start a new match to allocate a new target. If allocation fails, the renderer tries smaller targets.

Use the arrows on **Frame limit** for presets. Choose **Custom**, press Enter on the row, or start typing a number there. Enter 1 to 1000 FPS, or 0 for Unlimited. Choose **Set** or press Enter to update the draft. Escape cancels the edit. The limit applies to presentation. Vertical sync may keep the actual frame rate lower. Gameplay timing stays independent.

Select **Preview** to try a change. Choose **Keep** within 15 seconds to save it for all players and modes. Escape, losing focus or waiting out the timer restores the previous settings. The confirmation starts on **Revert**. Video changes save separately from the other Setup fields.

If a saved setting makes the menu unusable, run `"QuadRay Arena.exe" --safe-video` from the installation directory. Select the same private state location. This starts in a window and leaves saved preferences intact. Open Video to preview and keep a replacement. A monitor number can refer to a different display after reconnecting equipment.

In **Setup**, open **Controls** to set a primary and alternate input for each action. Choose a cell, then press the physical key or mouse button, or scroll the wheel for weapon selection. Labels use US keyboard positions. Page Up and Page Down change pages. Delete clears the focused binding. When a key is already in use, compare the two assignments. **Swap** exchanges their keys. **Replace** moves the key and clears its old slot. **Cancel** keeps both assignments. Swap requires a key in both slots and a valid input for each action. Escape cancels capture, dismisses a conflict or leaves the editor. Applying controls saves them separately for the next match. It leaves any other Setup edits in the draft.

Choose **Players** to select one of eight local slots for the current mode. Use F2 to edit a name, then **Use player** to save. Renaming a slot preserves its progress. The previous default player uses the first slot. Classic careers stay separate for each validated content version. The last selected slot is restored for each mode. A recovered slot uses the last readable save. An unavailable slot cannot be overwritten from this screen. Keep the entire private state directory when backing up.

Campaign difficulty runs from **I Can Win** through **Bring It On**, **Hurt Me Plenty**, **Hardcore** and **NIGHTMARE!**. Bot selectors use **Nightmare!** for the last level. Saves and game requests keep the original numbers 1 through 5.

Campaign progress and demo recordings are saved separately. If a recording fails, check free disk space. A result marked **Progress saved** still counts. If the game cannot confirm that a match closed, save the result first, then choose **Exit game** and relaunch before playing again. If progress could not be saved, use **Retry save** before exiting.

Use **HUD scale** in Setup to adjust match elements between 75% and 100%. The native view keeps edge groups at the gameplay edges and the sight at the aiming center. Bars outside the 16:9 scene are excluded. The optional Vulkan probe `hud_render_check.gd` runs in an external desktop test project and reads synthetic frames at several output sizes. It is excluded from the player package.

Choose **Skirmish** in Classic for a local bot match. Select Free For All, Tournament, Team Deathmatch or Capture the Flag, then choose a compatible arena. Use **Bots** to adjust the lineup and each skill level. Team games also offer side selection and friendly fire. Open slots reserve space in the local server. The game stays offline. The launcher checks the effective rules, team assignments and bot characters and skills before entering play.

Run `--skirmish-test` with a validated Classic installation to exercise one eligible arena per rule set in the same window. This checks startup, movement, firing and fresh frames. Complete matches, rotation and exhaustive arena coverage require separate checks.

Classic campaign checks require a verified local Classic installation. Run `--campaign-quick` to test catalog loading, the effective bot roster and active play in training at skill one. The game module controls spawn timing. The player checks active opponents again when a result arrives. Run `--campaign-test` to play training at skill five, wait for a real result, write it to an isolated test profile and reopen that profile. A defeat exercises persistence but cannot qualify progression. Neither check modifies career records in the normal profile. See the [single-player interface](../docs/boundary.md#classic-single-player-session-v1).

The skirmish check saves a 103-degree field of view, 7 percent effects volume and custom controls in a disposable slot. It reopens that slot and uses synthetic J and Mouse 4 events for firing and movement.

The launcher prepares the profile-relative `AppData/Local` folder under the chosen private state folder before each startup attempt. This lets Windows graphics components use a local cache on first launch. Keep that folder writable and free of links. The launcher leaves existing cache contents in place.

The executable accepts `--menu-test`, `--verify free,live,classic` and `--match-test free,live,classic`. Use a private test state with the required records, or specify just `free`. The first test opens the menu. Verification requires movement, weapon fire, bot movement and fresh rendered frames. The `--verify`, `--campaign-quick` and `--skirmish-test` checks also require a valid server information snapshot, an acknowledged menu pause with a stationary server clock for at least 750 milliseconds and two server ticks after resuming. Match tests additionally wait for intermission, request a restart and check the new session epoch. Inspect the private window log for each pass and the final `QR_DESKTOP_OK` marker on gameplay runs. Report physical input, audio and hardware coverage separately. Retain the prototype workflow below for comparison.

### Compare two local installations

For Classic, select a skirmish arena and match type, then choose **Direct LAN**. In the Free and Live prototypes the same button on the home screen selects the current training arena. Select Host on the first PC and Join or Spectate on the second. Enter each PC's own private IPv4 address first, the other PC's address second and the same host port on both. Choose **Check files** on the host first. Opening the form alone sends nothing.

The [direct check](../docs/boundary.md#direct-lan-check-v2) compares the selected game type and gameplay files with a trusted peer. It does not authenticate the other PC, open the game server, transfer missing files or start multiplayer. Only loopback has been exercised. Back cancels the check and clears the addresses.

A successful check shows the round-trip time for one exchange in milliseconds, including time spent waiting for both menus to poll. This reading describes the file check only. If a retry makes the timing ambiguous, the menu shows that ping is unavailable. Editing the addresses or changing roles clears the result.

## Play the developer build

Choose a mode, renderer and preset, then press **Start match**. The first Vulkan startup may be slow. The launcher retries a stalled startup once before starting the game. Keep the terminal open. Run one match at a time. Click to capture the mouse. Escape releases it while play continues.

| Control | Action |
| --- | --- |
| Physical WASD or ZQSD on AZERTY | Move |
| Space, Ctrl, Shift | Jump, crouch, walk |
| Left and right mouse buttons | Fire or respawn, zoom |
| Wheel or 1–9, Tab | Change weapon, show scores |
| F5, F10 | Restart map, exit game |
| F6, F7, F8 | Faithful, Enhanced, hardware RT |

**Native** uses the Godot Vulkan RenderingDevice for geometry, model and effect passes, materials, lighting and HUD. The simulation process prepares animated vertices and uses a hidden GL context for legacy state queries. No legacy scene framebuffer or depth image enters the native transport. **Comparison** displays the earlier framebuffer output. Its Classic Faithful option uses the dedicated baseline without graphics hotkeys.

For a traced campaign, choose Classic, Path Tracing and Campaign, then select an unlocked arena and difficulty. The player traces at up to 1280 × 720 and scales the resolved color and depth before drawing full-resolution overlays. This preview uses the built-in temporal filter and adjusts scene exposure before composing the HUD and view weapon. Some effects and surfaces still use raster rendering. It does not enable DLSS. Unsupported devices display an availability message. If a camera frame cannot be traced, the native renderer draws that frame in Faithful mode. A sustained fallback shows an in-game notice.

Use a separate test folder for older versions. They cannot read a player profile or career saved with the new `path` preset. Keep the original save folder intact when comparing builds.

Use `--path-quick` for an automated Classic training start, pause, resume and restart. Use `--path-campaign` for a full training result and save check. Both use a disposable slot and require a verified Classic installation and a supported device. They exercise the actual menu hit areas and check submitted path frames. Neither can establish visual quality, human input feel or campaign completion.

Faithful is the default recovery path. Enhanced adds screen-space effects. RT Shadows uses hardware rays for dynamic shadows from eligible visible meshes. A denied capability selects Faithful. If device or pipeline creation fails, restart in Faithful. Vulkan is still required. The standalone comparison and capture probes retain their 960 × 540 reference size. Complete scene coverage, vendor upscalers, generated frames and online play remain outside this build. Special shader stages, material fidelity and some Live sounds remain incomplete.

## Optional read-only profiles

Use only trusted, lawfully obtained inputs authorized for this use. The project does not supply or download commercial content. Do not select an untrusted archive, a preservation folder, a mod installation, a repository or a sync folder. No keys are needed. Never commit the input records or run directory.

**Classic** uses a clean external copy containing only a baseq3 directory with the nine original numbered 1.32 packages. **Live** supports the two-archive Steam layout and the Campgrounds test arena. It filters media and navigation data at mount time. Local ioquake3 QVMs supply the rules for Live and Free. No Live game executable, QVM, account or service is used.

Run the appropriate input step once per profile. It verifies ZIP readability and records local hashes in the private sessions directory. A changed input fails closed. Review the change before moving the old record aside and pinning replacements. These records detect changes after initial setup. They do not authenticate the original inputs or grant rights.

```powershell
$env:QR_LIVE_ROOT = $null
$env:QUADRAY_DATA = Read-Host 'Clean Classic root'
python -B integration/inputs.py classic
if ($LASTEXITCODE) { throw 'Classic check failed' }
python -B integration/play.py classic --preset faithful

$env:QUADRAY_DATA = $null
$env:QR_LIVE_ROOT = Read-Host 'Local Live root'
python -B integration/inputs.py live
if ($LASTEXITCODE) { throw 'Live check failed' }
python -B integration/play.py live --preset enhanced
```

For later launches set the corresponding variable again and omit the input step. The menu accepts both selectors and passes only the chosen one to its child. With the direct command, clear unrelated selectors. Each launch uses a new home and window project. Each mode and renderer has a separate presentation cache. Keep logs, traces, generated support packages, settings and captures private. Diagnostic captures may contain commercial imagery.

## Checks and reproducibility

```powershell
$env:QUADRAY_DATA = $null
$env:QR_LIVE_ROOT = $null
python -B -m unittest discover -s tests -q
python -B integration/menu.py --check
python -B integration/menu.py --ui-test
python -B integration/play.py free --exercise --preset rt
& ./integration/compare_pair.ps1 -Mode free -Preset rt
python -B integration/play.py free --exercise --preset rt --deny-rt
python -B integration/play.py free --warm --preset enhanced
python -B integration/play.py free --renderer comparison --quick
```

Use one test at a time and inspect the exit status. The RT exercise requires hardware support. The denial check is separate. A quick check is a short activity test. A full exercise requires an intermission. Native `--series` runs three matches in Classic and two in the other modes. Native `--warm` performs five restarts and checks texture pool growth before accepting a match. Exercises use scripted input and silent audio. The comparison helper checks changed pixels and exclusion masks in the most recent completed native pair. None of these tests establishes physical input latency or retail parity.

To compare completed native runs of the same length, set only the Classic input selector and use the following. Choose a new private sessions directory with its own local input record to begin a different comparison series.

```powershell
python -B integration/play.py classic --replay 240 --rate 85
python -B integration/play.py classic --replay 240 --rate 60 --preset enhanced
python -B integration/compare_replay.py 240
```

The deterministic command probe runs without an opponent. Counts from 100 through 10000 and rates 60, 85, 125 or 0 for uncapped are supported. The comparison stops at the first differing stream and record. Commands, authoritative state, trace queries and views are separate evidence. It does not read retail internal state.

## Source layout

The [scene protocol](../docs/boundary.md) defines ownership and stage data. The `.edits` files contain source changes for the pinned upstream tree. Each header gives a path relative to the engine code directory, a one-based line number before that layer, and a count of original lines to replace. Following lines beginning with `+` supply the replacement. The builder applies the common layer, the selected profile, then the native or dedicated baseline changes. The engine sources and their notices remain in the external lab. Godot presentation code, shared-memory layouts and receivers live beside these edits. A private run directory contains the generated project and a separate simulation process. Rendering never steps gameplay.
