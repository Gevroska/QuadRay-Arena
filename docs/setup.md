# Preparation runbook

## Workspace and trust boundaries

For an existing QuadRay Arena workspace, read the enclosing workspace rules first. Start in that container, dot-source its `Session.ps1` for tools or use the operator's private activation for authorized data checks, then change to `Source`. Keep worktrees under `Worktrees`, clean checkouts under `Checks`, builds and temporary files under `Lab`, and private player state under `Private`. Keep the container outside Git. Do not reuse stale environment variables or build caches from an old location.

### Standalone setup

Use Windows x64, PowerShell and a full Git checkout. Use three disjoint locations. Keep the worktree source-only. Reserve a new local lab for external sources, tools, build outputs and generated test projects. Keep private storage on a separate directory tree outside **all** Git roots, worktrees, cloud drives and sync roots. Check resolved paths, parent markers, access control, disk space and actual sync settings. A missing marker alone cannot prove that a directory is private.

Use local session variables. Enter absolute paths at the prompts. Keep any activation script outside all repositories. Do not store paths in tracked examples, support tickets or CI.

```powershell
$env:QUADRAY_LAB = Read-Host 'Existing empty external lab directory'
$env:QUADRAY_GODOT = Read-Host 'Verified Godot console executable under that lab'
# Optional, only for local validation
$env:QUADRAY_DATA = Read-Host 'External installation root containing baseq3'
```

Leave the last variable unset on a machine without private data. Do not point it at a backup archive. Never use a repository as game home, import project, extraction target, working cache or log directory. Future launches need a clean, separate writable home, explicit local package selection and no automatic downloads, discovery, network services or unreviewed native plugins. Treat mods, QVMs, scripts and archives as untrusted. Do not run original executables from an archive.

## Reproduce the toolchain

The verified tool versions are compatibility examples. The native probes target Windows x64. Install Python 3.11+ with venv, Git, and the MSYS2 UCRT64 GCC, CMake and Ninja packages. Use an ordinary PowerShell process. Prefer the selected virtual environment's Python over MSYS2 Python. Keep this environment local. Review the scripts before enabling the repository hooks.

```powershell
git config --local core.hooksPath hooks
python -m venv "$env:QUADRAY_LAB/tools"
$ucrt = Read-Host 'MSYS2 UCRT64 bin directory'
$env:Path = "$env:QUADRAY_LAB/tools/Scripts;$ucrt;$env:Path"
python -m pip install scons==4.10.1
python -B tools/prep.py doctor
python -B -m unittest discover -s tests -v
python -B tools/guard.py
```

Verified with Python 3.13.3, Git 2.56.0.windows.4, GCC 16.2.0, CMake 4.4.4, Ninja 1.13.2 and SCons 4.10.1. The reference needs CMake 3.25 or newer. SCons is only needed for the fork. The inventory prints versions and variable presence, never their values. The test suite creates synthetic ZIPs and a temporary local Git history. No network or installation is required for those tests. Use a temporary directory in the unsynced lab. The workspace activation sets TEMP, TMP and TMPDIR to Lab/Session/Temp.

## Probes

