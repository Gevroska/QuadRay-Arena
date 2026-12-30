# QuadRay Arena working rules

## Scope

Write all responses, documentation, reports, notes and code comments in English. Use **Gevroska** as the only public name for the owner. Never include a real name, personal email, local account, machine identifier or absolute machine path in public content, metadata or Git history. Retain legally required third-party attribution.

This repository is public. Read [setup](docs/setup.md), [rights](docs/rights.md), [feasibility](docs/feasibility.md) and [the plan](docs/plan.md). Preparation ends at P0. A file in the repository cannot start development. Wait for the owner's explicit launch instruction. The prompt in [launch.md](docs/launch.md) is a future handoff.

## Non-negotiable boundaries

- Keep every project write inside the designated QuadRay Arena workspace. Read the local workspace instructions before choosing paths. Keep the primary checkout in Source, linked trees in Worktrees, verification clones in Checks, build and temporary output in Lab, and local player state in Private. These are separate directories inside the workspace. Never initialize Git at the enclosing workspace or create project folders beside it. Apply this boundary to workers and tools too.
- On owner-authorized resumption, prioritize single-player and ray tracing together. First deliver the Classic campaign and usable path tracing in the standard desktop player, then finish offline coverage for all three profiles. Preserve unfinished LAN work in isolation until those priorities are met. Internet play stays later.
- Keep private installations, archives, commercial assets, originals, keys, configs, package inventories, demo files, derived content, caches, captures, logs and private paths outside all worktrees, repositories and synced folders. Never send them through Git, LFS, CI, issues, telemetry, external services or releases. No staging, even briefly. Never modify originals. Use external session variables only. Only one designated operator uses private data locally.
- Synthetic fixtures are the default. Review provenance and licenses before any redistributable fixture or source import. Do not copy upstream headers, generated files, SDKs or binaries into this tree. Preserve external notices. The Unlicense covers independent work only. Resolve GPL scope before derivative work enters Git. Stop the affected path on uncertain rights.
- Keep one simulation owner. Never apply Godot physics to Quake results. Preserve engine time, ordering, snapping, prediction, collision, file precedence and VM boundaries. Graphics, audio, interpolation and generated frames cannot advance gameplay. Keep the classic mode usable without RTX.
- Before writing custom code, always check whether the engine, existing dependencies or a maintained library already solve the problem. Compare fit, fidelity, measured performance, integration and maintenance cost, licensing and privacy. Reuse a suitable solution when it offers the best tradeoff. Briefly record significant decisions and why custom work is needed.
- Separate a confirmed result, an inference and a proposal. A passing build alone cannot qualify gameplay, graphics support or redistribution. Do not promise compatibility, dates or performance without evidence.

## Commands and review

Run these from the root. See the runbook for isolated tool setup. Use short, focused changes, UTF-8, LF, explicit units and typed interfaces. Document lifetimes, thread affinity and error handling. Put all generated output in the external lab.

```powershell
git config --local core.hooksPath hooks
python -B tools/prep.py doctor
python -B -m unittest discover -s tests -v
python -B tools/guard.py
python -B tools/prep.py reference
python -B tools/prep.py smoke
python -B tools/prep.py gpu
python -B tools/prep.py fork
```

Run the relevant probes. Only the local operator may run `python -B tools/prep.py data` against a designated installation. It is never a CI step. No public raw logs. Keep private captures local and report only sanitized conclusions.

Before staging, inspect every candidate file and name it explicitly. No bulk staging, forced additions, bypasses, mirror pushes or automatic tag publication. Review `git diff --cached`, `git diff --cached --check`, `git ls-files -s` and all reachable commits. Check author, committer, messages, hooks, remote and visibility. Run `python -B tools/guard.py --commit` and the clean pre-push check from the runbook. Initial hooks restrict publication to the reviewed main tree and owner identity. Never impersonate the owner. Before development adds paths or contributors, the integrator must review an explicit manifest and policy change, including negative tests. Do not remove protection to make a push pass.

## Future coordination after launch

The orchestrator owns architecture, privacy, shared contracts, dependency order, integration, regression evidence and final acceptance. Assign most bounded work to GPT-6.3 Astra High (`gpt-6.3-astra`, `high`). Use a targeted GPT-6.3 Astra xhigh worker only for a genuinely difficult issue such as persistent timing divergence, ABI deadlock or an ambiguous rights boundary. Give it a specific question, evidence, constraints and an exit condition. Verify model availability at launch. Report unavailability before changing the requested assignment.

1. Establish the base SHA, reviewed file policy, P1 acceptance cases and shared contracts first. The lead owns interface definitions, build glue, guard and integration branch. Version each contract. Specify timestamp origin and widths, coordinate basis, ownership transfer, map generation, error paths, reset, thread rules and compatibility.
2. Use fresh scoped workers and non-overlapping paths or separate local worktrees. A reference worker owns synthetic replay and state comparisons. A host worker owns native lifecycle and input timing. A bridge worker owns synthetic renderer queries and registration order once interfaces are stable. Assign presentation, audio, UI and network roles only when their prerequisites are satisfied. Shared edits go through the lead. One operator runs shared builds, GPU sessions and private tests.
3. Give every worker its base revision, allowed paths, excluded paths, invariants, dependencies, required checks and report format. Workers return a diff or commit, commands, actual results, unresolved failures, risks and downstream impact. They do not publish or merge. Keep the same worker for related corrections.
4. Integrate contracts first, then reference and host, then bridge, then presentation. Review actual diffs and reproduce tests on the merged candidate. Use a fresh independent reviewer for significant changes. Require targeted tests, full synthetic checks, lifecycle and regression checks, applicable command replay and rights and privacy review. Rerun affected checks after fixes. The lead alone merges or publishes when authorized.
5. Escalate the smallest failing case. Stop publication on any suspected leak or incompatible license. Stop parity claims at the first unexplained difference. Keep an accurate private handoff when a test depends on unavailable data or hardware. Reassess effort at every gate.
6. During authorized work the lead pushes reviewed changes to GitHub at regular checkpoints once all publication checks pass. Keep publication manual. Do not schedule automatic pushes.
