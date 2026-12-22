#!/usr/bin/env bash
# TrueNAS PREINIT script: activates coral.raw sysext on every boot.
# Runs before middleware starts, so the Coral TPU device is ready before
# app containers (e.g., Frigate) launch.
#
# Stored on persistent pool; registered via midclt during install.
# Idempotent: safe to run on every boot.

set -euo pipefail

log() {
    echo "[coral-preinit] $*"
    logger -t coral-preinit "$*" 2>/dev/null || true
}

# BEGIN docker-wait (the same block is in the PREINIT script of every sysext in
# this org; keep the copies identical)
#
# TrueNAS starts Docker while PREINIT entries still run. Merging a sysext takes
# the files of all merged sysexts away for a moment, the NVIDIA runtime's too,
# and a container that starts in that moment fails and stays down. This drop-in
# makes docker.service wait until the PREINIT entries are done.
#
# The wait is capped at 60 seconds, then Docker starts regardless: nothing else
# limits how long ix-preinit.service may run, so do not order Docker after it.
# /run is empty again after a reboot, so nothing is left behind.
hold_docker_for_preinit() {
    local dir=/run/systemd/system/docker.service.d
    local conf="$dir/10-wait-for-preinit.conf"
    [ -f "$conf" ] && return 0
    if mkdir -p "$dir" 2>/dev/null && cat > "$conf.tmp" <<'EOF' && mv -f "$conf.tmp" "$conf" && systemctl daemon-reload; then
# Written at boot by the truenas-community-sysexts PREINIT scripts.
[Service]
ExecStartPre=-/usr/bin/timeout 60 /bin/sh -c 'while [ "$$(systemctl is-active ix-preinit.service)" = activating ]; do sleep 0.2; done'
EOF
        return 0
    fi
    log "WARNING: could not make Docker wait for PREINIT; a container may fail to start on this boot"
}
# END docker-wait

# --- Find persistent config via glob ---
# nullglob: if no pool matches, the loop body never runs (instead of
# iterating once with the literal glob string). Localized via subshell-free
# save/restore so the rest of the script keeps default globbing.
PERSIST_DIR=""
PERSIST_DIRS=()
shopt -s nullglob
for d in /mnt/*/.config/coral; do
    [ -d "$d" ] && PERSIST_DIRS+=("$d")
done
shopt -u nullglob

if [ ${#PERSIST_DIRS[@]} -eq 0 ]; then
    log "No persistent config found at /mnt/*/.config/coral/, nothing to do"
    exit 0
fi
if [ ${#PERSIST_DIRS[@]} -gt 1 ]; then
    log "WARNING: coral config found on ${#PERSIST_DIRS[@]} pools: ${PERSIST_DIRS[*]}"
    log "WARNING: using ${PERSIST_DIRS[0]} (alphabetically first). Remove duplicates to silence this warning."
fi
PERSIST_DIR="${PERSIST_DIRS[0]}"

# The persistent blob on the data pool is the sysext image itself; we point
# /run/extensions at it directly instead of copying it onto the boot pool.
# /usr is wiped on every TrueNAS update, so a boot-pool copy would not survive
# anyway, and writing to /usr means toggling its readonly ZFS property.
CORAL_RAW="${PERSIST_DIR}/coral.raw"

# Read which repo this install came from (written by install.sh)
CORAL_REPO="truenas-community-sysexts/coral-pcie-support"
if [ -f "${PERSIST_DIR}/.coral-repo" ]; then
    CORAL_REPO=$(cat "${PERSIST_DIR}/.coral-repo" 2>/dev/null) || CORAL_REPO="truenas-community-sysexts/coral-pcie-support"
    [ -z "$CORAL_REPO" ] && CORAL_REPO="truenas-community-sysexts/coral-pcie-support"
fi

if [ ! -f "$CORAL_RAW" ]; then
    log "No coral.raw at ${CORAL_RAW}, nothing to do"
    exit 0
fi

hold_docker_for_preinit

# --- Activate sysext directly off the data pool ---
# /run/extensions is tmpfs (gone after reboot), so we recreate the symlink
# every boot. systemd-sysext loop-mounts the symlink target wherever it lives;
# loop_device_make_by_path() is filesystem-agnostic, so a ZFS data-pool path
# works the same as a boot-pool path.
log "Activating coral sysext..."
mkdir -p /run/extensions
ln -sf "$CORAL_RAW" /run/extensions/coral.raw
systemd-sysext refresh
ldconfig

# --- Check kernel version matches the modules in the sysext ---
# Both gasket.ko and apex.ko must be present for the running kernel.
running_kver=$(uname -r)
GASKET_KO="/usr/lib/modules/${running_kver}/extra/gasket.ko"
APEX_KO="/usr/lib/modules/${running_kver}/extra/apex.ko"
if [ -f "$GASKET_KO" ] && [ -f "$APEX_KO" ]; then
    log "Loading Coral modules..."
    gasket_ok=1
    if [ -e /sys/module/gasket ]; then
        log "gasket module already loaded, skipping insmod"
    else
        insmod_rc=0
        insmod_err=$(insmod "$GASKET_KO" 2>&1) || insmod_rc=$?
        if [ "$insmod_rc" -ne 0 ]; then
            gasket_ok=0
            log "ERROR: insmod gasket failed (rc=${insmod_rc}): ${insmod_err:-no output from insmod}"
            log "ERROR: check 'dmesg | grep -i gasket' for the kernel reason; a TrueNAS update can introduce a driver/kernel ABI mismatch"
            log "ERROR: if so, install a coral.raw release matching ${running_kver} from https://github.com/${CORAL_REPO}/releases"
        fi
    fi

    # apex binds to gasket's symbols, so only attempt it if gasket is present.
    if [ "$gasket_ok" -eq 1 ]; then
        if [ -e /sys/module/apex ]; then
            log "apex module already loaded, skipping insmod"
        else
            insmod_rc=0
            insmod_err=$(insmod "$APEX_KO" 2>&1) || insmod_rc=$?
            if [ "$insmod_rc" -ne 0 ]; then
                log "ERROR: insmod apex failed (rc=${insmod_rc}): ${insmod_err:-no output from insmod}"
                log "ERROR: check 'dmesg | grep -i apex' for the kernel reason"
            fi
        fi
    else
        log "ERROR: skipping apex because gasket is not loaded (apex depends on gasket)"
    fi
else
    SYSEXT_KVER=""
    for d in /usr/lib/modules/*/; do
        [ -d "$d" ] || continue
        name=${d%/}
        name=${name##*/}
        if [ "$name" != "$running_kver" ] && [ -f "${d}extra/gasket.ko" ] && [ -f "${d}extra/apex.ko" ]; then
            SYSEXT_KVER="$name"
            break
        fi
    done
    if [ -n "$SYSEXT_KVER" ]; then
        log "ERROR: Kernel version mismatch: running ${running_kver} but sysext has modules for ${SYSEXT_KVER}"
        log "ERROR: TrueNAS was likely updated. Download a new coral.raw release matching ${running_kver}"
        log "ERROR: Visit https://github.com/${CORAL_REPO}/releases"
    else
        log "WARNING: gasket.ko/apex.ko not found at /usr/lib/modules/${running_kver}/extra/"
    fi
fi

# --- Reload udev rules from sysext so /dev/apex_0 gets correct permissions ---
log "Reloading udev rules..."
udevadm control --reload-rules 2>/dev/null || true
if [ -e /dev/apex_0 ]; then
    udevadm trigger --subsystem-match=apex 2>/dev/null || true
fi

log "Done"
exit 0
