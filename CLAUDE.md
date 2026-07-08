# CLAUDE.md

This file provides guidance to Claude Code (claude.ai/code) when working with code in this repository.

## Overview

This repo contains installer shell scripts for EPICS (Experimental Physics and Industrial Control System) — a distributed control system framework used at synchrotron facilities. There are two scripts, meant to be run in order:

1. **`install_epics.sh`** — Downloads, builds, and installs EPICS Base to `/opt/epics/`
2. **`install_synapps.sh`** — Clones and configures the synApps collection of EPICS support modules

This is not a typical software project with build/lint/test commands. The "product" is a deployed EPICS environment.

## Installation flow

### EPICS Base (`install_epics.sh`)

```
./install_epics.sh [version]
```

- Default version: `7.0.10` (overridable via first argument)
- Installs to `/opt/epics/base-{version}` with a symlink `/opt/epics/base` → `/opt/epics/base-{version}`
- Detects architecture via `uname -m`: x86_64, x86, armv7l/armv6l (linux-arm), aarch64 (linux-aarch64)
- Writes environment variables to `/etc/profile.d/epics.sh` (sets `EPICS_BASE`, `EPICS_HOST_ARCH`, `PATH`, CA config)
- Also creates `~/.epicsrc` and adds a source line to `~/.bashrc`
- Requires root/sudo for system-wide installation
- Auto-detects OS package manager (yum for RHEL/CentOS, apt for Debian/Ubuntu) to install build dependencies

### synApps (`install_synapps.sh`)

```
./install_synapps.sh [full] [config_file]
```

- `full` — do full git clones instead of shallow (`--depth 1`) clones
- `config_file` — source an external config to override module versions instead of using the built-in defaults
- Installs all modules into `/opt/epics/support/` with a flat `module -> module-VERSION` symlink layout for each installed module

## Module version configuration

Module versions are defined as shell variables at the top of `install_synapps.sh` (lines 40–82). The `SUPPORT_TAG` variable (default `R6-3`) sets the synApps release train.

By default, only these modules are **active** (uncommented):
- `ALIVE`, `ASYN`, `AUTOSAVE`, `BUSY`, `CALC`, `CAPUTRECORDER`, `DEVIOCSTATS`, `SNCSEQ`, `SSCAN`, `STREAM`, `XXX`

All other modules are commented out (e.g., `# MOTOR=R7-3-1`). Uncomment a line to include that module. Some commented modules have additional setup logic in the script body (e.g., `AREA_DETECTOR`, `MOTOR`, `GALIL`).

To use different module versions without editing the script, pass an external config file:

```bash
./install_synapps.sh my_config.sh
```

## Key functions in `install_synapps.sh`

| Function | Purpose |
|---|---|
| `module_dir_name(module_var, tag)` | Derive the versioned directory name (e.g., `alive-R1-4-1`, `Galil-3-0-V3-6`) |
| `module_link_name(module_var)` | Derive the convenience symlink name (lowercase, e.g., `alive`, `seq`) |
| `shallow_repo(project, module, release_name, tag)` | Shallow clone from `github.com/{project}/{module}` at a tag into `$SUPPORT_DIR/` |
| `full_repo(...)` | Full clone + checkout tag into `$SUPPORT_DIR/` |
| `shallow_support(repo, branch)` | Clone support framework to a temp dir, rsync into `$SUPPORT_DIR/` (shallow) |
| `full_support(repo, branch)` | Clone support framework to a temp dir, rsync into `$SUPPORT_DIR/` (full) |

The `FULL_CLONE` flag switches between shallow and full via bash aliases (`get_repo`, `get_support`).

## Directory layout after installation

```
/opt/epics/
├── base -> base-7.0.10              # symlink to active EPICS Base
├── base-7.0.10/                      # EPICS Base installation
└── support/                          # synApps support area (flat layout)
    ├── configure/
    │   └── RELEASE                   # central RELEASE file (SUPPORT=/opt/epics/support)
    ├── Makefile                      # top-level build entry point
    ├── alive -> alive-R1-4-1         # convenience symlink (lowercase)
    ├── alive-R1-4-1/                 # module directory
    ├── asyn -> asyn-R4-44-2
    ├── asyn-R4-44-2/
    ├── xxx -> xxx-R6-3
    ├── xxx-R6-3/
    └── ...                           # one symlink + directory per active module
```

Each module follows the EPICS Base pattern: `module -> module-VERSION` symlink. The support framework's content (configure/, Makefile, templates) lives directly at the `/opt/epics/support/` level. The `SUPPORT` EPICS make variable points to `/opt/epics/support`, so `$(SUPPORT)/module-VERSION` resolves to the correct module path.

## Module-specific post-clone patching

After cloning, many modules have custom configuration applied in the script body (lines 260–487). Examples:

- **asyn**: Enables TIRPC support (`sed -i 's/^# \(TIRPC = YES\)/\1/' configure/CONFIG_SITE*`)
- **areaDetector**: Initializes submodules, copies example configs, sets `WITH_PVA`, disables GraphicsMagick/BLOSC/JSON for vxWorks and ARM
- **calc**: Uncomments `SNCSEQ` in RELEASE if sequencer is also being installed
- **motor**: Initializes and updates git submodules
- **StreamDevice**: Removes PSI's GNUmakefile (uses EPICS build system instead), comments out PCRE
- **dxp/mca**: Disables USB support for ARM targets

## Environment

After installation, the EPICS environment is configured via:
- `/etc/profile.d/epics.sh` — system-wide (sourced at login)
- `~/.epicsrc` — user-specific (sources the system file; auto-added to `~/.bashrc`)

Key environment variables:
- `EPICS_BASE` — path to EPICS Base symlink (`/opt/epics/base`)
- `EPICS_HOST_ARCH` — dynamically detected arch (e.g., `linux-x86_64`)
- `PATH` — includes `$EPICS_BASE/bin/$EPICS_HOST_ARCH`
- `EPICS_CA_ADDR_LIST`, `EPICS_CA_AUTO_ADDR_LIST`, `EPICS_CA_MAX_ARRAY_BYTES` — Channel Access defaults

## Branching

The repo's `main` branch (current) tracks `origin/master`. This is a deployment/installer repo — changes are typically version bumps to module tags or new per-module configuration workarounds.
