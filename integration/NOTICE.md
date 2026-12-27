# QuadRay Arena integration license

The engine edits, GDExtensions, Godot scripts and scenes, shaders, Windows player, packaging and build tools in this directory and the coupled [integration tests](../tests/test_integration.py), [desktop tests](../tests/test_desktop.py), [catalog tests](../tests/test_catalog.py) and [standings tests](../tests/test_standings.py) are licensed under the GNU General Public License, version 2 or (at your option) any later version. SPDX identifier `GPL-2.0-or-later`. The [license text](COPYING) applies here. The repository's root Unlicense does not replace these terms. The independently written fixtures and tools outside this directory retain their original terms. No warranty is provided.

## Source and changes

- QuadRay Arena integration, Copyright (C) 2026 Gevroska. Changes made on 2026-12-26 and 2026-12-27 include offline isolation, input, diagnostics, mode-specific mounts, scene transport, material and geometry submission, rendering, local gameplay setup, navigation generation, packaging, Windows startup, profile storage, input verification, campaign selection and single-player result handling.
- Engine edits are for [ioquake3](https://github.com/ioquake/ioq3/tree/d145e39361b1463814d27476c319438b9e65877e), based on Quake III Arena source code, Copyright (C) 1999-2005 Id Software, Inc. and changes by the ioquake3 contributors. The affected source files carry GPL v2 or later notices. The build preserves the original notices and adds a modification date to the changed files. Retain the upstream [license](https://github.com/ioquake/ioq3/blob/d145e39361b1463814d27476c319438b9e65877e/COPYING.txt), credits and [third-party notices](https://github.com/ioquake/ioq3/blob/d145e39361b1463814d27476c319438b9e65877e/README.md).
- The Free navigation tool applies a GCC portability change to [BSPC](https://github.com/id-Software/Quake-III-Arena/tree/dbe4ddb10315479fc00086f08e25d968b4b43c49/code/bspc), Copyright (C) 1999-2005 Id Software, Inc. The affected file carries a GPL v2 or later notice. See the [original source release notes](https://github.com/id-Software/Quake-III-Arena/blob/dbe4ddb10315479fc00086f08e25d968b4b43c49/README.txt).
- The external [Godot engine](https://godotengine.org/license/) is MIT-licensed. Its executable and generated GDExtension interface are supplied locally. This tree contains the project-specific receiver source. It does not vendor Godot, its generated header, a graphics SDK or any binary dependency.

## Distribution boundary

This is a source publication. Local builds depend on additional components, including SDL, zlib, toolchain runtimes, the QVM toolchain and separately licensed code in the upstream projects. Before distributing a build, review the actual linked and bundled components, retain applicable notices and meet the corresponding source obligations. See [the distribution review](../docs/rights.md).

No commercial maps, models, textures, game modules, music, keys, settings or installation records are supplied. Nothing here licenses third-party game content or grants trademark rights. Use only inputs you are authorized to use. This project is independent and unofficial.
