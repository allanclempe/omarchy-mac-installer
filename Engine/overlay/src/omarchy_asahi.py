# SPDX-License-Identifier: MIT
"""Concrete stage-1 adapter over pinned upstream Asahi primitives."""

import collections
import contextlib
import hashlib
import io
import json
import logging
import os
import plistlib
import re
import stat
import shutil
import struct
import subprocess
import sys
import tempfile
import time
import zipfile
import zlib
from pathlib import PurePosixPath

import asahi_firmware
import osinstall
import stub

import omarchy_apple_aea
import omarchy_mesa
import omarchy_mt7932
import omarchy_mt7932_policy
import omarchy_als
import omarchy_chip
import omarchy_isp
import omarchy_macho
import omarchy_recovery
import omarchy_planner
import omarchy_wifi
from omarchy_image import (
    WRITE_VERIFICATION, flush_device, hash_target, open_target, timing, write_image,
)


TARGET = "apple-silicon-full-os"
MAXIMUM_PASSWORD_BYTES = 1_024
MACHINE_OWNER_PATTERN = re.compile(r"^[A-Za-z0-9._-]{1,255}$")
INSTALLER_TITLE_PATTERN = re.compile(r"^[A-Za-z0-9 ._()-]{1,64}$")
VOLUME_GROUP_PATTERN = re.compile(r"^[0-9A-Fa-f]{8}(-[0-9A-Fa-f]{4}){3}-[0-9A-Fa-f]{12}$")
PARTITION_PATTERN = re.compile(r"^disk[0-9]+s[0-9]+$")
READBACK_CHUNK_BYTES = 1024 * 1024
# Where every macOS through 14 named its restore bundle in bootcaches.plist,
# and where macOS 26 still keeps it in Preboot, though its bless2 no longer
# names it.
RESTORE_BUNDLE_PATH = "./Restore"
# From macOS 15 the recovery image in a restore image is an Apple Encrypted
# Archive, which hdiutil cannot attach without Apple's key.
AEA_MAGIC = b"AEA1"
# Bounded retry window when macOS transiently omits the mutated disk from
# `diskutil list -plist` immediately after `addPartition` or `resizeContainer`.
DISKUTIL_LIST_RETRY_ATTEMPTS = 10
DISKUTIL_LIST_RETRY_DELAY_SECONDS = 0.5


def harden_diskutil_partition_lookup(
    dutil,
    *,
    max_attempts=DISKUTIL_LIST_RETRY_ATTEMPTS,
    retry_delay=DISKUTIL_LIST_RETRY_DELAY_SECONDS,
    sleep=time.sleep,
):
    """Retry read-only partition discovery briefly after `diskutil` mutations.

    Upstream `asahi-installer` `diskutil.py` calls `get_list()` and immediately
    indexes `self.disk_parts[dskname]` inside `get_partitions()` right after
    `diskutil addPartition`, and then selects `parts[i + 1].name`. macOS can
    transiently omit `disk0` from `AllDisksAndPartitions` (raising `KeyError:
    'disk0'`) or return a stale pre-mutation listing where `parts[i + 1]` is
    still the free extent carrying `after`'s name (e.g. `disk0s2`, the macOS
    partition!).

    Wrapping `get_partitions` and `addPartition` on the `DiskUtil` instance
    retries only read-only `get_list()` discovery within a single bounded
    budget without ever re-running the mutating `diskutil addPartition`
    command, and refuses to select a free extent or `after` itself.
    """
    if dutil is None or getattr(dutil, "_omarchy_partition_lookup_hardened", False):
        return dutil
    original_get_partitions = getattr(dutil, "get_partitions", None)
    if not callable(original_get_partitions):
        return dutil

    def get_partitions_with_retry(dskname):
        get_list = getattr(dutil, "get_list", None)
        disk_parts = getattr(dutil, "disk_parts", None)
        if callable(get_list) and isinstance(disk_parts, dict) and dskname not in disk_parts:
            for attempt in range(1, max_attempts + 1):
                logging.warning(
                    "diskutil list omitted %r in AllDisksAndPartitions; retrying (%d/%d)...",
                    dskname,
                    attempt,
                    max_attempts,
                )
                sleep(retry_delay)
                get_list()
                disk_parts = getattr(dutil, "disk_parts", None)
                if not isinstance(disk_parts, dict) or dskname in disk_parts:
                    break
        return original_get_partitions(dskname)

    dutil.get_partitions = get_partitions_with_retry

    # When `dutil` exposes the upstream `DiskUtil` primitives (`action`,
    # `get_list`, `get_partition_info`, `disk_parts`), wrap `addPartition` so
    # post-mutation discovery never stacks retry budgets and never selects a
    # stale free-space entry (`candidate.free` or `candidate.name == after`).
    original_add_partition = getattr(dutil, "addPartition", None)
    if (
        callable(original_add_partition)
        and callable(getattr(dutil, "action", None))
        and callable(getattr(dutil, "get_list", None))
        and callable(getattr(dutil, "get_partition_info", None))
        and isinstance(getattr(dutil, "disk_parts", None), dict)
    ):
        def add_partition_with_retry(after, fs, label, size):
            logging.info("DiskUtil.addPartition(%s, %s, %s, %s)", after, fs, label, size)
            size_str = str(size)
            if after in dutil.disk_parts:
                disk_entry = dutil.disk_parts[after]
                if not isinstance(disk_entry, dict) or "Partitions" not in disk_entry:
                    raise KeyError("Partitions")
                partitions = disk_entry["Partitions"]
                if not isinstance(partitions, list):
                    raise AsahiAdapterError(
                        f"diskutil metadata for {after} has invalid Partitions entry"
                    )
                if (
                    not partitions
                    and fs.lower() == "apfs"
                    and callable(getattr(dutil, "partitionDisk", None))
                ):
                    return dutil.partitionDisk(after, fs, label, size_str)

            # Run the mutating diskutil command exactly once.
            dutil.action("addPartition", after, fs, label, size_str, verbose=True)
            disk = after.rsplit("s", 1)[0]

            for attempt in range(max_attempts + 1):
                dutil.get_list()
                disk_parts = getattr(dutil, "disk_parts", None)
                if isinstance(disk_parts, dict) and disk in disk_parts:
                    parts = original_get_partitions(disk)
                    for idx, part in enumerate(parts):
                        if not getattr(part, "free", False) and part.name == after:
                            if idx + 1 < len(parts):
                                candidate = parts[idx + 1]
                                if (
                                    not getattr(candidate, "free", False)
                                    and candidate.name != after
                                ):
                                    return dutil.get_partition_info(
                                        candidate.name,
                                        refresh_apfs=(fs == "apfs"),
                                    )
                            break
                if attempt < max_attempts:
                    logging.warning(
                        "diskutil list has not yet reported new partition after %r on %r; retrying (%d/%d)...",
                        after,
                        disk,
                        attempt + 1,
                        max_attempts,
                    )
                    sleep(retry_delay)
            raise AsahiAdapterError(
                f"Could not find new partition after {after} on {disk}"
            )

        dutil.addPartition = add_partition_with_retry

    dutil._omarchy_partition_lookup_hardened = True
    return dutil


class AsahiAdapterError(RuntimeError):
    pass


class _GeometryConflictError(AsahiAdapterError):
    """Disk layout or APFS container geometry conflicted during verification."""


def verify_default_boot(dutil, group_uuid):
    """Read back the selected APFS group; bless exit status is insufficient."""
    try:
        result = subprocess.run(
            ["/usr/sbin/bless", "--getBoot", "--plist"], check=True,
            stdout=subprocess.PIPE, stderr=subprocess.PIPE,
        )
        selected = plistlib.loads(result.stdout).get("Boot Volume")
        if not isinstance(selected, str) or not selected:
            raise ValueError("missing startup volume")
        info = dutil.get("info", "-plist", selected)
        actual = info.get("APFSVolumeGroupID", "")
        if not isinstance(actual, str) or actual.upper() != group_uuid.upper():
            raise ValueError("another startup volume is selected")
    except (OSError, ValueError, TypeError, AttributeError, subprocess.CalledProcessError) as error:
        raise AsahiAdapterError(
            "Omarchy was not confirmed as the startup disk. Retry Recovery authorization."
        ) from error


