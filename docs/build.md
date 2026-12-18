# How It Works

## Build Process

This project compiles the Coral gasket/apex driver standalone (~10-20 minutes):

1. Downloads the TrueNAS ISO for the target version
2. Extracts kernel headers from the nested rootfs squashfs
3. Detects the real kernel version (e.g., `6.12.33-production+truenas`)
4. Clones [feranick/gasket-driver](https://github.com/feranick/gasket-driver) at the tracked ref
5. Compiles `gasket.ko` and `apex.ko` with the kernel-matching GCC against those exact headers
6. Packages everything as a squashfs sysext image

The runner image is pinned per TrueNAS train in `.github/tracked-versions.json` (25.10 on Debian Bookworm builds on `ubuntu-22.04`, 27 on Debian Trixie on `ubuntu-24.04`), so binaries link against a GLIBC that's no newer than the TrueNAS rootfs's. See [Build runner resolution](architecture.md#build-runner-resolution).

## TrueNAS-Specific Details

- **Sysext activation** uses TrueNAS's middleware pattern (symlink in `/run/extensions/` + `systemd-sysext refresh`), not the standard `systemd-sysext merge`
- **Module loading** uses `insmod` instead of `modprobe` because `/lib/modules` is on a read-only ZFS dataset where `depmod` cannot write

## Automated Updates

A single daily GitHub Actions workflow (`check-releases.yml`, 06:00 UTC) monitors the upstreams and keeps `.github/tracked-versions.json` current:

- **Stable trains**: `tracked-versions.json` lists every supported TrueNAS train (`truenas_trains`), each with its download directory, its pinned build runner and, for an older train, the last day it gets builds (`supported_until`). A train keeps getting builds for two years after the next major ships (25.10 until 2028-12-08); the file holds the current trains and dates. `.github/scripts/plan-stable-builds.py` lists each supported train's downloadable versions on `download.truenas.com`, resolves every version's kernel (from `.github/kernel-map.json`, or the version's `rootfs.mtree`), and plans a build of the newest version shipping any kernel that has no build of the current driver for that train yet. A build waiting for its hardware test, a kept draft, or a build already queued or running counts as built, so nothing is built twice; deleting a release is how to force a rebuild. At most 4 builds are dispatched per run, newest train and newest version first; the rest follow on the next run. The plan is recomputed from scratch every run, so a lost dispatch is simply planned again. A version whose build failed in the last 7 days is skipped with a warning instead of retried daily; fix the cause and run `build.yml` by hand. A version whose kernel cannot be read (no `rootfs.mtree`) is built once, with a warning, in case it ships a new kernel.
- **New majors**: TrueNAS ships one major a year (27, 28, ...) under `download.truenas.com/TrueNAS-<major>/` and no longer uses codenames. When the first final ISO of a new major appears, the daily check adds it to `truenas_trains` with the preview's runner, and gives the previous newest train two more years of builds unless it already has a `supported_until`. That needs `truenas_preview` to still be on the same major. If the preview has already moved on to the next major, the check adopts nothing and reports an error, and the train has to be added by hand with its runner.
- **TrueNAS preview**: tracks the latest TrueNAS beta or RC (`truenas_preview.version`, e.g. `27.0.0-RC.1`; TrueNAS 26 was renamed 27 at its first RC). Previews are published on `iso.sys.truenas.net` in one directory per channel, and the directory moves with the release (`TrueNAS-26-BETA/`, then `TrueNAS-27-RC/`). So this half runs `.github/scripts/latest-preview.py` over the server's root index (every channel) plus the tracked `truenas_preview.channel_url` listing, picks the highest `X.Y.Z-BETA.N` / `-RC.N`, gates on the ISO being uploaded, and moves `truenas_preview.version` and `channel_url` together. The runner is pinned (`truenas_preview.runner`); set it by hand when a new major's first beta needs a newer runner.
- **Gasket**: monitors [feranick/gasket-driver](https://github.com/feranick/gasket-driver) releases for new tags. Feranick actively maintains kernel compatibility fixes on top of the archived `google/gasket-driver`. When a new release appears, it bumps `gasket.driver` and `gasket.ref`.

If anything moved, the workflow writes the file in one commit and dispatches builds. A **gasket bump rebuilds every supported kernel**, paced by the 4-builds-a-run cap, and builds the preview target too while the preview's major is still in beta or RC (once that major is a tracked stable train, its leftover RC is not rebuilt). Until a rebuilt kernel passes its hardware test, the installer keeps serving that kernel's previous approved build. Run the workflow by hand with **dry_run** checked to see the plan and the `tracked-versions.json` change without committing or dispatching anything. Every build publishes as a pre-release with a hardware-test issue, and no install receives it until that test signs it off (see [Per-train approval](#per-train-approval)). Verify the build on Coral PCIe hardware, then close its `hardware-test` (stable) or `preview-hardware-test` (preview) issue as completed: `promote.yml` makes it a full release and approves it for its own train only (27 for a 27 RC build), and a stable box still never installs a preview build.

## Per-train approval

A hardware test approves a build for the TrueNAS **train** it was built for, and nothing unapproved is installed on any box, stable or preview. The train is the major version from 26 on (every 27.x release, RCs included, is train `27`) and major.minor before that (`25.10`).

- `build.yml` publishes **every** build as a pre-release and opens one issue for it: `hardware-test` for a stable target, `preview-hardware-test` for a preview (BETA/RC) one. There is no way to publish a build straight to Latest: a full release with no approval marker counts as approved for every train (the grandfather rule below), so it would reach every box untested. The old `mark_latest` dispatch input is gone.
- `promote.yml` runs when either issue is closed as **completed**. It reads the TrueNAS version from the release notes header (`for TrueNAS SCALE <version>`), derives its train, and appends `<!-- verified-train: <train> -->` to the release notes, once.
  - The build, stable or preview, becomes a full release: one that passed a hardware test is a release, whichever train it was tested on. It gets its changelog, counted from the previous full release of the same channel. Marker, promotion and changelog go in one release update.
  - It takes **Latest** if it is the newest signed-off build on any train, by build order (the `-r<N>` run number), so signing off an older build late never moves Latest backwards.
  - A stable box still never installs a preview build: the installers refuse BETA/RC builds there whatever the release flag says.
  - Closing as **not planned** changes nothing.
- `get.sh`, `install.sh` and `uninstall.sh` select, among the releases built for the running kernel, the newest one whose notes carry the box's train marker, or that is a full release with no marker at all (**grandfathered**: promoted before per-train sign-off). GitHub's Latest flag is cosmetic for them: they never select by it.
- The grandfather rule never covers a preview build: a preview release with no marker is approved for no train. Preview builds signed off before per-train approval (2026-09-19) got a one-time `verified-train: 26` marker by hand, and every signed-off preview build was made a full release on 2026-10-06.

## Kernel-keyed builds

A sysext's kernel modules bind to the exact kernel string (vermagic must
equal `uname -r`), and TrueNAS point releases usually reuse the previous
release's kernel. The pipeline is keyed accordingly:

- check-releases.yml builds per kernel, not per version: a TrueNAS version
  whose kernel already has a build of the current driver for its train
  needs nothing, and the installer serves it by kernel match. Preview
  (BETA/RC) builds never count, since a stable system never installs one.
- A new kernel or a driver bump always builds.
- install.sh selects releases by matching `uname -r` against the release's
  `Target kernel` row, falling back to the short kernel encoded in a k-tag
  when a body lost its row (the same rule check-releases' build planner
  uses), then verifies the downloaded image's own `usr/lib/modules/<kernel>`
  directory before installing. The `coral.kver`
  asset carries the same kernel string in machine-readable form for
  external tooling; install.sh does not read it (the notes row is the one
  key every release has, since older immutable releases predate the asset).
- New releases are tagged `k<kernel>-gasket<driver>-r<run>` (short kernel,
  e.g. `k6.12.91`). Releases published before the migration keep their
  `v<version>` tags; both install the same way.
- Hardware-test promotion is per build, which now means per kernel: one
  verification covers every TrueNAS version of the build's train sharing
  that kernel. A build approved for one train only never counts as
  coverage for another train's version; that version gets its own build
  and its own hardware test.

## Custom Builds

If you need a build for a TrueNAS version that doesn't have a pre-built release, you can build your own using GitHub Actions, no local build environment needed.

### Fork and Build

1. **Fork** this repository on GitHub
2. Go to **Actions** > **Build Coral Sysext** > **Run workflow**
3. Fill in the parameters:
   - **TrueNAS version** (required), e.g., `27.0.1` or `25.10.3.1`. The ISO URL and runner come from the version's train in [`.github/tracked-versions.json`](../.github/tracked-versions.json). For a version no tracked train holds (a beta on `iso.sys.truenas.net`, say), also fill in **ISO URL** and **Runner**.
   - **Gasket driver version** (required), e.g., `1.0-18.4` (used in the release tag and for tracking)
   - **Gasket ref**, e.g., `1.0-18.4` (git ref/tag to check out in `feranick/gasket-driver`; leave blank for the tracked ref)
   - **Train name**: leave blank. It only labels the release notes header (`Goldeye`, `27`).
4. The workflow builds `coral.raw` and creates a GitHub release in your fork (~10-20 min, ~5 min cached). Like every build, it is a pre-release with a hardware-test issue.
5. Install it pinned to its tag: `curl -fsSL https://raw.githubusercontent.com/truenas-community-sysexts/coral-pcie-support/main/get.sh | sudo bash -s -- --repo=YOU/coral-pcie-support --release=<tag>`. Or close its hardware-test issue in your fork as completed (with Actions enabled there, `promote.yml` approves it), after which `get.sh --repo=YOU/coral-pcie-support` selects it like any approved build.

### When to Build Custom

- **New TrueNAS release** not yet covered by a pre-built release (the daily check workflow usually catches these within 24 hours of the ISO going live)
- **Different gasket ref** (e.g., a specific `feranick/gasket-driver` tag or a different fork entirely)
- **Modified build** (you've forked the repo to change build options, add patches, etc.)

### Version Defaults

The TrueNAS version and gasket driver version are required: the run title (`Build <version> driver <driver>`) and the concurrency group name the target, so the daily check sees a manual build as in flight and two runs of the same target queue instead of running side by side. The other inputs default to blank, and the build's `resolve` job fills them in at runtime: the runner, ISO URL and train name from the version's train in `.github/tracked-versions.json`, and the gasket ref and repo from its `gasket` block.
