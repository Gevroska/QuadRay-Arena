# Version 1 host experiment

Use the in-tree C++17 contract only inside one build. Reject unknown versions at any future wire boundary. Keep upstream types external. This experiment accepts original fixtures only. There is no game launch or entitlement decision here.

## Selection

Select one numeric mode and one content version explicitly before creating resources. Mode 1 (Classic) requires a verified base and updates 1 through 8 in descending override order and IBSP 46. Mode 2 (Free) accepts only a reviewed independent set with explicit precedence and IBSP 46. Mode 3 (Live) defaults to disabled. Fixture policy 1.1 accepts a single explicitly approved synthetic layer and checks each map as IBSP 47 before activation. The fixture supplier attests to the exact approved version. A version change requires a matching attestation. BSP entries outside the maps directory are rejected. This in-memory test cannot authorize or access an installation. A selection error leaves no active mount. Invalidate previous handles and caches even on failure. Separate writable state by mode and content version. Deny missing data, ambiguous precedence, corrupt packages, path traversal and native modules. Select graphics independently and use faithful raster on capability denial.

## Lifecycle and clock

The creating thread exclusively owns each host, session, event queue and renderer. One simulation owns command generation, file lookup, VM state and collision. Godot owns input ingress, window and presentation. No host sleeps or nested dispatch. A pump delivers at most its positive event budget through a synchronous non-reentrant sink. Copy input by value. References expire on callback return. Reject a null sink, a backward pump, a past event before the last pump, decreasing timestamps, repeated or decreasing order, overflow or invalid enums without state changes. Equal event times are ordered by increasing sequence. Report the oldest delivered age in microseconds, zero when empty. Stop clears the queue. Require stop before destruction or restart. Restart resets the session clock and order. The caller must fence any consumer before destroy.

Use unsigned 64-bit microseconds since session start sampled from one monotonic clock at ingress and pump. Key and button events carry code and pressed state, motion carries raw deltas, focus carries active state in a. Preserve signed 32-bit engine milliseconds and angles, command numbers, signed byte axes and original button and weapon fields. Do not generate command times from presentation. Replay a fixed synthetic stream twice per schedule, compare fields exactly at corresponding boundaries and identify the first mismatch. A synthetic pass establishes transport repeatability only.

## Rendering

Use nonzero generation-scoped handles. Begin registration, copy immutable resources, close registration, then submit ordered frames with multiple views and HUD. Answer bounds, tag, visibility, clipping, token and light queries synchronously on the owner thread. Reject stale generations and bad order. No borrowed pointers survive return. Retire a generation after all readers finish. Map forward, left, up to right, up, back as (-y, z, -x) at unit scale. Conjugate orientation by the same basis. No simulation transform or second interpolation.

## Gate

Require two matching replays, intentional mismatch detection, two unloads with restart, measured queue age and callback latency, synchronous query tests and an external renderer API 8 negotiation. A native fixture does not establish that the real engine can yield. Test scheduling, exit containment and ownership separately before selecting a production route.

## Reproduction and interpretation

Follow [setup](setup.md), including the external reference build. Use Windows x64, the matching UCRT64 C++ compiler, and the stock console editor. Run these synthetic checks from the root with only the lab and editor configured.

```powershell
python -B -m unittest discover -s tests -v
python -B tools/guard.py
python -B tools/boundary.py
python -B tools/boundary.py --gpu
```

The fixture packs each command into five pairs of signed words solely to stress transport. It compares 10,000 commands per pass with the source sequence twice on each schedule and each enabled synthetic mode. The event-driven case has no presentation limit. Simulated queue age differs from measured single-call dispatch time, which can fall below clock resolution. The query timer includes the loop and validation of 1,024 translated tags.

The external caller checks version rejection and required table entries on both reference renderers without starting a renderer. The fixture implements no upstream callbacks. Registration, single-resource bounds, translation, three-cluster visibility, one clipping plane, character tokens, a light gradient and view order have synthetic equivalents. Real world loading, material and font registration, full tag rotation, light grids, polygon and entity submission, dynamic lighting, shader remaps, cinematics, video capture, HUD drawing and all engine imports remain unconnected.

The Godot test exchanges 64 synthetic packets with a child using nonblocking pipes. Version 1 uses two little-endian unsigned 64-bit words for sequence and microseconds. The child echoes delivered events. Sequence zero with the version in the second word requests shutdown. The host checks a five-second deadline per packet. Round trips include startup and presentation polling. They do not measure raw IPC or input-to-photon latency. Three subsequent extension loads each deliver two equal-time events over separate pumps, unregister the exposed method and unload. GPU acceptance requires the actual Forward+ Vulkan device.

## Architecture decision