# The Recovery setup that the stub's "Finish Installation" app opens in
# Terminal, replacing asahi-installer's step2.sh: the installer's own name, one
# password prompt and one confirmation. bputil and bless take the owner and
# password as arguments; kmutil has no credential options, so the script
# answers its prompts on a hidden terminal.
STEP2_SCRIPT = """#!/bin/sh
# SPDX-License-Identifier: MIT
# ##TITLE##, second step. Runs in the new install's own recoveryOS.

set -e

VGID="##VGID##"
PREBOOT="##PREBOOT##"
OWNER="##OWNER##"

self="$0"
cd "${self%%step2.sh}"
system_dir="$(cd ../../../; pwd)"
os_name="${system_dir##*/}"

BOLD="$(printf '\\033[1m')"
RST="$(printf '\\033[m')"

LOGS="/tmp/bp.txt /tmp/bless.log /tmp/bputil.log /tmp/bputil.status
/tmp/kmutil.log /tmp/kmutil.status /tmp/kmutil.pid /tmp/kmutil.done"
spinner_pid=""

# Stop the kmutil whose ID is in file $1, and wait until it is gone. A process
# that has since reused the ID is left alone.
stop_pid_in() {
    [ -s "$1" ] || return 0
    pid="$(cat "$1")"
    if command -v ps >/dev/null 2>&1; then
        case "$(ps -p "$pid" -o args= 2>/dev/null)" in
            *kmutil*configure-boot*) ;;
            *) return 0 ;;
        esac
    fi
    kill "$pid" 2>/dev/null || return 0
    waited=0
    while kill -0 "$pid" 2>/dev/null; do
        if [ "$waited" -eq 20 ]; then
            kill -9 "$pid" 2>/dev/null || true
        fi
        sleep 0.1
        waited=$((waited + 1))
    done
}

# On any exit: stop what this script started, restore the terminal, and
# forget the password and the logs.
cleanup() {
    if [ -n "$spinner_pid" ]; then
        kill "$spinner_pid" 2>/dev/null || true
        spinner_pid=""
    fi
    stop_pid_in /tmp/kmutil.pid
    stty echo 2>/dev/null || true
    PASSWORD=""
    rm -f $LOGS
}
trap cleanup EXIT
# bputil runs in the foreground, so Ctrl-C reaches it. kmutil runs under
# script on a hidden terminal; cleanup stops it through its PID file.
trap 'echo; echo "Stopped. Run this again to finish setting up $os_name."; exit 130' INT TERM HUP

# Spin after the current line until file $1 exists. After $2 seconds, stop
# the process whose ID is in file $3, if one is given. Runs in the background.
spin_until() {
    spun=0
    printf ' '
    while [ ! -e "$1" ]; do
        if [ "$spun" -eq $(($2 * 4)) ] && [ -n "$3" ]; then
            stop_pid_in "$3"
        fi
        case $((spun % 4)) in
            0) c='|' ;;
            1) c='/' ;;
            2) c='-' ;;
            *) c='\\' ;;
        esac
        printf '\\b%s' "$c"
        sleep 0.25
        spun=$((spun + 1))
    done
    printf '\\b '
}

# Run the rest of the line with a spinner after the current line, which the
# caller ends. Its exit status lands in file $1; after $2 seconds the process
# in file $3 is stopped.
run_with_spinner() {
    status_file=$1
    deadline=$2
    pid_file=$3
    shift 3
    rm -f "$status_file"
    spin_until "$status_file" "$deadline" "$pid_file" &
    spinner_pid=$!
    status=0
    "$@" || status=$?
    echo "$status" >"$status_file"
    wait "$spinner_pid" 2>/dev/null || true
    spinner_pid=""
    return "$status"
}

bputil_now() {
    bputil ##BOOT_POLICY## -v "$VGID" -u "$OWNER" -p "$PASSWORD" >/tmp/bputil.log 2>&1
}

read_password() {
    printf "Password for %s: " "$OWNER"
    stty -echo
    IFS= read -r PASSWORD
    stty echo
    echo
}

printf '\\033[2J\\033[H'
echo "${BOLD}##TITLE##${RST}"
echo

bputil -d -v "$VGID" >/tmp/bp.txt

if [ -z "$OWNER" ]; then
    printf "Your macOS user name: "
    read -r OWNER
fi

# Whether the startup disk is this Omarchy: bless names a volume of its group.
omarchy_is_startup() {
    boot="$(bless --getBoot 2>/dev/null)" || return 1
    [ -n "$boot" ] || return 1
    diskutil info "$boot" 2>/dev/null | grep -Eiq "^ *APFS Volume Group: +$VGID *\\$" && return 0
    [ "$boot" = "$(diskutil info "$system_dir" 2>/dev/null | sed -n 's/^ *Device Node: *//p')" ]
}

if ! grep -q ': Paired' /tmp/bp.txt; then
    if omarchy_is_startup; then
        echo "This step needs $os_name's own Recovery. $os_name is already the"
        echo "startup disk, so the next start opens it."
    else
        echo "This step needs $os_name's own Recovery. Making $os_name the startup"
        echo "disk so that the next start opens it."
        echo
        # bless takes the known owner and the password on stdin. It exits 0
        # even when it rejects the password, so check the startup disk instead.
        # After three failures, let bless ask on its own.
        tries=0
        while :; do
            read_password
            printf '%s\\n' "$PASSWORD" | bless --setBoot --mount "$system_dir" --user "$OWNER" --stdinpass >/tmp/bless.log 2>&1 || true
            if omarchy_is_startup; then
                break
            fi
            tries=$((tries + 1))
            if [ "$tries" -ge 3 ]; then
                echo "macOS asks itself now. Type your user name and password."
                until bless --setBoot --mount "$system_dir" && omarchy_is_startup; do
                    echo "That didn't work. Press Enter to try again."
                    read -r _
                done
                break
            fi
            echo "That password didn't work for $OWNER. Try again."
            echo
        done
        PASSWORD=""
    fi
    echo
    echo "Press Enter to shut down. Then hold the power button until you see"
    echo "'Loading startup options', choose $os_name, and log in."
    read -r _
    shutdown -h now
    exit 1
fi

if ! grep -q 'one true recoveryOS' /tmp/bp.txt; then
    echo "The power button was released too early to finish setting up."
    echo
    echo "Press Enter to shut down. Then hold the power button, without letting"
    echo "go, until you see 'Loading startup options', and choose $os_name."
    read -r _
    shutdown -h now
    exit 1
fi

echo "This lets $os_name start Linux by lowering the security level of"
echo "$os_name only. ${BOLD}macOS keeps Full Security.${RST}"
##BOOT_POLICY_DISCLOSURE##
echo
# Ask before anything changes: bputil lowers the security level at once.
printf "Are you sure you want to do this? (y or n) "
read -r answer
case "$answer" in
    y|Y|yes|Yes|YES) ;;
    *)
        echo "Nothing was changed. Run this again when you're ready."
        exit 1
        ;;
esac
echo

tries=0
while :; do
    read_password
    printf "Updating %s's security settings..." "$os_name"
    if run_with_spinner /tmp/bputil.status 0 "" bputil_now; then
        echo
        break
    fi
    # Nothing was updated: replace that line. bputil's log opens with its own
    # disclaimer, so don't show it here.
    printf '\\r\\033[K'
    tries=$((tries + 1))
    if [ "$tries" -ge 3 ]; then
        echo "macOS asks itself now. Type your user name and password."
        while ! bputil ##BOOT_POLICY## -v "$VGID"; do
            echo "That didn't work. Press Enter to try again."
            read -r _
        done
        # The typed password was rejected: never offer it to kmutil.
        PASSWORD=""
        break
    fi
    echo "That password didn't work for $OWNER. Try again."
    echo
done

if [ -e "/System/Volumes/iSCPreboot/$VGID/boot" ]; then
    # An external volume: kmutil looks for AdminUserRecoveryInfo.plist in the
    # wrong place.
    diskutil mount "$PREBOOT"
    preboot="$(diskutil info "$PREBOOT" | grep "Mount Point" | sed 's, *Mount Point: *,,')"
    cp -R "$preboot/$VGID/var" "/System/Volumes/iSCPreboot/$VGID/"
fi

printf "Installing Omarchy's boot loader..."
# kmutil asks "are you sure" on stdin, then reads a user name and password
# from its terminal, discarding anything typed ahead. So run it on a hidden
# terminal (script) and type each answer once its prompt appears. The
# password is typed with echo off, so the log never holds it. A small
# wrapper records kmutil's own process ID, so that if kmutil fails or is
# still running after a minute, it is stopped and the owner answers it.
kmutil_log=/tmp/kmutil.log
kmutil_status=/tmp/kmutil.status
kmutil_wait_for() {
    tries=0
    while ! grep -q "$1" "$kmutil_log" 2>/dev/null; do
        [ ! -e /tmp/kmutil.done ] && [ "$tries" -lt 600 ] || return 1
        sleep 0.1
        tries=$((tries + 1))
    done
}
kmutil_answers() {
    kmutil_wait_for 'enter y or n' && printf 'y\\n' &&
        kmutil_wait_for 'Username:' && printf '%s\\n' "$OWNER" &&
        kmutil_wait_for 'Password:' && printf '%s\\n' "$PASSWORD"
    # Keep kmutil's input open until it exits.
    while [ ! -e /tmp/kmutil.done ]; do
        sleep 0.1
    done
}
hidden_kmutil() {
    rm -f /tmp/kmutil.done
    kmutil_answers 2>/dev/null | {
        status=0
        script -q -t 0 "$kmutil_log" \\
            /bin/sh -c 'echo $$ >/tmp/kmutil.pid; exec kmutil configure-boot -c boot.bin --raw --entry-point 2048 --lowest-virtual-address 0 -v "$1"' \\
            sh "$system_dir" >/dev/null 2>&1 || status=$?
        # kmutil must not outlive script: stop it if it did, then forget its ID.
        stop_pid_in /tmp/kmutil.pid
        rm -f /tmp/kmutil.pid
        touch /tmp/kmutil.done
        exit "$status"
    }
}
kmutil_ok=no
if [ -n "$PASSWORD" ] && command -v script >/dev/null 2>&1; then
    rm -f "$kmutil_log" /tmp/kmutil.pid
    if run_with_spinner "$kmutil_status" 60 /tmp/kmutil.pid hidden_kmutil; then
        kmutil_ok=yes
    fi
    echo
    stop_pid_in /tmp/kmutil.pid
fi
PASSWORD=""
if [ "$kmutil_ok" != yes ]; then
    echo
    echo "macOS asks once more. Type y, then your user name and password."
    while ! kmutil configure-boot -c boot.bin --raw --entry-point 2048 --lowest-virtual-address 0 -v "$system_dir"; do
        echo "That didn't work. Press Enter to try again."
        read -r _
    done
fi

mount -u -w "$system_dir"
if [ -e "$system_dir/.IAPhysicalMedia" ]; then
    mv "$system_dir/.IAPhysicalMedia" "$system_dir/IAPhysicalMedia-disabled.plist"
fi
if [ -e "$system_dir/System/Library/CoreServices/SystemVersion-disabled.plist" ]; then
    mv -f "$system_dir/System/Library/CoreServices/SystemVersion-disabled.plist" \\
        "$system_dir/System/Library/CoreServices/SystemVersion.plist"
fi
cleanup

echo
echo "${BOLD}Done.${RST} Press Enter to restart into $os_name."
read -r _
reboot
"""


def _write_step2(installer):
    owner = os.environ.get("OMARCHY_MACHINE_OWNER", "")
    if owner and MACHINE_OWNER_PATTERN.fullmatch(owner) is None:
        raise AsahiAdapterError("machine owner name is invalid for the Recovery setup")
    # The app passes its configured name (Packaging/identity.conf).
    title = os.environ.get("OMARCHY_INSTALLER_NAME") or (
        os.environ.get("DISTRO", "Omarchy") + " installer"
    )
    if INSTALLER_TITLE_PATTERN.fullmatch(title) is None:
        raise AsahiAdapterError("installer name is invalid for the Recovery setup")
    for name, value in (("volume group", installer.osi.vgid), ("Preboot volume group", installer.osi.preboot_vgid)):
        if VOLUME_GROUP_PATTERN.fullmatch(value or "") is None:
            raise AsahiAdapterError(f"{name} is invalid for the Recovery setup")
    allow_custom_args = getattr(
        getattr(installer, "sysinfo", None), "device_class", ""
    ) == "j700ap"
    disclosure = (
        'echo "Custom Aura boot arguments, including USB proxy mode, will be allowed."'
        if allow_custom_args else ""
    )
    script = (
        STEP2_SCRIPT.replace("##TITLE##", title)
        .replace("##VGID##", installer.osi.vgid)
        .replace("##PREBOOT##", installer.osi.preboot_vgid)
        .replace("##OWNER##", owner)
        .replace("##BOOT_POLICY_DISCLOSURE##", disclosure)
        .replace("##BOOT_POLICY##", "-nca" if allow_custom_args else "-nc")
    )
    with open(installer.step2_sh, "w") as fd:
        fd.write(script)
    os.chmod(installer.step2_sh, 0o755)
# Aurora's board Stage 1 images carry one versioned config block that names
# the ESP and the Stage 2 path; it is filled in place so the image keeps its
# length and STACKBOT tail (port of aurora-silicon/m1n1
# tools/fill_stage1_config.py, MIT).
STAGE1_MAGIC = b"AURORA-S1-CFG01\0"
STAGE1_BODY = struct.Struct("<II40s192s")
STAGE1_BLOCK = len(STAGE1_MAGIC) + STAGE1_BODY.size + 4
CANONICAL_UUID = re.compile(r"[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}\Z")
# Checks an image before any disk changes, when there is no ESP yet.
PLACEHOLDER_UUID = "00000000-0000-0000-0000-000000000000"

BoardStage1 = collections.namedtuple("BoardStage1", "member window_ms os_firmware macs")
COMMON_STAGE1 = BoardStage1("esp/aurora/stage1.bin", 0, None, "all admitted Apple Silicon Macs")

# Boards that boot through Aurora's own Stage 1 instead of asahi's. os_firmware
# is the only OS firmware the image boots, or None for any.
BOARD_STAGE1 = {
    # The m3next Stage 1 boots only a J613 with 26.6.2 OS firmware and stays in
    # proxy mode on anything else, so older firmware keeps asahi's. asahi's
    # Stage 1 makes iBoot panic on 26.6.2 before m1n1 runs.
    "j613ap": BoardStage1(
        "esp/aurora/stage1-j613.bin", 0, "26.6.2",
        "a 13-inch M3 MacBook Air on macOS 26.6.2",
    ),
}

# The MacBook Neo (A18 Pro, T8140) has an execute window, so it boots aura's
# Mach-O Stage 1 and the confined Stage 2 like an M4 (confined_stage1): the
# boot its deep sleep was measured on. An image built before aura's Mach-O
# Stage 1, such as stable's m1n1-aurora images, carries neither, only the raw
# Stage 1 and Stage 2 the Neo was first qualified with. From such an image,
# and only from an image with no Mach-O Stage 1 at all, the Neo still installs
# that raw pair, as it always has: it boots, but has not been shown to deep
# sleep. An image that carries the Mach-O Stage 1 never falls back to it.
PRE_MACHO_STAGE1 = {
    "j700ap": BoardStage1("esp/aurora/stage1-j700.bin", 5000, None, "the MacBook Neo"),
}


def fill_aurora_stage1(image, uuid, path, window_ms):
    if not image.endswith(b"STACKBOT"):
        raise AsahiAdapterError("Aurora Stage 1 does not end at STACKBOT")
    return _fill_stage1_block(image, uuid, path, window_ms, len(image) - 8)


def fill_macho_stage1(image, uuid, path):
    """Aura's Mach-O Stage 1 with its configuration block filled in place.

    The boot object carries the raw Stage 1 at the start of __TEXT_EXEC, so
    its one configuration block reads and fills as in the raw image (aura
    src/stage1_config.c); every other byte, and the length, are unchanged. The
    native Recovery pads __TEXT_EXEC for the execute window just before
    enrollment, so the object here is the unpadded one.
    """
    try:
        start, end = omarchy_macho.text_exec_range(image)
    except omarchy_macho.MachOError as error:
        raise AsahiAdapterError(f"Aurora Mach-O Stage 1 is invalid: {error}") from error
    if image.count(STAGE1_MAGIC) == 1 and not start <= image.index(STAGE1_MAGIC) < end:
        raise AsahiAdapterError("Aurora Stage 1 config block is outside __TEXT_EXEC")
    return _fill_stage1_block(image, uuid, path, 0, end)


def _fill_stage1_block(image, uuid, path, window_ms, limit):
    if not CANONICAL_UUID.fullmatch(uuid):
        raise AsahiAdapterError("ESP PARTUUID must be canonical lowercase")
    if not path or any(not 0x20 <= ord(c) < 0x7F or c in ";\\" for c in path) or any(
        component in ("", ".", "..") for component in path.split("/")
    ):
        raise AsahiAdapterError("Stage 2 path must be relative to the ESP root")
    encoded = b";" + path.encode("ascii")
    if len(encoded) >= 192:
        raise AsahiAdapterError("Stage 2 path is too long")
    if not 0 <= window_ms <= 99999:
        raise AsahiAdapterError("proxy window must be 0..99999 ms")
    if image.count(STAGE1_MAGIC) != 1:
        raise AsahiAdapterError("Aurora Stage 1 config block must occur exactly once")
    offset = image.index(STAGE1_MAGIC)
    if offset + STAGE1_BLOCK > limit:
        raise AsahiAdapterError("Aurora Stage 1 config block extends past the image")
    if struct.unpack_from("<I", image, offset + len(STAGE1_MAGIC))[0] != 1:
        raise AsahiAdapterError("unsupported Aurora Stage 1 config version")
    body = STAGE1_BODY.pack(
        1, window_ms, uuid.encode("ascii").ljust(40, b"\0"), encoded.ljust(192, b"\0")
    )
    block = STAGE1_MAGIC + body + struct.pack("<I", zlib.crc32(body))
    return image[:offset] + block + image[offset + STAGE1_BLOCK:]


def board_stage1(device_class, os_firmware, members=(), *, common_allowed=False):
    """The Aurora Stage 1 this Mac and OS firmware boot through, or None."""
    if common_allowed and COMMON_STAGE1.member in members:
        return COMMON_STAGE1
    board = BOARD_STAGE1.get(device_class)
    if board is None and MACHO_STAGE1 not in members:
        board = PRE_MACHO_STAGE1.get(device_class)
    if board is None or board.os_firmware not in (None, os_firmware):
        return None
    return board


