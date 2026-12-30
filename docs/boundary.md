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

The native producer still requires a hidden SDL OpenGL context. At draw time it uses `glGetPointerv` for vertex, color and texture coordinate arrays, `glGetIntegerv` for strides, viewport and culling, `glGetFloatv` for matrices and depth range, and `glIsEnabled` for array, texture, culling and polygon offset state. It selects texture units to inspect both stages and restores the previous unit. Removing the context requires replacing those queries and the upstream driver initialization and state changes they depend on. Keep this requirement open until a playable run succeeds without that context.

The synthetic integration suite applies all build layers to blank source files for every profile. It checks that native submissions use geometry and omit the comparison color and depth readbacks. It also checks that the developer comparison builds retain their color transfer. This test isolates project edits from upstream code. Runtime acceptance still requires rendering a match with the comparison path disabled.

The synthetic checker in `tools/boundary.py` documents the little-endian wire layout. The transfer producer owns a slot until publication. A reader claims it, copies the exact packet and releases the slot. Skip a scene on backpressure. Input and simulation remain independent. Number scenes from one within a process. Reject stale or incomplete packets. Restart the process before sequence rollover. Texture IDs refer to immutable per-process uploads, with zero reserved for an absent second texture. On mode change, end the process and invalidate all cached IDs.

- A 64-byte header reports the version, draw count, vertex byte length, missing resources, overflow, counts for world, models, HUD, effects, two-texture passes and dynamic light passes, a presentation time in milliseconds, optional ray section length, sequence and two extension words. The original form sets both words to zero. Version 4.2 puts the nonnegative 32-bit simulation epoch at byte 56 and the tag 0x51520402 at byte 60. Zero is the pre-match epoch. The desktop waits for a completed camera frame from the connected epoch, including after a restart. End the session before the signed epoch counter overflows.
- Vertices use three binary32 position components in engine units, two UV pairs and four normalized color bytes. Each triple is a triangle. Draws reference consecutive spans without sharing vertices.
- Each 144-byte draw stores a column-major model-view-projection matrix, depth range, first vertex, reserved float, stage and blend state, combine operation, reserved word, category, two texture IDs, cull and bias flags, vertex count, signed viewport rectangle and three extension words. These identify a projected light pass, the overlay class and an optional HUD role. The consumer maps clip space and viewport coordinates into Vulkan on the render thread.
- An optional camera header contains eye, forward, left, up, half-angle tangents, caster vertex count and overflow. A flat array of binary32 XYZ triples follows. Only complete triangles are valid. No temporal history is transferred.

