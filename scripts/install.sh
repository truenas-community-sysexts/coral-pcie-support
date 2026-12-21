#!/usr/bin/env bash
# Installs the pre-built coral.raw sysext on a running TrueNAS system.
# All driver compilation happens on GitHub Actions; this script only
# downloads and places the pre-built coral.raw file.
#
# Unlike the Hailo sysext, no firmware download or injection is needed.
# The Coral PCIe TPU works with just the kernel modules (gasket + apex).
#
# Usually run by get.sh (the README one-liner), which picks the release,
# downloads this script from it and hands it that release's verified
# coral.raw. Run directly, it selects the release itself by the same rule:
# the newest release approved for this box's TrueNAS train and built for its
# running kernel (see the approved-release block below).
#
# Usage: curl -fsSL <release-url>/install.sh | sudo bash
#    or: sudo ./install.sh [path-to-coral.raw]
#    or: sudo ./install.sh --release=TAG    (that release, no selection)
#    or: sudo ./install.sh --pool=fast
#    or: sudo ./install.sh --check          (probe an existing install)
#    or: sudo ./install.sh --dry-run        (validate without modifying)
# See --help for the full option list.

set -euo pipefail

# tpu_on_pci_bus: succeeds if a Coral PCIe TPU (1ac1:089a) is visible on the
# PCI bus. Reads /sys directly instead of lspci: the numeric IDs are always
# there, while lspci output depends on the host's pci.ids knowing the device
# (see issue #23, where `lspci | grep 089a` matched nothing on a working TPU).
tpu_on_pci_bus() {
    local dev
    for dev in /sys/bus/pci/devices/*; do
        [ -r "${dev}/vendor" ] || continue
        if [ "$(cat "${dev}/vendor" 2>/dev/null)" = "0x1ac1" ] && \
           [ "$(cat "${dev}/device" 2>/dev/null)" = "0x089a" ]; then
            return 0
        fi
    done
    return 1
}

# do_check: read-only probe of an existing install. Exits 0 if all checks
# pass (warnings allowed), 1 if any check fails. Used by --check.
do_check() {
    local pass=0 warn=0 fail=0
    local mark_ok="✓" mark_warn="⚠" mark_fail="✗"
    local -a status_lines=()
    local -a hint_lines=()

    record_pass() { status_lines+=("  ${mark_ok} $1"); pass=$((pass+1)); }
    record_warn() {
        status_lines+=("  ${mark_warn} $1"); warn=$((warn+1))
        [ -n "${2:-}" ] && hint_lines+=("    → $2")
    }
    record_fail() {
        status_lines+=("  ${mark_fail} $1"); fail=$((fail+1))
        [ -n "${2:-}" ] && hint_lines+=("    → $2")
    }

    echo "=== Coral TPU install status ==="
    echo ""

    # 1. TPU visible on the PCI bus. Checked first: every later failure reads
    # differently depending on whether the hardware is there at all.
    local tpu_on_bus=0
    if tpu_on_pci_bus; then
        tpu_on_bus=1
        record_pass "Coral PCIe TPU visible on the PCI bus (1ac1:089a)"
    else
        record_fail "No Coral PCIe TPU visible on the PCI bus" \
            "check the card is seated and powered; verify with: lspci -nnk -d 1ac1:"
    fi

    # 2. PCIe device node
    if [ -e /dev/apex_0 ]; then
        record_pass "Device /dev/apex_0 present"
    elif [ "$tpu_on_bus" = "1" ]; then
        record_fail "Device /dev/apex_0 not present" \
            "TPU is on the bus but the driver has not bound it; check: dmesg | grep -iE 'gasket|apex'"
    else
        record_fail "Device /dev/apex_0 not present" \
            "expected while no TPU is visible on the PCI bus; fix the hardware first"
    fi

    # 3. Kernel modules loaded (both gasket and apex required)
    local gasket_loaded=0 apex_loaded=0
    # awk reads all of its input: an early-exiting grep -q would SIGPIPE
    # lsmod, and pipefail would turn a match into a failure.
    if lsmod 2>/dev/null | awk '$1 == "gasket" {f = 1} END {exit !f}'; then
        gasket_loaded=1
    fi
    if lsmod 2>/dev/null | awk '$1 == "apex" {f = 1} END {exit !f}'; then
        apex_loaded=1
    fi
    if [ "$gasket_loaded" = "1" ] && [ "$apex_loaded" = "1" ]; then
        record_pass "Kernel modules gasket and apex loaded"
    else
        local missing=""
        [ "$gasket_loaded" = "0" ] && missing="gasket"
        [ "$apex_loaded" = "0" ] && missing="${missing:+${missing}, }apex"
        record_fail "Kernel module(s) not loaded: ${missing}" \
            "re-run install.sh or manually insmod the modules under /usr/lib/modules/\$(uname -r)/extra/"
    fi

    # 4. Activation symlink present and resolves to an image. It lives on tmpfs
    # (/run/extensions), so the PREINIT script recreates it on every boot; a
    # missing symlink is a warning, not a hard failure.
    if [ -L /run/extensions/coral.raw ] && [ -f /run/extensions/coral.raw ]; then
        record_pass "Activation symlink /run/extensions/coral.raw resolves to an image"
    else
        record_warn "Activation symlink /run/extensions/coral.raw missing or dangling" \
            "the PREINIT script recreates it on boot; reboot or re-run install.sh"
    fi

    # 5. Sysext merged into /usr
    if systemd-sysext list 2>/dev/null | awk '$1 == "coral" {f = 1} END {exit !f}'; then
        record_pass "Sysext merged into /usr"
    else
        record_warn "Sysext not currently merged" \
            "the PREINIT script merges it on boot; check 'systemctl status systemd-sysext'"
    fi

    # 6. Persistent config dir (same resolver as install path)
    local persist_dir=""
    if resolve_persist_dir; then
        persist_dir="$PERSIST_DIR"
        record_pass "Persistent config at ${persist_dir}"
    else
        record_fail "No persistent config resolved" \
            "re-run install.sh with --pool=NAME or --persist-path=PATH"
    fi

    # 7. Backup coral.raw on persistent pool
    if [ -n "$persist_dir" ] && [ -f "${persist_dir}/coral.raw" ]; then
        record_pass "Backup ${persist_dir}/coral.raw present"
    elif [ -n "$persist_dir" ]; then
        record_fail "Backup coral.raw missing in ${persist_dir}" "re-run install.sh"
    fi

    # 8. PREINIT script on disk
    if [ -n "$persist_dir" ] && [ -x "${persist_dir}/coral-preinit.sh" ]; then
        record_pass "PREINIT script ${persist_dir}/coral-preinit.sh present and executable"
    elif [ -n "$persist_dir" ]; then
        record_fail "PREINIT script missing or not executable in ${persist_dir}" "re-run install.sh"
    fi

    # 9. PREINIT registered with TrueNAS middleware (read-only midclt query)
    if command -v midclt >/dev/null 2>&1; then
        local lookup script_when script_enabled
        lookup=$(coral_init_script_lookup)
        case "$lookup" in
            error)
                record_warn "Could not query TrueNAS middleware" \
                    "run with sudo on TrueNAS SCALE"
                ;;
            "")
                record_fail "No init script registered for coral" "re-run install.sh"
                ;;
            *)
                IFS='|' read -r _ script_when script_enabled <<<"$lookup"
                if [ "$script_when" = "PREINIT" ] && [ "$script_enabled" = "True" ]; then
                    record_pass "PREINIT script registered with TrueNAS middleware (PREINIT, enabled)"
                else
                    record_warn "Init script registered but not as enabled PREINIT" \
                        "re-run install.sh to fix"
                fi
                ;;
        esac
    else
        record_warn "midclt not available, skipping middleware check" \
            "this script must run on TrueNAS SCALE"
    fi

    # 10. Kernel module paths match running kernel (check both gasket.ko and apex.ko)
    local running_kver gasket_ko apex_ko
    running_kver=$(uname -r)
    gasket_ko="/usr/lib/modules/${running_kver}/extra/gasket.ko"
    apex_ko="/usr/lib/modules/${running_kver}/extra/apex.ko"
    if [ -f "$gasket_ko" ] && [ -f "$apex_ko" ]; then
        record_pass "Kernel module paths match running kernel ${running_kver}"
    else
        local missing_ko=""
        [ ! -f "$gasket_ko" ] && missing_ko="gasket.ko"
        [ ! -f "$apex_ko" ] && missing_ko="${missing_ko:+${missing_ko}, }apex.ko"
        record_fail "Missing ${missing_ko} for running kernel ${running_kver}" \
            "download a new coral.raw release matching this kernel"
    fi

    # 11. PREINIT script result on last boot.
    # coral-preinit.sh logs via `logger -t coral-preinit`, so journalctl can
    # filter by tag. The script ends with a "Done" sentinel on success; any
    # ERROR: line in the same boot indicates a failure path was hit.
    if ! command -v journalctl >/dev/null 2>&1; then
        record_fail "journalctl not available, cannot read PREINIT result" \
            "this script must run on TrueNAS SCALE"
    else
        local preinit_log preinit_last
        preinit_log=$(journalctl -b -t coral-preinit --no-pager -o cat 2>/dev/null || true)
        if [ -z "$preinit_log" ]; then
            record_warn "No coral-preinit entries this boot" \
                "PREINIT may not be registered yet; reboot after install, or re-run install.sh"
        elif grep -q '^ERROR:' <<< "$preinit_log"; then
            preinit_last=$(printf '%s' "$preinit_log" | grep '^ERROR:' | head -1)
            record_fail "PREINIT logged an error this boot: ${preinit_last}" \
                "see full log: journalctl -b -t coral-preinit"
        else
            preinit_last=$(printf '%s' "$preinit_log" | tail -1)
            if [ "$preinit_last" = "Done" ]; then
                record_pass "PREINIT completed successfully this boot"
            else
                record_warn "PREINIT ran but did not log the Done sentinel (last: ${preinit_last})" \
                    "review full log: journalctl -b -t coral-preinit"
            fi
        fi
    fi

    printf '%s\n' "${status_lines[@]}"
    echo ""
    if [ "${#hint_lines[@]}" -gt 0 ]; then
        printf '%s\n' "${hint_lines[@]}"
        echo ""
    fi
    printf 'Summary: %d ok, %d warn, %d fail\n' "$pass" "$warn" "$fail"

    [ "$fail" -gt 0 ] && return 1
    return 0
}

# if_real: run a command unless --dry-run is set, in which case print what
# would have been run. For redirections and heredocs, gate the entire block
# manually with `if [ "$DRY_RUN" = "1" ]; then ... else ... fi` since the
# shell evaluates redirections before the command runs.
if_real() {
    if [ "$DRY_RUN" = "1" ]; then
        printf '[dry-run] would: %s\n' "$*"
    else
        "$@"
    fi
}

# resolve_persist_dir: determine where persistent config lives.
# Priority: --persist-path > --pool > existing config dir > only-data-pool
#         > interactive prompt (multi-pool) > error (no tty + ambiguous)
# Sets PERSIST_DIR on success; prints to stderr and returns 1 on failure.
resolve_persist_dir() {
    PERSIST_DIR=""
    local d p
    local -a existing=() pools=() choices=()
    local header n i

    if [ -n "${PERSIST_PATH:-}" ]; then
        PERSIST_DIR="$PERSIST_PATH"
        return 0
    fi
    if [ -n "${POOL_NAME:-}" ]; then
        PERSIST_DIR="/mnt/${POOL_NAME}/.config/coral"
        return 0
    fi

    shopt -s nullglob
    for d in /mnt/*/.config/coral; do
        [ -d "$d" ] && existing+=("$d")
    done
    shopt -u nullglob

    if [ "${#existing[@]}" -eq 1 ]; then
        PERSIST_DIR="${existing[0]}"
        echo "Re-using existing config: $PERSIST_DIR"
        return 0
    fi

    while IFS= read -r p; do
        [ -n "$p" ] && [ "$p" != "boot-pool" ] && pools+=("$p")
    done < <(zpool list -H -o name 2>/dev/null)

    if [ "${#existing[@]}" -eq 0 ] && [ "${#pools[@]}" -eq 0 ]; then
        echo "ERROR: No ZFS pool found (excluding boot-pool). Cannot set up persistence." >&2
        echo "  Re-run with --pool=<name> or --persist-path=/mnt/<pool>/<path>" >&2
        return 1
    fi

    if [ "${#existing[@]}" -eq 0 ] && [ "${#pools[@]}" -eq 1 ]; then
        PERSIST_DIR="/mnt/${pools[0]}/.config/coral"
        echo "Auto-selected pool: ${pools[0]} → $PERSIST_DIR"
        return 0
    fi

    if [ "${#existing[@]}" -gt 1 ]; then
        header="Found existing coral configs on multiple pools:"
        choices=("${existing[@]}")
    else
        header="Multiple data pools available (no existing config):"
        for p in "${pools[@]}"; do
            choices+=("/mnt/${p}/.config/coral")
        done
    fi

    if ! { : </dev/tty; } 2>/dev/null; then
        echo "ERROR: $header" >&2
        echo "  No controlling terminal. Pass --pool=<name> or --persist-path=<path>." >&2
        return 1
    fi

    echo "$header"
    for i in "${!choices[@]}"; do
        echo "  [$((i+1))] ${choices[$i]}"
    done
    while true; do
        printf 'Pick one (1-%d): ' "${#choices[@]}"
        read -r n </dev/tty || return 1
        if [[ "$n" =~ ^[0-9]+$ ]] && [ "$n" -ge 1 ] && [ "$n" -le "${#choices[@]}" ]; then
            PERSIST_DIR="${choices[$((n-1))]}"
            echo "Selected: $PERSIST_DIR"
            return 0
        fi
        echo "  Invalid. Enter 1-${#choices[@]}."
    done
}