# Execute-window chips (omarchy_chip.uses_execute_window: M4, A18 Pro, M5 and
# later) boot aura's Mach-O Stage 1, padded for the window by the native
# Recovery and enrolled with `kmutil configure-boot --compress`. It loads the
# confined Stage 2, m1n1/boot-ctxr.bin, which aura keeps a 16 MiB slot for.
# The payload supplies it from esp/m1n1/boot-ctxr-<board>.bin if it has one,
# otherwise from esp/m1n1/boot-ctxr.bin; other chips never receive it. The
# choice is by chip, never by a board list; a board in BOARD_STAGE1 keeps the
# Stage 1 it was qualified with, and the Neo keeps its raw one only on an image
# that predates the Mach-O Stage 1 (PRE_MACHO_STAGE1). Ported from
# aurora-installer 7be5339 (AuraStage1Format, assemble-distribution-payload.py),
# MIT.
MACHO_STAGE1 = "esp/aurora/stage1.macho"
CONFINED_STAGE2 = "m1n1/boot-ctxr.bin"
MAX_CONFINED_STAGE2_BYTES = 16 << 20
_CONFINED_MEMBER = re.compile(r"esp/m1n1/boot-ctxr(?:-[jk][0-9]+[a-z]*)?\.bin\Z")
ConfinedStage1 = collections.namedtuple("ConfinedStage1", "member stage2_member")


def confined_stage1(device_class, chip_id, members):
    """The Mach-O Stage 1 and confined Stage 2 this Mac boots, or None when
    its chip has no execute window, its board keeps a qualified Stage 1, or
    the payload predates the Mach-O Stage 1 (PRE_MACHO_STAGE1). Refuses an
    execute-window Mac the payload cannot boot."""
    members = set(members)
    pre_macho = PRE_MACHO_STAGE1.get(device_class)
    if device_class in BOARD_STAGE1 or not omarchy_chip.uses_execute_window(chip_id):
        if pre_macho is not None and MACHO_STAGE1 in members:
            # Never the raw Stage 1 from an image that carries the Mach-O one.
            raise AsahiAdapterError(
                f"{pre_macho.macs} boots {MACHO_STAGE1}, but its chip was not read as one with an execute window")
        return None
    if MACHO_STAGE1 not in members:
        if pre_macho is not None:
            return None
        raise AsahiAdapterError(f"this image has no {MACHO_STAGE1} for an M4, A18 Pro or later Mac")
    board = device_class[:-2] if device_class.endswith("ap") else device_class
    own = f"{ESP_SOURCE}/m1n1/boot-ctxr-{board}.bin"
    shared = f"{ESP_SOURCE}/{CONFINED_STAGE2}"
    stage2 = own if own in members else shared if shared in members else None
    if stage2 is None:
        raise AsahiAdapterError(f"this image has no {shared} for an M4, A18 Pro or later Mac")
    return ConfinedStage1(MACHO_STAGE1, stage2)


def read_macho_stage1(confined, read_member):
    """The Mach-O Stage 1 from the payload, refused unless fillable and unless the
    native Recovery can pad its execute window (before any disk change)."""
    image = read_member(confined.member)
    try:
        omarchy_macho.check_execute_window(image)
    except omarchy_macho.MachOError as error:
        raise AsahiAdapterError(f"Aurora Mach-O Stage 1 is invalid: {error}") from error
    fill_macho_stage1(image, PLACEHOLDER_UUID, CONFINED_STAGE2)
    return image


def install_macho_stage1(confined, read_member, esp_uuid, boot_object):
    """Write this Mac's filled Mach-O Stage 1 as the boot object Recovery enrolls."""
    filled = fill_macho_stage1(read_macho_stage1(confined, read_member), esp_uuid.lower(), CONFINED_STAGE2)
    with open(boot_object, "wb") as fd:
        fd.write(filled)


def common_stage1_allowed(template, device_class, os_firmware):
    policy = template.get("aurora_stage1")
    if policy is None:
        return False
    if (not isinstance(policy, dict) or set(policy) != {"kind", "qualified_machines"}
            or policy["kind"] != "common-raw-v1" or not isinstance(policy["qualified_machines"], dict)):
        raise AsahiAdapterError("invalid common Stage 1 qualification contract")
    firmware = policy["qualified_machines"].get(device_class, [])
    if not isinstance(firmware, list) or not all(isinstance(value, str) for value in firmware):
        raise AsahiAdapterError("invalid qualified Stage 1 firmware list")
    return os_firmware in firmware


def read_board_stage1(board, read_member, next_object="m1n1/boot.bin"):
    """The board's Stage 1 image from the payload, refused unless fillable."""
    try:
        image = read_member(board.member)
    except KeyError as error:
        raise AsahiAdapterError(f"this image has no {board.member} for {board.macs}") from error
    fill_aurora_stage1(image, PLACEHOLDER_UUID, next_object, board.window_ms)
    return image


def install_board_stage1(
    device_class, os_firmware, read_member, esp_uuid, boot_object, next_object="m1n1/boot.bin",
    *, common_allowed=False,
):
    """Use the common image when supplied, with legacy image compatibility."""
    try:
        common_image = read_member(COMMON_STAGE1.member)
    except KeyError:
        common_image = None
    use_common = common_allowed and common_image is not None
    board = COMMON_STAGE1 if use_common else board_stage1(device_class, os_firmware)
    if board is None:
        return
    image = common_image if use_common else read_board_stage1(board, read_member, next_object)
    filled = fill_aurora_stage1(image, esp_uuid.lower(), next_object, board.window_ms)
    with open(boot_object, "wb") as fd:
        fd.write(filled)


ESP_SOURCE = "esp"
ESP_STAGE2 = "esp/m1n1/boot.bin"

# The Stage 2 that goes with a PRE_MACHO_STAGE1 board's raw Stage 1, which is
# not the image's generic m1n1/boot.bin. On its own board, from an image
# without the Mach-O Stage 1, the file replaces m1n1/boot.bin; every other ESP
# drops it (an image with the Mach-O Stage 1 may still carry it for older
# engines), so no ESP ever holds another board's Stage 2.
PRE_MACHO_STAGE2 = {"j700ap": "esp/m1n1/boot-j700.bin"}


def board_stage2(device_class, members):
    """The payload member this board installs as m1n1/boot.bin, or None for the generic one."""
    return None if MACHO_STAGE1 in members else PRE_MACHO_STAGE2.get(device_class)


def esp_board_layout(device_class, members, *, common_allowed=False, confined=None):
    """Each payload ESP member's path on this board's ESP; absent ones are not installed.

    CONFINED (from confined_stage1) puts its Stage 2 at m1n1/boot-ctxr.bin
    beside m1n1/boot.bin; every other ESP gets no confined Stage 2 and no
    Mach-O Stage 1, which only the boot object carries."""
    members = set(members)
    common = common_allowed and COMMON_STAGE1.member in members
    if common and ESP_STAGE2 not in members:
        raise AsahiAdapterError(f"this common image has no {ESP_STAGE2}")
    own = None if common else board_stage2(device_class, members)
    if own is not None and own not in members:
        board = BOARD_STAGE1.get(device_class, PRE_MACHO_STAGE1.get(device_class))
        macs = board.macs if board is not None else device_class
        raise AsahiAdapterError(f"this image has no {own} for {macs}")
    board_stage1_members = {board.member for board in (*BOARD_STAGE1.values(), *PRE_MACHO_STAGE1.values())}
    prefix = ESP_SOURCE + "/"
    layout = {}
    for member in members:
        if not member.startswith(prefix):
            raise AsahiAdapterError("ESP member is outside the ESP source")
        if member == own:
            layout[member] = ESP_STAGE2[len(prefix):]
        elif confined is not None and member == confined.stage2_member:
            layout[member] = CONFINED_STAGE2
        elif member == MACHO_STAGE1 or _CONFINED_MEMBER.fullmatch(member):
            continue
        elif (member == COMMON_STAGE1.member and not common
              or member in PRE_MACHO_STAGE2.values()
              or (common and member in board_stage1_members)
              or (own is not None and member == ESP_STAGE2)):
            continue
        else:
            layout[member] = member[len(prefix):]
    return layout


def install_esp_board_layout(device_class, members, esp_root, *, common_allowed=False, confined=None):
    """Turn the copied payload ESP into this board's ESP."""
    layout = esp_board_layout(device_class, members, common_allowed=common_allowed, confined=confined)
    prefix = ESP_SOURCE + "/"
    installed = set(layout.values())
    for member in sorted(set(members)):
        copied = member[len(prefix):]
        target = layout.get(member)
        if target == copied:
            continue
        copied_path = os.path.join(esp_root, *PurePosixPath(copied).parts)
        if target is not None:
            os.replace(copied_path, os.path.join(esp_root, *PurePosixPath(target).parts))
        elif copied not in installed:
            os.unlink(copied_path)


class _WithoutRecoveryMount:
    """subprocess for stub, minus attaching or detaching its recovery image."""

    def __init__(self, module):
        self._module = module

    def __getattr__(self, name):
        return getattr(self._module, name)

    def run(self, command, *args, **kwargs):
        if command[:1] == ["hdiutil"] and "recovery" in command:
            return self._module.CompletedProcess(command, 0)
        return self._module.run(command, *args, **kwargs)


class _WithDecryptedImage:
    """subprocess for stub, attaching IMAGE's decrypted copy in its place."""

    def __init__(self, module, image, decrypted):
        self._module, self._image, self._decrypted = module, image, decrypted

    def __getattr__(self, name):
        return getattr(self._module, name)

    def run(self, command, *args, **kwargs):
        if command[:2] == ["hdiutil", "attach"]:
            command = [self._decrypted if part == self._image else part for part in command]
        return self._module.run(command, *args, **kwargs)


class _WithNeoFirmwareArchive(_WithoutRecoveryMount):
    """Preserve the newer camera daemon and raw ALS input in fallback data."""

    def __init__(self, module, raw_directory):
        super().__init__(module)
        self.raw_directory = raw_directory

    def run(self, command, *args, **kwargs):
        if command[:3] == ["tar", "czf", "all_firmware.tar.gz"]:
            command = list(command)
            camera_directory = os.path.abspath("recovery/usr/sbin")
            if os.path.isfile(os.path.join(camera_directory, "appleh16camerad")):
                command += ["-C", camera_directory, "appleh16camerad"]
            command += ["-C", self.raw_directory, "j700-exbright-LSCI.bin"]
        # Mount handling remains delegated to the original stub module (or
        # the encrypted-Recovery wrapper), not suppressed by this wrapper.
        return self._module.run(command, *args, **kwargs)


@contextlib.contextmanager
def _neo_peripheral_collectors(installer):
    """Patch only the Neo's collectors; retain the inherited legacy paths."""
    if getattr(getattr(installer, "sysinfo", None), "device_class", "") != "j700ap":
        yield
        return
    try:
        raw = omarchy_als.read_lsci()
        als = omarchy_als.calibration(raw)
    except (OSError, ValueError, subprocess.CalledProcessError) as error:
        raise AsahiAdapterError(f"MacBook Neo ALS calibration collection failed: {error}") from error

    class NeoAlsCollection:
        def files(self):
            name = omarchy_als.FIRMWARE_NAME
            return [(name, asahi_firmware.core.FWFile(name, als))]

    upgraded_isp = omarchy_isp.collection_class(asahi_firmware.isp)

    class NeoIspCollection(upgraded_isp):
        def __init__(self, source_path):
            super().__init__(source_path)
            names = {name for name, _ in self.files()}
            required = {"apple/isp_" + sensor + ".dat" for sensor in (
                "1921_01XX", "1922_02XX", "1925_03XX",
            )}
            missing = required - names
            if missing:
                raise AsahiAdapterError("MacBook Neo camera firmware is missing: " + ", ".join(sorted(missing)))

    old_als, old_isp, old_process = stub.AlsFWCollection, stub.ISPFWCollection, stub.subprocess
    with tempfile.TemporaryDirectory(prefix="omarchy-neo-firmware-") as directory:
        with open(os.path.join(directory, "j700-exbright-LSCI.bin"), "wb") as output:
            output.write(raw)
        try:
            stub.AlsFWCollection = NeoAlsCollection
            stub.ISPFWCollection = NeoIspCollection
            stub.subprocess = _WithNeoFirmwareArchive(old_process, directory)
            yield
        except omarchy_isp.IspError as error:
            raise AsahiAdapterError(f"MacBook Neo camera firmware collection failed: {error}") from error
        finally:
            stub.AlsFWCollection, stub.ISPFWCollection, stub.subprocess = old_als, old_isp, old_process


@contextlib.contextmanager
def _installed_macos_wifi(installer):
    """Collect BCM4388 rev C2 Wi-Fi, from the installed macOS when Recovery
    lacks this Mac's board (omarchy_wifi).

    The MacBook Neo's MediaTek MT7932 radio is collected by _collect_neo_radios
    instead; its ADT wlan node still carries a wlan-pcie,bcm4387 compatible
    beside module-instance izuba. Keep omarchy_wifi's Recovery collection (and
    its dangling-alias handling) active on j700ap without probing or requiring
    a Broadcom board.
    """
    upstream = getattr(asahi_firmware, "wifi", None)
    if upstream is None or not hasattr(stub, "WiFiFWCollection"):
        yield None
        return
    device = getattr(getattr(installer, "sysinfo", None), "device_class", "")
    machine = device[:-2] if device.endswith("ap") else device
    kwargs = {"read_board": lambda: None} if device == "j700ap" else {}
    with omarchy_wifi.collectors(stub, upstream, machine, **kwargs) as radios:
        yield radios