Continue with a separate local engine process for the first arena experiment. The pinned engine waits in its frame loop, runs its own input pump and can exit the process. Do not call that loop on Godot's main thread. Keep synchronous renderer data with the simulation and use bounded asynchronous presentation. Validate child failure, stalls, clock ownership and real frame transfer before accepting this for play. Preserve the unmodified comparator separately. The process boundary does not settle license compatibility.

## Additional checks

The world inspectors borrow immutable bytes and return detached counts. Use `inspect_world` for IBSP 46 and the separate `inspect_47` for IBSP 47. The latter validates the extra directory entry and its stride without interpreting advertisements. Neither method mounts content or enables a profile. Checks include rendering records, patch dimensions, collision references, relative indices and visibility row sizes. A consumer must clear unused lightmap coordinates on vertex-lit surfaces before interpolation. Counts alone cannot verify visual coverage, navigation or collision.

The original Relay fixtures are deterministic. `arena.resources()` constructs a two-level training court with cover, steps, lightmaps, spawn points and pickups. `avatars.resources()` builds a segmented maintenance robot and its animation table. `glyphs.resources()` supplies the text atlas, numerals, icons and reticles. Each call returns a fresh mapping of virtual paths to immutable bytes. The generators perform no discovery or file writes. The focused tests inspect geometry, sockets, animation bounds, character cells and masks. They require no installation or private data. Generated files, navigation output and engine modules must stay outside the source tree.

The state comparator consumes two independent streams of unsigned 32-bit words. Its caller supplies fixed field names and marks binary32 fields. First differences use zero-based row indices. Compare each server stream with its server counterpart and each prediction stream with its prediction counterpart. Report missing rows and nonfinite discrepancies. A camera sample or client collision query is insufficient to identify the full predicted state.

Use `python -B tools/boundary.py --lighting` with game data unset to test a synthetic scene on Forward+ Vulkan. Compare the source, enhanced output and a known shadow mask. Zero depth excludes the synthetic overlay from lighting.

For the optional stock hardware test, use the same external tools with game data unset and run `python -B tools/boundary.py --ray`. The first run forces capability denial. The second requires either an explicit fallback or three verified readbacks. The shader binding table has one explicit hit-group record. Readback tests a translated triangle at two positions and then a masked instance. A success here cannot qualify gameplay, graphics presets or an in-match fallback.

## Native scene protocol v4

The [source integration](../integration/README.md) keeps the earlier raster output as a selectable comparison. Native mode submits triangles to the Godot engine's global Vulkan RenderingDevice. The renderer creates its own color, distance and depth attachments. The input surface contains no scene framebuffer, depth image or pointer. The game still computes visibility, animation, stage order, texture coordinates and light inputs. The stock driver context remains available for querying stage state. Godot shaders sample textures, apply lightmap and vertex lighting, combine stages and draw particles, models and the HUD. Hardware shadows are opt-in. The implementation is in the integration directory. Private fixtures, generated binaries and local sessions remain external.

The synthetic checker in `tools/boundary.py` documents the little-endian wire layout. The transfer producer owns a slot until publication. A reader claims it, copies the exact packet and releases the slot. Skip a scene on backpressure. Input and simulation remain independent. Number scenes from one within a process. Reject stale or incomplete packets. Restart the process before sequence rollover. Texture IDs refer to immutable per-process uploads, with zero reserved for an absent second texture. On mode change, end the process and invalidate all cached IDs.

- A 64-byte header reports the version, draw count, vertex byte length, missing resources, overflow, counts for world, models, HUD, effects, two-texture passes and dynamic light passes, a presentation time in milliseconds, optional ray section length, sequence and two extension words. The original form sets both words to zero. Version 4.2 puts the nonnegative 32-bit simulation epoch at byte 56 and the tag 0x51520402 at byte 60. Zero is the pre-match epoch. The desktop waits for a completed camera frame from the connected epoch, including after a restart. End the session before the signed epoch counter overflows.
- Vertices use three binary32 position components in engine units, two UV pairs and four normalized color bytes. Each triple is a triangle. Draws reference consecutive spans without sharing vertices.
- Each 144-byte draw stores a column-major model-view-projection matrix, depth range, first vertex, reserved float, stage and blend state, combine operation, reserved word, category, two texture IDs, cull and bias flags, vertex count, signed viewport rectangle and three reserved words. The consumer maps clip space and viewport coordinates into Vulkan on the render thread.
- An optional camera header contains eye, forward, left, up, half-angle tangents, caster vertex count and overflow. A flat array of binary32 XYZ triples follows. Only complete triangles are valid. No temporal history is transferred.

This checker exercises independent synthetic packets. It provides no evidence of a match by itself. Reject version confusion, inconsistent sizes or counts, incomplete texture bindings, malformed spans, nonfinite geometry and truncated camera sections. Host and renderer checks remain separate.