# REPO can be overridden via --repo=OWNER/NAME or CORAL_REPO env var.
REPO="${CORAL_REPO:-truenas-community-sysexts/coral-pcie-support}"
# CORAL_RAW (the sysext image we activate) lives on the data pool and is set
# to "${PERSIST_DIR}/coral.raw" once the persistent pool is resolved below.
CORAL_RAW=""

# BEGIN approved-release (a verbatim copy lives in get.sh, scripts/install.sh
# and scripts/uninstall.sh, each a self-contained curl|bash script;
# tests/test_release_selection.py fails CI when the copies differ)

# TrueNAS version of this box: the version string decides the release channel
# (stable vs preview) and the train. It is never inferred from the kernel
# number.
detect_truenas_version() {
    local v
    v=$(midclt call system.info | python3 -c "
import sys, json
try:
    print(json.load(sys.stdin)['version'])
except Exception as e:
    print(f'ERROR: {e}', file=sys.stderr)
    sys.exit(1)
") || { echo "ERROR: Failed to detect TrueNAS version" >&2; return 1; }
    [ -n "$v" ] || { echo "ERROR: TrueNAS version is empty" >&2; return 1; }
    printf '%s\n' "$v"
}

# Train key of a TrueNAS version: the major version from 26 on (26.0.0-BETA.3
# and 26.1.2 are both train 26), major.minor before that (25.10.7 is 25.10,
# 25.04.2.6 is 25.04). Fails on anything else. The same rule as
# nvidia-driver-support's get.sh; promote.yml's trainKey and the train_key
# of truenas_trains.py and gen-supported-versions.py are held to it by the
# tests.
truenas_train_key() {
    local v="$1" major minor
    major="${v%%.*}"
    case "$major" in ''|*[!0-9]*) return 1 ;; esac
    if [ "$major" -ge 26 ]; then
        printf '%s\n' "$major"
        return 0
    fi
    case "$v" in *.*) ;; *) return 1 ;; esac
    minor="${v#*.}"
    minor="${minor%%[!0-9]*}"
    [ -n "$minor" ] || return 1
    printf '%s.%s\n' "$major" "$minor"
}