def stub_installer(sysinfo, dutil, osinfo):
    """A StubInstaller that reads macOS 26 firmware's bootcaches.plist and
    writes Omarchy's own step2.sh as its Recovery setup."""
    installer = stub.StubInstaller(sysinfo, dutil, osinfo)
    load_identity = installer.load_identity

    def load_identity_naming_the_restore_bundle():
        identity = load_identity()
        installer.bootcaches["bless2"].setdefault(
            "RestoreBundlePath", RESTORE_BUNDLE_PATH
        )
        return identity

    installer.load_identity = load_identity_naming_the_restore_bundle

    collect_firmware = installer.collect_firmware

    def collect_firmware_from_an_encrypted_recovery(pkg):
        with _newer_trackpad_keys(), _neo_peripheral_collectors(installer), \
                _installed_macos_wifi(installer) as radios:
            result = _collect_firmware(pkg)
            if radios is not None:
                try:
                    radios.require()
                except omarchy_wifi.WiFiError as error:
                    raise AsahiAdapterError(f"Wi-Fi firmware collection failed: {error}") from error
        required = getattr(installer, "required_neo_peripherals", [])
        _collect_neo_radios(installer, pkg, required="radio" in required)
        _collect_neo_touch_id(installer, pkg, required="touch-id" in required)
        if getattr(getattr(installer, "sysinfo", None), "device_class", "") == "j700ap":
            _validate_neo_firmware_package(pkg)
        return result

    def _collect_firmware(pkg):
        try:
            return _collect_firmware_once(pkg)
        except BaseException:
            _detach_recovery_ramdisk()
            raise

    def _collect_firmware_once(pkg):
        image = os.path.join(
            installer.osi.recovery,
            installer.osi.vgid,
            "usr/standalone/firmware/arm64eBaseSystem.dmg",
        )
        if not _is_encrypted(image):
            return collect_firmware(pkg)
        # The recovery image's firmware is its own build's, so it is read
        # from the image itself, decrypted, whichever macOS this Mac runs.
        decrypted = _decrypted_copy(installer, image)
        module = stub.subprocess
        try:
            # Only stub's own name is rebound, never the shared module.
            stub.subprocess = _WithDecryptedImage(module, image, decrypted)
            return collect_firmware(pkg)
        finally:
            stub.subprocess = module

    installer.collect_firmware = collect_firmware_from_an_encrypted_recovery

    install_files = installer.install_files

    def install_files_with_decrypted_images_and_omarchys_step2(cur_os):
        result = install_files(cur_os)
        _use_decrypted_images(installer, cur_os)
        _write_step2(installer)
        return result

    installer.install_files = install_files_with_decrypted_images_and_omarchys_step2
    return installer


def _detach_recovery_ramdisk(mountpoint="recovery"):
    """Detach the ramdisk stub's collect_firmware attached at its relative
    "recovery" mountpoint, which it detaches only when the collection
    succeeds. A ramdisk left attached makes the next attach of the same image
    fail. Only this run's own mountpoint, in the engine's working directory, is
    touched, and a detach that fails never hides the collection's error."""
    path = os.path.abspath(mountpoint)
    if not os.path.ismount(path):
        return
    for command in (["hdiutil", "detach", "-quiet", path], ["hdiutil", "detach", "-quiet", "-force", path]):
        try:
            if subprocess.run(command, check=False).returncode == 0:
                return
        except OSError:
            return
    logging.warning(f"could not detach the recovery ramdisk at {path}")


def _validate_neo_firmware_package(pkg):
    """Verify legacy collection did not silently omit Neo's trackpad."""
    names = {entry.split()[1] for entry in pkg.manifest if len(entry.split()) >= 2}
    required = {"apple/tpmtfw-j700.bin", omarchy_als.FIRMWARE_NAME} | {
        "apple/isp_" + sensor + ".dat" for sensor in (
            "1921_01XX", "1922_02XX", "1925_03XX",
        )
    }
    missing = required - names
    if missing:
        raise AsahiAdapterError("MacBook Neo firmware package is incomplete: " + ", ".join(sorted(missing)))


def _neo_country_policy(derive):
    """(files, None) or ({}, error): the Wi-Fi country policy on its own,
    so its failure costs Wi-Fi only and not Bluetooth."""
    try:
        files = derive() if derive is not None else {}
        missing = sorted(name for name, _country in omarchy_mt7932_policy.POLICIES if not files.get(name))
        if missing:
            raise omarchy_mt7932.Mt7932Error("missing required files: " + ", ".join(missing))
        return files, None
    except Exception as error:  # any failure here costs the policy files only
        return {}, error


def _collect_neo_radios(installer, pkg, collect=None, policy=None, *, required=False):
    """Collect the Neo's complete MT7932 Wi-Fi and Bluetooth input set.

    The model-wide files are Apple's pinned 25G83 ones, fetched by the
    bundled decoder; the calibration and address are this Mac's own. The
    Wi-Fi country policy is derived from those files in a step of its own:
    when radios are not required, its failure drops only the policy files,
    and when they are, the policy is required with the rest.
    """
    if getattr(getattr(installer, "sysinfo", None), "device_class", "") != "j700ap":
        return
    try:
        if collect is None:
            with omarchy_apple_aea.neo_radio_root() as root:
                files = omarchy_mt7932.collect(root, policy=False)
                policy_files, policy_error = _neo_country_policy(lambda: omarchy_mt7932.country_policy(root))
        else:
            files = collect()
            policy_files, policy_error = _neo_country_policy(policy)
        required_files = {
            "mediatek/mt7932/" + name for name in (
                omarchy_mt7932.WIFI_PATCH, omarchy_mt7932.WIFI_RAM,
                "ppr.bin", "oca2.bin", "wcal.bin", "config-original.bin",
            )
        } | {"mediatek/" + name for name in omarchy_mt7932.BT_FIRMWARE} | {
            "mediatek/" + omarchy_mt7932.BT_PTX,
            "mediatek/j700-mt7932-btcal.bin", "mediatek/j700-mt7932-bdaddr.bin",
        }
        if required:
            if policy_error is not None:
                raise omarchy_mt7932.Mt7932Error(f"Wi-Fi country policy: {policy_error}")
            required_files |= {name for name, _country in omarchy_mt7932_policy.POLICIES}
        files = {**files, **policy_files}
        missing = sorted(name for name in required_files if not files.get(name))
        if missing:
            raise omarchy_mt7932.Mt7932Error("missing required files: " + ", ".join(missing))
    except (OSError, ValueError, subprocess.CalledProcessError, omarchy_mt7932.Mt7932Error,
            omarchy_apple_aea.AppleInputError) as error:
        if required:
            raise AsahiAdapterError(f"MacBook Neo radio firmware collection failed: {error}") from error
        logging.warning("MacBook Neo radio firmware unavailable; Wi-Fi and Bluetooth may be unavailable: %s", error)
        return
    if policy_error is not None:
        logging.warning("MacBook Neo Wi-Fi country policy unavailable; Wi-Fi will not start: %s", policy_error)
    for name, data in sorted(files.items()):
        pkg.add_file(name, asahi_firmware.core.FWFile(name, data))
    logging.info("MacBook Neo radio firmware: %d files", len(files))


def _iboot_system_container(dutil):
    """The raw device of the system disk's iBoot System Container, its first
    partition (asahi-installer's find_system_disk test)."""
    partition = dutil.disk_parts[dutil.find_system_disk()]["Partitions"][0]
    if partition.get("Content") != "Apple_APFS_ISC":
        raise omarchy_mesa.MesaError("the system disk does not start with its iBoot System Container")
    return "/dev/r" + partition["DeviceIdentifier"]


# The rebuilt root key is device-private. Keep collecting it off until the
# firmware archive writer and the installed system keep it root-only 0600.
COLLECT_NEO_ROOT_KEY = False


def _collect_neo_touch_id(installer, pkg, collect=omarchy_mesa.collect,
                          sensor_present=omarchy_mesa.has_builtin_sensor,
                          factory_root_key=omarchy_mesa.factory_root_key, *, required=False,
                          collect_root_key=None):
    """Collect optional calibration; requiring it needs an explicit template opt-in."""
    if getattr(getattr(installer, "sysinfo", None), "device_class", "") != "j700ap":
        return
    try:
        if not sensor_present():
            logging.info("MacBook Neo has no built-in Touch ID sensor; skipping calibration")
            return
        root_key = None
        if COLLECT_NEO_ROOT_KEY if collect_root_key is None else collect_root_key:
            try:
                root_key = factory_root_key()
            except (OSError, omarchy_mesa.MesaError) as error:
                logging.warning("MacBook Neo Touch ID root key unavailable: %s", error)
        device = _iboot_system_container(installer.dutil)
        files = collect(device) if root_key is None else collect(device, root_key_record=root_key)
        if not files.get(omarchy_mesa.FIRMWARE_NAME):
            raise omarchy_mesa.MesaError("sensor is present but calibration is missing")
    except (OSError, KeyError, IndexError, subprocess.CalledProcessError, omarchy_mesa.MesaError) as error:
        if required:
            raise AsahiAdapterError(f"MacBook Neo Touch ID collection failed: {error}") from error
        logging.warning("MacBook Neo Touch ID calibration unavailable; fingerprint support is optional: %s", error)
        return
    for name, data in sorted(files.items()):
        pkg.add_file(name, asahi_firmware.core.FWFile(name, data))
    logging.info("MacBook Neo Touch ID calibration: %d bytes", sum(map(len, files.values())))


@contextlib.contextmanager
def _newer_trackpad_keys():
    """Count C1FE multitouch keys (the J700's trackpad) as trackpads.

    asahi_firmware knows C1FD trackpads and C1FB Touch Bars; the MacBook Neo's
    J700_Multitouch.im4p keys its trackpad C1FE0,0, which converts the same way.
    """
    multitouch = getattr(asahi_firmware, "multitouch", None)
    if multitouch is None:
        yield
        return
    original = multitouch.device_key_to_kind

    def device_key_to_kind(key):
        if key.startswith("C1FE"):
            return multitouch.DEVICE_KIND_TRACKPAD
        return original(key)

    multitouch.device_key_to_kind = device_key_to_kind
    try:
        yield
    finally:
        multitouch.device_key_to_kind = original


def _is_encrypted(path):
    with open(path, "rb") as fd:
        return fd.read(len(AEA_MAGIC)) == AEA_MAGIC


def _decrypted_copy(installer, image):
    """IMAGE's AEA archive decrypted into the engine's working directory, once.

    The copy lives beside the engine's other downloads, not in the stub,
    whose container has room for one copy of each image at a time.
    """
    copies = installer.__dict__.setdefault("_omarchy_decrypted", {})
    if image not in copies:
        destination = os.path.abspath(f"decrypted-{len(copies)}-{os.path.basename(image)}")
        try:
            omarchy_apple_aea.decrypt(image, destination)
        except (OSError, subprocess.CalledProcessError, omarchy_apple_aea.AppleInputError) as error:
            raise AsahiAdapterError(f"could not decrypt {os.path.basename(image)}: {error}") from error
        copies[image] = destination
    return copies[image]


def _use_decrypted_images(installer, cur_os):
    """Decrypt the stub's AEA images in place.

    A macOS 26 restore image ships its recoveryOS and ExclaveOS images
    encrypted; the stub's recoveryOS kernel cannot mount them ("Failed to
    mount root image"). Decrypting an archive yields Apple's own image, whose
    signed root hash is the one the stub's boot objects are personalized for,
    whichever macOS this Mac runs.
    """
    image = "usr/standalone/firmware/arm64eBaseSystem.dmg"
    stub_image = os.path.join(installer.osi.recovery, installer.osi.vgid, image)
    if not _is_encrypted(stub_image):
        return
    host_image = _decrypted_copy(installer, stub_image)
    # A UDIF image ends in its 512-byte "koly" trailer.
    with open(host_image, "rb") as fd:
        fd.seek(0, os.SEEK_END)
        trailer = b""
        if fd.tell() >= 512:
            fd.seek(-512, os.SEEK_END)
            trailer = fd.read(4)
    if trailer != b"koly":
        raise AsahiAdapterError(
            "the decrypted recovery image is not a disk image"
        )
    copies = [(host_image, stub_image)]
    bless2 = installer.bootcaches["bless2"]
    restore = os.path.join(
        installer.pb_vgid, bless2.get("RestoreBundlePath", RESTORE_BUNDLE_PATH)
    )
    for name in sorted(os.listdir(restore)):
        path = os.path.join(restore, name)
        if not os.path.isfile(path) or not _is_encrypted(path):
            continue
        copies.append((_decrypted_copy(installer, path), path))
    for source, target in copies:
        # Removed first: the stub container has room for one copy at a time.
        os.unlink(target)
        shutil.copyfile(source, target)
        os.unlink(source)