Material use v1 reserves the draw word at byte 88 in desktop raster camera packets (`0x51520404`). Zero is unassigned. A qualified static world draw may carry `0x51550000 | use_id` with a nonzero 16-bit selector. If camera submission falls back the producer clears the word. The consumer overwrites it in the GPU copy before setting shading flags. Unknown or ineligible selectors leave base shading intact. The legacy checker still requires a zero reserved word in the earlier formats it accepts. See [material selection](scene.md#material-use-v1).

This checker exercises independent synthetic packets. It provides no evidence of a match by itself. Reject version confusion, inconsistent sizes or counts, incomplete texture bindings, malformed spans, nonfinite geometry and truncated camera sections. Host and renderer checks remain separate.

## Classic single-player session v1

The game VM owns the roster, skill, match rules, rank and awards. The Godot host chooses a campaign index and a skill. It can only start a stage unlocked in the current slot. The session worker reads the local arena list after input verification. No package names, source text or textures are stored in the repository. Never evaluate a descriptor string as a command.

- The catalog is an immutable ordered array of records with integer index in 0 through 25, display title, safe map identifier, opponent labels, frag limit and time limit in minutes. Entry 0 is training, entries 1 through 24 form six groups, and entry 25 is the final. Resolve special entries by their tags. Preserve the effective order of ordinary single-player entries. Reject missing, duplicate or unsafe records. Keep display text separate from command tokens.
- Start requests pass the zero-based stage and a skill in 1 through 5. The host resolves the identifier internally before starting the authoritative single-player game. A restart reloads the same stage and skill. No fixed opponent is injected in campaign matches.
- Observe the original game module's results without consuming, changing or reordering its command. Only accept one complete local result per connected epoch. Reject invalid or incomplete standings. The owner thread alone may apply a verified result to the selected profile. Tied ranks retain the shared place and use one-based display ranks. Store accuracy medals at the reference threshold and preserve impressive, excellent, gauntlet, frag and perfect counters.
- A failed save keeps the result available to retry. An abandoned run cannot confer awards or unlock another arena. Completed records survive restart, menu navigation, relaunch and changes to other profiles. Never let a discarded session or stale render callback submit a result.

### Interface rules

Only the Godot owner thread sends control messages. The worker holds all private package handles only during preflight. Pass C++ stage records by value and expose the display fields as copied JSON, never file paths. Begin a catalog request with CATALOG. Poll CATALOG_STATUS for CHECKING, a CATALOG response containing a JSON array, or a terminal failure code. The loaded catalog belongs to that state directory and is cleared by changing the root. CATALOG_KEY returns a SHA-256 digest of the canonical input version and archive records without the installation path. Use this digest to isolate campaign saves. An exclusive file handle protects the save directory across processes. Recheck hashes before play. STAGE requests have two bounded decimal fields, the zero-based stage and the one-based skill. They select Classic only. Reject invalid or extra fields. Use the existing STOP and STATUS lifecycle for matches.

Campaign roster v2 uses the existing bot fields of QRCampaignBus in a paired native build. Catalog loading resolves each opponent to a unique local AI file. The owner copies the expected entries into the suspended child's mapping. The game VM alone creates the bots. Verify each active character, team and skill exactly once regardless of slot order. Multiple opponents may use the same descriptor. Reject distinct descriptors sharing an AI file because the observer could not distinguish them.

Delayed spawns can outlast the first playable frame. STAGE_ROSTER returns PENDING until the server observes the entire roster, READY after verification or STAGE_RULES on rejection. The server allows 30,000 milliseconds of simulation time for the initial roster and resets the observed count on a new server. ACCEPT allows immediate input. If bots are still joining, defer installation persistence to STATUS in the same epoch. Bind both RESULT and FINALIZE to the epoch accepted on first display, including after the installation is saved. Recheck active bots, local slot and server identity in the postgame call before publishing. A later valid observation cannot repair a rejected result.

Each campaign match allocates a fresh QRCampaignBus. Its QRBus prefix retains the existing scene format. A suffix contains signed 32-bit publication state, result epoch, local player slot, game type, skill, frag and time limits, a 64-byte map field and a 1024-byte command buffer. The map and command are NUL-terminated. The server identifies the active loopback client independently of bot slot order. A single writer publishes a complete result after the module supplies the command. Validate the epoch, stage, difficulty and user slot before persistence. Results are immutable while the desktop reads them. The producer exchanges a zero publication state for one after copying the command, or minus one on overflow or failed roster verification. The consumer uses an interlocked read before accessing the record. RESULT polls the current game. FINALIZE atomically changes a pending zero to minus two to abandon a match. If publication wins this race, consume the existing result before leaving. Validate the map, game type, skill, limits, participant count and local slot before awarding progress. Store no raw client names, commands, private paths or timestamps in the public tree. A completed result is consumed once, with explicit retry on a failed save. The six award counts are accuracy, impressive, excellent, gauntlet, signed frags and perfect. Accuracy is one at 50 percent or better and zero otherwise. The other counters use the game VM's values.

Desktop v9 appends eight one-byte values indexed by client slot. In a campaign the server records the one-based opponent index in the verified stage roster at postgame, before publishing the result. Zero denotes the player, an unused slot or an unresolved identity. The desktop reads these bytes only after accepting the matching epoch and standings. It looks up each valid, unique index in the original stage catalog and includes the optional `opponent` identifier in that result row. Unresolved rows retain their slot labels. Names never affect ranking, awards, persistence or unlocks. The developer mapping has no such suffix.

## Setup console v1

The Setup page opens an in-memory console for the selected mode and player. Only the Godot owner thread operates it. Opening copies the current Setup draft and the player's control bindings. A player with no saved controls uses the same default bindings as a new match. An unreadable binding bank disables binding queries and edits without resetting it. The console clears input, output, history and in-memory drafts when it closes. History never crosses player or mode boundaries.

Run one local command per line, up to 96 printable ASCII characters. Accept a leading slash or backslash. Reject command chaining, embedded controls, paths, command substitution, unknown names and invalid numeric values. Do not execute text in the engine, file system or shell. Only known settings may change. The console displays the Setup draft, which can differ from the configuration used by a running game.

Use Tab for completion and Up or Down to recall lines. Escape cancels the console draft. Done returns a validated copy to Setup. Only Apply in Setup makes the draft active for future matches. A stale page or invalid result cannot write a different player's settings. The existing numeric Setup protocol remains unchanged.

### Console controls v1

Commands use the same 23 numeric actions as Controls. A key name identifies a physical position. Use `bindactions` to see the action tokens. A plus sign is part of a recognized action such as `+attack`. No command string is sent to the game. A wheel pulse is valid only for weapon selection.

Each console visit starts with a detached copy of the selected player's controls. `bind` and `unbind` edit this copy. An occupied key or slot requires explicit replacement. `savebinds` checks the current page, owner, root and original save generation before writing a separate binding bank. On failure the draft stays open. `discardbinds` restores the last saved copy. Done requires a clean binding draft. Escape cancels unsaved edits. Applied controls take effect on the next launch of a match and remain independent of numeric Setup copies.

### Named Setup copies v1

Use `writeconfig duel` to save a private copy of all 29 numeric Setup settings. It takes effect immediately as a saved copy, even if you cancel the draft. Use `configs` to list names and `exec duel` to load a copy into the draft. Check the settings with `list`, then choose Done and Apply to use them. To replace or remove a saved copy, enter `writeconfig duel replace` or `deleteconfig duel confirm`. Removal drops the entry from the current list. The recovery bank can still contain the previous copy.

Each mode and player slot has room for 16 names of up to 24 characters. Start with a letter and use ASCII letters, digits and underscores. Commands fold names to lowercase. Names are dictionary keys inside the player's private pair of config banks. They never select a path or supply executable text. The banks exclude identity, bindings, hardware settings and campaign data. Only a complete, validated Setup snapshot can enter the draft.

The host checks the active page, mode, slot and storage root for each operation. It opens the bank on first use and retains its generation until close. On a stale write, reopen the console to read the current copies. Failure to open the bank leaves ordinary Setup editing available.

## Native scene size v1

The desktop snapshots the physical window size on the Godot owner thread at match creation. It passes a copy to the render thread. A 16 by 9 grid uses the largest whole multiplier fitting both axes, clamped to 60 through 240. This retains the camera projection and centered aspect ratio, including on ultrawide displays. A window resize during play scales the current scene until the next match.

The renderer allocates matching color, distance, depth and shadow images. On a recoverable attachment or framebuffer failure it releases the partial set and tries smaller sizes in descending order, using 1440p, 1080p, 720p and 540p as applicable. It reports the actual size. Exhausting the list fails initialization. The desktop retains its saved display choice.

### Match HUD layout v1

The last draw word at byte 140 describes a flat draw. Zero means unspecified, 1 means sight, 2 means score header, 3 means text, 4 means number and 5 means weapon selection. Other values are invalid. The overlay class at byte 136 uses 2 for a separate no-world model view. The camera section distinguishes gameplay from standalone menus. Consumers that ignore the hints still receive the original vertices and viewport. Hints contain no resource names.

The render thread groups quads in packet order and anchors edge panels to the aspect-fitted gameplay area. The source rectangle expands 640 × 480 to 960 × 540. Multiplying X by 0.75 restores uniform units for VM graphics. With the default `con_scale` of 1, the client draws console notifications directly in 8 × 16 pixel cells on a 16-pixel row grid. The renderer separates these cells before grouping neighboring VM text from the same font batch. Notifications keep a top-left origin and equal scaling on both axes, including when a scoreboard is visible. Central content scales about the center. Small model views use the same anchors, their own clip bounds and a near depth range. Full-width blends retain their original bounds. A scoreboard can use the fallback texture for its header.

An unobstructed single sight quad uses a Godot canvas pass at output resolution. Its center rounds down on odd dimensions. A later overlapping HUD run keeps the sight in submission order in the scene. The main thread detaches the borrowed texture before the render thread retires the images. Camera transforms, input coordinates and the simulation clock are independent of these draw adjustments.

HUD scale is a local presentation preference from 75 to 100 percent. Older configuration and setup records acquire a 100 percent default after digest verification. The SETUP wire omits HUD scale in all versions.

The 960 × 540 viewport in the draw packet defines the source coordinate system. The vertex shader maps it to normalized clip coordinates. The Vulkan framebuffer determines the raster size. Ray dispatch and shadow lookup use the same extent as scene distance. The display, sampling rate and dispatch dimensions cannot modify input timestamps, gameplay or the simulation clock. The standalone inspection tools keep their original capture dimensions.

## Desktop demos v1

The game records one optional clip per offline match. The owner thread may send `RECORD_STATUS epoch`, `RECORD_START epoch` and `RECORD_STOP epoch` only during an acknowledged hold of the current match. Reject input during playback, after shutdown or when a request is pending. The epoch is a positive signed 32-bit generation. The 64-bit interlocked request uses that epoch in the upper word and 2 for start or 1 for stop in the lower word. Zero means no pending request. Resume on a queued start. Keep the menu open for a queued stop. The client thread handles the request on its next frame using a fixed recorder command and the existing demo writer. No caller path or command text enters the engine. A start requires a valid local snapshot and disabled networking. Do not change the simulation clock or enable synchronous gameplay for recording.

The client publishes a signed 32-bit recorder state. Zero means idle, 1 means recording, 2 means the file has closed and −1 means failure. The host reports `READY`, `RECORDING`, `SAVING`, `SAVED` or `FAILED`. The archive worker reads only a closed recording from this session. On leave, let the client finalize, then join any archive worker or save the closed recording before private session cleanup. Retain the private session if archiving fails. At the start of the client frame, sample the desktop shutdown request before processing recording commands. If shutdown was already requested, dispatch the fixed engine quit command immediately after the recorder step so buffered waits cannot delay exit. If shutdown arrives after the sample, the recorder may still close in that frame. Quit dispatch waits for the next client frame. The host still requires confirmed process exit before cleanup or a new match. Separate recording and playback from campaign results, content selection and save credit.

The owner sends `DEMO_LIST mode` and polls `DEMO_LIST_STATUS`. A successful reply starts with `DEMOS` and contains up to 256 newest mode-local IDs, each with a UTC timestamp and a random suffix. `PLAY_DEMO mode id` starts asynchronous verification. The local archive uses protocol 68 or 71, a 512 MiB limit, length-bounded messages and an exact end marker. A Windows current-user DPAPI receipt binds the recording digest to the ID, mode, protocol, input fingerprint and applicable VM support bundle. The receipt protects local metadata. It does not encrypt the demo or establish trust against other code running as the same user. Do not import external recordings. Only playback verifies the full archived file and checks the content fingerprint against the current installation.

The host stages a verified copy under the disposable home folder, holds a read lock and permits demo lookup only in that home game directory. The dedicated playback child receives a fixed demo command instead of a map command. The signed 32-bit playback state is 1 while loading, 2 for active snapshots, 3 at normal end and −1 for failure. Start a fresh presentation epoch for playback. Ignore gameplay input and return to the browser on Escape or completion. A demo measures presentation. It does not prove command replay parity.

### Demo transport v1

The host sends `DEMO_RATE quarters` with 0 for pause or 1, 2, 4, 8 or 16 for ¼× through 4×. The default is 4. `DEMO_TIME` returns `TIME milliseconds` relative to the first active snapshot. All three transport fields use signed 32-bit integers. The client writes the last applied position, initially −1, and carries fractional milliseconds across frames. The host writes the rate and sets an immutable seek target before launch. The client adjusts elapsed time only for the demo decoder. Live simulation and server time are unchanged.

`SEEK_DEMO mode id milliseconds quarters` requires a new session. Close the prior child, validate the same recording again and rebuild from the beginning with client steps of up to 200 ms. Consume the stream in order. Never jump to an arbitrary byte offset. Silence the audio callback during pause and rebuild. Stamp packets with epoch zero during catch-up. Publish epoch 1 only when the target is reached. Keep the loading screen until a matching camera frame arrives. Reset the stall deadline as the decoder advances. Going past the end returns to the browser. The playback rate affects event timing. Sound samples keep their original pitch and duration.

## Desktop pause control v1

Every offline Windows match starts with the same desktop mapping. A path-traced session adds the optional view stamp described in [scene transport](scene.md). The existing native scene and campaign regions precede a 32-bit version word (0x51524409), a signed 32-bit pause request and a signed 32-bit pause acknowledgement. Desktop mapping v9 retains audio fields from v2, sides from v3, team orders from v4 and live skirmish edits from v5. It preserves the demo request, recorder state, playback state and transport fields from v6 and v7. The signed 32-bit skirmish exit epoch from v8 precedes eight unsigned bytes for campaign opponent identities. The host initializes both pause fields to zero. Reject unpaired builds. Developer scene transfers retain their original layout.

The Godot owner thread sends PAUSE 1 or PAUSE 0 while a simulation is live. A READY reply acknowledges delivery only. The server checks for exactly one active loopback player, no other connected human and disabled networking before requesting its built-in pause. Bot connections do not prevent pausing. The engine retains the final decision. Only the server updates the applied flag. Both sides exchange the control words with interlocked operations. PAUSE_STATUS returns PAUSED or RUNNING followed by the last observed simulation time in milliseconds. Use that time for diagnostics only. A paused server keeps its simulation time stationary. The Godot menu, rendering and control transport remain live. Resume, restart and teardown clear the request. Release the engine pause only if the desktop set it and its modification counter is unchanged. Each match gets a fresh mapping.

## Classic skirmish side selection v1

The Windows x64 mapping stores side selection in two aligned, interlocked 64-bit integers. The host writes a request and the local server publishes a separate observation. Zero means empty. The high 32 bits hold the positive map epoch. The low 32 bits hold one plus the side number. Side 0 means play, 1 means red, 2 means blue and 3 means spectate. Free for all and Duel allow 0 and 3. Team deathmatch and Capture the flag allow 1, 2 and 3.

During a confirmed offline pause the Godot owner thread sends `SIDE_STATUS epoch` for the displayed Classic skirmish. A valid reply is `SIDE epoch rule current`. The current side comes from the local client's roster entry, even when the camera follows another player. Sending `SIDE epoch side` can queue one change to an allowed alternative for that same epoch. All fields are canonical decimal integers separated by single spaces. A stale, unavailable or pending request returns `BUSY`. The menu resumes play on `QUEUED`.

On the next server sample the engine consumes the request once. It checks the epoch, connection, local slot, isolation, rules, intermission and roster before passing a fixed team command to the server's client command handler on that tick. The game module decides eligibility, cooldowns, penalties, duel rotation and team balance. A fresh roster read after dispatch reports the actual outcome, even if another pause precedes the next tick. Validate the requested side on first acceptance. On an automatic round change, accept a valid side chosen by the game for the new epoch, including a duel spectator. Choosing Restart in the menu creates a fresh session with the original lineup. Quick matches and campaigns have no side controls.

## Classic team orders v1

The v4 mapping appends two aligned 64-bit words. Only the local server writes them. The first is zero until an isolated, active player has an active bot on the same team. It uses the same side and epoch encoding as the roster observation. The second holds the last order dispatched to the client command handler, initially zero. Read both with interlocked operations. Dispatch does not prove that the game module accepted a message or that a bot acted on it.

The Godot owner thread sends `ORDER_STATUS epoch` during an acknowledged offline pause. Require the exact reply `ORDERS epoch rule side` for the displayed roster. On activation check again and send `ORDER epoch rule side order` using canonical decimal fields. Valid orders for both team games are 0 to claim leadership, 1 to request accompaniment, 2 to camp, 3 to report and 4 to step down. Team Deathmatch also allows 5 to roam. Capture the Flag allows 6 to defend and 7 to get the opposing flag.

A side change and an order share one request slot. Zero is empty. The high 32 bits hold the positive map epoch. The low word uses bit 16 for orders, bits 12–15 for rule, bits 8–11 for side and the low byte for one plus the order. The menu resumes on `QUEUED`. Reject unavailable or stale requests with `BUSY`. The server consumes each request once on a live tick and checks the full code against the current context, including a friendly bot. It sends a fixed team message through the local player's normal command handler. No caller-supplied message, player name, team text or target crosses the boundary.

## Classic skirmish bot changes v1

The Godot owner thread sends `LINEUP_STATUS epoch` for the displayed Classic skirmish during an acknowledged offline pause. The reply is `LINEUP epoch rule side revision capacity count` followed by one `catalogIndex skill team` triple per bot. All numbers are canonical decimal fields separated by one space. Capacity excludes the local slot and includes open slots. Catalog and lineup indices start at zero. Skills run from 1 through 5. Teams are 0 for individual games, 1 for red and 2 for blue. The lineup identifies scheduled bot entries even when duelists rotate through spectator slots.

Check the same report before sending `BOT_ADD epoch rule side revision catalogIndex skill team` or `BOT_DROP epoch rule side revision lineupIndex`. The native host resolves the name and character from the local catalog. Desktop mapping v5 appends a signed 32-bit lineup revision, signed 32-bit requested revision and one bot specification in the same format as a launch entry. The host initializes a skirmish at revision 1. Only the server updates the lineup and increments the revision after launch. Disable edits at the maximum positive revision. The host writes the payload during the hold before publishing the shared side request with an interlocked exchange. Use the same epoch, rule and side fields as team orders, with bit 17 instead of bit 16. The low byte is 1 for addition or 2 plus the lineup index for removal. A pending or stale request returns `BUSY`.

On `QUEUED`, resume play. The isolated server rechecks the context, revision, free slots and actual lineup on the next live tick. Match duplicate entries in ascending slot order by character, skill and team, allowing queued duelists. Reject different catalog names that would match the same character, skill and team. Never drop a human, the only bot or a team player's last opposing bot. Submit an addition directly to the running game module. If a team bot enters as a spectator, verify its character and skill before requesting its team through the bot's client command handler. Check the actual slot and team before reporting success. Remove a new bot that fails verification. A refused request leaves the previous lineup in place. Check the next pause for the effective count. Automatic rounds retain the edited lineup. A menu restart recreates the launch request.

## Local server information v1

On opening the match menu or a confirmation, the Godot owner thread sends `SERVER_INFO`. The native host borrows the active mapping for the call and returns a space-delimited snapshot in this order.

```text
SERVER 1 epoch kind map rule frags minutes captures slots bots skill friendly
```

All numbers are unsigned decimal text. The epoch must match the positive server generation displayed by the client. A disconnected, rejected or changing session returns `SERVER_UNAVAILABLE`. The menu discards invalid replies and clears its copy on disconnect, epoch change, resume or leaving the match. A matching camera frame permits a fresh snapshot after reconnection. A missing snapshot never blocks a pause or changes match state.

For `campaign` and `skirmish`, the server rules must match the selected catalog entry and request. The map is a validated identifier of at most 48 ASCII characters. Rules 0 through 4 denote free for all, duel, campaign, team deathmatch and capture the flag. Zero disables a limit. Slots include the local player. Campaign reports scheduled opponents and skill 1 through 5, even while bots spawn. Skirmish reports the verified bot count and uses a zero skill field because each bot has its own skill. Friendly fire uses 0 or 1. For `quick`, show only the launch settings. The zero bot count in that reply means unknown. No user names, addresses, paths, server strings or commands cross this interface.

## Classic appearance v2

The owner thread requests `APPEARANCES` while idle. A cancellable worker rechecks the selected Classic installation without writing a pin, walks packages in descending priority and returns a snapshot through `APPEARANCE_STATUS`. Poll until the reply changes from `CHECKING`. A successful reply starts with `APPEARANCES` and contains up to 256 space-separated identifiers in lexical order. An empty set still allows a reset to the mode default.

Each identifier contains two nonempty segments separated by one slash. Only lowercase ASCII letters, digits, underscores and hyphens are allowed within a segment. The total limit is 48 bytes. Keep at most 4,096 model or skin records. Require nonempty lower, upper and head models, animation metadata and three corresponding skin files. Reject ambiguous members within one package and respect higher-priority shadows. Presence alone cannot verify the meshes, animations or team substitutions.

The existing preview call uses selector 2 and a zero-based index. It returns a copy of the local icon or no data. Limit icons to 512 KiB each and 8 MiB total, validate their CRC and decode them with the bounded image reader. The menu releases the current texture when the selection changes. `CLEAR_APPEARANCES` releases the native snapshot. Stop and root changes also invalidate it.

Selectors 3 through 138 copy one part at the same choice index on the owner thread. The first three parts are lower, upper and head MD3 files. Next come the animation table and three corresponding skins. Selector 10 returns a newline-delimited texture table. Direct basenames precede optional shader stems marked with `*` and hidden surfaces marked with `!`. Hidden surfaces have no image bytes. Selectors 11 through 138 return the corresponding bytes. An unavailable part returns no data. Virtual names never become filesystem paths.

Only the menu opts into pose capture. The worker limits this additional snapshot to 8,192 records and 160 MiB of raw members. Each MD3 part may use 8 MiB, each texture 2 MiB and each skin or animation file 64 KiB. Scripts have limits of 512 KiB each and 4 MiB total. The reader recognizes `surfaceparm nodraw` and static map and clampmap arguments of matching player materials. A skin with one extra grouping directory may resolve the same model’s basename within its own table. If every grouped surface shares one extra letter suffix, remove it only when the resulting names match every mesh surface exactly once. The reader prefers local player textures and can use a referenced effects or sfx texture when a direct image is absent. It never executes a shader. At most 128 entries per model are exposed. A selection decodes at most 16 distinct textures with dimensions up to 1,024 on each side.

The panel waits 120 ms after selection and creates a separate Godot world. Keyframes keep the source axes and game units. The root maps forward, left and up to Godot +Z, +X and +Y. The torso attaches to the legs and the head attaches to the torso. Interpolation and rotation use menu time in seconds and never advance gameplay. Changing selection or closing the list releases the viewport. Missing parts, unsafe transforms and unsupported materials leave the portrait fallback available.

Save the choice separately for each Classic slot in two alternating banks. An empty string requests the mode default. Each `PLAYER` resets the match selection. A subsequent `LOOK` carries a validated identifier. The launch worker rechecks membership against the actual installation before writing the model and head model to the disposable configuration. Missing entries require an explicit replacement or reset. Free and Live use their own defaults.

## Local player selection v1

The owner thread selects a slot from zero through seven per content mode. Unversioned profile banks store the display label and graphics preset. A separate pair of banks stores each versioned career for that slot. Changing the label preserves stage progress and awards. The default slot remains zero. An unavailable profile is never replaced with an empty one. The menu uses the last valid bank's modification time and breaks ties by generation. Ordinary menu saves advance the generation across slots. To prevent a nearly exhausted slot from exhausting other counters, generations at or above 2^30 no longer participate in that sequence. Use fixed mode and slot ordering for remaining ties.

After root validation and before starting a match, send PLAYER followed by a space and a label of 1 through 31 ASCII characters. Allow letters, digits, internal spaces, periods, underscores and hyphens. The native host repeats validation and copies the label by value into the worker request. Only that bounded value can become the quoted name in the disposable local configuration. Reject controls, delimiters, invalid characters and attempts to change the player during a match. Keep labels out of host status messages and source control. The local game module can include names in its private engine and match logs. Keep all logs in the private state directory.

### Classic career reset v1

The campaign catalog offers reset only after a recorded result, including a loss. The confirmation identifies the current player and slot. Default to keeping progress on entry or focus loss. Escape cancels. An explicit confirmation emits one request on the Godot owner thread. The host checks that the game is idle, the open versioned career belongs to the selected slot and state directory, and the native catalog key is unchanged.

Commit an empty set of 130 result rows, zero medal totals, stage zero and skill one through the existing bank writer. Preserve the active player settings. The previous bank remains available for corruption recovery until a later save replaces it. A failed reset keeps the in-memory results and requires a fresh catalog and save read before play or another confirmation. Keep other slots, content versions, player preferences and original game files untouched.

## Player setup v3

The owner thread sends PLAYER and then SETUP before a direct launch or when opening a roster or campaign. Subsequent matches and restarts in that selection reuse the same snapshot. A new player or state root clears the previous selection of settings. SETUP starts with the 13 original unsigned ASCII decimal integers separated by single spaces. With custom HUD or effects values, append a space, the version digit 2 and all 14 HUD integers, each preceded by a space. For custom zoom sensitivity, use the version digit 3 instead and append the zoom percentage after the 14 HUD integers, even when those HUD values are all defaults. The payload after the first space is at most 128 bytes. Reject missing, extra or invalid fields as a unit with SETUP_INVALID. The host copies validated settings into the match request by value and checks them again when writing the disposable local configuration. No saved string becomes a command.

| Field in wire order | Allowed values | Default |
| --- | --- | --- |
| Mouse sensitivity in tenths | 1–300 | 30 |
| Invert vertical mouse movement | 0 or 1 | 0 |
| Field of view in degrees | 75–130 | 90 |
| Zoom field of view in tenths of a degree | 100–750 | 225 |
| Automatic weapon switch | 0 or 1 | 1 |
| Weapon display | 0 or 1 | 1 |
| Simple item icons | 0 or 1 | 0 |
| Crosshair display | 0 or 1 | 1 |
| Crosshair size in game units | 8–64 | 24 |
| Reduce pitch and roll bob | 0 or 1 | 0 |
| Impact marks | 0 or 1 | 1 |
| Frame rate display | 0 or 1 | 0 |
| Effects volume in percent | 0–100 | 18 |

| Extension in wire order | Allowed values | Default |
| --- | --- | --- |
| Crosshair style | 0 for profile default, 1–10 for a numbered style | 0 |
| Health-based crosshair color | 0 or 1 | 1 |
| Target names | 0 or 1 | 1 |
| Match timer | 0 or 1 | 0 |
| Award indicators | 0 or 1 | 1 |
| Attacker indicator | 0 or 1 | 1 |
| Low ammo warning | 0 or 1 | 1 |
| Team overlay | 0 off, 1 top right, 2 bottom right, 3 bottom left | 0 |
| Friend markers | 0 or 1 | 1 |
| Network graph | 0 or 1 | 1 |
| Reduce gore | 0 or 1 | 0 |
| Hide ejected brass | 0 or 1 | 0 |
| Rail core color | 1–7 | 4 |
| Rail ring color | 1–7 | 5 |
| Zoom sensitivity in percent, v3 only | 10–300 | 100 |

The desktop client applies the zoom percentage to both mouse axes after the game module's zoom factor and before calculating angles. When the module reports its normal factor of 1, the client leaves input unchanged. At 100 percent the client skips the extra multiplication. The game module retains control of zoom transitions. The renderer never infers zoom from the displayed image or modifies aim.

A hidden crosshair stays hidden regardless of style. A visible crosshair with style zero keeps the mode default. The game module indexes ten shaders modulo ten. Styles 1 through 9 select b through j and style 10 selects a. Free and Live use original generated reticles in the desktop support bundles. Rail colors follow the game module's blue, green and red bit flags. Reduction switches can disable effects. Leaving them off preserves mode restrictions.

Keep the existing bank envelope. Accept only complete schemas. Setup supports the original 13 settings, the 27 including HUD effects, the 28 including HUD scale and the 29 including zoom sensitivity. Named configurations support the latter three. Validate old digests against the original fields and add defaults only to the editable copy. Store the draft only on Apply. Use a separate pair of versioned setup banks for each mode and slot under the private state root. Each bank carries its own generation, settings, version, profile identity and digest. Use the same validation, stale writer checks and recovery procedure as player saves. Setup does not change career generations or the selected player. New matches read the saved values. A fresh slot starts with the defaults above. When setup cannot be read, use defaults for play and keep the settings editor read-only. Report recovery or unreadable settings on the Setup screen.

## Desktop audio v1

The Godot owner thread manages the menu test and output selection. Load only the verified Windows x64 SDL2 library in the Free runtime directory. All three profiles must package the same digest. The menu and the child simulation own independent instances. Open playback only. Treat enumeration as a snapshot and reject ambiguous labels. Keep names in local memory. Save only a lowercase SHA-256 digest of the selected UTF-8 name or an empty string for system default, plus master volume as an integer percentage from 0 to 100. Both values use a shared pair of private audio banks.

SOUND_LIST returns DEVICES followed by a line per output, with a 64-digit key, a space and its display label. SOUND_TEST accepts an integer level from 1 to 100 and an output key. A single dash means system default. Queue a left pulse then a right pulse with a silent tail, in signed 16-bit stereo at 48 kHz. SOUND_POLL reports PLAYING until the queue drains, then IDLE. Close the device on error, focus loss, draft change, SOUND_STOP, page exit or teardown. No playback is triggered by opening the page. A completed queue cannot establish what the player heard.

PLAYER clears the previous output selection. SOUND_OUTPUT resolves a key against a fresh enumeration before launch. The worker receives a copy of the validated label. Before resuming the child, write a signed 32-bit output acknowledgement initialized to zero and a 1025-byte NUL-terminated UTF-8 field in the private mapping. An empty field requests the system default. The child supplies the name directly to SDL and publishes 1 on open or −1 on rejection. Require success for a selected device before accepting the match. Default output failure permits silent play. SOUND_STATUS distinguishes SELECTED, DEFAULT and NO_OUTPUT without disclosing a name.

Multiply the player's effects percentage by the shared master percentage and round the product divided by 100 to the nearest whole percentage. Preserve zero as mute and use at least 1 for a positive product. Send the scaled value only in the match setup snapshot. Preserve the player's saved effects value. The original engine mixer still owns gameplay sounds. The menu check and volume controls never supply gameplay timestamps or advance the simulation.

## Display settings v1

The Godot owner thread manages the main window across all profiles. The launcher requests fullscreen except for `--safe-video`, which requests a 960 × 540 window before scripts run and skips the saved display choice. The packed project defaults to a window for recovery. Automated gameplay checks use the standard fullscreen path without loading or saving display preferences.

Save a separate pair of private display banks. Accept only the six integer fields in `display.gd`. Monitor −1 follows the primary screen. Nonnegative monitor ordinals refer to the current desktop enumeration. Mode 0 means borderless desktop fullscreen, 1 means exclusive fullscreen and 2 means windowed. Use Godot's corresponding window modes and verify the selected mode and dimensions after the transition. Width and height are window client pixels from the size list. Allow room for decorations. FPS 0 removes the presentation cap. Sync 0 requests disabled vertical sync and 1 requests enabled sync. Keep refresh and the monitor inventory in memory only. Do not change the Windows display mode or simulation time.

Each preview copies the requested values and the screen list. Expire it after 15,000 monotonic milliseconds, including time spent applying the change. Check the observed window and screen list before saving and after a two-second settling interval. Reject a late Keep even if rendering stalled. Revert on focus loss, timeout, rejection, failed verification or failed save. If all monitors disappear, defer restoration and check again after a monitor returns. Keep remains unavailable until restoration is verified. Recovery never replaces the saved bank on its own. Window readback cannot establish driver behavior or physical frame delivery.

## Classic arena previews v1

The catalog worker retains compressed image files from the same validated local packages as the arena descriptors. It accepts only levelshots with a valid arena identifier and a JPG or TGA suffix. Keep at most 128 names, 512 KiB per member and 8 MiB of member data in total. Respect descending package priority per virtual name. A duplicate in the winning archive invalidates that name. Oversized or ambiguous entries cannot reveal a shadowed lower-priority copy. Prefer TGA when both formats are available. No extraction to disk.

After catalog completion the owner thread calls the desktop preview method with an empty byte array, a menu number (0 for Campaign or 1 for Skirmish) and the absolute catalog index. The extension returns a Godot-owned byte copy or null. It rejects requests during scans, preparation, matches and teardown. No path or map string is accepted. A changed root, new catalog or direct match clears the previous catalog. CLEAR_CATALOG releases it on return home and after a fault. A normal match can retain its originating catalog for the return to selection.

The menu decodes the selected image on demand with a maximum of 1024 pixels per side. Support single-scan baseline color JPEG and uncompressed true-color TGA. The menu holds one selected texture and preserves aspect ratio when drawing it. Missing or unsupported previews leave the normal controls available. The automated Classic campaign and skirmish checks additionally require complete preview coverage, reject the wrong menu and check both index bounds. Keep all image data and captures private.

## Desktop content selection v1

On ordinary first launch, offer the supported profiles before input calibration. A saved player selection triggers a check of that profile on ordinary startup. Return to the menu on success and offer recovery on failure. Safe video and automated launches bypass this page. Match startup still checks the selected files.

Only the Godot owner thread sends commands. After ROOT, send CONTENT followed by a space, mode digit (1 Classic, 2 Free, 3 Live), space and optional private UTF-8 folder. Free accepts an empty folder only. An empty field reuses the active choice for that mode or falls back to its saved installation. A single worker owns copies of its inputs, verifies the runtime manifest and payloads and checks applicable local packages. Poll CONTENT_STATUS until CHECKING becomes VERIFIED with the matching digit or a fixed failure code. Report RUNTIME_INVALID for missing, inaccessible or changed runtime files. Keep paths and raw errors out of UI and logs. The 180,000 ms deadline uses Godot monotonic ticks since startup. On cancellation or timeout, poll STOP until IDLE before another selection.

CONTENT_DISCARD drops the pending result. CONTENT_USE with the verified mode transfers it once into the session and invalidates the catalog. Changing ROOT clears all choices. A failed or cancelled check preserves the previous selection. Compare the selected fingerprint again on catalog, roster and match preparation. Only ACCEPT after a connected, displayed match authorizes replacing a saved installation record. Campaigns also require roster verification. Player preferences have a separate save step.

## Input calibration v1

The Godot owner thread checks the validated state directory on ordinary startup. Look only at direct entry names for supported modes and slots. Any player, campaign, setup, named config, appearance, binding, audio, display or DLSS bank suppresses the welcome page, including damaged banks, retained backups and interrupted writes. Skip the welcome page on discovery failure or an automated launch. Skipping calibration does not save a player or change the selection.

A calibration session copies the Setup draft and the selected player's binding map into a separate router. Start captures the mouse. Escape, focus loss, hiding the panel or leaving the scene drops held actions and releases capture. The exercise works in a flat 960 × 540 design space and counts individual attack presses. It sends no engine input, starts no match and records no input history. Returning from the panel can update sensitivity and inversion only. Apply in Setup performs the existing validated save.

During welcome, accepting calibration opens Audio. Skipping audio or saving it successfully opens Video. Returning from Video restores the input draft in Setup. Opening Video alone does not preview or save a change. The normal display confirmation and rollback rules apply. Audio and display saves remain independent of Setup. Going home or closing the game ends the review.

## Desktop bindings v2

The offline pause menu exposes Controls after the simulation has acknowledged its hold. The owner thread checks the active epoch, displayed camera, mode and slot before applying any edit. `MATCH_STORAGE` takes the decimal epoch and private root. It checks the epoch against the producer before and after the storage check, accepts only the current private root, validates it again and requires the same active, connected and paused session. This command never selects a new folder. It returns `READY` on success.

Keep the cursor released and gameplay input suspended throughout editing. Validate and save the draft before replacing the router. A failed save keeps the old bindings active. Cancel, loss of confirmation, session teardown and a change of epoch discard unsaved edits. Return to the pause menu after Apply or Cancel. Only Resume recaptures input.

The Godot owner thread opens a separate pair of private binding banks per mode and slot. The settings dictionary contains a single keys array with 46 integers. Pair zero maps to action one and each following pair advances one action. Each pair holds a primary and an alternate. Zero is unbound, positive values identify Godot physical keys and negative values identify mouse buttons. Use the supported set in `bindings.gd`. Reject duplicates except zero. A missing or unreadable map uses defaults for play. Preserve damaged files and offer recovery through Controls.

Copy the saved map into a fresh router before the match accepts input. For keys use the physical code whenever present. The logical code is a fallback for events without a physical code. Send kind 1 with the unchanged action number and 1 on the first press, then 0 on the last release. Both sides of a modifier may be held. Only actions 10 through 20 accept the wheel. A wheel step sends both edges unless the action is already held. Focus loss or menu entry clears held sources and sends kind 3 to release all actions when captured. A click used for recapture does not shoot. The host retains its reserved shortcuts, mouse motion packets and time source. No binding text or new engine command crosses the transport.

| Action numbers | Actions in order |
| --- | --- |
| 1–7 | Forward, strafe left, back, strafe right, jump, crouch, walk |
| 8–11 | Attack, zoom, next weapon, previous weapon |
| 12–20 | Weapons 1–9 |
| 21–23 | Scores, engine Enter, use item |

## Private LAN compatibility v1

The [peer codec](../integration/peer.hpp) compares two independently verified gameplay identities before a QuadRay host or client proceeds. This is a local compatibility check. It opens no sockets and provides no authentication. Only explicit submission of the Direct LAN form starts a peer check after fresh local verification. Offline play never sends discovery traffic. The [synthetic tests](../tests/test_peer.py) use invented bytes and do not establish multiplayer operation.

Each message is exactly 128 bytes. Encode unsigned integers little endian without compiler padding. Digests contain binary SHA-256 values. A packet never carries a path, archive inventory, map name, player name, credential, executable, asset or cosmetic setting.

| Bytes | Field |
| --- | --- |
| 0–3 | ASCII QRLP |
| 4 | Format version 1 |
| 5 | Offer 1, join 2 or spectate 3 |
| 6 | Classic 1, Free 2 or Live 3 |
| 7 | Free For All 0, Tournament 1, Team Deathmatch 3 or Capture the Flag 4 |
| 8–11 | Nonzero gameplay protocol |
| 12–15 | Reserved zero |
| 16–23 | Nonzero host session identifier |
| 24–31 | Nonzero map generation |
| 32–63 | Compatible simulation build digest |
| 64–95 | Gameplay module set digest |
| 96–127 | Required arena digest |

The host supplies a fresh session identifier and a verified local identity. The single lobby owner starts generation 1 and increments it for each rotation, including a return to the same arena. A failed rotation closes the offer. Reject malformed lengths and fields, unsupported versions, zero digests and unexpected roles. Reject stale session or generation before comparing profile, protocol, build, modules, arena and rule in order. The local respond helper creates a compatible reply only after all checks pass. The Direct LAN diagnostic below compares session tags in both directions even on mismatch. Recheck the response against the current map after asynchronous work. Close invalidates all pending requests. Independent callers can use the stateless codec on any thread with separate outputs.

The Classic skirmish menu can check local files for a selected arena. The owner thread sends LAN_FILES with three canonical decimal fields separated by single spaces. They specify profile, rule and absolute roster index. Classic requires a verified roster and a rule supported by that arena. Free and Live currently accept only rule and index zero through the native interface. The worker takes copied local selections. Poll LAN_STATUS for CHECKING, LAN_VERIFIED or a terminal failure. STOP requests cancellation and drains the worker before reuse. No match is launched and no installation record is written. Discard the result after display and repeat the check before hosting or joining.

The [local identity builder](../integration/peer_content.hpp) verifies the embedded manifest pin and runtime payloads. The build field contains the SHA-256 digest of the pinned engine executable. The client protocol is 71. Each group digest hashes ASCII lines terminated with LF, including the last line. The first line is QR_MODULES_1 for gameplay or QR_ARENA_1 for the arena. The gameplay lines that follow are lowercase hexadecimal SHA-256 digests of the effective server and client game modules in that order. The arena lines are the lowercase local map identifier, then the BSP and AAS digests in that order. Hash uncompressed member bytes. Ignore presentation settings, compression and unrelated assets.

Keep paths stable during verification. The worker holds each package open read-shared across pin verification and member reads. It walks Classic packages in reverse load order, retaining the first match per virtual name. Free uses bundled support for both groups. Live uses bundled gameplay modules and the exact local map and navigation names from verified media. Ambiguous entries within one package, empty selected entries, missing required members and malformed archives fail the check. The [synthetic cases](../tests/test_peer_content.py) exercise this boundary without installed game data.

### Direct LAN check v2

Choose Direct LAN in the Classic skirmish menu after selecting an arena and game type. Free and Live expose this action on their home screens for their current training arenas. Both players choose matching content independently. Select Host on one PC, Join or Spectate on the other. On each, enter the local and other PC's numeric private IPv4 addresses and the same host port. Use Check files on the host first. Viewing or editing the form does not open a socket. Cancel stops any verification, closes the socket and clears the address fields.

The desktop owner sends LAN_PEER with the same three selection fields as LAN_FILES, then host, join or spectate, the local IPv4 address, peer IPv4 address and host port. Use canonical decimal octets and port 1024 through 65535. Both addresses must be distinct and private. The current filter excludes last octets 0 and 255. The loopback test pair is isolated from private endpoints. There is no DNS, multicast, broadcast or automatic discovery. Do not log commands or addresses. LAN_STATUS polls the copied selection check and then the owner-thread socket. STOP cancels both. Gameplay remains offline.

The [exchange](../integration/lan_exchange.hpp) sends fixed 144-byte UDP datagrams through a [nonblocking socket](../integration/lan_socket.hpp). The first 16 bytes contain ASCII QRLC, version 2, phase, two zero bytes and a random nonzero little-endian 64-bit client token. The remaining 128 bytes are zero for hello (1), a host QRLP offer for offer (2), a local join or spectate packet for request (3) and the original host offer for receipt (4). Each side compares independently. The receipt confirms processing only. The three QRLP digest fields on this wire contain single-attempt comparison tags. Each tag is SHA-256 over 54 bytes in order, ASCII QRLC, byte 2, field byte (1 build, 2 gameplay or 3 arena), little-endian uint64 client token and host session, then the 32-byte local digest. Fresh contributions from both peers prevent a stable file identifier from being sent. The tags and challenges are public. An observer with matching files can recognize them. Neither side sends file bytes, names, local paths or the stable digests. Both sides reject the old envelope. Correlation values and endpoint filtering do not authenticate anyone. Use trusted peers.

The owner polls at most eight datagrams per tick. The client retries every 500 ms for up to 30 seconds. The host waits up to 90 seconds, limits duplicate replies, and can accept a new hello after two quiet seconds before a request arrives. A new attempt replaces the session. A 1.6 second grace period permits lost receipts to be retried. Each side caps transmissions at 96 per attempt. A failed or cancelled attempt never reserves a game slot. The [loopback tests](../tests/test_lan_socket.py) compare synthetic identities, malformed packets, role selection and cancellation recovery.

The desktop can poll with `LAN_STATUS_TIMED` to request a local round-trip sample. The host measures offer to first request and the client measures request to receipt. Each side uses its own monotonic poll clock in milliseconds. This includes menu polling delays and excludes the initial file verification and the host's receipt grace period. A single unambiguous timed send yields `LAN_MATCH <ms>` with a decimal value from 0 to 89999. The menu displays a same-tick sample as `<1 ms`. A repeated timed send suppresses that side's sample. If the first request is lost, the host still measures from its one offer to the first request it receives, including the client's retry delay. In that case, or when polling with the original `LAN_STATUS`, success remains `LAN_MATCH`. No wire fields change. Closing or replacing an attempt discards its timing state. A backward clock ends the check with `LAN_CLOCK`.

Actual gameplay transport, password handling, peer authentication, discovery, slot assignment, match hosting and real multi-machine tests remain separate gates. Never select content from remote input, download missing files or accept remote code.

### Local two-process transport v1

The [local development transport](../integration/pair_bus.h) connects two trusted synthetic endpoints on one Windows x64 machine. A supervisor supplies a fresh instance name, retains the kernel mapping handle, observes both processes and closes the session on a timeout or exit. It releases that handle only after both endpoints have stopped. The identifier separates launches and provides no authentication. No socket, discovery, network listener or game session is created by these checks.

The 2,097,700-byte mapping starts with five 32-bit words. They contain version 0x51525001, total bytes, a stop flag and two single-use role claims. Each endpoint owns one [outbound queue](../integration/pair_packet.h) with a 32-bit read cursor, 32-bit write cursor and 64 slots. A slot contains a little-endian uint32 byte count followed by room for 16,384 opaque bytes. At most 63 packets may wait. The producer drops a new datagram if full. The consumer copies only the indicated bytes and publishes the read cursor after copying. Invalid lengths or indices stop the session. A transfer already admitted may finish during shutdown. The supervisor never recycles a session.

The [thread checks](../tests/test_pair_packet.py) exercise both C and C++ callers. The [process checks](../tests/test_pair_bus.py) exercise role collisions, two-way transfers, cleanup and abrupt exits before and after readiness. Transport readiness only establishes two local endpoints. Gameplay, timing and LAN acceptance require separate evidence.

## Classic skirmish rotation v1

The player can switch **Map rotation** from **Off** to **Cycle** when two or more arenas support the selected rules. Cycle starts on the selected arena, follows catalog order and wraps. It skips incompatible arenas. A different roster resets the option. Manual Restart stays on the current map. Leave returns to its setup screen. With rotation off, the VM retains normal round and tournament behavior.

The server observes the local VM's appended exit command during Classic intermission. Only an isolated active skirmish with a matching rule and a connected local player can publish the first eligible exit epoch. Tournament waits one completed duel per configured opponent, counted once per distinct epoch. The VM keeps its normal winner and spectator queue between duels. The observer never modifies the command. An intermission starting, a frag count or a restart during warmup cannot advance the selection. The owner thread polls `ROUND_STATUS` only for an accepted rotating match. A valid `FINISHED epoch` can arrive while a new round is connecting. A paused or suspended player keeps the pending result until resume. Reject earlier epochs or invalid owners.

A change of arena retires the child and finishes its recording before launching a fresh match. The local host validates the next index and all original rules and bot slots again. Mid-match team changes, live bot edits and the duel queue belong to the previous arena. A new match never writes campaign results. Close during teardown prevents relaunch. A failed recording stops rotation and leaves a warning for the next demo list. Unconfirmed engine exit blocks further starts until the player closes the application.

## Desktop path tracing v1

The Godot owner thread sends exactly `PATH 1` or `PATH 0` after player, sound and setup selection, immediately before the idle launch request. The host replies `READY`. The selection defaults to off and the next launch consumes it even on failure. The worker receives a value copy. No address, data directory or other command is supplied by the renderer.

The match owns one optional world-v2 mapping and an aligned eight-byte view stamp following desktop controls v9. The engine receives the desktop world and path options together only after allocation. If allocation fails the worker retries the base transport without the optional resources. Once attached, `PATH_STATUS` returns `READY` for the mapped world or `OFF` for raster. This status alone cannot prove a traced draw.

The owner calls receive with a negative map generation to copy a complete world and with minus 2^32 minus the generation to retire a copied world. See [the scene protocol](scene.md) for camera continuity and lifetime. The desktop accepts camera tag 0x51520403 only with a world attached, alongside ordinary 0x51520402 frames. The view prepares one immutable snapshot per submitted frame. Only the render thread uses its GPU resources. The owner samples trace status after completion, before queuing the next draw. Stop drains the renderer, detaches the active mapping and hands the whole session to the shutdown worker. A new stage owns a fresh session.

## Classic skirmish request v1

The Godot owner thread uses ROSTER followed by an optional installation selection. Poll ROSTER_STATUS until ready or failed. The worker loads only verified local descriptors. It returns an immutable roster of arenas with map, title and modes and an ordered array of bot labels. Bit values 1, 2, 4 and 8 mean Free For All, Tournament, Team Deathmatch and Capture the Flag respectively. Single-player arenas also belong to Free For All. Preserve descriptor ordering within ordinary singles, special singles and other arenas.

Only the host can submit MATCH followed by an ASCII decimal request. The fields are arena index, rule, frag limit, minutes, capture limit, warmup seconds, friendly fire, local team, open slots and bot count, followed by one index, skill and team triple per bot. Indices start at zero. Rule values are 0, 1, 3 and 4 in menu order. Teams are 0 for free, 1 for red and 2 for blue. Each skill is 1 through 5. Separate fields with one space. No other tokens are legal. Never insert user strings into commands.

Frag and minute limits are 0 through 999. Capture limit is 0 through 99. Use zero for inapplicable limits. Require a time or score limit for local matches. Warmup is zero or 5 through 120 seconds. Friendly fire is 0 or 1 and must be off outside team games. Require at least one opponent and at most 11 bots. Teams must include both sides. A player, bots and 0 to 10 open slots may use at most 12 slots. Remaining slots are closed. Tournament initially allows one active opponent and additional entrants may queue for rotation.

Validate membership and all fields again in the native host. Recheck the selected archive hashes before launch. The child simulation accepts a bounded, typed configuration at startup. The game VM owns the actual rules, bot decisions, teams, combat and scores. No scoring is sent to campaign saves. Restart reloads the same configuration in a fresh child. Leaving returns to the preceding selection. No internet services or remote peers are involved.