# Every page of the repo's releases, appended to $1 as one JSON array per
# page. The legacy releases the version fallback needs are the oldest,
# exactly the ones a single newest-first page drops once the repo outgrows
# it. Only a full page can have more behind it; anything else (short page,
# API error object) ends the loop, and the selection reports API errors.
fetch_release_pages() {
    local out="$1" page=1 page_json page_len
    : > "$out"
    while :; do
        page_json=$(curl -sS --max-time 30 "https://api.github.com/repos/${REPO}/releases?per_page=100&page=${page}") \
            || { echo "ERROR: Failed to query GitHub releases" >&2; return 1; }
        printf '%s\n' "$page_json" >> "$out"
        page_len=$(printf '%s' "$page_json" | python3 -c "
import sys, json
try:
    doc = json.load(sys.stdin)
except Exception:
    print(0)
else:
    print(len(doc) if isinstance(doc, list) else 0)
")
        [ "$page_len" -eq 100 ] || break
        page=$((page + 1))
    done
}

# The newest release approved for train $3 on a box running TrueNAS $2 and
# kernel $4, chosen from the release pages in $5. $1 is the mode: "install"
# (the image is installed, so it must be built for this kernel) or "scripts"
# (only the release's scripts run: --check, --help, uninstall, a user's own
# image; see the selection below). $6, when given, is a file holding the
# repo's open issues, so the no-match message can name the hardware tests
# that are waiting. Prints the tag; explains on stderr and fails when there
# is none (exit 3 when nothing is approved, 1 on an API or parse error).
select_approved_release() {
    # On stdin, not in -c: sudo's log_subcmds (on in TrueNAS 24.10 to 25.10)
    # kills any command with an argument of 4096 bytes or more.
    MODE="$1" VERSION="$2" TRAIN="$3" KVER="$4" ISSUES_FILE="${6:-}" REPO="$REPO" RELEASES_FILE="$5" python3 - <<'PY'
# BEGIN release-selection (extracted verbatim by tests/test_release_selection.py;
# no line may be exactly PY, which would end the heredoc)
import sys, json, os, re
# RELEASES_FILE holds one JSON array per fetched API page, concatenated.
decoder = json.JSONDecoder()
with open(os.environ['RELEASES_FILE'], encoding='utf-8') as f:
    text = f.read()
data = []
pos = 0
while pos < len(text):
    if text[pos].isspace():
        pos += 1
        continue
    try:
        doc, pos = decoder.raw_decode(text, pos)
    except ValueError:
        print('Failed to parse GitHub API response', file=sys.stderr)
        sys.exit(1)
    if isinstance(doc, dict) and 'message' in doc:
        msg = doc['message']
        if 'rate limit' in msg.lower():
            print('GitHub API rate limit exceeded (60 requests/hour for unauthenticated calls).', file=sys.stderr)
            print('Wait a few minutes and try again.', file=sys.stderr)
        else:
            print(f'GitHub API error: {msg}', file=sys.stderr)
        sys.exit(1)
    elif isinstance(doc, list):
        data.extend(doc)
    else:
        print('Failed to parse GitHub API response', file=sys.stderr)
        sys.exit(1)
if not text.strip():
    print('Failed to parse GitHub API response', file=sys.stderr)
    sys.exit(1)
version = os.environ['VERSION']
train = os.environ['TRAIN']
kver = os.environ.get('KVER', '')
repo = os.environ.get('REPO', '')
# Scripts only (--check, --help, uninstall, a user's own image): no module
# from the release is loaded, so a build for another kernel of this train
# serves when this kernel has no approved build. See the selection below.
scripts_only = os.environ.get('MODE', 'install') == 'scripts'
# Channel gate: a BETA/RC box is on the preview channel and may install
# preview builds, full releases or prereleases (preview builds signed off
# before 2026-10-06 stayed prereleases). A stable box only installs promoted
# (non-prerelease) builds and never a preview build, whatever its flag: an
# unverified stable build stays a prerelease until a human closes its
# hardware-test issue, and auto-installing one would bypass that gate. On
# both channels the approval gate below also applies: no unverified build is
# installed, not even on a preview box.
vu = version.upper()
is_preview = ('-BETA' in vu) or ('-RC' in vu)
ker_re = re.compile(r'Target kernel\s*\|\s*\x60([^\x60]+)\x60')
hdr_re = re.compile(r'for TrueNAS SCALE (\S+)')
def target_kernel(release):
    m = ker_re.search(release.get('body') or '')
    return m.group(1) if m else ''
def preview_release(release):
    # Kernel-keyed tags (k6.18.23-...) carry no BETA marker, so the tag
    # check alone stopped covering new preview builds; the notes header
    # still names the TrueNAS version they were built for.
    tu = release.get('tag_name', '').upper()
    if ('-BETA' in tu) or ('-RC' in tu):
        return True
    m = hdr_re.search(release.get('body') or '')
    hv = m.group(1).upper() if m else ''
    return ('-BETA' in hv) or ('-RC' in hv)
# Approval gate (per-train sign-off). promote.yml writes one verified-train
# line into the notes when a hardware-test issue for the build closes as
# completed; the train is the one the build was made for. A release with a
# line for this train is approved here; lines for other trains only are not.
# A full release with no line at all was promoted before per-train sign-off
# and is grandfathered for every train. Nothing else qualifies: there is no
# fallback to an unverified build, on stable or preview boxes.
vt_re = re.compile(r'^[ \t]*<!--\s*verified-train:\s*([^\s>]+?)\s*-->', re.M)
def verified_trains(release):
    return set(vt_re.findall(release.get('body') or ''))
def approved(release):
    trains = verified_trains(release)
    if trains:
        return train in trains
    return not release.get('prerelease') and not preview_release(release)
def published(release):
    return release.get('published_at') or release.get('created_at') or ''
# The TrueNAS train a build was made for: the version in its notes header (a
# legacy v-tag also names it), keyed like truenas_train_key.
def built_train(release):
    m = hdr_re.search(release.get('body') or '')
    v = m.group(1) if m else ''
    if not v:
        tm = re.match(r'v(.+?)-gasket', release.get('tag_name', ''))
        v = tm.group(1) if tm else ''
    major, dot, rest = v.partition('.')
    if not major.isdigit():
        return ''
    if int(major) >= 26:
        return major
    minor = ''
    for ch in rest:
        if not ch.isdigit():
            break
        minor += ch
    return major + '.' + minor if dot and minor else ''
# A stable box also refuses preview (BETA/RC) releases outright. The old
# version-prefix match made installing one structurally impossible; with
# kernel matching, the prerelease flag alone would be one mispublished
# release away from serving a beta build to stable boxes.
candidates = [r for r in data
              if not r.get('draft')
              and (is_preview or (not r.get('prerelease') and not preview_release(r)))
              and approved(r)]
# The Target kernel notes row is the primary key. A k-tag whose body lost
# the row still encodes its short kernel in the tag; check-releases counts
# such a release as covering its kernel (and skips builds for it), so the
# installer must serve it by the same rule. A body row always wins over the
# tag: it is written from REAL_KVER at build time, so a tag/body mismatch
# means a mispublished release that must not be served.
short = kver.split('-')[0]
def kernel_match(release):
    tk = target_kernel(release)
    if tk:
        return tk == kver
    return release.get('tag_name', '').startswith(f'k{short}-gasket')
if scripts_only:
    # Only a release built for this box's own train serves, grandfathered or
    # not: an older train's install.sh --check inspects another install
    # layout, and its restore.sh runs another removal flow. The build for
    # this kernel if it is approved, else the newest approved one of the
    # train.
    own = [r for r in candidates if built_train(r) == train]
    matches = [r for r in own if kver and kernel_match(r)] or own
else:
    # Not train-scoped, unlike hailo: coral ships kernel modules only, so an
    # approved build for this kernel serves (hailo's userspace is per train).
    matches = [r for r in candidates if kernel_match(r)]
if not matches:
    # Releases published before the Target kernel row existed can only be
    # matched the old way: exact TrueNAS version. Never fall back onto a
    # release that DOES advertise a kernel: a version match with the wrong
    # kernel would ship modules that cannot load.
    prefix = f'v{version}-'
    matches = [r for r in candidates
               if r.get('tag_name', '').startswith(prefix) and not target_kernel(r)]
    if matches:
        print(f'NOTE: no release advertises kernel {kver}; matched by TrueNAS version instead.', file=sys.stderr)
if not matches:
    channel = 'preview (beta)' if is_preview else 'stable'
    if scripts_only:
        print(f'No {channel} release built for TrueNAS train {train} is approved yet (TrueNAS {version}).', file=sys.stderr)
        print('Its scripts are needed here, and a release built for another train does not', file=sys.stderr)
        print('serve: pin one with --release=TAG to use it anyway.', file=sys.stderr)
    else:
        print(f'No {channel} release found for kernel {kver} (TrueNAS {version}).', file=sys.stderr)
        print(f'Only a release approved for TrueNAS train {train} is installed: a hardware test on', file=sys.stderr)
        print('that train signed it off, or it was promoted before per-train sign-off.', file=sys.stderr)
    # Builds this box would take once approved: its channel, its kernel (by
    # the notes row, as check-releases counts pending builds) or for scripts
    # its train, not approved. A stable box never takes a preview build, so
    # none is promised to it.
    pending = sorted([r for r in data
                      if not r.get('draft')
                      and (is_preview or not preview_release(r))
                      and (built_train(r) == train if scripts_only else target_kernel(r) == kver)
                      and not approved(r)], key=published, reverse=True)
    what = f'TrueNAS train {train}' if scripts_only else 'this kernel'
    if pending:
        if is_preview:
            print(f'A build for {what} exists but is a prerelease awaiting its preview hardware', file=sys.stderr)
            print('test; re-run this installer once it is signed off.', file=sys.stderr)
        else:
            print(f'A build for {what} exists but is a prerelease awaiting hardware-test', file=sys.stderr)
            print('promotion; re-run this installer once it is promoted.', file=sys.stderr)
        print('Builds waiting for a hardware test:', file=sys.stderr)
        for r in pending[:5]:
            t = r.get('tag_name', '?')
            mark = ' (prerelease)' if r.get('prerelease') else ''
            print(f'  {t}{mark}', file=sys.stderr)
        # Name the open hardware-test issues for those builds, from the issue
        # list approved_release_tag fetched into ISSUES_FILE.
        issues = None
        path = os.environ.get('ISSUES_FILE', '')
        if path:
            try:
                with open(path, encoding='utf-8') as f:
                    issues = json.load(f)
            except Exception:
                issues = None
        if isinstance(issues, list):
            tags = [r.get('tag_name', '') for r in pending[:5]]
            rt_re = re.compile(r'<!--\s*release-tag:\s*(\S+?)\s*-->')
            waiting = []
            for i in issues:
                if not isinstance(i, dict) or 'pull_request' in i:
                    continue
                names = [(l.get('name') if isinstance(l, dict) else l) for l in i.get('labels') or []]
                if 'hardware-test' not in names and 'preview-hardware-test' not in names:
                    continue
                m = rt_re.search(i.get('body') or '')
                it = m.group(1) if m else ''
                title = i.get('title') or ''
                if it in tags or any(t and t in title for t in tags):
                    waiting.append(i)
            if waiting:
                print('Open hardware-test issues for these builds, waiting for a tester:', file=sys.stderr)
                for i in waiting:
                    num, ttl, url = i.get('number'), i.get('title'), i.get('html_url')
                    print(f'  #{num} {ttl}', file=sys.stderr)
                    print(f'  {url}', file=sys.stderr)
            else:
                print('No hardware-test issue is open for these builds yet.', file=sys.stderr)
        else:
            label = 'preview-hardware-test' if is_preview else 'hardware-test'
            print('Open hardware tests:', file=sys.stderr)
            print(f'  https://github.com/{repo}/issues?q=is%3Aissue+is%3Aopen+label%3A{label}', file=sys.stderr)
    else:
        print(f'No build for {what} is waiting for a hardware test, so no hardware-test issue', file=sys.stderr)
        print('exists for it yet.', file=sys.stderr)
    print('Otherwise a build may not exist yet (the daily check builds within ~24h of an', file=sys.stderr)
    print('ISO going live), or you can build one yourself from the repo. Available releases:', file=sys.stderr)
    for r in [x for x in data if not x.get('draft')]:
        t = r.get('tag_name', '?')
        k = target_kernel(r) or 'no kernel recorded'
        mark = ' (prerelease)' if r.get('prerelease') else ''
        print(f'  {t} ({k}){mark}', file=sys.stderr)
    sys.exit(3)
matches.sort(key=published, reverse=True)
print(matches[0]['tag_name'], end='')
# END release-selection
PY
}

# The release to use on this box when none is pinned with --release: the
# newest one approved for its TrueNAS train and built for its running
# kernel. With --scripts-only (--check, --help, uninstall, a user's own
# image: only the release's scripts run) the approved build for this kernel,
# else the newest approved one built for this train, never one built for
# another train. Prints the tag; with nothing approved, the message names
# the hardware tests that are waiting.
approved_release_tag() {
    local mode=install version train kver pages err issues tag="" rc=0
    [ "${1:-}" = --scripts-only ] && mode=scripts
    version=$(detect_truenas_version) || return 1
    train=$(truenas_train_key "$version") || {
        echo "ERROR: cannot derive a TrueNAS train from version '${version}'" >&2
        return 1
    }
    # The running kernel is the match key: kernel modules bind to the exact
    # kernel string, and many TrueNAS versions share one kernel, so the right
    # release is the one built for this kernel, whichever TrueNAS version
    # produced it.
    kver=$(uname -r)
    [ -n "$kver" ] || { echo "ERROR: could not read the running kernel (uname -r)" >&2; return 1; }
    echo "Detected TrueNAS version: ${version} (train ${train}, kernel: ${kver})" >&2
    if [ "$mode" = scripts ]; then
        echo "Searching for an approved release of this train, preferring this kernel..." >&2
    else
        echo "Searching for an approved release matching this kernel..." >&2
    fi
    pages=$(mktemp) || return 1
    err=$(mktemp) || { rm -f "$pages"; return 1; }
    if fetch_release_pages "$pages"; then
        tag=$(select_approved_release "$mode" "$version" "$train" "$kver" "$pages" 2>"$err") || rc=$?
    else
        rc=1
    fi
    if [ "$rc" -eq 3 ]; then
        # Nothing approved: select again with the open issues, so the message
        # names the hardware tests waiting. Best effort: without the issue
        # list it links the open tests instead.
        if issues=$(mktemp); then
            curl -sS --max-time 30 "https://api.github.com/repos/${REPO}/issues?state=open&per_page=100" \
                > "$issues" 2>/dev/null || : > "$issues"
            select_approved_release "$mode" "$version" "$train" "$kver" "$pages" "$issues" \
                > /dev/null 2>"$err" || true
            rm -f "$issues"
        fi
    fi
    cat "$err" >&2
    rm -f "$pages" "$err"
    [ "$rc" -eq 0 ] || return 1
    echo "Found release: ${tag} (approved for TrueNAS train ${train})" >&2
    printf '%s\n' "$tag"
}
# END approved-release

# --- Parse CLI arguments ---
LOCAL_RAW=""
RELEASE_TAG=""
POOL_NAME=""
PERSIST_PATH=""
CHECK_MODE=0
DRY_RUN=0

for arg in "$@"; do
    case "$arg" in
        --repo=*)
            REPO="${arg#*=}"
            [ -n "$REPO" ] || { echo "ERROR: --repo= requires a non-empty value (e.g., --repo=owner/name)" >&2; exit 2; }
            ;;
        --pool=*)
            POOL_NAME="${arg#*=}"
            [ -n "$POOL_NAME" ] || { echo "ERROR: --pool= requires a non-empty value" >&2; exit 2; }
            ;;
        --persist-path=*)
            PERSIST_PATH="${arg#*=}"
            [ -n "$PERSIST_PATH" ] || { echo "ERROR: --persist-path= requires a non-empty value" >&2; exit 2; }
            ;;
        --release=*)
            RELEASE_TAG="${arg#*=}"
            [ -n "$RELEASE_TAG" ] || { echo "ERROR: --release= requires a release tag (e.g., --release=k6.12.91-gasket1.0-18.4-r41)" >&2; exit 2; }
            ;;
        --check) CHECK_MODE=1 ;;
        --dry-run) DRY_RUN=1 ;;
        --help)
            echo "Usage: sudo ./install.sh [OPTIONS] [path-to-coral.raw]"
            echo ""
            echo "Options:"
            echo "  --repo=OWNER/NAME             GitHub repo to download release from (default: truenas-community-sysexts/coral-pcie-support)"
            echo "                                Can also be set via CORAL_REPO env var."
            echo "  --pool=NAME                   ZFS pool for persistent config (e.g., fast)"
            echo "  --persist-path=PATH           Exact path for persistent config"
            echo "  --release=TAG                 Install that release (no selection); with a path to coral.raw,"
            echo "                                record it as that release's image"
            echo "  --check                       Probe an existing install (read-only) and report status"
            echo "  --dry-run                     Validate everything (downloads, checksums, network) without modifying the system"
            echo "  --help                        Show this help"
            echo ""
            echo "Examples:"
            echo "  sudo ./install.sh --pool=fast"
            echo "  sudo ./install.sh --check"
            echo "  sudo ./install.sh --dry-run"
            echo "  sudo ./install.sh /tmp/coral-input.raw"
            echo "  curl -fsSL <url>/install.sh | sudo bash"
            exit 0
            ;;
        *)
            # A `curl | sudo bash` user who typos `--pol=fast` or `/tmp/typ.raw`
            # silently gets auto-detect / a release download. They think their
            # flag took effect when it didn't. Refuse rather than guess.
            if [ -f "$arg" ]; then
                LOCAL_RAW="$arg"
            elif [[ "$arg" == -* ]]; then
                echo "ERROR: unknown option: $arg (see --help)" >&2
                exit 2
            else
                echo "ERROR: positional argument is not an existing file: $arg" >&2
                echo "  Pass --help for usage." >&2
                exit 2
            fi
            ;;
    esac