class AsahiInPlaceRepairAdapter:
    """Non-partitioning adapter for one manifest-bound installed system."""

    def __init__(
        self,
        *,
        installer,
        manifest,
        metadata_path,
        payload_path,
        raw_partition_opener=None,
        boot_policy_authorizer=None,
    ):
        self.installer = installer
        self.manifest = manifest
        self.metadata_path = metadata_path
        self.payload_path = payload_path
        self.raw_partition_opener = (
            raw_partition_opener or self._open_raw_partition
        )
        self.boot_policy_authorizer = (
            boot_policy_authorizer or self._authorize_boot_policy
        )
        harden_diskutil_partition_lookup(getattr(installer, "dutil", None))

    def validate_existing_install(self, plan):
        return self._content_evidence(
            plan,
            self.manifest["existing_content"],
            "existing",
        )

    def rewrite_existing_content(self, plan):
        rewritten = []
        try:
            payload = zipfile.ZipFile(self.payload_path)
        except (OSError, zipfile.BadZipFile) as error:
            raise AsahiAdapterError("invalid repair payload") from error
        with payload:
            names = payload.namelist()
            if len(names) != len(set(names)):
                raise AsahiAdapterError("ambiguous repair payload")
            for role in ("stub", "efi", "boot", "root"):
                expected = self.manifest["replacement_content"][role]
                member = expected["payload_member"]
                if member is None:
                    if expected != {
                        **self.manifest["existing_content"][role],
                        "payload_member": None,
                    }:
                        raise AsahiAdapterError(
                            "preserved repair content changed"
                        )
                    continue
                if (
                    not isinstance(member, str)
                    or member not in names
                    or PurePosixPath(member).is_absolute()
                    or ".." in PurePosixPath(member).parts
                ):
                    raise AsahiAdapterError("invalid repair payload member")
                info = payload.getinfo(member)
                if info.file_size != expected["size_bytes"]:
                    raise AsahiAdapterError("repair payload size changed")
                identifier = self._partition_identifier(role)
                digest = hashlib.sha256()
                written = 0
                with payload.open(info) as source, self.raw_partition_opener(
                    identifier,
                    "r+b",
                ) as target:
                    target.seek(0)
                    while True:
                        chunk = source.read(READBACK_CHUNK_BYTES)
                        if not chunk:
                            break
                        digest.update(chunk)
                        written += len(chunk)
                        if target.write(chunk) != len(chunk):
                            raise AsahiAdapterError(
                                "incomplete repair content write"
                            )
                    target.flush()
                    try:
                        os.fsync(target.fileno())
                    except (AttributeError, io.UnsupportedOperation):
                        pass
                if (
                    written != expected["size_bytes"]
                    or "sha256:" + digest.hexdigest() != expected["sha256"]
                ):
                    raise AsahiAdapterError("repair payload digest changed")
                rewritten.append(role)
        return self._canonical_evidence(
            plan,
            {"rewritten_roles": rewritten},
        )

    def validate_repaired_content(self, plan):
        return self._content_evidence(
            plan,
            self.manifest["replacement_content"],
            "repaired",
        )

    def authorize_existing_boot_policy(self, plan):
        evidence = self.boot_policy_authorizer(
            plan,
            self._partition_identifier("stub"),
        )
        if not isinstance(evidence, bytes) or not evidence:
            raise AsahiAdapterError("invalid repair authorization evidence")
        return evidence

    def _content_evidence(self, plan, expected_by_role, state):
        observed = {}
        preserved_roles = [
            role
            for role in ("stub", "efi", "boot", "root")
            if self.manifest["replacement_content"][role]["payload_member"]
            is None
        ]
        rewritten_roles = [
            role
            for role in ("stub", "efi", "boot", "root")
            if role not in preserved_roles
        ]
        for role in rewritten_roles:
            expected = expected_by_role[role]
            size = expected["size_bytes"]
            digest = hashlib.sha256()
            remaining = size
            with self.raw_partition_opener(
                self._partition_identifier(role),
                "rb",
            ) as stream:
                stream.seek(0)
                while remaining:
                    chunk = stream.read(min(remaining, READBACK_CHUNK_BYTES))
                    if not chunk:
                        raise AsahiAdapterError("repair content changed")
                    digest.update(chunk)
                    remaining -= len(chunk)
            actual = "sha256:" + digest.hexdigest()
            if actual != expected["sha256"]:
                raise AsahiAdapterError("repair content changed")
            observed[role] = {"size_bytes": size, "sha256": actual}
        return self._canonical_evidence(
            plan,
            {
                "state": state,
                "content": observed,
                "preserved_roles": preserved_roles,
            },
        )

    def _partition_identifier(self, role):
        matches = [
            item["identifier"]
            for item in self.manifest["partitions"]
            if item["role"] == role
        ]
        if len(matches) != 1 or PARTITION_PATTERN.fullmatch(matches[0]) is None:
            raise AsahiAdapterError("repair partition identity changed")
        return matches[0]

    @staticmethod
    def _canonical_evidence(plan, evidence):
        return json.dumps(
            {"plan_digest": plan.plan_digest, **evidence},
            sort_keys=True,
            separators=(",", ":"),
        ).encode("utf-8")

    @staticmethod
    def _open_raw_partition(identifier, mode):
        if PARTITION_PATTERN.fullmatch(identifier or "") is None:
            raise AsahiAdapterError("invalid raw partition identity")
        return open("/dev/r" + identifier, mode, buffering=0)

    def _authorize_boot_policy(self, plan, stub_identifier):
        owner = os.environ.get("OMARCHY_MACHINE_OWNER", "")
        if MACHINE_OWNER_PATTERN.fullmatch(owner) is None:
            raise AsahiAdapterError("machine owner is unavailable")
        password_input = sys.stdin.buffer.read(MAXIMUM_PASSWORD_BYTES + 2)
        if not password_input.endswith(b"\n"):
            raise AsahiAdapterError("machine owner password is unavailable")
        password = password_input[:-1]
        if (
            not password
            or len(password) > MAXIMUM_PASSWORD_BYTES
            or b"\x00" in password
            or b"\n" in password
            or b"\r" in password
        ):
            raise AsahiAdapterError("machine owner password is invalid")

        matches = [
            part
            for part in self.installer.parts
            if part.name == stub_identifier and not part.free
        ]
        if len(matches) != 1:
            raise AsahiAdapterError("repair stub identity changed")
        target = matches[0]
        existing = stub_installer(
            self.installer.sysinfo,
            self.installer.dutil,
            self.installer.osinfo,
        )
        existing.check_volume(target)
        existing.prepare_for_bless()
        try:
            subprocess.run(
                [
                    "/usr/sbin/bless",
                    "--setBoot",
                    "--device",
                    "/dev/" + existing.osi.sys_volume,
                    "--user",
                    owner,
                    "--stdinpass",
                ],
                input=password_input,
                check=True,
                stdout=subprocess.DEVNULL,
                stderr=subprocess.DEVNULL,
            )
        except (OSError, subprocess.CalledProcessError) as error:
            raise AsahiAdapterError(
                "Recovery handoff authorization failed"
            ) from error
        verify_default_boot(self.installer.dutil, existing.osi.vgid)
        existing.prepare_for_step2()
        return self._canonical_evidence(
            plan,
            {"outcome": "awaiting_recovery"},
        )


class OmarchyOSInstaller(osinstall.OSInstaller):
    def extract_tree(self, source, destination):
        # ZIPs need not contain directory entries, and any entries they do
        # contain can follow the files. Asahi's extractor only creates the
        # directories it encounters, so prepare parents for the validated
        # payload tree before delegating its file copying and CRC checks.
        prefix = self.path(source).rstrip("/") + "/"
        for member in self.pkg.infolist():
            if member.filename.startswith(prefix):
                relative = member.filename[len(prefix):]
                parent = os.path.dirname(os.path.join(destination, relative))
                os.makedirs(parent, exist_ok=True)
        return super().extract_tree(source, destination)

    def install_raw_image(self, image, info):
        self.image_receipts[image] = write_image(
            self.pkg, image, info,
            opener=self.image_opener, flush=self.image_flush,
        )


