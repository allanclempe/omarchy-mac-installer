#!/bin/bash

set -euo pipefail

if (( BASH_VERSINFO[0] < 5 )); then
  echo "verify-apfs-trapped-space-dmg.sh requires Bash 5 or newer" >&2
  exit 1
fi

capture_dir=""
while (( $# > 0 )); do
  case "$1" in
    --capture-dir)
      if (( $# < 2 )); then
        echo "Missing argument for --capture-dir" >&2
        exit 1
      fi
      capture_dir="$2"
      shift 2
      ;;
    *)
      echo "Usage: $0 [--capture-dir <dir>]" >&2
      exit 1
      ;;
  esac
done

work_dir=$(mktemp -d "${TMPDIR:-/tmp}/omarchy-apfs-dmg-verify.XXXXXX")
image_path="$work_dir/apfs-verify.sparseimage"
image_created=0
verified_attached_disk=""

# Exit codes:
#   0  = hdiutil info confirmed candidate_id is attached to image_path
#   10 = hdiutil info returned a validated inventory and candidate_id is NOT attached
#   anything else (1, 2, ...) = hdiutil info or inventory validation failed (unknown)
disk_matches_image() {
  local candidate_id="$1"
  python3 - "$candidate_id" "$image_path" <<'PY'
import os
import plistlib
import subprocess
import sys

try:
    disk_id = sys.argv[1].removeprefix("/dev/")
    expected_image = os.path.realpath(sys.argv[2])
    info = plistlib.loads(subprocess.check_output(["hdiutil", "info", "-plist"]))
    if not isinstance(info, dict) or "images" not in info or not isinstance(info["images"], list):
        raise SystemExit(2)
    for image in info["images"]:
        if not isinstance(image, dict):
            raise SystemExit(2)
        path = image.get("image-path")
        if path is not None and not isinstance(path, str):
            raise SystemExit(2)
        entities = image.get("system-entities")
        if entities is not None and not isinstance(entities, list):
            raise SystemExit(2)
        if not path or os.path.realpath(path) != expected_image:
            continue
        for entity in entities or []:
            if not isinstance(entity, dict):
                raise SystemExit(2)
            raw_dev = entity.get("dev-entry")
            if raw_dev is not None and not isinstance(raw_dev, str):
                raise SystemExit(2)
            dev = (raw_dev or "").removeprefix("/dev/")
            if dev == disk_id:
                raise SystemExit(0)
    raise SystemExit(10)
except SystemExit:
    raise
except Exception:
    raise SystemExit(2)
PY
}

# Exit codes:
#   0  = hdiutil info confirmed image_path still has at least one attachment
#   10 = hdiutil info returned a validated inventory and image_path has NO attachment
#   anything else (1, 2, ...) = hdiutil info or inventory validation failed (unknown)
image_has_attachment() {
  python3 - "$image_path" <<'PY'
import os
import plistlib
import subprocess
import sys

try:
    expected_image = os.path.realpath(sys.argv[1])
    info = plistlib.loads(subprocess.check_output(["hdiutil", "info", "-plist"]))
    if not isinstance(info, dict) or "images" not in info or not isinstance(info["images"], list):
        raise SystemExit(2)
    for image in info["images"]:
        if not isinstance(image, dict):
            raise SystemExit(2)
        path = image.get("image-path")
        if path is not None and not isinstance(path, str):
            raise SystemExit(2)
        if path and os.path.realpath(path) == expected_image:
            raise SystemExit(0)
    raise SystemExit(10)
except SystemExit:
    raise
except Exception:
    raise SystemExit(2)
PY
}

cleanup_finished=0

cleanup() {
  if (( cleanup_finished == 1 )); then
    return 0
  fi
  local detach_ok=1
  if [[ -n "$verified_attached_disk" ]]; then
    local match_rc=0
    set +e
    disk_matches_image "$verified_attached_disk" >/dev/null 2>&1
    match_rc=$?
    set -e
    if (( match_rc == 0 )); then
      if ! hdiutil detach -force "$verified_attached_disk" >/dev/null 2>&1; then
        detach_ok=0
        echo "Warning: failed to detach $verified_attached_disk; preserving $work_dir" >&2
      fi
    elif (( match_rc != 10 )); then
      detach_ok=0
      echo "Warning: could not verify attachment of $verified_attached_disk (rc=$match_rc); preserving $work_dir" >&2
    fi
  fi
  if (( detach_ok == 1 && image_created == 1 )); then
    local attached_rc=0
    set +e
    image_has_attachment >/dev/null 2>&1
    attached_rc=$?
    set -e
    if (( attached_rc != 10 )); then
      detach_ok=0
      echo "Warning: could not confirm $image_path is detached (rc=$attached_rc); preserving $work_dir" >&2
    fi
  fi
  if (( detach_ok == 1 )); then
    rm -rf -- "$work_dir"
    verified_attached_disk=""
    cleanup_finished=1
    return 0
  fi
  return 1
}
trap 'cleanup || true' EXIT

echo "== T-DMG-1: Creating 4 GiB disposable GPT sparse image =="
image_created=1
hdiutil create -size 4g -type SPARSE -layout GPTSPUD "$image_path"
candidate_disk=$(hdiutil attach -nomount -nobrowse "$image_path" | awk 'NR==1 {print $1}')

if [[ -z "$candidate_disk" || "$candidate_disk" == "/dev/disk0" || "$candidate_disk" == "disk0" ]]; then
  echo "Refusing unsafe disk identifier: ${candidate_disk:-<empty>}" >&2
  exit 1
fi

disk_id="${candidate_disk#/dev/}"

# Verify the attached device is strictly our disposable virtual disk image
# BEFORE arming detach cleanup or issuing any partition/resize command.
python3 - "$disk_id" "$image_path" <<'PY'
import os
import plistlib
import subprocess
import sys

disk_id = sys.argv[1]
expected_image = os.path.realpath(sys.argv[2])
raw = subprocess.check_output(["diskutil", "info", "-plist", disk_id])
info = plistlib.loads(raw)
if info.get("Internal", True) is True:
    raise SystemExit(f"Refusing internal disk {disk_id}")
if info.get("VirtualOrPhysical") != "Virtual":
    raise SystemExit(f"Refusing non-virtual disk {disk_id}: {info.get('VirtualOrPhysical')}")
if info.get("BusProtocol") != "Disk Image":
    raise SystemExit(f"Refusing non-Disk-Image bus for {disk_id}: {info.get('BusProtocol')}")
hdi = plistlib.loads(subprocess.check_output(["hdiutil", "info", "-plist"]))
matched = False
for image in hdi.get("images", []):
    path = image.get("image-path")
    if not path or os.path.realpath(path) != expected_image:
        continue
    for entity in image.get("system-entities", []):
        dev = (entity.get("dev-entry") or "").removeprefix("/dev/")
        if dev == disk_id:
            matched = True
            break
if not matched:
    raise SystemExit(f"Refusing disk {disk_id}: hdiutil info does not map it to {expected_image}")
print(f"Verified virtual disk image: {disk_id} ({info.get('MediaName')}) -> {expected_image}")
PY

verified_attached_disk="$candidate_disk"

require_verified_image_disk() {
  if ! disk_matches_image "$disk_id"; then
    echo "Refusing mutation: $disk_id is no longer mapped to $image_path" >&2
    exit 1
  fi
  if [[ -n "${store_id:-}" ]] && ! disk_matches_image "$store_id"; then
    echo "Refusing mutation: $store_id is no longer mapped to $image_path" >&2
    exit 1
  fi
}

require_verified_mount_point() {
  require_verified_image_disk
  if ! disk_matches_image "$volume_id"; then
    echo "Refusing volume mutation: $volume_id is no longer mapped to $image_path" >&2
    exit 1
  fi
  python3 - "$volume_id" "$mount_point" <<'PY'
import os
import plistlib
import subprocess
import sys

volume_id, expected_mount = sys.argv[1:]
info = plistlib.loads(subprocess.check_output(["diskutil", "info", "-plist", volume_id]))
actual_mount = info.get("MountPoint") or ""
if not actual_mount or os.path.realpath(actual_mount) == "/":
    raise SystemExit(f"Refusing unsafe mount point for {volume_id}: {actual_mount!r}")
if os.path.realpath(actual_mount) != os.path.realpath(expected_mount):
    raise SystemExit(
        f"Refusing mount point mismatch for {volume_id}: actual={actual_mount!r} expected={expected_mount!r}"
    )
PY
}

require_verified_image_disk
echo "Partitioning $disk_id into [APFS ~3.5 GiB, HFS+ guard ~256 MiB]..."
diskutil partitionDisk "$disk_id" GPT APFS "OmarchyDmgMacOS" 3584m HFS+ "OmarchyDmgGuard" 0b >/dev/null

# Discover physical store, APFS container, and mounted volume.
read -r store_id container_id volume_id mount_point < <(
  python3 - "$disk_id" <<'PY'
import plistlib
import subprocess
import sys

disk_id = sys.argv[1]
apfs = plistlib.loads(subprocess.check_output(["diskutil", "apfs", "list", "-plist"]))
for container in apfs.get("Containers", []):
    stores = container.get("PhysicalStores", [])
    for store in stores:
        sid = store.get("DeviceIdentifier", "")
        if sid.startswith(f"{disk_id}s"):
            cid = container["ContainerReference"]
            volumes = container.get("Volumes", [])
            vid = volumes[0]["DeviceIdentifier"]
            info = plistlib.loads(subprocess.check_output(["diskutil", "info", "-plist", vid]))
            mp = info.get("MountPoint", "")
            print(sid, cid, vid, mp)
            raise SystemExit(0)
raise SystemExit(f"Could not find APFS container on {disk_id}")
PY
)

if [[ -z "$store_id" || -z "$container_id" || -z "$volume_id" || -z "$mount_point" ]]; then
  echo "Failed to resolve store/container/volume/mountpoint" >&2
  exit 1
fi

echo "Resolved store=$store_id container=$container_id volume=$volume_id mount=$mount_point"

measure_state() {
  local label="$1"
  local expected_size="${2:-}"
  python3 - "$label" "$store_id" "$container_id" "$volume_id" "$mount_point" "$expected_size" <<'PY'
import os
import plistlib
import subprocess
import sys

label, store_id, container_id, volume_id, mount_point, expected_size = sys.argv[1:]
store_info = plistlib.loads(subprocess.check_output(["diskutil", "info", "-plist", store_id]))
vol_info = plistlib.loads(subprocess.check_output(["diskutil", "info", "-plist", volume_id]))
apfs_info = plistlib.loads(subprocess.check_output(["diskutil", "apfs", "list", "-plist", container_id]))
container = apfs_info["Containers"][0]
st = os.statvfs(mount_point)
statvfs_bytes = st.f_blocks * st.f_frsize

store_size = int(store_info["Size"])
apfs_container_size = int(vol_info.get("APFSContainerSize", -1))
ceiling = int(container["CapacityCeiling"])
free_bytes = int(container["CapacityFree"])
print(
    f"[{label}] store.Size={store_size} CapacityCeiling={ceiling} "
    f"APFSContainerSize={apfs_container_size} statvfs={statvfs_bytes} "
    f"delta(statvfs-ceiling)={statvfs_bytes - ceiling} "
    f"delta(store-ceiling)={store_size - ceiling} free={free_bytes}"
)
if statvfs_bytes != ceiling:
    raise SystemExit(f"[{label}] statvfs ({statvfs_bytes}) != CapacityCeiling ({ceiling})")
if store_size != ceiling:
    raise SystemExit(f"[{label}] store.Size ({store_size}) != CapacityCeiling ({ceiling})")
if expected_size:
    expected = int(expected_size)
    if abs(store_size - expected) > 1_048_576:
        raise SystemExit(f"[{label}] store.Size ({store_size}) drifted from expected ({expected})")
PY
}

echo "== T-DMG-2: Measuring statvfs vs CapacityCeiling across real APFS shrink =="
measure_state "initial"

initial_size=$(
  python3 - "$store_id" <<'PY'
import plistlib, subprocess, sys
print(int(plistlib.loads(subprocess.check_output(["diskutil", "info", "-plist", sys.argv[1]]))["Size"]))
PY
)

shrink_target=$(( (initial_size - 1610612736) / 1048576 * 1048576 ))
echo "Shrinking $store_id to $shrink_target bytes (-1.5 GiB)..."
require_verified_image_disk
diskutil apfs resizeContainer "$store_id" "$shrink_target" >/dev/null
measure_state "after-shrink-1.5GiB" "$shrink_target"

echo "Growing $store_id back to 0 (full partition)..."
require_verified_image_disk
diskutil apfs resizeContainer "$store_id" 0 >/dev/null
measure_state "after-grow-0" "$initial_size"

echo "== T-DMG-3: Exercising 2 GiB / 1 GiB notch geometry & tight-margin error codes =="
notch_2g=$(( (initial_size - 2147483648) / 1048576 * 1048576 ))
notch_1g=$(( (initial_size - 1073741824) / 1048576 * 1048576 ))

echo "Testing spacious notch (P - 2 GiB = $notch_2g) -> grow(0)..."
require_verified_image_disk
diskutil apfs resizeContainer "$store_id" "$notch_2g" >/dev/null
measure_state "spacious-notch-2g" "$notch_2g"
require_verified_image_disk
diskutil apfs resizeContainer "$store_id" 0 >/dev/null
measure_state "spacious-restored-from-2g" "$initial_size"

echo "Testing spacious notch (P - 1 GiB = $notch_1g) -> grow(0)..."
require_verified_image_disk
diskutil apfs resizeContainer "$store_id" "$notch_1g" >/dev/null
measure_state "spacious-notch-1g" "$notch_1g"
require_verified_image_disk
diskutil apfs resizeContainer "$store_id" 0 >/dev/null
measure_state "spacious-restored-from-1g" "$initial_size"

echo "Filling APFS volume with ~2.2 GiB test file to probe tight-margin behavior..."
require_verified_mount_point
python3 - "$mount_point/fill.bin" <<'PY'
import os, sys
path = sys.argv[1]
chunk = os.urandom(1024 * 1024)
flags = os.O_WRONLY | os.O_CREAT | os.O_EXCL | getattr(os, "O_NOFOLLOW", 0)
fd = os.open(path, flags, 0o600)
with os.fdopen(fd, "wb") as f:
    for _ in range(2200):
        f.write(chunk)
    f.flush()
    os.fsync(f.fileno())
PY

require_verified_image_disk
limits_out=$(diskutil apfs resizeContainer "$store_id" limits -plist)
read -r min_no_guard min_preferred < <(
  python3 - "$limits_out" <<'PY'
import plistlib, sys
data = plistlib.loads(sys.argv[1].encode())
print(int(data["MinimumSizeNoGuard"]), int(data["MinimumSizePreferred"]))
PY
)
echo "Tight container MinimumSizeNoGuard=$min_no_guard MinimumSizePreferred=$min_preferred (P=$initial_size, notch_2g=$notch_2g, notch_1g=$notch_1g)"

echo "Probing below-MinimumSizeNoGuard shrink error code (expected APFS space refusal)..."
below_min=$(( (min_no_guard - 419430400) / 1048576 * 1048576 ))
require_verified_image_disk
set +e
below_err=$(diskutil apfs resizeContainer "$store_id" "$below_min" 2>&1)
below_rc=$?
set -e
echo "Below-MinimumSizeNoGuard (target=$below_min) exit=$below_rc output: $(echo "$below_err" | tr '\n' ' ')"
if (( below_rc == 0 )); then
  echo "Unexpectedly succeeded shrinking below MinimumSizeNoGuard" >&2
  exit 1
fi
if ! grep -Eqi -- '-69605|-69519|not enough free space' <<<"$below_err"; then
  echo "Below-MinimumSizeNoGuard failed for an unexpected reason (not APFS space refusal): $below_err" >&2
  exit 1
fi

echo "Probing tight-margin shrink to notch_1g ($notch_1g) -> grow(0)..."
require_verified_image_disk
set +e
tight_out=$(diskutil apfs resizeContainer "$store_id" "$notch_1g" 2>&1)
tight_rc=$?
set -e
echo "Tight notch_1g exit=$tight_rc output: $(echo "$tight_out" | tr '\n' ' ')"
if (( tight_rc == 0 )); then
  measure_state "tight-after-notch-1g" "$notch_1g"
  require_verified_image_disk
  diskutil apfs resizeContainer "$store_id" 0 >/dev/null
  measure_state "tight-restored" "$initial_size"
elif ! grep -Eqi -- '-69605|-69519|not enough free space' <<<"$tight_out"; then
  echo "Tight notch_1g failed for an unexpected reason (not APFS space refusal): $tight_out" >&2
  exit 1
fi

require_verified_mount_point
rm -f -- "$mount_point/fill.bin"
sync

if [[ -n "$capture_dir" ]]; then
  echo "== T-DMG-4: Capturing raw plist snapshots into $capture_dir =="
  require_verified_image_disk
  require_verified_mount_point
  if ! disk_matches_image "$container_id"; then
    echo "Refusing capture: $container_id is no longer mapped to $image_path" >&2
    exit 1
  fi
  mkdir -p "$capture_dir/info"
  diskutil list -plist "$disk_id" > "$capture_dir/list.plist"
  diskutil info -plist "$store_id" > "$capture_dir/info/store.plist"
  diskutil info -plist "$volume_id" > "$capture_dir/info/volume.plist"
  diskutil apfs list -plist "$container_id" > "$capture_dir/apfs-list.plist"
  diskutil apfs listVolumeGroups -plist "$container_id" > "$capture_dir/apfs-volumegroups.plist"
  require_verified_image_disk
  diskutil apfs resizeContainer "$store_id" limits -plist > "$capture_dir/macos-limits.plist"
fi

echo "== T-DMG-5: Verifying IOPMAssertionCreateWithName(NoIdleSleep) via pmset -g assertions =="
python3 - <<'PY'
import ctypes
import subprocess

iokit = ctypes.CDLL("/System/Library/Frameworks/IOKit.framework/IOKit")
cf = ctypes.CDLL("/System/Library/Frameworks/CoreFoundation.framework/CoreFoundation")

cf.CFStringCreateWithCString.argtypes = [ctypes.c_void_p, ctypes.c_char_p, ctypes.c_uint32]
cf.CFStringCreateWithCString.restype = ctypes.c_void_p
cf.CFRelease.argtypes = [ctypes.c_void_p]

iokit.IOPMAssertionCreateWithName.argtypes = [
    ctypes.c_void_p,
    ctypes.c_uint32,
    ctypes.c_void_p,
    ctypes.POINTER(ctypes.c_uint32),
]
iokit.IOPMAssertionCreateWithName.restype = ctypes.c_int32
iokit.IOPMAssertionRelease.argtypes = [ctypes.c_uint32]
iokit.IOPMAssertionRelease.restype = ctypes.c_int32

kCFStringEncodingUTF8 = 0x08000100
kIOPMAssertionLevelOn = 255
reason = "Omarchy DMG verification keep-awake"
atype = cf.CFStringCreateWithCString(None, b"NoIdleSleepAssertion", kCFStringEncodingUTF8)
aname = cf.CFStringCreateWithCString(None, reason.encode(), kCFStringEncodingUTF8)
assertion_id = ctypes.c_uint32(0)

try:
    rc = iokit.IOPMAssertionCreateWithName(atype, kIOPMAssertionLevelOn, aname, ctypes.byref(assertion_id))
    if rc != 0:
        raise SystemExit(f"IOPMAssertionCreateWithName failed: {rc}")
    during = subprocess.check_output(["pmset", "-g", "assertions"], text=True)
    if reason not in during:
        raise SystemExit("Assertion missing from pmset -g assertions while held")
    print(f"Verified NoIdleSleepAssertion visible while held (id={assertion_id.value})")
finally:
    if assertion_id.value != 0:
        iokit.IOPMAssertionRelease(assertion_id)
    cf.CFRelease(atype)
    cf.CFRelease(aname)

after = subprocess.check_output(["pmset", "-g", "assertions"], text=True)
if reason in after:
    raise SystemExit("Assertion still present after release")
print("Verified NoIdleSleepAssertion cleared on release")
PY

cleanup
echo "ALL T-DMG CHECKS PASSED (statvfs==CapacityCeiling, shrink/grow geometry, tight-margin error, IOPMAssertion; real P>C execution requires hardware lab TKT-011)"