done

if [ "$CHECK_MODE" = "1" ] && [ "$DRY_RUN" = "1" ]; then
    echo "ERROR: --check and --dry-run are mutually exclusive" >&2
    exit 2
fi

# Every mode past --help touches privileged state: zfs readonly toggles,
# writes under /usr, midclt, insmod. Fail fast with a clear message rather
# than partway through after a download and unsquash.
if [ "$(id -u 2>/dev/null)" != "0" ]; then
    echo "ERROR: must run as root (use sudo)" >&2
    exit 1
fi

# Persistence only works if --persist-path is the exact location the
# boot-time PREINIT script scans: /mnt/<pool>/.config/coral, a single pool
# component under /mnt. coral-preinit.sh re-derives the dir by globbing
# /mnt/*/.config/coral and reads nothing else, so any other path silently
# breaks persistence after the next reboot or TrueNAS update:
#   - tmpfs (/tmp, /run): backup and script gone on the next reboot
#   - an OS dir (/usr, /etc, /var, /data, /): wiped on the next update
#   - a real pool but wrong/deeper subdir (/mnt/tank/foo): the glob misses it
# Anchored regex (not a case glob, whose * would span /) enforces a single
# pool component. --pool resolves to this shape automatically.
if [ -n "$PERSIST_PATH" ]; then
    PERSIST_PATH_REAL=$(realpath -m "$PERSIST_PATH" 2>/dev/null || echo "$PERSIST_PATH")
    if [[ ! "$PERSIST_PATH_REAL" =~ ^/mnt/[^/]+/\.config/coral/?$ ]]; then
        echo "ERROR: --persist-path must be /mnt/<pool>/.config/coral (got: ${PERSIST_PATH})" >&2
        echo "  The boot-time PREINIT script only scans /mnt/*/.config/coral for the backup," >&2
        echo "  so any other location silently breaks persistence after a reboot or update." >&2
        echo "  Pass --pool=<name> instead (it resolves to /mnt/<name>/.config/coral)." >&2
        exit 2
    fi
