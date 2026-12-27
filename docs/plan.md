# Backlog, validation and risk register

## Current V1 priorities

On owner-authorized resumption, develop Classic single-player and ray tracing together. The next milestone is a campaign match with path tracing selectable in the normal desktop player. Verify gameplay, loading, aiming, saving, map transitions and fallback on that path. Finish the offline experience across Classic, Live and Free before resuming LAN. Preserve network work separately. Internet multiplayer comes later.

The original preparation gates and estimates below are historical. The current order above takes precedence. Keep all project writes in the designated workspace as described in [setup](setup.md).

## Three content modes, one gameplay reference

**Quake III Arena is the gameplay reference for every mode.** Keep one simulation for movement, collision rules, prediction, weapon timing, damage, pickups, bots, scoring and respawn. Content selection controls which maps, models, materials, sounds and UI resources are available. Graphics presets are a separate choice. All three modes must have a non-RTX path.

| Planned mode | Inputs | Acceptance before enabling |
|---|---|---|
| **QuadRay Classic** | The player's clean local Quake III Arena installation with the base package and matching official updates. | Deliver P2–P4 here first. Verify package order and module identity with mods and replacement textures disabled. Compare the first match against the Quake III Arena reference. |
| **QuadRay Free** | Original or independently licensed resources. [OpenArena](https://www.openarena.ws/about.html) is a candidate subject to a per-component review of rights, notices and source obligations. | Complete a local bot match on a machine with neither commercial game installed. Verify that every required resource and gameplay module works without commercial data, keys, downloads or caches. Do not promise the original arenas or campaign. |
| **QuadRay Live** | A player's own local Quake Live installation, subject to a separate rights and compatibility review. | Keep disabled pending clearance. Then test a supported arena on a machine with only Quake Live installed, including geometry, entities, pickups, shaders and bot navigation. Reject unsupported content explicitly. No Live rules, native game binaries, matchmaking or server compatibility are implied. |

### Selection and isolation

- At P1, specify a content profile with a mode ID, allowed formats, package precedence, capabilities and failure reasons. Keep personal paths and hashes local. Require explicit selection when both games are present. Show unavailable modes with the reason and offer a deliberate switch to Free when ready.
- Mount only the selected source and approved shared resources. Keep caches, saves and settings separate by mode and data version. Clear mounts and handles on a switch. Never borrow a missing map, sound, asset or game module from another installation. Do not let a content pack choose the simulation or load native code.
- Use synthetic fixtures at P1 to test no installation, each installation alone, both together, corrupt or missing input, denied Live clearance and conflicting virtual paths. Switch away and back after warming caches. Verify identical selections and no cross-mode reads. Keep commercial files and derived outputs outside Git and CI.
- Replay the same timed commands on an identical controlled fixture with matching collision geometry, spawn state, entities and seed across enabled modes. Compare each run against the same Quake III Arena expectations. Different maps need separate content tests. A successful load or a good match on a different map cannot establish gameplay parity.

## Gates and estimates

The owner decides when implementation starts. The ranges below are **incremental active engineering hours**, including integration and review, excluding waiting for assets, legal decisions, hardware or external responses. They are planning judgments, not empirical throughput or calendar promises. The only measured build timings cover clean upstream compilation. The previous optimistic cumulative estimates did not price synchronous renderer queries, host lifecycle, content qualification or compatibility testing.

| Gate | Depends on | Work and acceptance | Hours |
|---|---|---|---:|
| P0, preparation | None | Pins, local builds, synthetic tests, private boundary, evidence and handoff. No port. | Completed |
| P1, reference and host experiments | Separate owner launch | Establish provenance and source licensing. Allocate 8–16 h for deterministic command capture and 8–24 h for lifecycle, clock and fake renderer queries. Reproduce one synthetic sequence twice, unload twice, and compare the two runs. Record a go/no-go. | 16–40 |
| P2, one arena | P1 contracts, trusted local data for map test | 12–32 h for lump, patch, PVS and registration work plus 12–32 h for materials, views and capture comparison. Show one agreed arena with original surfaces and lightmaps, correct view transforms, no missing visible clusters and no growth over five reloads after warm-up. | 24–64 |
| P3, motion and prediction | P1 replay, P2 map | Compare authoritative and predicted state, traces, input timestamps and corrections using the matrix below. Explain or eliminate every divergence. No duplicate movement or collision. | 20–52 |
| P4, Classic first playable | P2 and P3 | 16–40 h for animated players, tags, HUD and audio, 12–32 h for weapon and bot integration, 8–24 h for restart, scoring and regression. Pass the match below. | 36–96 |
| Free qualification | P4 and approved free content | Validate a complete independent resource set, the shared replay and the Free-only match. Publish a list of supported features and required notices. | Estimate after content selection |
| Live qualification | P4 and explicit rights clearance | Test IBSP 47 loading separately from Classic IBSP 46. Check map names, entities, shaders, collision and bot data before the Live-only match. Rerun Classic after switching back. Keep this gate independent of Free. | Estimate after clearance and format review |
| P5, menus and campaign | P4 | Original UI flow, tier progression, unlocks, results, saves, restarts and map coverage. Complete a tier and reload it, then sweep all agreed maps and difficulties. | 40–110 |
| P6, network and mods | P4 and controlled peers | Protocol, pure checks, challenge, snapshots, prediction under adverse conditions, compatibility matrix and safe content handling. Test each client/server direction. Keep unverified mods disabled. | 64–180 |
| G1, upgraded raster | P4 parity freeze | Optional materials, spatial sound, shadows, fog, reflections, particles, HDR and scaling. Show measurable cost, retain identical state and classic fallback. | 24–72 |
| G2, RT research | G1, vendor clearance for vendor route | 16–48 h for device, engine and export checks, 24–72 h for animated geometry, lights and materials, 16–48 h for reconstruction, latency, fallback and artifacts. Deliver a measured decision even if a candidate fails. | 56–168 |
| P7, release quality | Accepted target matrix | Profile stalls, frame pacing, memory, accessibility and presets. Test clean installation, device loss, missing data, long matches, release notices and source rebuild. | 64–180+ |

The previous **96–252 hours** estimate covers the Classic path through P4 only. Confidence is low. Re-estimate the shared profile work at P1 and price Free and Live independently. The existing native build, managed compile and extension smoke reduce setup risk. No frame has crossed the proposed renderer boundary. Re-estimate after P2 using observed hours, first divergences, synchronous callback coverage, shader counts, draw calls and reload behavior. Stop for a design decision if a second simulation, blocking loop or incompatible distribution model becomes necessary.

## Reference protocol

- **Gameplay authority.** Use clean retail Quake III Arena 1.32 as the behavioral target. Record the exact patch and executable identity privately. Use pinned unmodified ioquake3 on Windows x64 as a repeatable comparison harness with matching packages, QVM mode and commands. If it differs from retail, isolate the discrepancy and prioritize verified retail behavior. Label results provisional wherever retail evidence is unavailable. Neither Free nor Live may redefine expected behavior. Target a small base arena such as `q3dm1` only after input qualification. Use controlled fixtures for features absent from that arena.
- **Environment.** Freeze package order, module source and identities, CPU/FP rounding, compiler, architecture, tick source, initial state, map checksum, bot seed, skill, spawn and command ordering. Record actual effective settings after initialization, not just requested values. Start with `g_speed=320`, `g_gravity=800`, `pmove_fixed=0`, `pmove_msec=8`, `sv_fps=20`, `com_maxfps=85`, `cl_maxpackets=30` and `vm_game=vm_cgame=vm_ui=2`. Check the VM mode actually selected. Compare fixed movement separately and test 60, 85, 125 and uncapped presentation. Keep frame generation off for the baseline.
- **Replay.** Capture ordered command numbers, serverTime in integer milliseconds, signed axes, view angles, buttons, weapon and relevant event times. Replay identical commands against the same starting state and snapshot stream. Store raw captures externally. First demand repeatability of reference against itself. Record authoritative state at each command or server step and predicted state at the corresponding prediction boundary. Instrument the reference in a separate controlled build and check that instrumentation leaves observations unchanged.
- **Comparison.** Match command time, snapped velocity, flags, ground entity, weapon state, ammo, health, armor, hits, damage, death, score, events and timers exactly. For origin, pre-snap velocity, trace fractions and normals, report bit differences and maximum absolute error with the first differing tick. Use exact equality by default under an identical toolchain. Any tolerance requires a documented cause, a bounded threshold agreed in advance and a no-drift test. Compare server against server and prediction against prediction. Preserve corrections instead of smoothing over errors.
- **Coverage.** Start, stop, friction, diagonal input, air strafing, jump timing, crouch, slopes, stair lips, wall slides, corners, water, movers, jump pads, teleports, falls, rocket jumps, knockback, hitscan, projectile travel, splash/armor, weapon switching, bot navigation, respawn and score changes. Include 1, 8, 16, 66 and 67 ms command intervals and long-frame catch-up. Compare 10,000 synthetic commands across presentation rates before closing P3. Replaying a demo only tests presentation, event playback and decoding. It cannot certify command generation, movement or authoritative damage.
- **First playable.** Load the local arena through Godot with original textures, models, animations and sounds. Complete a local frag-limit match against a navigating bot with no external networking. Exercise strafe and rocket jumps, pickups, firing and damage in both directions, bot and player death, respawn, HUD scores, end-of-match and restart. Use a second approved local fixture if an item is unavailable. Repeat three times, recording private results, visible defects, frame-time percentiles and input delay. No parity label while any reference gate remains open.
- **Network.** Inspect protocol 71 and legacy 68 separately. Use only owned or explicitly authorized peers. Test clean connect, pure verification, map change, disconnect, latency, loss, reordering and prediction recovery. Record supported client, server, patch and mod tuples. Do not enable automatic downloads or arbitrary native mods. Claim only passing tuples.

## Risks and escalation

| Risk or blocker | Trigger | Owner and response |
|---|---|---|
| Unqualified data | Missing, damaged or unverifiable content | Local operator blocks reference runs, preserves originals and obtains trusted input. Synthetic work can proceed. |
| Cross-mode contamination | A mode reads another mode's packages, modules or cached resources | Block the affected mode, isolate the lookup and repeat the clean-install and switching matrix. |
| Unclear content rights | Free content lacks provenance or Live use remains unresolved | Keep the affected content disabled. Continue independent work on cleared modes. Never redistribute commercial assets. |
| GPL and SDK combination | Import, linking or release would add uncertain terms | Lead pauses that dependency and requests a rights decision. Continue independent tests. |
| Main loop conflict | Sleeps, nested dispatch, process exit or input drift | Host owner isolates the first event and tests explicit pump versus process isolation. |
| Renderer incompleteness | Missing tag, PVS, model or lighting response | Bridge owner inventories synchronous queries before adding features. |
| Visual and load costs | Missing surfaces, slow cold load or high p99 | Presentation owner compares a fixed path and smaller batches, verifies culling and bounds. |
| Physics or prediction drift | Reference repeat fails or one command diverges | Simulation owner minimizes the failing sequence and checks VM, rounding, trace and timing. |
| Vendor or managed runtime failure | Build/export mismatch, missing features or temporal artifacts | Graphics owner keeps stock fallback. Test full clean link and capability denial before enabling. |
| Privacy failure | Unexpected tracked object, path, capture or artifact | Stop publication. Isolate the candidate, document locally and escalate without sending contents. |
| Scope expansion | Mod, campaign or RT work displaces P4 | Lead defers it and updates the acceptance matrix. |

Open owner choices before dependent work are the GPL-compatible distribution route, an approved clean local reference and the eventual hardware and server support matrix. Only the first two affect the initial retail milestone. No production implementation, team dispatch or release is authorized by this document.
