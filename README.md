# QuadRay Arena

QuadRay Arena is an offline arena shooter prototype for Windows x64. Godot 4.8 draws the world, models, materials, lighting, effects and HUD. One ioquake3 simulation owns gameplay. Choose Faithful, Enhanced, RT Shadows or experimental Path Tracing. Path Tracing requires supported Vulkan hardware.

**[Build and play the source integration](integration/README.md)**. Start with Free for an original training arena and a bot match without commercial data. Classic and Live are optional compatibility profiles for authorized local inputs. The [standalone desktop build](integration/README.md#standalone-desktop-candidate) uses a fullscreen Godot window and runs without Python, Git, an editor or a compiler. The development harness includes a comparison renderer and repeatable command and graphics checks. This is a source distribution with no game packages or prebuilt executables.

The [integration](integration/NOTICE.md) and its coupled runtime tests use **GPL-2.0-or-later**. The [Unlicense](LICENSE) remains limited to independently authored work outside that scope. Third-party components and game content retain their own terms.

## Start here

- [Setup and safe smoke tests](docs/setup.md) lists the tools, local-only inputs and expected results.
- [Feasibility and architecture](docs/feasibility.md) separates observations from engineering recommendations.
- [Licensing and distribution](docs/rights.md) defines the limits of the [Unlicense](LICENSE). See the integration notice for the separate GPL scope.
- [Milestones and risk register](docs/plan.md) defines the first playable and the fidelity gates.
- [Working rules](AGENTS.md) and the [original handoff](docs/launch.md) cover orchestration.

Run the offline checks from the repository root with Python 3.11+ and Git.

```powershell
python -B -m unittest discover -s tests -v
python -B tools/guard.py
```

Keep installations, personal settings, local paths, captures, downloaded sources and all build outputs outside this repository. The offline tests above use synthetic data. Only select a commercial profile for local validation or play if you have the necessary rights. Never submit game files in an issue, pull request, log, artifact or release.