fi

# Source shared library (provides coral_init_script_lookup).
# Try the sibling file first (checkout, extracted release, or get.sh, which
# downloads it beside this script); fall back to downloading it from the
# release this run uses (--release, or the one selected for this box) for
# the curl|bash case, never from whatever GitHub marks Latest.
_source_coral_lib() {
    local dir tag
    dir="$(cd "$(dirname "${BASH_SOURCE[0]:-$0}")" 2>/dev/null && pwd)" || dir=""
    if [ -n "$dir" ] && [ -f "${dir}/coral-lib.sh" ]; then
        # shellcheck source=scripts/coral-lib.sh
        source "${dir}/coral-lib.sh"
        return 0
    fi
    # The lib has no kernel code: with no release chosen yet (--check, or a
    # local coral.raw), an approved release of this train serves.
    tag="$RELEASE_TAG"
    if [ -z "$tag" ]; then
        tag=$(approved_release_tag --scripts-only) || return 1
    fi
    local tmp
    tmp=$(mktemp /tmp/coral-lib.XXXXXXXXXX)
    if curl -fsSL --max-time 30 \
           "https://github.com/${REPO}/releases/download/${tag}/coral-lib.sh" \
           -o "$tmp" 2>/dev/null && [ -s "$tmp" ]; then
        # shellcheck source=scripts/coral-lib.sh
        source "$tmp"
        rm -f "$tmp"
        return 0
    fi
    rm -f "$tmp"
    return 1
}
load_coral_lib() {
    _source_coral_lib || {
        echo "ERROR: Could not load coral-lib.sh (not found locally, download failed)." >&2
        echo "  Run from the release directory, or ensure network access to GitHub." >&2
        exit 1
    }
}