class AsahiStage1Adapter:
    def __init__(
        self,
        *,
        installer,
        metadata_path,
        payload_path,
        stub_size,
        raw_partition_opener=None,
        raw_partition_writer=None,
        image_flush=flush_device,
        full_readback=False,
        recovery_app=None,
        recovery_manifest=None,
        recovery_requirement=None,
        authorized_owner=None,
        sleep=time.sleep,
    ):
        self.installer = installer
        self.metadata_path = metadata_path
        self.payload_path = payload_path
        self.stub_size = stub_size
        self.raw_partition_opener = (
            raw_partition_opener or self._open_raw_partition
        )
        self.image_writer = raw_partition_writer or open_target
        self.image_flush = image_flush
        self.full_readback = full_readback
        self.recovery_app = recovery_app
        self.recovery_manifest = recovery_manifest
        self.recovery_requirement = recovery_requirement
        self.authorized_owner = authorized_owner
        self._sleep = sleep
        harden_diskutil_partition_lookup(
            getattr(installer, "dutil", None),
            sleep=sleep,
        )
        self.source_bootstrap = None
        self.template = None
        self.osins = None
        self.os_firmware = None
        self.confined = None
        self.target_part = None
        self.store_receipt = None
        self.preflight_complete = False
        self._prepared_target_preflight = None
        self._clean_abort = None

    def preflight(self, plan):
        if self.preflight_complete:
            return
        metadata = self._load_metadata()
        templates = [
            template
            for template in metadata["os_list"]
            if template.get("omarchy_target") == TARGET
        ]
        if len(templates) != 1:
            raise AsahiAdapterError(
                "metadata must contain exactly one Omarchy full-OS target"
            )
        template = templates[0]
        use_helper_recovery = (template.get("recovery_gui") is None
                               and self.recovery_app is not None)
        if use_helper_recovery:
            helper_recovery = (self.recovery_app, self.recovery_manifest,
                               self.recovery_requirement)
            if not all(isinstance(value, str) and value for value in helper_recovery):
                raise AsahiAdapterError("incomplete helper Recovery template contract")
            try:
                omarchy_recovery.validate_source(
                    self.recovery_app, self.recovery_manifest,
                    requirement=self.recovery_requirement,
                )
                self.source_bootstrap = omarchy_recovery.source_bootstrap(
                    self.installer.dutil, self.installer.cur_os, self.authorized_owner,
                )
            except (omarchy_recovery.RecoveryError, subprocess.CalledProcessError) as error:
                raise AsahiAdapterError("native Recovery preflight failed") from error
        elif any(value is not None for value in
                 (self.recovery_app, self.recovery_manifest, self.recovery_requirement)):
            # A partial helper contract is never an acceptable fallback.
            if not all(isinstance(value, str) and value for value in
                       (self.recovery_app, self.recovery_manifest, self.recovery_requirement)):
                raise AsahiAdapterError("incomplete helper Recovery template contract")
        self.installer.data = metadata
        self.template = template
        self.use_helper_recovery = use_helper_recovery
        board = getattr(self.installer.sysinfo, "device_class", "")
        allowed = self.template.get("allowed_device_classes")
        excluded = self.template.get("excluded_device_classes", [])
        if (allowed is not None and board not in allowed) or board in excluded:
            raise AsahiAdapterError("this image is not qualified for this Mac")
        self.osins = OmarchyOSInstaller(
            self.installer.dutil,
            metadata,
            self.template,
        )
        self.osins.image_receipts = {}
        self.osins.image_opener = self.image_writer
        self.osins.image_flush = self.image_flush
        # min_size is the partition floor the images fit in.
        # min_recommended_size doubles an expandable root for later upgrades,
        # and a tight disk is allowed to install at the floor instead.
        partition_floor = getattr(
            self.osins, "min_size", self.osins.min_recommended_size
        )
        if plan.length_bytes < self.stub_size + partition_floor:
            raise AsahiAdapterError(
                "approved extent is smaller than Asahi minimum"
            )
        try:
            self.osins.pkg = zipfile.ZipFile(self.payload_path)
            # Authenticated package admission precedes this adapter. CRC is
            # checked during extraction; avoid a separate full expansion.
        except (OSError, zipfile.BadZipFile) as error:
            raise AsahiAdapterError("invalid Omarchy payload") from error
        self._validate_full_os_package()
        ipsw = self.installer.choose_ipsw(
            self.template.get("supported_fw"),
        )
        self.installer.ins = stub_installer(
            self.installer.sysinfo,
            self.installer.dutil,
            self.installer.osinfo,
        )
        required = self.template.get("required_neo_peripherals", [])
        if not isinstance(required, list) or any(item not in ("radio", "touch-id") for item in required):
            raise AsahiAdapterError("unknown required Neo peripheral contract")
        self.installer.ins.required_neo_peripherals = required
        self.installer.ins.load_ipsw(ipsw)
        self.os_firmware = ipsw.version.split(maxsplit=1)[0]
        esp_members = self._esp_members()
        self.common_stage1 = COMMON_STAGE1.member in esp_members and common_stage1_allowed(
            self.template, self.installer.sysinfo.device_class, self.os_firmware)
        board = board_stage1(self.installer.sysinfo.device_class, self.os_firmware, esp_members,
                             common_allowed=self.common_stage1)
        if board is not None:
            read_board_stage1(board, self.osins.pkg.read, self.template["next_object"])
        device_class = self.installer.sysinfo.device_class
        if board is not None and board is PRE_MACHO_STAGE1.get(device_class):
            logging.warning("this image has no %s, so %s installs the raw Stage 1 it was first qualified "
                            "with: it boots, but has not been shown to deep sleep", MACHO_STAGE1, board.macs)
        self.confined = confined_stage1(
            device_class, getattr(self.installer.sysinfo, "chip_id", None), esp_members)
        if self.confined is not None:
            if self.common_stage1:
                raise AsahiAdapterError("an M4, A18 Pro or later Mac never boots the raw common Stage 1")
            if not self.native_recovery_gui:
                # Only the native Recovery pads the Mach-O for the window.
                raise AsahiAdapterError("an M4, A18 Pro or later Mac needs the native Recovery")
            read_macho_stage1(self.confined, self.osins.pkg.read)
            size = self.osins.pkg.getinfo(self.confined.stage2_member).file_size
            if not 0 < size <= MAX_CONFINED_STAGE2_BYTES:
                raise AsahiAdapterError(
                    f"{self.confined.stage2_member} must hold 1 byte to 16 MiB, the slot aura keeps for it")
        esp_board_layout(device_class, esp_members, common_allowed=self.common_stage1,
                         confined=self.confined)
        stage2 = ESP_STAGE2 if self.common_stage1 else board_stage2(device_class, esp_members)
        if stage2 is not None and self.osins.pkg.getinfo(stage2).file_size <= 0:
            raise AsahiAdapterError(f"this image has an empty {stage2}")
        self.installer.osins = self.osins
        self.preflight_complete = True

    def remove_existing_install(self, plan):
        """Free the exact partitions of the approved existing install.

        Runs against the partition table the admission just validated: the
        candidate identity digest is re-derived from the live parts and must
        equal the approved plan's before anything is erased. Erasure
        addresses partitions by UUID because identifiers shift as space is
        released. Afterwards one free extent must cover the approved extent.
        """
        self._require_preflight()
        if plan.candidate_kind != "replace":
            raise AsahiAdapterError("removal requires a replace candidate")
        if not plan.candidate_identity_digest:
            raise AsahiAdapterError("replace plan carries no identity")
        self.installer.check_cur_os()

        os_label = self.template.get("default_os_name")
        candidates = omarchy_planner.collect_existing_installs(
            self.installer,
            os_label,
            plan.minimum_install_bytes,
            1,
        )
        matches = [
            candidate
            for candidate in candidates
            if candidate["source_identifier"] == plan.source_identifier
            and candidate["offset_bytes"] == plan.offset_bytes
            and candidate["length_bytes"] >= plan.length_bytes
            and candidate["identity_digest"]
            == plan.candidate_identity_digest
        ]
        if len(matches) != 1:
            raise AsahiAdapterError("approved existing install changed")

        stub_index = next(
            index
            for index, part in enumerate(self.installer.parts)
            if not part.free and part.name == plan.source_identifier
        )
        members = self.installer.parts[stub_index : stub_index + 4]
        observed = omarchy_planner.replace_identity_digest(
            members,
            os_label,
            next(
                getattr(os_info, "vgid", None)
                for os_info in members[0].os
                if getattr(os_info, "stub", False)
                and getattr(os_info, "label", None) == os_label
            ),
        )
        if observed != plan.candidate_identity_digest:
            raise AsahiAdapterError("approved existing install changed")

        container = getattr(members[0], "container", None) or {}
        reference = container.get("ContainerReference")
        if not isinstance(reference, str) or not reference:
            raise AsahiAdapterError("existing stub container is unreadable")
        # Delete the stub first: a rejected deleteContainer must leave its
        # ESP and Linux partitions intact. Disk deletion is not atomic; the
        # outer mutation journal refuses automatic replay after interruption.
        # deleteContainer may free the store or replace it with an HFS identity.
        self.installer.dutil.action(
            "apfs", "deleteContainer", reference, verbose=True
        )
        self._refresh_parts()
        stub = members[0]
        remaining = [part for part in self.installer.parts
                     if not part.free and part.offset < stub.offset + stub.size
                     and part.offset + part.size > stub.offset]
        if remaining:
            if (len(remaining) != 1 or remaining[0].offset != stub.offset
                    or remaining[0].size != stub.size
                    or remaining[0].type not in ("Apple_HFS", "Apple_HFSX")
                    or remaining[0].os or not remaining[0].uuid):
                raise AsahiAdapterError("deleted stub left an unexpected partition")
            self.installer.dutil.action(
                "eraseVolume", "free", "none", remaining[0].uuid, verbose=True
            )
        for member in reversed(members[1:]):
            self.installer.dutil.action(
                "eraseVolume", "free", "none", member.uuid, verbose=True
            )
        self._refresh_parts()
        freed = self._find_free_extent(plan)
        return json.dumps(
            {
                "plan_digest": plan.plan_digest,
                "removed": [
                    {
                        "name": member.name,
                        "offset_bytes": member.offset,
                        "size_bytes": member.size,
                        "type": member.type,
                        "uuid": member.uuid,
                    }
                    for member in members
                ],
                "free_offset_bytes": freed.offset,
                "free_size_bytes": freed.size,
            },
            sort_keys=True,
            separators=(",", ":"),
        ).encode("utf-8")

    _CANONICAL_UUID_PATTERN = re.compile(
        r"^[0-9A-Fa-f]{8}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{12}$"
    )

    def _partition_snapshot(self):
        rows = []
        for part in self.installer.parts:
            container = getattr(part, "container", None)
            if isinstance(container, dict):
                raw_uuid = container.get("APFSContainerUUID")
                container_uuid = (
                    raw_uuid.strip().upper()
                    if isinstance(raw_uuid, str)
                    and self._CANONICAL_UUID_PATTERN.fullmatch(raw_uuid.strip())
                    else None
                )
                capacity_ceiling = container.get("CapacityCeiling")
            else:
                container_uuid = None
                capacity_ceiling = None
            raw_part_uuid = getattr(part, "uuid", None)
            part_uuid = (
                raw_part_uuid.strip().upper()
                if isinstance(raw_part_uuid, str) and raw_part_uuid.strip()
                else None
            )
            rows.append(
                (
                    part.name,
                    bool(part.free),
                    part.type,
                    part.offset,
                    part.size,
                    part_uuid,
                    container_uuid,
                    capacity_ceiling,
                )
            )
        return tuple(rows)

    def _check_cur_os_may_mutate_preboot(self):
        """Return True when upstream Installer.check_cur_os() might run updatePreboot."""
        cur_os = getattr(self.installer, "cur_os", None)
        if cur_os is None:
            return False
        admin_users = getattr(cur_os, "admin_users", None)
        if not admin_users or admin_users == ["_mbsetupuser"]:
            return True
        sysinfo = getattr(self.installer, "sysinfo", None)
        boot_mode = getattr(sysinfo, "boot_mode", None)
        login_user = getattr(sysinfo, "login_user", None)
        if boot_mode == "macOS":
            return login_user not in admin_users
        return boot_mode is None

    def consume_clean_abort(self, stage_name, plan):
        """Return True once if `stage_name` aborted before any mutating diskutil call."""
        matched = self._clean_abort == (stage_name, plan.plan_digest)
        self._clean_abort = None
        return matched

    def _verify_container_capacity(self, part):
        container = getattr(part, "container", None)
        if not isinstance(container, dict):
            raise _GeometryConflictError(
                "approved APFS container capacity is unavailable"
            )
        raw_uuid = container.get("APFSContainerUUID")
        if (
            not isinstance(raw_uuid, str)
            or self._CANONICAL_UUID_PATTERN.fullmatch(raw_uuid.strip()) is None
        ):
            raise _GeometryConflictError(
                "approved APFS container UUID is unavailable"
            )
        ceiling = container.get("CapacityCeiling")
        if type(ceiling) is not int or ceiling != part.size:
            raise _GeometryConflictError(
                "approved APFS container capacity does not match partition size"
            )

    def _verify_apfs_containers_consistent(self):
        for part in self.installer.parts:
            if not part.free and part.type == "Apple_APFS":
                self._verify_container_capacity(part)

    def _verify_live_resize_limits(self, source, new_size):
        """Check read-only APFS resize limits before invoking resizeContainer."""
        get_limits = getattr(self.installer.dutil, "get_resize_limits", None)
        if not callable(get_limits):
            raise AsahiAdapterError("approved APFS resize limits are unavailable")
        limits = get_limits(source.name)
        if not isinstance(limits, dict):
            raise AsahiAdapterError("approved APFS resize limits are unavailable")
        current_size = limits.get("CurrentSize")
        if current_size is not None and (
            type(current_size) is not int or current_size != source.size
        ):
            raise _GeometryConflictError("approved APFS container size changed")
        container_current = limits.get("ContainerCurrentSize")
        if container_current is not None and (
            type(container_current) is not int or container_current != source.size
        ):
            raise _GeometryConflictError(
                "approved APFS container capacity does not match partition size"
            )
        min_preferred = limits.get("MinimumSizePreferred")
        if type(min_preferred) is not int or not (0 < min_preferred <= source.size):
            raise AsahiAdapterError("approved APFS resize limits are unavailable")
        required_min = min_preferred
        min_no_guard = limits.get("MinimumSizeNoGuard")
        if min_no_guard is not None:
            if type(min_no_guard) is not int or not (0 < min_no_guard <= source.size):
                raise AsahiAdapterError(
                    "approved APFS resize limits are unavailable"
                )
            if min_no_guard > required_min:
                required_min = min_no_guard
        if new_size < required_min:
            raise AsahiAdapterError(
                "resize would cross the approved minimum"
            )

    def preflight_stage(self, stage_name, plan):
        """Run strictly read-only stage validation before the journal records intent."""
        if stage_name != "prepare_target":
            return
        self._require_preflight()
        self._prepared_target_preflight = None
        # Do NOT call installer.check_cur_os() here: upstream main.py can run
        # `diskutil apfs updatePreboot` inside check_cur_os(), which mutates
        # Preboot before apfs_preparation_started is recorded. Only perform the
        # read-only primary-OS presence check before intent.
        if getattr(self.installer, "cur_os", None) is None:
            raise AsahiAdapterError("unable to determine primary macOS")
        self._refresh_parts()
        self._verify_apfs_containers_consistent()
        if plan.candidate_kind == "resize":
            source = self._find_partition(
                name=plan.source_identifier,
                free=False,
            )
            self._verify_container_capacity(source)
            if source.offset + source.size - plan.length_bytes != plan.offset_bytes:
                raise AsahiAdapterError("approved source geometry changed")
            new_size = source.size - plan.length_bytes
            if new_size < plan.minimum_container_bytes:
                raise AsahiAdapterError(
                    "resize would cross the approved minimum"
                )
            self._verify_live_resize_limits(source, new_size)
        else:
            self._find_free_extent(plan)
        snapshot = self._partition_snapshot()
        self._prepared_target_preflight = (plan.plan_digest, snapshot)

    def prepare_target(self, plan):
        self._require_preflight()
        self._clean_abort = None
        preflight_snapshot = self._prepared_target_preflight
        self._prepared_target_preflight = None
        preboot_may_mutate = self._check_cur_os_may_mutate_preboot()
        mutation_attempted = False
        try:
            self.installer.check_cur_os()
            # Always re-read live partition geometry and APFS container ceilings
            # after check_cur_os() and immediately before any disk mutation.
            self._refresh_parts()
            if (
                preflight_snapshot is not None
                and preflight_snapshot[0] == plan.plan_digest
                and self._partition_snapshot() != preflight_snapshot[1]
            ):
                raise _GeometryConflictError("approved disk layout changed before mutation")
            self._verify_apfs_containers_consistent()
            if plan.candidate_kind == "resize":
                source = self._find_partition(
                    name=plan.source_identifier,
                    free=False,
                )
                self._verify_container_capacity(source)
                if source.offset + source.size - plan.length_bytes != plan.offset_bytes:
                    raise _GeometryConflictError("approved source geometry changed")
                new_size = source.size - plan.length_bytes
                if new_size < plan.minimum_container_bytes:
                    raise AsahiAdapterError(
                        "resize would cross the approved minimum"
                    )
                self._verify_live_resize_limits(source, new_size)
                # Once resizeContainer starts, diskutil can exit non-zero after
                # mutating APFS internals even when partition geometry still
                # looks unchanged, so every post-start failure must fail closed.
                mutation_attempted = True
                self.installer.dutil.resizeContainer(source.name, new_size)
                self._refresh_parts()
            free = self._find_free_extent(plan)
            mutation_attempted = True
            target_part = self.installer.dutil.addPartition(
                free.name,
                "apfs",
                self.osins.name,
                self.stub_size,
            )
            self._verify_prepared_target(target_part, plan, previous_name=free.name)
            self.target_part = target_part
            self.installer.part = self.target_part
            return self._target_evidence(plan)
        except Exception as exc:
            if (
                not isinstance(exc, _GeometryConflictError)
                and plan.candidate_kind != "replace"
                and not preboot_may_mutate
                and not mutation_attempted
                and preflight_snapshot is not None
                and preflight_snapshot[0] == plan.plan_digest
            ):
                try:
                    self._refresh_parts()
                    self._verify_apfs_containers_consistent()
                    if self._partition_snapshot() == preflight_snapshot[1]:
                        self._clean_abort = ("prepare_target", plan.plan_digest)
                except Exception:
                    pass
            raise

    def install_stub_and_esp(self, plan):
        self._require_preflight()
        if self.target_part is None:
            self._refresh_parts()
            self.target_part = self._find_prepared_target(plan)
            self.installer.part = self.target_part

        self.installer.ins.prepare_volume(self.target_part)
        self.installer.ins.check_volume()
        self.installer.ins.install_files(self.installer.cur_os)
        os_size = plan.length_bytes - self.stub_size
        self.osins.partition_disk(self.target_part.name, os_size)
        self._record_partitions(plan)

        firmware_package = None
        if self.osins.needs_firmware:
            os.makedirs("vendorfw", exist_ok=True)
            firmware_package = asahi_firmware.core.FWPackage(
                "vendorfw"
            )
            self.installer.ins.collect_firmware(firmware_package)
            firmware_package.close()
            self.osins.firmware_package = firmware_package

        self.osins.install(self.installer.ins)
        if self.confined is not None:
            install_macho_stage1(
                self.confined,
                self.osins.pkg.read,
                self.osins.efi_part.uuid,
                self.installer.ins.boot_obj_path,
            )
        else:
            install_board_stage1(
                self.installer.sysinfo.device_class,
                self.os_firmware,
                self.osins.pkg.read,
                self.osins.efi_part.uuid,
                self.installer.ins.boot_obj_path,
                self.template.get("next_object", "m1n1/boot.bin"),
                common_allowed=self.common_stage1,
            )
        install_esp_board_layout(
            self.installer.sysinfo.device_class,
            self._esp_members(),
            self.installer.dutil.mount(self.osins.efi_part.name),
            common_allowed=self.common_stage1,
            confined=self.confined,
        )
        # Removal recognises an installation by these ESP records, so write
        # them before any later step can fail, and again once it is complete.
        self._record_installation()
        self._clean_esp()
        if self.native_recovery_gui:
            omarchy_recovery.stage(
                self.installer.ins, self.osins.efi_part.uuid,
                self.installer.dutil.mount(self.osins.efi_part.name),
                source_os=self.installer.cur_os,
                app_source=self.recovery_app if self.use_helper_recovery else None,
                manifest_path=self.recovery_manifest if self.use_helper_recovery else None,
                requirement=self.recovery_requirement if self.use_helper_recovery else None,
                authorized_owner=self.authorized_owner if self.use_helper_recovery else None,
                expected_bootstrap=self.source_bootstrap if self.use_helper_recovery else None,
                boot_mode="macho" if self.confined is not None else "raw",
            )
        self._record_installation(log_only=True)
        self._clean_esp()
        return self._installed_evidence(plan)

    def bind_receipts(self, store):
        self.store_receipt = store

    def _record_partitions(self, plan):
        """Name every partition this install made, before writing into any.

        Removal proves an install that stopped before its ESP records
        existed by these exact identities, read from the helper's journal.
        """
        if self.store_receipt is None:
            return
        parts = [self.target_part, *self.osins.part_info]
        receipt = {
            "plan_digest": plan.plan_digest,
            "partitions": [
                {
                    "uuid": str(part.uuid).upper(),
                    "offset_bytes": part.offset,
                    "size_bytes": part.size,
                }
                for part in parts
            ],
        }
        self.store_receipt(
            "partitions",
            json.dumps(receipt, sort_keys=True, separators=(",", ":")).encode("utf-8"),
        )

    def _record_installation(self, log_only=False):
        """Write the ESP records, each replaced whole, never left truncated."""
        for target in self.osins.idata_targets:
            if not log_only:
                staging = os.path.join(target, ".omarchy-records")
                shutil.rmtree(staging, ignore_errors=True)
                os.mkdir(staging)
                self.installer.ins.collect_installer_data(staging)
                for name in sorted(os.listdir(staging)):
                    if not name.startswith("._"):
                        os.replace(os.path.join(staging, name), os.path.join(target, name))
                shutil.rmtree(staging)
            log = os.path.join(target, "installer.log")
            shutil.copy("installer.log", log + ".new")
            os.replace(log + ".new", log)

    def _clean_esp(self):
        omarchy_recovery.remove_appledouble_sidecars(
            self.installer.dutil.mount(self.osins.efi_part.name)
        )

    def validate_installed_checkpoint(
        self,
        plan,
        target_evidence,
        installed_evidence,
    ):
        """Re-read the exact completed stage-one state without mutation."""
        self._require_preflight()
        target = self._parse_checkpoint_evidence(
            target_evidence,
            {
                "plan_digest",
                "partition_identifier",
                "offset_bytes",
                "size_bytes",
                "uuid",
            },
        )
        installed = self._parse_checkpoint_evidence(
            installed_evidence,
            {
                "plan_digest",
                "apfs_vgid",
                "system_volume",
                "efi_partition",
                "startup_volume_icon",
                "populated_partitions",
            },
        )
        if (
            target["plan_digest"] != plan.plan_digest
            or installed["plan_digest"] != plan.plan_digest
        ):
            raise AsahiAdapterError("installed checkpoint plan changed")

        self._refresh_parts()
        self.target_part = self._find_prepared_target(plan)
        self.installer.part = self.target_part
        if self._target_evidence(plan) != target_evidence:
            raise AsahiAdapterError("prepared target identity changed")

        recorded = installed["populated_partitions"]
        if (
            not isinstance(recorded, list)
            or len(recorded) != len(self.template["partitions"])
        ):
            raise AsahiAdapterError("installed partition count changed")
        expected_keys = {
            "name",
            "partition_identifier",
            "partition_uuid",
            "partition_size_bytes",
            "population",
            "installed_bytes",
            "verification",
            "content_sha256",
        }
        identifiers = []
        for item, partition in zip(
            recorded,
            self.template["partitions"],
            strict=True,
        ):
            if not isinstance(item, dict) or set(item) != expected_keys:
                raise AsahiAdapterError(
                    "installed checkpoint shape changed"
                )
            expected_population = partition.get("image") or partition.get(
                "source"
            )
            if (
                item["name"] != partition["name"]
                or item["population"] != expected_population
            ):
                raise AsahiAdapterError(
                    "installed checkpoint metadata changed"
                )
            identifiers.append(item["partition_identifier"])

        extent_end = plan.offset_bytes + plan.length_bytes
        physical = [
            part
            for part in self.installer.parts
            if not part.free
            and part.offset >= self.target_part.offset + self.target_part.size
            and part.offset < extent_end
        ]
        physical.sort(key=lambda part: part.offset)
        if [part.name for part in physical] != identifiers:
            raise AsahiAdapterError("installed partition identity changed")

        for item, part in zip(recorded, physical, strict=True):
            if (
                not isinstance(part.uuid, str)
                or part.uuid.lower() != item["partition_uuid"]
                or part.size != item["partition_size_bytes"]
                or part.offset + part.size > extent_end
            ):
                raise AsahiAdapterError(
                    "installed partition identity changed"
                )

        self.osins.part_info = physical
        self.osins.efi_part = next(
            (
                part
                for partition, part in zip(
                    self.template["partitions"],
                    physical,
                    strict=True,
                )
                if partition["type"] == "EFI"
            ),
            None,
        )
        self.installer.ins.check_volume(self.target_part)
        if self._installed_evidence(plan, recorded=recorded) != installed_evidence:
            raise AsahiAdapterError("installed content checkpoint changed")

    def prepare_recovery_handoff(self, plan):
        self._require_preflight()
        owner = os.environ.get("OMARCHY_MACHINE_OWNER", "")
        if MACHINE_OWNER_PATTERN.fullmatch(owner) is None:
            raise AsahiAdapterError("machine owner is unavailable")

        password_input = sys.stdin.buffer.read(MAXIMUM_PASSWORD_BYTES + 2)
        if not password_input.endswith(b"\n"):
            raise AsahiAdapterError("machine owner password is unavailable")
        password = password_input[:-1]
        if (
            not password
            or len(password) > MAXIMUM_PASSWORD_BYTES
            or b"\x00" in password
            or b"\n" in password
            or b"\r" in password
        ):
            raise AsahiAdapterError("machine owner password is invalid")

        if self.target_part is None:
            self._refresh_parts()
            self.target_part = self._find_prepared_target(plan)
            self.installer.part = self.target_part
        if not hasattr(self.installer.ins, "osi"):
            self.installer.ins.check_volume(self.target_part)

        self.installer.ins.prepare_for_bless()
        try:
            subprocess.run(
                [
                    "/usr/sbin/bless",
                    "--setBoot",
                    "--device",
                    "/dev/" + self.installer.ins.osi.sys_volume,
                    "--user",
                    owner,
                    "--stdinpass",
                ],
                input=password_input,
                check=True,
                stdout=subprocess.DEVNULL,
                stderr=subprocess.DEVNULL,
            )
        except (OSError, subprocess.CalledProcessError) as error:
            raise AsahiAdapterError(
                "Recovery handoff authorization failed"
            ) from error

        verify_default_boot(self.installer.dutil, self.installer.ins.osi.vgid)
        self.installer.ins.prepare_for_step2()
        return json.dumps(
            {
                "plan_digest": plan.plan_digest,
                "outcome": "awaiting_recovery",
            },
            sort_keys=True,
            separators=(",", ":"),
        ).encode("utf-8")

    def _load_metadata(self):
        return load_metadata(self.metadata_path)

    def _parse_checkpoint_evidence(self, evidence, expected_keys):
        try:
            payload = json.loads(evidence)
        except (UnicodeDecodeError, json.JSONDecodeError, TypeError) as error:
            raise AsahiAdapterError(
                "installed checkpoint is invalid"
            ) from error
        if (
            not isinstance(payload, dict)
            or set(payload) != expected_keys
            or json.dumps(
                payload,
                sort_keys=True,
                separators=(",", ":"),
            ).encode("utf-8")
            != evidence
        ):
            raise AsahiAdapterError("installed checkpoint is invalid")
        return payload

    def _verify_prepared_target(self, target_part, plan, *, previous_name):
        minimum = int(self.stub_size * 0.95)
        maximum = int(self.stub_size * 1.05)
        if (
            target_part is None
            or getattr(target_part, "free", False)
            or getattr(target_part, "name", None) in (None, "", previous_name)
            or getattr(target_part, "type", None) != "Apple_APFS"
            or getattr(target_part, "offset", None) != plan.offset_bytes
            or not (minimum <= getattr(target_part, "size", -1) <= maximum)
            or not getattr(target_part, "uuid", None)
        ):
            raise AsahiAdapterError(
                "prepared APFS target partition did not match the approved plan"
            )

    def _refresh_parts(self):
        dutil = self.installer.dutil
        sys_disk = self.installer.sys_disk
        for attempt in range(DISKUTIL_LIST_RETRY_ATTEMPTS + 1):
            dutil.get_info()
            disk_parts = getattr(dutil, "disk_parts", None)
            disks = getattr(dutil, "disks", None)
            missing_parts = isinstance(disk_parts, dict) and sys_disk not in disk_parts
            missing_disk = isinstance(disks, dict) and sys_disk not in disks
            if not missing_parts and not missing_disk:
                break
            if attempt < DISKUTIL_LIST_RETRY_ATTEMPTS:
                logging.warning(
                    "diskutil get_info omitted %r; retrying (%d/%d)...",
                    sys_disk,
                    attempt + 1,
                    DISKUTIL_LIST_RETRY_ATTEMPTS,
                )
                self._sleep(DISKUTIL_LIST_RETRY_DELAY_SECONDS)
            else:
                raise KeyError(sys_disk)
        self.installer.parts = dutil.get_partitions(sys_disk)

    def _find_partition(self, *, name, free):
        matches = [
            part
            for part in self.installer.parts
            if part.name == name and part.free is free
        ]
        if len(matches) != 1:
            raise _GeometryConflictError("approved source partition changed")
        return matches[0]

    def _find_free_extent(self, plan):
        matches = [
            part
            for part in self.installer.parts
            if part.free
            and part.offset == plan.offset_bytes
            and part.size >= plan.length_bytes
        ]
        if len(matches) != 1:
            raise _GeometryConflictError("approved free extent changed")
        return matches[0]

    def _find_prepared_target(self, plan):
        minimum = int(self.stub_size * 0.95)
        maximum = int(self.stub_size * 1.05)
        matches = [
            part
            for part in self.installer.parts
            if not part.free
            and part.offset == plan.offset_bytes
            and minimum <= part.size <= maximum
            and isinstance(part.type, str)
            and "APFS" in part.type
        ]
        if len(matches) != 1:
            raise AsahiAdapterError(
                "prepared APFS target cannot be reconciled"
            )
        return matches[0]

    def _target_evidence(self, plan):
        return json.dumps(
            {
                "plan_digest": plan.plan_digest,
                "partition_identifier": self.target_part.name,
                "offset_bytes": self.target_part.offset,
                "size_bytes": self.target_part.size,
                "uuid": self.target_part.uuid,
            },
            sort_keys=True,
            separators=(",", ":"),
        ).encode("utf-8")

    def _installed_evidence(self, plan, recorded=None):
        osi = self.installer.ins.osi
        startup_volume_icon = self._verify_installed_file(
            self.template["icon"],
            self.installer.ins.icon_path,
        )
        populated_partitions = []
        if len(self.template["partitions"]) != len(self.osins.part_info):
            raise AsahiAdapterError("installed partition count changed")
        for partition, info in zip(
            self.template["partitions"],
            self.osins.part_info,
        ):
            image = partition.get("image")
            source = partition.get("source")
            if image:
                previous = next((item for item in (recorded or [])
                                 if item["population"] == image), None)
                receipt = previous or self.osins.image_receipts.get(image)
                if receipt is None:
                    raise AsahiAdapterError("completed image write receipt missing")
                installed_bytes = self.osins.pkg.getinfo(image).file_size
                if (receipt["partition_identifier"] != info.name
                        or receipt["partition_uuid"] != info.uuid.lower()
                        or receipt["partition_size_bytes"] != info.size
                        or receipt["installed_bytes"] != installed_bytes
                        or installed_bytes <= 0 or installed_bytes > info.size
                        or re.fullmatch(r"[0-9a-f]{64}", receipt["content_sha256"]) is None):
                    raise AsahiAdapterError("installed image receipt changed")
                content_digest = receipt["content_sha256"]
                verification = (previous["verification"] if previous else
                                WRITE_VERIFICATION if image == "root.img"
                                and not self.full_readback else "raw-prefix-sha256")
                if verification not in (WRITE_VERIFICATION, "raw-prefix-sha256"):
                    raise AsahiAdapterError("unknown image verification method")
                # On exceptional Recovery retry, recheck all installed images
                # against their recorded hashes without decompressing source.
                if previous or image != "root.img" or self.full_readback:
                    observed = hash_target(self.raw_partition_opener, info.name,
                                           installed_bytes)
                    if observed != content_digest:
                        raise AsahiAdapterError("installed content does not match payload")
                population = image
            else:
                installed_bytes, content_digest = self._verify_copied_tree(
                    source,
                    info,
                )
                population = source
                verification = "copied-tree-sha256"
            if installed_bytes <= 0:
                raise AsahiAdapterError("installed partition is empty")
            populated_partitions.append(
                {
                    "name": partition["name"],
                    "partition_identifier": info.name,
                    "partition_uuid": info.uuid.lower(),
                    "partition_size_bytes": info.size,
                    "population": population,
                    "installed_bytes": installed_bytes,
                    "verification": verification,
                    "content_sha256": content_digest,
                }
            )
        return json.dumps(
            {
                "plan_digest": plan.plan_digest,
                "apfs_vgid": osi.vgid,
                "system_volume": osi.sys_volume,
                "efi_partition": (
                    self.osins.efi_part.uuid.lower()
                    if self.osins.efi_part is not None
                    else None
                ),
                "startup_volume_icon": startup_volume_icon,
                "populated_partitions": populated_partitions,
            },
            sort_keys=True,
            separators=(",", ":"),
        ).encode("utf-8")

    def _verify_raw_image(self, image, info):
        if (
            PARTITION_PATTERN.fullmatch(info.name) is None
            or not isinstance(info.size, int)
        ):
            raise AsahiAdapterError("installed partition identity changed")
        member = self.osins.pkg.getinfo(image)
        if member.file_size <= 0 or member.file_size > info.size:
            raise AsahiAdapterError("installed image does not fit partition")
        try:
            with self.osins.pkg.open(member) as source:
                with self.raw_partition_opener(info.name) as target:
                    digest = self._matching_stream_digest(
                        source,
                        target,
                        member.file_size,
                    )
        except (OSError, KeyError, zipfile.BadZipFile) as error:
            raise AsahiAdapterError("installed image read-back failed") from error
        return member.file_size, digest

    def _verify_installed_file(self, member_name, target_path):
        try:
            member = self.osins.pkg.getinfo(member_name)
            target_status = os.lstat(target_path)
            if (
                not stat.S_ISREG(target_status.st_mode)
                or stat.S_ISLNK(target_status.st_mode)
                or target_status.st_size != member.file_size
                or member.file_size <= 0
            ):
                raise AsahiAdapterError("installed branding changed")
            flags = os.O_RDONLY
            if hasattr(os, "O_CLOEXEC"):
                flags |= os.O_CLOEXEC
            if hasattr(os, "O_NOFOLLOW"):
                flags |= os.O_NOFOLLOW
            descriptor = os.open(target_path, flags)
            with os.fdopen(descriptor, "rb") as observed, self.osins.pkg.open(
                member
            ) as expected:
                digest = self._matching_stream_digest(
                    expected,
                    observed,
                    member.file_size,
                )
        except (OSError, KeyError, zipfile.BadZipFile) as error:
            raise AsahiAdapterError("installed branding read-back failed") from error
        return {
            "member": member_name,
            "installed_bytes": member.file_size,
            "verification": "stub-file-sha256",
            "content_sha256": digest,
        }

    def _verify_copied_tree(self, source, info):
        if PARTITION_PATTERN.fullmatch(info.name) is None:
            raise AsahiAdapterError("installed partition identity changed")
        try:
            mountpoint = self.installer.dutil.mount(info.name)
            mount_status = os.lstat(mountpoint)
        except OSError as error:
            raise AsahiAdapterError("installed tree read-back failed") from error
        if not stat.S_ISDIR(mount_status.st_mode) or stat.S_ISLNK(
            mount_status.st_mode
        ):
            raise AsahiAdapterError("installed tree mount is unsafe")

        prefix = source.rstrip("/") + "/"
        members = sorted(
            (
                member
                for member in self.osins.pkg.infolist()
                if not member.is_dir()
                and member.filename.startswith(prefix)
            ),
            key=lambda member: member.filename,
        )
        if not members:
            raise AsahiAdapterError("installed tree source is empty")
        # The ESP holds this board's layout of the payload tree, so the
        # install step and every later recheck expect the same files.
        if source == ESP_SOURCE:
            layout = esp_board_layout(
                self.installer.sysinfo.device_class,
                (member.filename for member in members),
                common_allowed=self.common_stage1,
                confined=self.confined,
            )
        else:
            layout = {
                member.filename: member.filename[len(prefix) :] for member in members
            }
        for member in members:
            relative = member.filename[len(prefix) :]
            if relative in layout.values():
                continue
            # A dropped or moved member must leave no copy behind.
            try:
                os.lstat(os.path.join(mountpoint, *PurePosixPath(relative).parts))
            except FileNotFoundError:
                continue
            except OSError as error:
                raise AsahiAdapterError("installed tree read-back failed") from error
            raise AsahiAdapterError("installed tree holds a dropped member")
        members = [member for member in members if member.filename in layout]
        tree_digest = hashlib.sha256()
        installed_bytes = 0
        for member in members:
            relative = layout[member.filename]
            target_path = os.path.join(mountpoint, *PurePosixPath(relative).parts)
            try:
                target_status = os.lstat(target_path)
                if (
                    not stat.S_ISREG(target_status.st_mode)
                    or stat.S_ISLNK(target_status.st_mode)
                    or target_status.st_size != member.file_size
                ):
                    raise AsahiAdapterError(
                        "installed tree member changed"
                    )
                flags = os.O_RDONLY
                if hasattr(os, "O_CLOEXEC"):
                    flags |= os.O_CLOEXEC
                if hasattr(os, "O_NOFOLLOW"):
                    flags |= os.O_NOFOLLOW
                descriptor = os.open(target_path, flags)
                with os.fdopen(descriptor, "rb") as observed, self.osins.pkg.open(
                    member
                ) as expected:
                    member_digest = self._matching_stream_digest(
                        expected,
                        observed,
                        member.file_size,
                    )
            except (OSError, KeyError, zipfile.BadZipFile) as error:
                raise AsahiAdapterError(
                    "installed tree read-back failed"
                ) from error
            encoded_name = member.filename.encode("utf-8")
            tree_digest.update(len(encoded_name).to_bytes(8, "big"))
            tree_digest.update(encoded_name)
            tree_digest.update(bytes.fromhex(member_digest))
            installed_bytes += member.file_size
        return installed_bytes, tree_digest.hexdigest()

    def _matching_stream_digest(self, expected, observed, expected_bytes):
        digest = hashlib.sha256()
        remaining = expected_bytes
        while remaining:
            chunk = expected.read(min(READBACK_CHUNK_BYTES, remaining))
            if not chunk:
                raise AsahiAdapterError("installed content is truncated")
            observed_chunk = bytearray()
            while len(observed_chunk) < len(chunk):
                addition = observed.read(len(chunk) - len(observed_chunk))
                if not addition:
                    raise AsahiAdapterError("installed content is truncated")
                observed_chunk.extend(addition)
            if chunk != observed_chunk:
                raise AsahiAdapterError("installed content differs from payload")
            digest.update(chunk)
            remaining -= len(chunk)
        if expected.read(1):
            raise AsahiAdapterError("payload member size changed")
        return digest.hexdigest()

    @staticmethod
    def _open_raw_partition(name):
        return open("/dev/r" + name, "rb", buffering=0)

    def _validate_full_os_package(self):
        if self.template.get("package") != os.path.basename(
            self.payload_path
        ):
            raise AsahiAdapterError("metadata package does not match payload")
        if (
            self.template.get("boot_object") != "m1n1.bin"
            or self.template.get("next_object") != "m1n1/boot.bin"
        ):
            raise AsahiAdapterError("invalid Omarchy boot chain metadata")
        if self.template.get("icon") != "omarchy-volume.icns":
            raise AsahiAdapterError(
                "invalid Omarchy Startup Options icon metadata"
            )

        partitions = self.template.get("partitions")
        expected = (
            ("EFI", "EFI", "esp", None, False),
            ("Boot", "Linux", None, "boot.img", False),
            ("Root", "Linux", None, "root.img", True),
        )
        if not isinstance(partitions, list) or len(partitions) != len(expected):
            raise AsahiAdapterError("invalid Omarchy full-OS partitions")
        for partition, contract in zip(partitions, expected):
            name, part_type, source, image, expand = contract
            if (
                partition.get("name") != name
                or partition.get("type") != part_type
                or partition.get("source") != source
                or partition.get("image") != image
                or bool(partition.get("expand", False)) is not expand
            ):
                raise AsahiAdapterError("invalid Omarchy full-OS partitions")
        efi = partitions[0]
        if (
            efi.get("format") != "fat"
            or efi.get("copy_firmware") is not True
            or efi.get("copy_installer_data") is not True
        ):
            raise AsahiAdapterError("invalid Omarchy ESP metadata")

        required = {
            "boot.img",
            "root.img",
            "esp/m1n1/boot.bin",
            "esp/EFI/BOOT/BOOTAA64.EFI",
            "omarchy-volume.icns",
        }
        members = {}
        for member in self.osins.pkg.infolist():
            path = PurePosixPath(member.filename)
            file_type = (member.external_attr >> 16) & 0o170000
            if (
                not member.filename
                or "\\" in member.filename
                or path.is_absolute()
                or ".." in path.parts
                or file_type == 0o120000
                or member.filename in members
            ):
                raise AsahiAdapterError("unsafe Omarchy payload member")
            members[member.filename] = member
        if not required.issubset(members):
            raise AsahiAdapterError("incomplete Omarchy full-OS payload")
        recovery_manifest = (
            "esp/" + omarchy_recovery.PAYLOAD_DIRECTORY + "/" + omarchy_recovery.MANIFEST_NAME
        )
        recovery_mode = self.template.get("recovery_gui")
        if recovery_mode not in (None, "omarchy-native-v1"):
            raise AsahiAdapterError("unknown Recovery GUI contract")
        self.native_recovery_gui = self.use_helper_recovery or recovery_mode is not None
        if not self.use_helper_recovery and self.native_recovery_gui:
            try:
                omarchy_recovery.validate_payload(self.osins.pkg)
            except omarchy_recovery.RecoveryError as error:
                raise AsahiAdapterError(str(error)) from error
        for name in required:
            if members[name].file_size <= 0:
                raise AsahiAdapterError("empty Omarchy full-OS payload member")
        for partition in partitions[1:]:
            try:
                capacity = osinstall.psize(partition["size"])
            except (KeyError, TypeError, ValueError) as error:
                raise AsahiAdapterError("invalid Omarchy partition capacity") from error
            if capacity <= 0 or members[partition["image"]].file_size > capacity:
                raise AsahiAdapterError("Omarchy image exceeds partition capacity")
        for name in ("boot.img", "root.img"):
            if members[name].file_size % 4096 != 0:
                raise AsahiAdapterError("Omarchy image size is not 4KiB aligned")

    def _esp_members(self):
        prefix = ESP_SOURCE + "/"
        return [
            member.filename
            for member in self.osins.pkg.infolist()
            if not member.is_dir() and member.filename.startswith(prefix)
        ]

    def _require_preflight(self):
        if not self.preflight_complete:
            raise AsahiAdapterError("adapter preflight is required")


def load_metadata(path):
    flags = os.O_RDONLY
    if hasattr(os, "O_NOFOLLOW"):
        flags |= os.O_NOFOLLOW
    try:
        descriptor = os.open(path, flags)
    except OSError as error:
        raise AsahiAdapterError("metadata is unavailable") from error
    try:
        status = os.fstat(descriptor)
        if (
            not stat.S_ISREG(status.st_mode)
            or status.st_mode & (stat.S_IWGRP | stat.S_IWOTH)
            or status.st_size < 1
            or status.st_size > 65_536
        ):
            raise AsahiAdapterError("metadata is invalid")
        data = os.read(descriptor, status.st_size + 1)
    finally:
        os.close(descriptor)
    if not data or len(data) > 65_536:
        raise AsahiAdapterError("metadata is invalid")
    try:
        metadata = json.loads(data)
    except (UnicodeDecodeError, json.JSONDecodeError) as error:
        raise AsahiAdapterError("metadata is invalid") from error
    if (
        not isinstance(metadata, dict)
        or set(metadata) != {"os_list"}
        or not isinstance(metadata["os_list"], list)
    ):
        raise AsahiAdapterError("metadata is invalid")
    return metadata