1. **Reference.** Run `python -B tools/prep.py reference`. First use fetches just the pinned ioq3 Git revision to the lab and runs its reviewed build system. A second run checks HEAD and tracked changes. Use a fresh lab if anything differs. Never reuse an untrusted build tree. The Debug Ninja build disables HTTP, Mumble and VoIP. It checks the client, dedicated server, both renderer libraries and three base QVMs, then calls the two new executables with `--version` only. Expect the reference success line. No server, original files or game session are needed. Rebuild separately for Release and compare before using performance numbers.
2. **Stock editor.** Obtain [Godot 4.8 stable Windows x64](https://github.com/godotengine/godot-builds/releases/tag/4.8-stable) from the official release. Use `Godot_v4.8-stable_win64.exe.zip`. Compare `Get-FileHash -Algorithm SHA256` against `a7e86c1dcbf8a1846f5f26c3d35a2bdd222459b5fc74c52f13f4422941e38001` before unpacking to a new lab subdirectory. Set `QUADRAY_GODOT` to the extracted console executable. Run `python -B tools/prep.py smoke`. The editor generates its ABI header, GCC builds a tiny C DLL, and a temporary empty project loads it. Expect `QR_EXTENSION_READY` and `QR_SMOKE_OK`.
3. **Vulkan.** Run `python -B tools/prep.py gpu` on a desktop with a Vulkan device. It requests a small window, verifies Forward+ and Vulkan, and prints `QR_VULKAN` with two device capability flags. False flags are a valid raster result. No rays are dispatched. A headless run uses a dummy renderer and cannot qualify the GPU.
4. **Experimental fork.** Run `python -B tools/prep.py fork` only in a local lab. The same pinned-source policy applies. The probe compiles six native objects with Mono and Streamline enabled, Vulkan on, D3D12, WinRT, ANGLE and AccessKit off. No proprietary runtime downloads, link, export, SDK activation or application launch. To inspect the larger build graph, run SCons in the fork with the same options from `tools/prep.py`, omit object targets and add `-n`. A dry run checks the build graph only. For a future real .NET trial follow the pinned `modules/mono/README.md` to link the tools editor, generate matching glue, build managed assemblies and test a trivial C# project plus extension. Run export templates separately.
5. **Private validation.** Run `python -B tools/prep.py data` only locally. It checks for nonempty numbered base packages 0–8 and reads ZIP entries for CRC errors. A failure is a stop for reference qualification. A pass cannot verify authenticity, effective search order, modifications or compatibility. Compare a clean, lawfully supplied installation with its trusted patch provenance before use. Never try to repair an original in place. Do not put even redacted inventory output into Git.

The source pins are in [pins.json](../tools/pins.json). Only reference and fork fetch sources. Do not place a private installation inside either checkout. Build output can contain local paths. Never forward raw build logs.

## Optional managed compilation experiment

Use the [Quadot revision](feasibility.md#source-revisions) outside the project. Sparse-check out the project file, `project.godot`, `README.TXT`, `LICENSE.md` and C# sources including the three third-party audio scripts. Do not fetch or import upstream content packs. Use a local .NET SDK 10.0.405, with .NET 8 targeting packs when needed. Run this in the external source directory.

```powershell
dotnet build 'Quadot Arena.csproj' -c Debug -p:PublishAot=false
```

Repeat on a separate disposable source copy changing only `Godot.NET.Sdk/4.3.0` to `Godot.NET.Sdk/4.8.0` and `net8.0` to `net10.0` in that project file. No port edits. If the NuGet service index fails, use a temporary lab-only feed of the same official NuGet packages. The successful offline builds used Godot.NET.Sdk, GodotSharp, GodotSharpEditor and Godot.SourceGenerators at each matching version, Microsoft.NETCore.App.Ref, Microsoft.WindowsDesktop.App.Ref and Microsoft.AspNetCore.App.Ref at 8.0.34 and `-p:NuGetAudit=false` for the isolated restore. No global NuGet changes. This did not audit dependencies or test AOT, scenes, managed runtime, audio or imports.

## Publication

Use an explicit path list. Read the cached diff and inspect Git identity, commit messages, tracked files, branches, tags, remote URL and history. During preparation, only the owner publishes. Both owner identities must use Gevroska and the matching GitHub noreply address. Other contributors must use their own identities and wait for an explicit contributor policy. Run `git diff --cached --check` and `python -B tools/guard.py` before commit. Repeat with `python -B tools/guard.py --push (git rev-parse HEAD)` on clean main. Verify that the destination is the public Gevroska/QuadRay-Arena repository and push only `refs/heads/main:refs/heads/main` with automatic tag following disabled. Confirm the remote SHA and audit a fresh full checkout.

The guard checks exact preparation paths and modes, UTF-8 size and signatures, selected secrets, paths and LFS pointers, the complete index and all reachable commit trees and messages. Hooks are local and bypassable. This cannot identify all private text, altered Git settings or deliberately disguised content. Inspect every diff manually. Never stage unapproved material to see whether detection works. If any private material enters history, stop publishing, isolate that history, preserve the originals and escalate before remediation.