if [ "$CHECK_MODE" = "1" ]; then
    load_coral_lib
    do_check
    exit $?
fi

WORK_DIR=$(mktemp -d /tmp/coral-install.XXXXXXXXXX)

cleanup() {
    [ -n "${WORK_DIR:-}" ] && rm -rf "$WORK_DIR"
}
trap cleanup EXIT INT TERM

# The release to install: --release=TAG as given, else the newest release
# approved for this box's TrueNAS train and built for its running kernel
# (approved_release_tag above). A local coral.raw needs no release; with
# --release too (get.sh passes both) it is recorded as that release's image.
if [ -z "$LOCAL_RAW" ]; then
    if [ -n "$RELEASE_TAG" ]; then
        echo "Release ${RELEASE_TAG} (pinned with --release)"
    else
        RELEASE_TAG=$(approved_release_tag) || exit 1
    fi
fi

if [ -n "$RELEASE_TAG" ]; then
    # Extract gasket driver version from the tag for informational purposes.
    # Tags look like k6.12.91-gasket1.0-18.4-r41 (kernel-keyed) or
    # v25.10.3.1-gasket1.0-18.4-r1 (legacy); both carry the gasket token.
    GASKET_VERSION=$(echo "$RELEASE_TAG" | sed -n 's/.*gasket\([0-9][0-9._-]*[0-9]\).*/\1/p')
    if [ -z "$GASKET_VERSION" ]; then
        echo "ERROR: Could not parse gasket driver version from release tag '${RELEASE_TAG}'." >&2
        echo "  Expected format: k<kernel>-gasket<driver>-r<run> (or legacy v<truenas>-gasket<driver>-r<run>)" >&2
        exit 1
    fi
    echo "Gasket driver version: ${GASKET_VERSION}"
fi

# If a local path is provided, use it; otherwise download from GitHub releases
if [ -n "$LOCAL_RAW" ]; then
    # Reject input path == staging path: cp would refuse with "are the same
    # file" and the EXIT trap would then rm -rf the work dir, deleting the
    # user's input. Detect and refuse rather than risk data loss.
    LOCAL_REAL=$(realpath "$LOCAL_RAW" 2>/dev/null || echo "$LOCAL_RAW")
    STAGE_REAL=$(realpath -m "${WORK_DIR}/coral.raw" 2>/dev/null || echo "${WORK_DIR}/coral.raw")
    if [ "$LOCAL_REAL" = "$STAGE_REAL" ]; then
        echo "ERROR: input file collides with the installer's staging path." >&2
        echo "  Move or copy it to a different path and re-run." >&2
        exit 2
    fi
    echo "Using local coral.raw: $LOCAL_RAW"
    cp "$LOCAL_RAW" "${WORK_DIR}/coral.raw"
