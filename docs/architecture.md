# Build Pipeline Architecture

## Overview

This project builds a systemd-sysext package (`coral.raw`) containing the Google Coral PCIe TPU driver for TrueNAS. The sysext is a squashfs image that overlays `/usr/` via overlayfs when activated with `systemd-sysext refresh`.

The Coral PCIe TPU requires two kernel modules (`gasket.ko` and `apex.ko`) and nothing else: no firmware download, no userspace library, no CLI tool. This makes the build and install simpler than other accelerator sysexts.

## Why Not scale-build?

The gasket/apex driver is a standard out-of-tree kernel module that only needs:
- Kernel headers matching the target TrueNAS kernel
- Standard build toolchain (gcc, make)
- gasket-driver source code (from [feranick/gasket-driver](https://github.com/feranick/gasket-driver))

This means we can skip scale-build entirely, reducing build time from hours to minutes.

## Build Pipeline

```
┌──────────────────────────────────────────────────────────────┐
│  resolve job (ubuntu-latest)                                 │
│                                                              │
│  Read the inputs and tracked-versions.json: TrueNAS          │
│  version, driver, ISO URL, the train's pinned runner         │
├──────────────────────────────────────────────────────────────┤
│  build job (the train's pinned runner)                       │
│                                                              │
│  1. Download TrueNAS ISO (cached)                            │
│  2. Extract kernel headers from nested squashfs (cached)     │
│  3. Detect real kernel version from headers                  │
│  4. Clone feranick/gasket-driver at tracked ref              │
│  5. Build gasket.ko + apex.ko (gcc matching kernel)          │
│  6. Assemble sysext tree (NO firmware, NO depmod)            │
│  7. mksquashfs -> coral.raw (zstd compressed)                │
├──────────────────────────────────────────────────────────────┤
│  release job (ubuntu-latest)                                 │
│                                                              │
│  8. Publish a pre-release, open its hardware-test issue      │
└──────────────────────────────────────────────────────────────┘
```

### Build Environment

The runner image must match the Debian release of the TrueNAS train being built (the runner's GLIBC must be <= the TrueNAS rootfs's). For example, Debian Bookworm (GLIBC 2.36, TrueNAS 25.10) builds on **ubuntu-22.04** (GLIBC 2.35); Ubuntu 24.04 (GLIBC 2.39) would produce binaries that won't run on a Bookworm-based rootfs. TrueNAS 27 is on Debian Trixie (GLIBC 2.41) and builds on **ubuntu-24.04**.

The kernel modules are compiled with the same GCC major version that built the TrueNAS kernel, auto-detected from the kernel headers at build time (e.g., `gcc-12` for Bookworm). The version matters because kernel build configs can use compiler-specific flags (e.g., `-ftrivial-auto-var-init=zero` in GCC 12+) that older GCC versions don't support.

#### Build runner resolution

Each train in `.github/tracked-versions.json` pins its runner (`runner`), and the preview block pins the runner for the current beta/RC. TrueNAS only changes Debian release between majors, so a train's runner never changes. A new major starts as a preview, whose runner a person sets when its first beta builds; when the major ships, the daily check adopts it with that same runner.

Runners used to be resolved from the `GITMANIFEST` TrueNAS published next to each ISO. TrueNAS 27 publishes none, so the pin replaced that lookup.

### Caching Strategy

Two levels of caching minimize build times:

| Cache | Key | Contents | Saves |
| --- | --- | --- | --- |
| TrueNAS ISO | `truenas-iso-{version}` | The ~1.3 GB ISO download | ~2-3 min |
| Kernel headers | `kernel-headers-v3-{version}` | Extracted headers + `.real-kver` | ~3-5 min |

No userspace build cache is needed (unlike the Hailo sysext, there is no HailoRT library or CLI tool to compile).

Cache keys include version prefixes (e.g., `v3-`) to allow invalidation when the extraction logic changes.

### Step Detail: Kernel Header Extraction

TrueNAS ISOs have a nested squashfs structure:

```
TrueNAS-SCALE-25.10.2.1.iso       <- TrueNAS-<version>.iso from 27 on
├── live/filesystem.squashfs      <- installer-only (NO kernel headers)
└── TrueNAS-SCALE.update          <- TrueNAS.update from 27 on; outer squashfs containing:
    └── rootfs.squashfs           <- full rootfs with headers at:
        └── usr/src/linux-headers-truenas-production-amd64/
```

The extraction step:

1. Mounts the ISO
2. Extracts `rootfs.squashfs` from the `.update` file (`TrueNAS-SCALE.update`, else `TrueNAS.update`, else any `*.update`)
3. Extracts `usr/src/linux-headers-*` and `lib/modules/*` from the rootfs
4. Selects the production headers (prefers `production` keyword, avoids `debug`)

### Step Detail: Kernel Version Detection

TrueNAS uses non-standard kernel header directory names. The header package is named `linux-headers-truenas-production-amd64`, but the actual kernel version (what `uname -r` returns) is something like `6.12.33-production+truenas`. These must match for the kernel module to load.

The build detects the real kernel version via:

1. **`include/config/kernel.release`** in the headers directory (most reliable)
2. **`/lib/modules/` directory names** from the rootfs (fallback)
3. **Header directory name** (last resort, may not work)

Both `KVER` (header dir name, used for compilation) and `REAL_KVER` (actual kernel version, used for module install path) are tracked separately.

### Step Detail: Kernel Module Build

```bash
cd gasket-driver/src
make CC=$KERNEL_GCC -C /path/to/linux-headers-<KVER> M=$(pwd) modules
```

This produces `gasket.ko` and `apex.ko`. `KERNEL_GCC` is auto-detected from the kernel headers (`include/config/cc-version-text` or `include/generated/compile.h`), falling back to `gcc-12` if detection fails. Matching the kernel's compiler is critical: a mismatch can fail the build on compiler-specific flags baked into the kernel config.

### Step Detail: Sysext Assembly

The assembly step explicitly does **NOT**:

- Include firmware (none needed for Coral)
- Run `depmod` (would overwrite the base system's `modules.dep` via overlayfs, breaking all other kernel modules)
- Include any userspace library or CLI tool (the Coral TPU needs only kernel modules)

## Sysext Structure

```text
coral.raw (squashfs, zstd compressed)
└── usr/
    ├── lib/
    │   ├── extension-release.d/
    │   │   └── extension-release.coral    # ID=_any
    │   ├── modules/<REAL_KVER>/
    │   │   └── extra/
    │   │       ├── gasket.ko
    │   │       └── apex.ko
    │   ├── coral/
    │   │   └── coral-preinit.sh           # PREINIT script (extracted by install.sh)
    │   ├── systemd/system/
    │   │   ├── coral-load.service
    │   │   └── multi-user.target.wants/coral-load.service
    │   └── udev/rules.d/
    │       └── 51-coral-udev.rules
    └── (no usr/bin/ - no CLI tool needed)
```

### extension-release

The file `usr/lib/extension-release.d/extension-release.coral` contains `ID=_any`, matching the pattern used by TrueNAS's own NVIDIA sysext. This makes the extension compatible regardless of the OS ID string.

### Module Path

The kernel modules are placed at `usr/lib/modules/<REAL_KVER>/extra/gasket.ko` and `usr/lib/modules/<REAL_KVER>/extra/apex.ko` where `<REAL_KVER>` is the actual kernel version string (e.g., `6.12.33-production+truenas`), **not** the header package name. On TrueNAS, `/lib` is a symlink to `/usr/lib`, so after sysext merge the modules appear at `/lib/modules/<REAL_KVER>/extra/`.

### Module Loading

The `coral-load.service` uses `insmod` with absolute paths instead of `modprobe`:

```ini
ExecStart=/bin/bash -c '[ -e /sys/module/gasket ] || /sbin/insmod /usr/lib/modules/$(uname -r)/extra/gasket.ko'
ExecStart=/bin/bash -c '[ -e /sys/module/apex ] || /sbin/insmod /usr/lib/modules/$(uname -r)/extra/apex.ko'
```

This is necessary because `/lib/modules/` is on a read-only ZFS dataset on TrueNAS. `depmod` cannot write module dependency files, so `modprobe` cannot find the module. `insmod` bypasses module dependency resolution entirely, loading the `.ko` directly by path.

The load order matters: `gasket.ko` must be loaded first because `apex.ko` depends on the gasket framework. The `[ -e /sys/module/... ]` guards make each line idempotent. The PREINIT script normally loads the modules before `multi-user.target`, so by the time this service runs they are already in the kernel and the insmod calls are skipped. The unit ships inside the sysext, so it only exists once PREINIT has merged the sysext: it retries the insmod calls after PREINIT, but it is no backup for a missing or broken PREINIT registration.

## TrueNAS Sysext Activation

TrueNAS does **not** use the standard `systemd-sysext merge` path (`/var/lib/extensions/`). Instead, activation uses a symlink in `/run/extensions/` that points at the image on the data pool:

```
/mnt/<pool>/.config/coral/coral.raw  <- the actual file (data pool, persistent)
           | symlink
/run/extensions/coral.raw            <- where systemd-sysext looks (tmpfs)
           | systemd-sysext refresh
/usr/ overlayfs merge                <- files appear in /usr/
```

`systemd-sysext` loop-mounts whatever the symlink resolves to. `loop_device_make_by_path()` is filesystem-agnostic, so the image can live on the ZFS data pool just as well as on the boot pool, and there is no need to copy it under `/usr/` first. Keeping the only copy on the data pool also means it already survives a TrueNAS update (which reclones `/usr` from scratch).

The activation sequence (`install.sh`):

1. Image already on the data pool at `/mnt/<pool>/.config/coral/coral.raw`
2. `rm -f /run/extensions/coral.raw` and `systemd-sysext unmerge` - drops a previous merge ("No extensions found" is fine; any other unmerge failure stops the install)
3. Create symlink: `ln -sf /mnt/<pool>/.config/coral/coral.raw /run/extensions/coral.raw`
4. `systemd-sysext refresh` - merges the sysext via overlayfs
5. `ldconfig` - updates shared library cache

At boot, PREINIT runs steps 3 to 5 only.

The deactivation sequence (`restore.sh`):

1. Unload `apex` before `gasket`. If `/proc/modules` lists `gasket` as `Live` and `[permanent]` with zero references, leave it loaded until reboot. An active user of either module still blocks removal unless the caller passes `--force`.
2. `rm -f /run/extensions/coral.raw`
3. `systemd-sysext unmerge` - drops the overlay of every sysext
4. `systemd-sysext refresh` and `ldconfig` - re-merges any other sysext still linked in `/run/extensions/` (e.g. NVIDIA)

Because nothing is written under `/usr/`, neither activation nor deactivation toggles the `/usr` ZFS `readonly` property.

**Note:** Raw `systemd-sysext merge` does not work on TrueNAS because `/var/lib/extensions/` does not exist.

## Persistence Mechanism

TrueNAS updates replace the rootfs, wiping anything placed in `/usr/`. The persistence mechanism has two layers:

### Layer 1: Persistent Storage

The sysext image and its config live on a ZFS data pool (survives OS updates):

```text
/mnt/<pool>/.config/coral/
├── coral.raw                - The sysext image itself, activated in place
├── .coral-driver-version    - Gasket driver version (informational)
├── .coral-repo              - Source repo for error output (informational)
└── coral-preinit.sh         - The PREINIT script itself
```

### Layer 2: PREINIT Script

A script registered with TrueNAS via `midclt call initshutdownscript.create` with `"when": "PREINIT"`. Runs on every boot **before the middleware starts**, which means the Coral TPU device is ready before app containers (e.g., Frigate) launch.

Why PREINIT and not POSTINIT:

- PREINIT runs after ZFS pools are mounted but before the middleware starts apps
- POSTINIT runs after the middleware is up, by which time app containers may already be starting
- The script only uses `systemd-sysext`, `ln`, and `insmod`, all available at PREINIT time
- The timeout is set to 30 seconds (default is 10, which is too tight for the sysext refresh)

The script:

1. Finds the image at `/mnt/<pool>/.config/coral/coral.raw` (scans `/mnt/*/.config/coral/`)
2. Symlinks `/run/extensions/coral.raw` at it and runs `systemd-sysext refresh` (the `/run/extensions/` symlink is on tmpfs and gone after every reboot)
3. Loads kernel modules via `insmod` (gasket first, then apex)

There is no copy step or ZFS `readonly` toggle: the image is activated in place on the data pool, so the same path works on a normal reboot and after a TrueNAS update. The script is idempotent. Re-running it just re-points the symlink and refreshes.

### Pool Selection

The install script selects a persistent storage pool in this order:

1. `--persist-path=PATH` - exact path (highest priority)
2. `--pool=NAME` - specific pool name, resolves to `/mnt/<NAME>/.config/coral`
3. **Existing config** - the one `/mnt/*/.config/coral` that already exists, if there is exactly one
4. **Only data pool** - with no existing config, the one ZFS pool that is not `boot-pool`, resolves to `/mnt/<pool>/.config/coral`
5. **Prompt** - with several candidates, a numbered list on the terminal; with no terminal, the install exits and asks for `--pool` or `--persist-path`

## Read-Only Filesystem Constraints

TrueNAS has multiple read-only ZFS datasets:

| Path | Writable? | Notes |
| --- | --- | --- |
| `/usr` | No (ZFS readonly) | Can be temporarily unlocked via `zfs set readonly=off` |
| `/lib` | No (separate ZFS dataset) | Symlink to `/usr/lib` but on its own readonly dataset |
| `/lib/modules` | No | Part of the `/lib` dataset |
| `/run/extensions` | Yes (tmpfs) | Where sysext symlinks go |
| `/mnt/<pool>` | Yes | ZFS data pools, persistent |

This is why:

- `insmod` is used instead of `modprobe` (can't run `depmod` on read-only `/lib/modules`)
- `coral.raw` is kept on the writable data pool and activated in place, so `/usr` never has to be unlocked

## Automated Version Monitoring

A daily workflow (`check-releases.yml`, 06:00 UTC) monitors the upstreams and updates `.github/tracked-versions.json`.

### TrueNAS stable trains

`tracked-versions.json` lists every supported train in `truenas_trains`. `.github/scripts/plan-stable-builds.py` reads `download.truenas.com` directly, in both of its layouts: `TrueNAS-SCALE-<codename>/<version>/` up to 25.10, `TrueNAS-<major>/<version>/` from 27 on (TrueNAS dropped codenames with 27). For every supported train it:

- Lists the downloadable versions and resolves each one's kernel (`.github/kernel-map.json`, else the version's `rootfs.mtree`)
- Plans a build of the newest version shipping each kernel that has no build of the current driver for that train, at most 4 per run. Only a version whose ISO and `.sha256` are published is built; while the newest is still uploading, an older version shipping the same kernel stands in
- Moves the train's tracked `version` to its newest version whose ISO and `.sha256` are published

A new major on `download.truenas.com` becomes a new train automatically, and the previous newest train is supported for two more years (`supported_until`). A new TrueNAS release often ships a different kernel, requiring recompiled kernel modules; point releases that reuse a kernel need no build.

### Gasket driver

The daily check also monitors [feranick/gasket-driver](https://github.com/feranick/gasket-driver) releases for new tags. Feranick actively maintains kernel compatibility fixes on top of the archived `google/gasket-driver`. When a new release is found (e.g., `1.0-18.4` -> `1.0-18.5`), the workflow bumps `gasket.driver` and `gasket.ref` in `tracked-versions.json` and dispatches a build.

Unlike the Hailo sysext (which caps the driver version at Frigate's pin), the gasket driver has no consumer version gate. Any gasket release that compiles against the target kernel is usable with any Frigate version.

### Consolidated commit and dispatch

If anything moved, the workflow writes the state file in one commit and dispatches the builds. Every dispatch names the TrueNAS version and driver, and the daily check also passes the train's runner and ISO URL from its plan; a manual run that leaves them blank gets them from the version's train in `tracked-versions.json`. Every build publishes as a pre-release with a hardware-test issue. A human verifies the build on Coral hardware and closes the issue as completed: `promote.yml` then approves the build for the TrueNAS train it was built for (a `verified-train` marker in its release notes) and makes it a full release, stable or preview. Installs only ever receive approved builds (see [Per-train approval](build.md#per-train-approval)).
