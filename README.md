# QuadRay Arena

QuadRay Arena is a feasibility project for presenting a player's own Quake III Arena installation through Godot. The name combines Quad Damage, Quadot and ray tracing. The first technical goal is to preserve the measured behavior of the original game. Modern graphics are optional.

**Preparation only.** This tree contains research, reproducible build probes and data safeguards. There is no playable port, content bundle or announced feature set. Development requires a separate start instruction from the owner.

## Start here

- [Setup and safe smoke tests](docs/setup.md) lists the tools, local-only inputs and expected results.
- [Feasibility and architecture](docs/feasibility.md) separates observations from engineering recommendations.
- [Licensing and distribution](docs/rights.md) defines the limits of the [Unlicense](LICENSE). It applies to independently authored work here. Third-party engines, libraries and game content retain their own terms.
- [Milestones and risk register](docs/plan.md) defines the first playable and the fidelity gates.
- [Working rules](AGENTS.md) and the [future launch prompt](docs/launch.md) cover the handoff.

Run the offline checks from the repository root with Python 3.11+ and Git.

```powershell
python -B -m unittest discover -s tests -v
python -B tools/guard.py
```

Keep installations, personal settings, local paths, captures, downloaded sources and all build outputs outside this repository. Only the optional local data check reads game packages. The other probes run without them. Never submit game files in an issue, pull request, log, artifact or release.