else
    # Download coral.raw and checksum
    BASE_URL="https://github.com/${REPO}/releases/download/${RELEASE_TAG}"
    echo "Downloading coral.raw..."
    curl -fSL --max-time 600 "${BASE_URL}/coral.raw" -o "${WORK_DIR}/coral.raw" || { echo "ERROR: Failed to download coral.raw"; exit 1; }
    curl -fSL --max-time 600 "${BASE_URL}/coral.raw.sha256" -o "${WORK_DIR}/coral.raw.sha256" || { echo "ERROR: Failed to download checksum"; exit 1; }

    # Validate downloads are non-empty
    [ -s "${WORK_DIR}/coral.raw" ] || { echo "ERROR: coral.raw is empty"; exit 1; }
    [ -s "${WORK_DIR}/coral.raw.sha256" ] || { echo "ERROR: checksum file is empty"; exit 1; }

    # Verify checksum
    echo "Verifying checksum..."
    if ! (cd "$WORK_DIR" && sha256sum -c coral.raw.sha256); then
        echo "ERROR: Checksum verification failed!"
        exit 1
    fi
    echo "Checksum OK"
fi

# coral-lib.sh (for the PREINIT registration below), loaded before anything
# on the system changes.
load_coral_lib

# --- Extract PREINIT script from sysext ---
# The sysext bundles coral-preinit.sh at usr/lib/coral/coral-preinit.sh.
# Extract it via unsquashfs (read-only). No repacking is needed since the
# Coral sysext has no firmware to inject.
echo ""
echo "=== Extracting PREINIT script from coral.raw ==="

if ! command -v unsquashfs &>/dev/null; then
    echo "ERROR: unsquashfs not found, cannot extract PREINIT script from sysext"
    echo "  Install squashfs-tools: apt-get install squashfs-tools"
    exit 1
fi

unsquashfs -q -d "${WORK_DIR}/coral-sysext-unpack" "${WORK_DIR}/coral.raw" usr/lib/coral/coral-preinit.sh

BUNDLED_PREINIT="${WORK_DIR}/coral-sysext-unpack/usr/lib/coral/coral-preinit.sh"
if [ ! -f "$BUNDLED_PREINIT" ]; then
    echo "ERROR: coral-preinit.sh not found in sysext at /usr/lib/coral/coral-preinit.sh" >&2
    echo "  This coral.raw was built before the preinit script was bundled in." >&2
    echo "  Re-fetch a current release: https://github.com/${REPO}/releases/latest" >&2
    exit 1
fi
cp "$BUNDLED_PREINIT" "${WORK_DIR}/coral-preinit.sh"
chmod +x "${WORK_DIR}/coral-preinit.sh"
rm -rf "${WORK_DIR}/coral-sysext-unpack"
echo "PREINIT script extracted"

# --- Verify the image was built for the running kernel ---
# The selected release should already match uname -r, but the legacy version
# fallback and a hand-supplied coral.raw can still deliver modules built for a
# different kernel, which can never load. Refuse before touching the system:
# without this check the install "succeeds", registers persistence, and the
# user reboots into a sysext whose modules never come up.
echo ""
echo "=== Verifying image kernel ==="
RUNNING_KVER=$(uname -r)
# || true: unsquashfs exits nonzero on an unmatched pattern, and pipefail
# would kill the script before the no-module-directory diagnostic prints.
IMAGE_MODULE_DIRS=$(unsquashfs -l "${WORK_DIR}/coral.raw" 'usr/lib/modules/*' 2>/dev/null \
    | sed -n 's|^squashfs-root/usr/lib/modules/\([^/]*\)/.*|\1|p' | sort -u) || true
if ! grep -qxF "$RUNNING_KVER" <<< "$IMAGE_MODULE_DIRS"; then
    echo "ERROR: this coral.raw was not built for the running kernel (${RUNNING_KVER})." >&2
    if [ -n "$IMAGE_MODULE_DIRS" ]; then
        echo "  Kernels in the image:" >&2
        printf '%s\n' "$IMAGE_MODULE_DIRS" | sed 's/^/    /' >&2
    else
        echo "  The image contains no kernel module directory at all." >&2
    fi
    echo "  Its modules could never load. Get the build for this kernel from:" >&2
    echo "  https://github.com/${REPO}/releases" >&2
    exit 1
fi
echo "Image kernel matches running kernel (${RUNNING_KVER})"

echo ""
echo "=== Installing coral.raw ==="

# --- Detect persistent storage pool ---
# The sysext image lives only on the data pool; /run/extensions points at it
# directly. Resolve the pool first so the blob is in place before we activate.
if ! resolve_persist_dir; then
    echo "ERROR: No persistent storage pool found; cannot install." >&2
    exit 1
fi
echo "Persistent config directory: ${PERSIST_DIR}"
if_real mkdir -p "$PERSIST_DIR"
CORAL_RAW="${PERSIST_DIR}/coral.raw"

# Write the sysext image to the data pool. This is the single copy we activate
# and the one that survives reboots and TrueNAS updates (no boot-pool copy).
echo "Installing coral.raw to ${CORAL_RAW}..."
if_real cp "${WORK_DIR}/coral.raw" "${CORAL_RAW}"

# Remove coral from sysext before modifying. If nothing is currently merged,
# unmerge exits non-zero with "No extensions found" on stderr, which is fine.
# A real failure (overlay held open by another process) must not be swallowed.
echo "Removing old coral sysext symlink..."
if_real rm -f /run/extensions/coral.raw
if [ "$DRY_RUN" != "1" ]; then
    UNMERGE_ERR=$(systemd-sysext unmerge 2>&1) || {
        if grep -qi "no extensions" <<< "$UNMERGE_ERR"; then
            true  # nothing was merged, harmless
        else
            echo "ERROR: systemd-sysext unmerge failed: ${UNMERGE_ERR}" >&2
            echo "  Another process may be holding the overlay open." >&2
            exit 1
        fi
    }
else
    echo "[dry-run] would: systemd-sysext unmerge"
fi

# Activate sysext via symlink + refresh (TrueNAS middleware pattern).
# systemd-sysext loop-mounts the symlink target wherever it lives, so pointing
# at the ZFS data-pool path works the same as a boot-pool path would.
echo "Activating coral sysext..."
if_real mkdir -p /run/extensions
if_real ln -sf "${CORAL_RAW}" /run/extensions/coral.raw
if_real systemd-sysext refresh
if_real ldconfig

# Load the kernel modules (use insmod directly, /lib/modules is read-only on
# TrueNAS so depmod can't update module deps, and modprobe can't find modules
# without it). gasket must be loaded before apex (apex depends on gasket).
# A module already loaded (reinstall on the same kernel) would make insmod
# fail with "File exists"; the loaded one stays in use until the next reboot.
echo "Loading Coral kernel modules..."
GASKET_KO="/usr/lib/modules/$(uname -r)/extra/gasket.ko"
APEX_KO="/usr/lib/modules/$(uname -r)/extra/apex.ko"
if [ "$DRY_RUN" = "1" ]; then
    echo "[dry-run] would: insmod ${GASKET_KO} (if present and not already loaded)"
    echo "[dry-run] would: insmod ${APEX_KO} (if present and not already loaded)"
elif [ -f "$GASKET_KO" ] && [ -f "$APEX_KO" ]; then
    if [ -e /sys/module/gasket ]; then
        echo "gasket already loaded, skipping insmod (the new build's module loads at the next reboot)"
    else
        insmod "$GASKET_KO" || echo "WARNING: insmod gasket failed"
    fi
    if [ -e /sys/module/apex ]; then
        echo "apex already loaded, skipping insmod (the new build's module loads at the next reboot)"
    else
        insmod "$APEX_KO" || echo "WARNING: insmod apex failed (device may not be present)"
    fi
else
    [ ! -f "$GASKET_KO" ] && echo "WARNING: gasket.ko not found at ${GASKET_KO}"
    [ ! -f "$APEX_KO" ] && echo "WARNING: apex.ko not found at ${APEX_KO}"
fi

# Reload udev rules from sysext so /dev/apex_0 gets correct permissions
echo "Reloading udev rules..."
if_real udevadm control --reload-rules 2>/dev/null || true
if [ -e /dev/apex_0 ]; then
    if_real udevadm trigger --subsystem-match=apex 2>/dev/null || true
fi

echo ""
echo "=== Installation complete ==="
echo ""

# Verify
if [ -e /dev/apex_0 ]; then
    echo "Device /dev/apex_0 detected!"
elif tpu_on_pci_bus; then
    echo "Device /dev/apex_0 not found, but the Coral TPU is visible on the PCI bus."
    echo "  - The driver did not bind; inspect: dmesg | grep -iE 'gasket|apex'"
    echo "  - Try rebooting the system"
else
    echo "Device /dev/apex_0 not found and no Coral TPU is visible on the PCI bus."
    echo "  - Check the card is seated and powered (verify with: lspci -nnk -d 1ac1:)"
    echo "  - Then reboot the system"
fi

# ==========================================================================
# Persistence setup: survives reboots and TrueNAS updates
# ==========================================================================

echo ""
echo "=== Setting up persistence ==="

# The sysext image (${PERSIST_DIR}/coral.raw) and its activation symlink were
# put in place during install above. Here we record metadata and register the
# boot-time PREINIT script that re-creates the symlink after each reboot.

# Save gasket driver version for reference
if [ -n "${GASKET_VERSION:-}" ]; then
    if [ "$DRY_RUN" = "1" ]; then
        echo "[dry-run] would: write \$GASKET_VERSION (${GASKET_VERSION}) to ${PERSIST_DIR}/.coral-driver-version"
    else
        printf '%s' "$GASKET_VERSION" > "${PERSIST_DIR}/.coral-driver-version"
    fi
fi

# Save source repo so the boot-time PREINIT script can point users at the right
# releases page when a kernel mismatch is detected.
if [ "$DRY_RUN" = "1" ]; then
    echo "[dry-run] would: write \$REPO (${REPO}) to ${PERSIST_DIR}/.coral-repo"
else
    printf '%s' "$REPO" > "${PERSIST_DIR}/.coral-repo"
fi

# --- Install PREINIT script to persistent storage ---
# Source is ${WORK_DIR}/coral-preinit.sh, extracted from the unsquashed
# sysext earlier. Bundling the script in the sysext means the coral.raw
# release artifact is self-contained.
echo "Installing PREINIT script..."

# Clean up old postinit script if present
if_real rm -f "${PERSIST_DIR}/coral-postinit.sh"

if_real cp "${WORK_DIR}/coral-preinit.sh" "${PERSIST_DIR}/coral-preinit.sh"
if_real chmod +x "${PERSIST_DIR}/coral-preinit.sh"

# --- Register PREINIT script via midclt ---
PREINIT_SCRIPT="${PERSIST_DIR}/coral-preinit.sh"
echo "Registering PREINIT script..."

# Find any existing coral init script (postinit or preinit). A midclt
# lookup error is NOT the same as not-found: midclt records aren't keyed
# by command, so falling through to create on a transient query failure
# can produce a duplicate registration that restore.sh's first-match
# cleanup won't fully undo. Refuse rather than guess.
EXISTING_LOOKUP=$(coral_init_script_lookup)
if [ "$EXISTING_LOOKUP" = "error" ]; then
    echo "ERROR: Could not query TrueNAS middleware to check for existing init scripts." >&2
    echo "  Refusing to register without a clean lookup, risks duplicate PREINIT entries." >&2
    echo "  Run 'midclt call initshutdownscript.query' to confirm middleware health, then re-run." >&2
    exit 1
fi
EXISTING_ID="${EXISTING_LOOKUP%%|*}"

# Build the payload via python3 -> json.dumps so PREINIT_SCRIPT is escaped
# correctly even if the path ever grows characters that are special to JSON.
PREINIT_PAYLOAD=$(PREINIT_SCRIPT="$PREINIT_SCRIPT" python3 -c '
import json, os
print(json.dumps({
    "type": "COMMAND",
    "command": os.environ["PREINIT_SCRIPT"],
    "when": "PREINIT",
    "enabled": True,
    "timeout": 30,
    "comment": "Activate Coral TPU sysext before apps start",
}))
')

if [ -n "$EXISTING_ID" ]; then
    echo "Coral init script already registered (id: ${EXISTING_ID}), updating to PREINIT..."
    if ! if_real midclt call initshutdownscript.update "$EXISTING_ID" "$PREINIT_PAYLOAD"; then
        echo "ERROR: Failed to update init script (id: ${EXISTING_ID})." >&2
        echo "ERROR: Without a registered PREINIT script the sysext will NOT survive a reboot." >&2
        echo "ERROR: Check 'midclt call initshutdownscript.query' and re-run the installer." >&2
        exit 1
    fi
else
    if ! if_real midclt call initshutdownscript.create "$PREINIT_PAYLOAD"; then
        echo "ERROR: Failed to register PREINIT script via midclt." >&2
        echo "ERROR: Without a registered PREINIT script the sysext will NOT survive a reboot." >&2
        echo "ERROR: Check that the TrueNAS middleware is reachable (midclt call core.ping) and re-run." >&2
        exit 1
    fi
    echo "PREINIT script registered"
fi

echo ""
echo "=== Persistence setup complete ==="
echo ""
echo "Persistent config: ${PERSIST_DIR}/"
echo "  coral.raw                - sysext backup"
echo "  .coral-driver-version    - gasket driver version (informational)"
echo "  coral-preinit.sh         - runs before apps start (registered as PREINIT)"
echo ""
echo "The Coral TPU driver will survive TrueNAS updates and reboots."

if [ "$DRY_RUN" = "1" ]; then
    echo ""
    echo "=== Dry-run complete ==="
    echo "No changes were made to the system."
    echo ""
    echo "Would have installed:"
    echo "  Sysext image:      ${CORAL_RAW}"
    echo "  Persistent dir:    ${PERSIST_DIR}"
    [ -n "${GASKET_VERSION:-}" ] && echo "  Gasket version:    ${GASKET_VERSION}"
    [ -n "${RELEASE_TAG:-}" ] && echo "  Release tag:       ${RELEASE_TAG}"
fi
