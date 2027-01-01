#!/bin/bash

# The builder's own decisions, without a container: which repositories a
# transaction reads and from where, the order the package set installs in, the
# image-target manifests, the pre-check's refusals and the first-boot contract.

set -euo pipefail

here=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)
# shellcheck source=../bin/build-mac-image
source "$here/bin/build-mac-image"
scratch=$(mktemp -d)
trap 'rm -rf "$scratch"' EXIT
# The builder's own work directory, for what it records.
work=$scratch

builder_fail() {
  echo "build-mac-image: $*" >&2
  exit 1
}

fail() {
  echo "FAIL: $*" >&2
  exit 1
}

pass() {
  echo "ok - $*"
}

cat >"$scratch/inputs" <<'EOF'
omarchy_channel=edge
omarchy_server=https://pkgs.omarchy.org/edge/$arch
omarchy_db_sha256=1111111111111111111111111111111111111111111111111111111111111111
alarm_server=https://ca.us.mirror.archlinuxarm.org/$arch/$repo
alarm_core_db_sha256=3333333333333333333333333333333333333333333333333333333333333333
alarm_extra_db_sha256=4444444444444444444444444444444444444444444444444444444444444444
alarm_alarm_db_sha256=5555555555555555555555555555555555555555555555555555555555555555
alarm_aur_db_sha256=6666666666666666666666666666666666666666666666666666666666666666
EOF
field() {
  sed -n "s/^$1=//p" "$scratch/inputs"
}

# ── repositories ───────────────────────────────────────────────────────────
render_config /repos /cache >"$scratch/pacman.conf"
sections=$(sed -n 's/^\[\(.*\)\]$/\1/p' "$scratch/pacman.conf" | paste -sd' ' -)
[[ $sections == "options omarchy-candidates omarchy core extra alarm aur omarchy-aarch64" ]] ||
  fail "the candidate set is first, then the channel templates' order: $sections"
pass "the candidate set comes first, then [omarchy] and Arch Linux ARM"

files=$(grep -c '^Server = file://' "$scratch/pacman.conf")
((files == 2)) && grep -Fxq 'Server = file:///repos/omarchy-candidates' "$scratch/pacman.conf" &&
  grep -Fxq 'Server = file:///repos/omarchy-aarch64' "$scratch/pacman.conf" ||
  fail "only the candidate set and the empty fork repository are served from disk"
grep -Fxq 'Server = https://pkgs.omarchy.org/edge/$arch' "$scratch/pacman.conf" &&
  grep -Fxq 'Server = https://ca.us.mirror.archlinuxarm.org/$arch/$repo' "$scratch/pacman.conf" ||
  fail "the remote servers are the record's"
pass "only the set and the empty [omarchy-aarch64] come from disk; the rest from the record's servers"

# ── package set ────────────────────────────────────────────────────────────
candidates=$scratch/candidates
mkdir -p "$candidates"
cat >"$candidates/import.json" <<'EOF'
{"packages": [
  {"name": "omarchy", "version": "4.0.0-1", "filename": "omarchy-4.0.0-1-aarch64.pkg.tar.xz", "group": "runtime"},
  {"name": "omarchy-settings", "version": "4.0.0-1", "filename": "s.pkg.tar.xz", "group": "runtime"},
  {"name": "omarchy-mac", "version": "0.1.0-1", "filename": "m.pkg.tar.xz", "group": "runtime"},
  {"name": "omarchy-mac-boot", "version": "20260921-10", "filename": "b.pkg.tar.xz", "group": "runtime"},
  {"name": "linux-aurora", "version": "7.0-1", "filename": "k.pkg.tar.zst", "group": "boot"},
  {"name": "m1n1-aurora", "version": "1.6.1.aurora20-3", "filename": "n.pkg.tar.zst", "group": "boot"},
  {"name": "uboot-aurora", "version": "2026.07-1", "filename": "u.pkg.tar.zst", "group": "boot"},
  {"name": "aurora-audio", "version": "4.1.aurora2-1", "filename": "audio.pkg.tar.zst", "group": "support"},
  {"name": "alsa-ucm-conf-aurora", "version": "10.aurora2-1", "filename": "ucm.pkg.tar.zst", "group": "support"},
  {"name": "speakerguardd", "version": "0.1.0.aurora2-1", "filename": "guard.pkg.tar.zst", "group": "support"},
  {"name": "omarchy-aurora-firmware", "version": "20261014-2", "filename": "fw.pkg.tar.zst", "group": "support"},
  {"name": "mesa-aurora", "version": "26.3-1", "filename": "mesa.pkg.tar.zst", "group": "support"},
  {"name": "vulkan-aurora", "version": "26.3-1", "filename": "vulkan.pkg.tar.zst", "group": "support"},
  {"name": "aurora-bless", "version": "0.4-1", "filename": "bless.pkg.tar.zst", "group": "support"}
]}
EOF
[[ $(qualified uboot-aurora limine gum | paste -sd' ' -) == "omarchy-candidates/uboot-aurora limine gum" ]] ||
  fail "set packages are installed by their repository-qualified name"
pass "a plain uboot-aurora request cannot resolve to another repository: set packages are qualified"

# What omarchy-pkg-defaults composes before the Apple list: base, then aarch64 when the runtime ships it.
mkdir -p "$scratch/runtime/usr/share/omarchy/install"
printf '# Base\nhyprland\nzram-generator\n' >"$scratch/runtime/usr/share/omarchy/install/omarchy-base.packages"
printf 'omarchy-mac\n' >"$scratch/runtime/usr/share/omarchy/install/omarchy-apple-silicon.packages"
(cd "$scratch/runtime" && bsdtar -cJf "$candidates/omarchy-4.0.0-1-aarch64.pkg.tar.xz" usr)
[[ $(runtime_lists | paste -sd' ' -) == "hyprland zram-generator" ]] ||
  fail "a runtime without an aarch64 list composes the base list alone"
printf '# aarch64\nzram-generator\n' >"$scratch/runtime/usr/share/omarchy/install/omarchy-aarch64.packages"
(cd "$scratch/runtime" && bsdtar -cJf "$candidates/omarchy-4.0.0-1-aarch64.pkg.tar.xz" usr)
[[ $(runtime_lists | paste -sd' ' -) == "hyprland zram-generator zram-generator" ]] ||
  fail "the aarch64 additions follow the base list"
pass "the runtime's base list, then its aarch64 additions, as omarchy-pkg-defaults composes them"

# The Apple list by the platform's name (omacom/omarchy e1b0e5e9b), else an older runtime's; never a
# link, which bsdtar reads as empty.
install_dir=$scratch/runtime/usr/share/omarchy/install
apple_layout() {
  rm -f "$install_dir"/omarchy-apple*.packages "$install_dir"/omarchy-aarch64-apple.packages
  while (($#)); do
    if [[ $2 == @* ]]; then
      ln -s "${2#@}" "$install_dir/$1"
    else
      { echo "# Apple"; tr ' ' '\n' <<<"$2"; } >"$install_dir/$1"
    fi
    shift 2
  done
  (cd "$scratch/runtime" && bsdtar -cJf "$candidates/omarchy-4.0.0-1-aarch64.pkg.tar.xz" usr)
}
chosen_apple() {
  (fail() { builder_fail "$@"; }; read_apple_list && echo "${apple_names[*]}")
}
apple_layout omarchy-aarch64-apple.packages 'omarchy-mac omarchy-mac-boot'
[[ $(chosen_apple) == "omarchy-mac omarchy-mac-boot" ]] || fail "an e1b0e5e9b runtime's omarchy-aarch64-apple.packages is the Apple list"
apple_layout omarchy-apple-silicon.packages 'omarchy-mac wf-recorder'
[[ $(chosen_apple) == "omarchy-mac wf-recorder" ]] || fail "a 5397950a2 runtime's omarchy-apple-silicon.packages is the Apple list"
apple_layout omarchy-apple.packages omarchy-mac
[[ $(chosen_apple) == omarchy-mac ]] || fail "an older runtime's omarchy-apple.packages is the Apple list"
apple_layout omarchy-aarch64-apple.packages 'omarchy-mac omarchy-mac-boot' omarchy-apple-silicon.packages 'omarchy-mac wf-recorder'
[[ $(chosen_apple) == "omarchy-mac omarchy-mac-boot" ]] || fail "the platform's name wins over apple-silicon"
apple_layout omarchy-aarch64-apple.packages @omarchy-apple-silicon.packages omarchy-apple-silicon.packages 'omarchy-mac wf-recorder'
[[ $(chosen_apple) == "omarchy-mac wf-recorder" ]] || fail "a link by the platform's name is passed over for the list it names"
apple_layout omarchy-apple-silicon.packages 'omarchy-mac wf-recorder' omarchy-apple.packages omarchy-mac
[[ $(chosen_apple) == "omarchy-mac wf-recorder" ]] || fail "apple-silicon wins over the oldest name when a runtime ships both"
apple_layout omarchy-apple-silicon.packages 'omarchy-mac wf-recorder' omarchy-apple.packages @omarchy-apple-silicon.packages
[[ $(chosen_apple) == "omarchy-mac wf-recorder" ]] || fail "a compatibility link beside the list changes nothing"
apple_layout omarchy-apple.packages omarchy-mac omarchy-apple-silicon.packages @omarchy-apple.packages
[[ $(chosen_apple) == omarchy-mac ]] || fail "a link by upstream's name is passed over for the list it names"
pass "the Apple list is omarchy-aarch64-apple.packages, else omarchy-apple-silicon.packages, else omarchy-apple.packages, never a link"
refused_apple() {
  local output
  if output=$(chosen_apple 2>&1); then
    fail "$2 is refused"
  fi
  [[ $output == "build-mac-image: $1" ]] || fail "$2 is refused with: $1 (got: $output)"
}
apple_layout
refused_apple "the runtime ships no Apple package list (omarchy-aarch64-apple.packages, omarchy-apple-silicon.packages or omarchy-apple.packages)" \
  "a runtime with no Apple list"
apple_layout omarchy-aarch64-apple.packages @omarchy-apple.packages omarchy-apple.packages @omarchy-apple-silicon.packages
refused_apple "the runtime ships no Apple package list (omarchy-aarch64-apple.packages, omarchy-apple-silicon.packages or omarchy-apple.packages)" \
  "a runtime whose only Apple list is a link"
apple_layout omarchy-apple-silicon.packages ''
refused_apple "the runtime's omarchy-apple-silicon.packages names no package" "a runtime whose Apple list names nothing"
rm -f "$candidates/omarchy-4.0.0-1-aarch64.pkg.tar.xz"
pass "a runtime with no Apple list, only a link to one, or an empty one stops the build before anything installs"
grep -A3 '^  prepare_repositories$' "$here/bin/build-mac-image" | grep -Fxq '  read_apple_list' ||
  fail "the build reads the Apple list before it creates the images"
pass "the build reads the Apple list once, before it creates the images"

# The installed pacman configuration, from each runtime layout: e1b0e5e9b's aarch64-apple templates,
# 5397950a2's apple-silicon template with its aarch64 mirror list, and older ones.
installed_config() {
  local layout
  target=$scratch/installed
  rm -rf "$target"
  mkdir -p "$target/etc"
  for layout in "$@"; do
    mkdir -p "$target/${layout%/*}"
    printf '[options]\n# %s\n' "$layout" >"$target/$layout"
  done
  (fail() { builder_fail "$@"; }; write_installed_config) || return
  printf '%s %s\n' "$(sed -n 2p "$target/etc/pacman.conf")" "$(sed -n 2p "$target/etc/pacman.d/mirrorlist")"
}
templates=usr/share/omarchy/default/pacman
e1b0e5e9b=("$templates"/aarch64/{pacman-edge.conf,mirrorlist-edge} "$templates"/aarch64-apple/{pacman-edge.conf,mirrorlist-edge})
r5397950a2=("$templates"/aarch64/{pacman-edge.conf,mirrorlist-edge} "$templates"/apple-silicon/{pacman-edge.conf,mirrorlist-edge})
[[ $(installed_config "${e1b0e5e9b[@]}") == "# $templates/aarch64-apple/pacman-edge.conf # $templates/aarch64-apple/mirrorlist-edge" ]] ||
  fail "an e1b0e5e9b runtime installs its aarch64-apple template and mirror list"
[[ $(installed_config "${e1b0e5e9b[@]}" usr/share/omarchy-mac/pacman/pacman-edge.conf) == \
  "# $templates/aarch64-apple/pacman-edge.conf # $templates/aarch64-apple/mirrorlist-edge" ]] ||
  fail "the runtime's aarch64-apple template wins over omarchy-mac's"
[[ $(installed_config "${r5397950a2[@]}") == "# $templates/apple-silicon/pacman-edge.conf # $templates/aarch64/mirrorlist-edge" ]] ||
  fail "a 5397950a2 runtime installs its apple-silicon template with its aarch64 mirror list"
[[ $(installed_config "${r5397950a2[@]}" usr/share/omarchy-mac/pacman/pacman-edge.conf) == \
  "# usr/share/omarchy-mac/pacman/pacman-edge.conf # $templates/aarch64/mirrorlist-edge" ]] ||
  fail "omarchy-mac's template wins over a 5397950a2 runtime's apple-silicon one"
[[ $(installed_config "$templates"/aarch64/pacman-edge.conf "$templates"/mirrorlist-aarch64) == \
  "# $templates/aarch64/pacman-edge.conf # $templates/mirrorlist-aarch64" ]] ||
  fail "an older runtime installs its aarch64 template and single mirror list"
[[ $(installed_config "$templates"/aarch64-apple/pacman-edge.conf "$templates"/aarch64/mirrorlist-edge) == \
  "# $templates/aarch64-apple/pacman-edge.conf # $templates/aarch64/mirrorlist-edge" ]] ||
  fail "an aarch64-apple template without its own mirror list takes the aarch64 one"
if output=$(installed_config "$templates"/aarch64-apple/mirrorlist-edge 2>&1); then
  fail "a runtime with no Apple Silicon template for the channel is refused"
fi
[[ $output == "build-mac-image: the image ships no Apple Silicon pacman configuration for edge" ]] ||
  fail "a runtime with no template is refused with its reason (got: $output)"
unset target
pass "the installed pacman.conf is the runtime's aarch64-apple template with its mirror list, else omarchy-mac's, apple-silicon or aarch64 with the aarch64 list"

runtime_list() {
  case $1 in
    base) printf 'hyprland\nobs-studio\n' ;;
  esac
}
apple_names=(omarchy-mac omarchy-mac-boot)
resolution=good
target_pacman() {
  local name
  if [[ $1 == -Sp && $3 == x ]]; then
    case $4 in
      obs-studio) echo "error: target not found: obs-studio"; return 1 ;;
      broken) echo "error: failed to prepare transaction (could not satisfy dependencies)"; return 1 ;;
    esac
    return
  fi
  printf '%s\n' "$@" >"$scratch/requested"
  for name in omarchy omarchy-settings omarchy-mac omarchy-mac-boot linux-aurora m1n1-aurora uboot-aurora aurora-audio alsa-ucm-conf-aurora speakerguardd omarchy-aurora-firmware mesa-aurora vulkan-aurora aurora-bless; do
    if [[ $resolution == stolen && $name == uboot-aurora ]]; then
      echo "omarchy uboot-aurora 2026.07.aurora1-1"
    else
      echo "omarchy-candidates $name 1-1"
    fi
  done
  [[ $resolution != refused ]] || echo "extra linux-asahi 6.16-1"
  echo "extra hyprland 0.56.2-3"
}
logs=$scratch/logs
mkdir -p "$logs"
(fail() { builder_fail "$@"; }; precheck_transaction) >/dev/null || fail "a set that resolves from itself passes the pre-check"
cp "$candidates/import.json" "$scratch/complete-support.json"
for required_support in aurora-audio alsa-ucm-conf-aurora speakerguardd omarchy-aurora-firmware mesa-aurora vulkan-aurora aurora-bless; do
  jq --arg name "$required_support" '.packages |= map(select(.name != $name))' \
    "$scratch/complete-support.json" >"$candidates/import.json"
  if (fail() { builder_fail "$@"; }; precheck_transaction) >/dev/null 2>&1; then
    fail "Neo image accepted missing $required_support"
  fi
done
cp "$scratch/complete-support.json" "$candidates/import.json"
pass "Neo images reject incomplete support packages before transactions"

(fail() { builder_fail "$@"; }; precheck_transaction; printf '%s\n' "${base_names[@]}" >"$scratch/base"; printf '%s\n' "${unavailable[@]}" >"$scratch/missing") >/dev/null
[[ $(<"$scratch/base") == hyprland && $(<"$scratch/missing") == obs-studio ]] ||
  fail "base names the pinned repositories lack are left out and recorded"
for name in omarchy omarchy-settings omarchy-mac omarchy-mac-boot linux-aurora m1n1-aurora uboot-aurora aurora-audio alsa-ucm-conf-aurora speakerguardd omarchy-aurora-firmware mesa-aurora vulkan-aurora aurora-bless; do
  grep -Fxq "omarchy-candidates/$name" "$scratch/requested" || fail "the pre-check resolves $name by its qualified name"
  ! grep -Fxq "$name" "$scratch/requested" || fail "the pre-check also asks for a plain $name"
done
grep -Fxq hyprland "$scratch/requested" && ! grep -Fxq obs-studio "$scratch/requested" ||
  fail "the pre-check resolves the base names the repositories carry, and only those"
grep -Fxq omarchy-candidates/alsa-ucm-conf-aurora "$scratch/requested" && grep -Fxq omarchy-candidates/aurora-audio "$scratch/requested" ||
  fail "the pre-check resolves the speaker stack's profiles and DSP chain"
pass "the pre-check passes a set that resolves from itself and records base names the repositories lack"
runtime_list() {
  case $1 in
    base) printf 'hyprland\nbroken\n' ;;
  esac
}
if (fail() { builder_fail "$@"; }; precheck_transaction) >/dev/null 2>&1; then
  fail "the pre-check drops a base name that exists but does not resolve"
fi
runtime_list() {
  case $1 in
    base) printf 'hyprland\nobs-studio\n' ;;
  esac
}
for resolution in stolen refused; do
  if (fail() { builder_fail "$@"; }; precheck_transaction) >/dev/null 2>&1; then
    fail "the pre-check accepts a $resolution resolution"
  fi
done
pass "the pre-check refuses a set package resolved elsewhere, a refused package, and a base name that does not resolve"

# ── install order ──────────────────────────────────────────────────────────
source_commit=$(printf 'a%.0s' {1..40})
builder_commit=$(printf 'c%.0s' {1..40})
printf 'candidate_set=apple-test-fixture\ncandidate_source_commit=%s\n' "$source_commit" >>"$scratch/inputs"
jq '. + {candidate_only: true}' "$candidates/import.json" >"$scratch/import.json" && mv "$scratch/import.json" "$candidates/import.json"
export MAC_IMAGE_BUILDER_COMMIT=$builder_commit MAC_IMAGE_BUILDER_CLEAN=false
target=$scratch/target
mkdir -p "$target"
mount_api() { :; }
unmount_api() { :; }
chown() { :; }
pacman() { printf 'omarchy 4.0.0-1\nomarchy-settings 4.0.0-1\nomarchy-mac 0.1.0-1\nomarchy-mac-boot 20260921-10\nlinux-aurora 7.0-1\nm1n1-aurora 1.6.1.aurora20-3\nuboot-aurora 2026.07-1\naurora-audio 4.1.aurora2-1\nalsa-ucm-conf-aurora 10.aurora2-1\nspeakerguardd 0.1.0.aurora2-1\nomarchy-aurora-firmware 20261014-2\nmesa-aurora 26.3-1\nvulkan-aurora 26.3-1\naurora-bless 0.4-1\n'; }
target_pacman() {
  [[ -e $target/var/lib/omarchy/image/target ]] && manifest=yes || manifest=no
  printf '%s manifest=%s\n' "$*" "$manifest" >>"$scratch/transactions"
}
: >"$scratch/transactions"
base_names=(hyprland)
(fail() { builder_fail "$@"; }; install_settings; write_image_target; install_runtime; install_apple_set)
unset -f chown pacman
mapfile -t transactions <"$scratch/transactions"
((${#transactions[@]} == 3)) || fail "three transactions: ${transactions[*]}"
[[ ${transactions[0]} == *" omarchy-candidates/omarchy-settings manifest=no" && ${transactions[0]} != *linux-aurora* ]] ||
  fail "the first transaction is the base and omarchy-settings alone, before the manifest: ${transactions[0]}"
# This fixture is a Neo set: its reviewed Mesa installs with the runtime.
[[ ${transactions[1]} == "-S omarchy-candidates/omarchy hyprland omarchy-candidates/mesa-aurora omarchy-candidates/vulkan-aurora manifest=yes" ]] ||
  fail "the runtime comes next, after the manifest: ${transactions[1]}"
for name in omarchy-mac omarchy-mac-boot linux-aurora m1n1-aurora uboot-aurora; do
  [[ " ${transactions[2]} " == *" omarchy-candidates/$name "* ]] || fail "the Apple set installs $name by its qualified name"
done
[[ " ${transactions[2]} " == *" omarchy-candidates/alsa-ucm-conf-aurora omarchy-candidates/aurora-audio "* ]] ||
  fail "the Apple set installs canonical Aurora profiles and audio: ${transactions[2]}"
pass "omarchy-settings installs alone, then the manifest, the runtime and the Apple set, set packages by qualified name"
pass "the Apple set carries the speaker stack's model profiles and DSP chain"

expected_target="format=1
platform=apple-silicon
candidate_set=apple-test-fixture
candidate_source_commit=$source_commit
builder_commit=$builder_commit
builder_tree_clean=false
image_profile=test"
[[ $(<"$target/var/lib/omarchy/image/target") == "$expected_target" ]] ||
  fail "the image-target manifest names the platform, then the set, the builder and the profile" \
    "$(<"$target/var/lib/omarchy/image/target")"
[[ $(stat -c %a "$target/var/lib/omarchy/image/target" 2>/dev/null || stat -f %Lp "$target/var/lib/omarchy/image/target") == 644 ]] ||
  fail "the image-target manifest is mode 0644"
[[ ! -e $target/var/lib/omarchy/image-target ]] || fail "only the one manifest path is written"
pass "the image-target manifest names apple-silicon, mode 0644, at /var/lib/omarchy/image/target"
pass "the image-target manifest records the candidate set, its source commit, the builder commit and tree state, and the test profile"

image_profile_of() {
  (profile=$1; jq "$2" "$candidates/import.json" >"$scratch/import.json.new" &&
    cp "$candidates/import.json" "$scratch/import.json.keep" && mv "$scratch/import.json.new" "$candidates/import.json" &&
    image_profile; mv "$scratch/import.json.keep" "$candidates/import.json")
}
[[ $(image_profile_of lab .) == lab && $(image_profile_of release .) == test &&
  $(image_profile_of release '. + {candidate_only: false}') == release ]] ||
  fail "the image profile is lab for a lab image, else test for a candidate-only set, else release"
pass "the image profile is lab for a lab image, else test for a candidate-only set, else release"

mv "$candidates/import.json" "$scratch/import.json.keep"
if (chown() { :; }; fail() { builder_fail "$@"; }; write_image_target) >/dev/null 2>&1; then
  fail "the image-target manifest is refused when the candidate set cannot be read"
fi
mv "$scratch/import.json.keep" "$candidates/import.json"
pass "the image-target manifest is refused when the candidate set cannot be read"

for unset_variable in MAC_IMAGE_BUILDER_COMMIT MAC_IMAGE_BUILDER_CLEAN; do
  if (unset "$unset_variable"; chown() { :; }; fail() { builder_fail "$@"; }; write_image_target) >/dev/null 2>&1; then
    fail "the image-target manifest is refused without $unset_variable"
  fi
done
pass "the image-target manifest is not written without the builder commit and tree state"

# ── build identity ─────────────────────────────────────────────────────────
printf 'omarchy|4.0.0-1|omarchy-candidates|omarchy-4.0.0-1-aarch64.pkg.tar.xz|%s\nglibc|2.43-1|core|glibc-2.43-1-aarch64.pkg.tar.xz|%s\n' \
  "$(printf '3%.0s' {1..64})" "$(printf '5%.0s' {1..64})" >"$scratch/packages"
digest=$(package_set_sha256)
[[ $digest =~ ^[0-9a-f]{64}$ ]] || fail "the package set digest is 64 hex digits: $digest"
before=$(<"$target/var/lib/omarchy/image/target")
(fail() { builder_fail "$@"; }; write_build_identity; printf '%s\n' "$built" >"$scratch/built")
recorded_built=$(<"$scratch/built")
[[ $recorded_built =~ ^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}Z$ ]] ||
  fail "the build time is UTC, YYYY-MM-DDTHH:MM:SSZ: $recorded_built"
[[ $(<"$target/var/lib/omarchy/image/target") == "$before"$'\n'"package_set_sha256=$digest"$'\n'"built=$recorded_built" ]] ||
  fail "the build identity follows the manifest's other lines, unchanged" "$(<"$target/var/lib/omarchy/image/target")"
[[ $(stat -c %a "$target/var/lib/omarchy/image/target" 2>/dev/null || stat -f %Lp "$target/var/lib/omarchy/image/target") == 644 ]] ||
  fail "the image-target manifest stays mode 0644"
pass "the image-target manifest records the build's package set digest and UTC build time after its other lines"

if (fail() { builder_fail "$@"; }; write_build_identity) >/dev/null 2>&1; then
  fail "the build identity is refused when the manifest already records one"
fi
pass "the build identity is written once"

cp "$target/var/lib/omarchy/image/target" "$scratch/target.keep"
printf '%s\n' "$before" >"$target/var/lib/omarchy/image/target"
for bad_date in '2026-09-28 03:04:05' '2026-09-28T03:04:05+10:00' $'2026-09-28T03:04:05Z\nsecret=x' ''; do
  if (date() { printf '%s\n' "$bad_date"; }; fail() { builder_fail "$@"; }; write_build_identity) >/dev/null 2>&1; then
    fail "a malformed build time is refused: $bad_date"
  fi
  [[ $(<"$target/var/lib/omarchy/image/target") == "$before" ]] || fail "a refused build identity leaves the manifest unchanged"
done
if (package_set_sha256() { echo "not-a-digest"; }; fail() { builder_fail "$@"; }; write_build_identity) >/dev/null 2>&1; then
  fail "a malformed package set digest is refused"
fi
[[ $(<"$target/var/lib/omarchy/image/target") == "$before" ]] || fail "a refused build identity leaves the manifest unchanged"
rm "$target/var/lib/omarchy/image/target"
if (fail() { builder_fail "$@"; }; write_build_identity) >/dev/null 2>&1; then
  fail "the build identity is refused without a manifest"
fi
mv "$scratch/target.keep" "$target/var/lib/omarchy/image/target"
pass "the build identity is refused when malformed or when there is no manifest, and never half-written"

mkdir -p "$scratch/final"
: >"$scratch/final/root.img"
image_record() {
  (lane=edge hardware_setup=build test_image_pin="" profile=release
    sha256_of() { printf '%064d\n' 0; }
    fail() { builder_fail "$@"; }
    "$@")
}
(fail() { builder_fail "$@"; }; package_set_digest="" built=""
  [[ -e $target/var/lib/omarchy/image/target ]] || fail "the manifest is still there"
  sed -i.bak '/^package_set_sha256=/d; /^built=/d' "$target/var/lib/omarchy/image/target"
  rm -f "$target/var/lib/omarchy/image/target.bak"
  write_build_identity
  package_set_sha256() { echo recomputed; }
  image_record write_image >"$scratch/IMAGE")
manifest_identity=$(grep -E '^(package_set_sha256|built)=' "$target/var/lib/omarchy/image/target")
image_identity=$(grep -E '^(package_set_sha256|built)=' "$scratch/IMAGE")
[[ $image_identity == "$manifest_identity" && $(grep -c '^built=' "$scratch/IMAGE") == 1 ]] ||
  fail "IMAGE records the manifest's package set digest and build time" "$image_identity" "$manifest_identity"
pass "IMAGE records the package set digest and build time the manifest recorded, computed once"

for writer in write_image write_provenance; do
  if (package_set_digest="" built=""; image_record "$writer" z.zip) >/dev/null 2>&1; then
    fail "$writer is refused before the build recorded its identity"
  fi
done
pass "IMAGE and PROVENANCE are not written before the build recorded its identity"

# ── first boot ─────────────────────────────────────────────────────────────
make_first_boot() {
  rm -rf "$target"
  mkdir -p "$target/usr/lib/omarchy/mac-first-boot"
  cat >"$target/usr/lib/omarchy/mac-first-boot/omarchy-mac-first-boot" <<EOF
#!/bin/bash
if [[ \$1 == arm ]]; then mkdir -p "\$2/var/lib/omarchy/mac-first-boot"; : >"\$2/var/lib/omarchy/mac-first-boot/pending"; fi
exit 0
run_deferred_steps() { $1; }
EOF
  chmod +x "$target/usr/lib/omarchy/mac-first-boot/omarchy-mac-first-boot"
}
make_first_boot "cmp -s \"\$steps\" <(printf '%s\\n' 'install/hardware/apple/limine-boot.sh')"
(fail() { builder_fail "$@"; }; arm_first_boot)
[[ -f $target/var/lib/omarchy/mac-first-boot/pending &&
  $(<"$target/var/lib/omarchy/mac-first-boot/deferred-steps") == install/hardware/apple/limine-boot.sh ]] ||
  fail "a first boot that runs the Limine leaf gets its deferred-steps contract"
make_first_boot "/usr/bin/omarchy-provision-hardware"
(fail() { builder_fail "$@"; }; arm_first_boot)
[[ -f $target/var/lib/omarchy/mac-first-boot/pending && ! -e $target/var/lib/omarchy/mac-first-boot/deferred-steps ]] ||
  fail "a first boot without that contract gets pending only"
pass "first boot is armed by the boot package, with deferred-steps only for the contract it reads"

# ── snapper's subvolume ────────────────────────────────────────────────────
# The build root's btrfs subvolumes, as btrfs subvolume show would find them.
: >"$scratch/subvolumes"
btrfs() {
  case "$1 $2" in
    "subvolume show") grep -Fxq "$3" "$scratch/subvolumes" ;;
    "subvolume create") mkdir "$3" && printf '%s\n' "$3" >>"$scratch/created" ;;
    *) return 1 ;;
  esac
}
carry() {
  rm -rf "$scratch/build" "$scratch/sealed" "$scratch/created"
  mkdir -p "$scratch/build" "$scratch/sealed"
  : >"$scratch/created"
  "$@"
  (fail() { builder_fail "$@"; }; carry_snapshots_subvolume "$scratch/build" "$scratch/sealed") >/dev/null 2>&1
}
carry true || fail "a build root without /.snapshots seals"
[[ ! -s $scratch/created ]] || fail "no /.snapshots is made when the runtime made none"
carry eval 'mkdir "$scratch/build/.snapshots"; echo "$scratch/build/.snapshots" >"$scratch/subvolumes"' ||
  fail "an empty /.snapshots subvolume is carried"
[[ $(<"$scratch/created") == "$scratch/sealed/.snapshots" ]] || fail "the sealed @ gets its own /.snapshots subvolume"
if carry eval 'mkdir "$scratch/build/.snapshots"; : >"$scratch/subvolumes"'; then
  fail "a flattened /.snapshots is carried as a plain directory"
fi
if carry eval 'mkdir -p "$scratch/build/.snapshots/1"; echo "$scratch/build/.snapshots" >"$scratch/subvolumes"'; then
  fail "snapshots taken during the build are carried"
fi
unset -f btrfs carry
pass "snapper's empty /.snapshots subvolume is carried into the sealed @; a plain or non-empty one stops the build"

# ── @tmp subvolume (omacom/omarchy#24521) ──────────────────────────────────
: >"$scratch/subvolumes"
btrfs() {
  case "$1 $2" in
    "subvolume show") grep -Fxq "$3" "$scratch/subvolumes" ;;
    "subvolume create") mkdir "$3" && printf '%s\n' "$3" >>"$scratch/created" ;;
    *) return 1 ;;
  esac
}
# This test also runs on macOS, whose Python has no os.getxattr or os.setxattr.
# There the tag lives in a file beside @tmp, which carry_tmp clears each time.
if ! python3 -c 'import os; os.getxattr, os.setxattr' 2>/dev/null; then
  python3() {
    command python3 -c 'import os
def setxattr(path, name, value):
    with open(f"{path}.{name}", "wb") as tag:
        tag.write(value)
def getxattr(path, name):
    with open(f"{path}.{name}", "rb") as tag:
        return tag.read()
os.getxattr, os.setxattr = getxattr, setxattr
'"$2" "${@:3}"
  }
fi
carry_tmp() {
  rm -rf "$scratch/build" "$scratch/sealed" "$scratch/created"
  mkdir -p "$scratch/build" "$scratch/sealed"
  : >"$scratch/created"
  "$@"
  (fail() { builder_fail "$@"; }; carry_tmp_subvolume "$scratch/build" "$scratch/sealed") >/dev/null 2>&1
}
carry_tmp true || fail "a build root without @tmp seals"
[[ ! -s $scratch/created ]] || fail "no @tmp is made when the runtime made none"
carry_tmp eval 'mkdir -m 1777 "$scratch/build/@tmp"; echo "$scratch/build/@tmp" >"$scratch/subvolumes"; python3 -c "import os, sys; os.setxattr(sys.argv[1], \"user.omarchy.tmp\", b\"1\")" "$scratch/build/@tmp"' ||
  fail "a tagged empty @tmp subvolume is carried"
[[ $(<"$scratch/created") == "$scratch/sealed/@tmp" ]] || fail "the sealed root gets its own @tmp subvolume"
[[ $(python3 -c 'import os, sys; print(os.getxattr(sys.argv[1], "user.omarchy.tmp").decode())' "$scratch/sealed/@tmp") == "1" ]] ||
  fail "the sealed @tmp keeps user.omarchy.tmp=1"
[[ $(stat -c %a "$scratch/sealed/@tmp" 2>/dev/null || stat -f %Mp%Lp "$scratch/sealed/@tmp") == 1777 ]] || fail "the sealed @tmp keeps mode 1777"
if carry_tmp eval 'mkdir -m 1777 "$scratch/build/@tmp"; : >"$scratch/subvolumes"; python3 -c "import os, sys; os.setxattr(sys.argv[1], \"user.omarchy.tmp\", b\"1\")" "$scratch/build/@tmp"'; then
  fail "a plain directory @tmp is carried"
fi
if carry_tmp eval 'mkdir -m 1777 "$scratch/build/@tmp"; echo "$scratch/build/@tmp" >"$scratch/subvolumes"'; then
  fail "an untagged @tmp is carried"
fi
if carry_tmp eval 'mkdir -m 1777 "$scratch/build/@tmp"; touch "$scratch/build/@tmp/junk"; echo "$scratch/build/@tmp" >"$scratch/subvolumes"; python3 -c "import os, sys; os.setxattr(sys.argv[1], \"user.omarchy.tmp\", b\"1\")" "$scratch/build/@tmp"'; then
  fail "a non-empty @tmp is carried"
fi
unset -f btrfs carry_tmp python3
pass "tagged empty @tmp subvolume is carried into the sealed root; plain, untagged, or non-empty @tmp stops the build"

# ── desktop automounters ───────────────────────────────────────────────────
if ((EUID != 0)); then
  sudo() { return 1; }
  pgrep() { [[ $2 == *udiskie* ]]; }
  if (fail() { builder_fail "$@"; }; hide_loop_devices) >/dev/null 2>&1; then
    fail "a build without root or passwordless sudo runs beside a desktop automounter"
  fi
  pgrep() { return 1; }
  (fail() { builder_fail "$@"; }; hide_loop_devices) || fail "a build without an automounter needs no root"
  unset -f sudo pgrep
  pass "without a way to hide its loop devices, the build refuses to run beside a desktop automounter"
fi

# ── boot setup ─────────────────────────────────────────────────────────────
# The boot setup's script runs outside a chroot here: its fixed paths move
# under the scratch root, and the dispatcher and the runtime's leaves are
# fakes that record whether the Limine gate was set when each ran.
boot_root=$scratch/boot-root
logs=$scratch/boot-logs
findmnt() { echo /dev/loop7; }
isolated_chroot() {
  shift
  if [[ $1 == /usr/bin/omarchy-lifecycle-dispatch ]]; then
    [[ $* == "/usr/bin/omarchy-lifecycle-dispatch --resolve setup-boot" ]] || return 99
    [[ -z $resolve_output ]] || echo "$resolve_output"
    return "$resolve_status"
  fi
  # The image's own limine-entry-tool: noise, then its command line last.
  if [[ $1 == limine-entry-tool ]]; then
    [[ $* == "limine-entry-tool --get-cmdline $KERNEL --no-mutex --no-hooks" ]] || return 99
    printf 'limine-entry-tool: notice\n%s' "$entry_tool_output"
    return "$entry_tool_status"
  fi
  local mode=${*: -1} script
  script=$(sed -e "s|/dev/disk/by-uuid|$boot_root/by-uuid|g" -e "s|/var/lib/omarchy/limine.enabled|$boot_root/gate|g" \
    -e "s|/usr/bin/omarchy-lifecycle-dispatch|$boot_root/bin/omarchy-lifecycle-dispatch|g")
  PATH=$boot_root/bin:$PATH OMARCHY_PATH=$boot_root/runtime /bin/bash -eE -s -- /dev/loop7 "$ROOT_UUID" "$mode" <<<"$script" || return
  mkdir -p "$target/boot/efi/EFI/Linux" "$target/boot/efi/EFI/BOOT" "$target/usr/share/limine" "$target/etc"
  echo "/Omarchy" >"$target/boot/efi/limine.conf"
  python3 -c 'import sys; sys.path.insert(0, sys.argv[1]); import fixtures
open(sys.argv[2], "wb").write(fixtures.pe_image({".cmdline": sys.argv[3].encode() + b" \n\0"}))' \
    "$here/test" "$target/boot/efi/EFI/Linux/omarchy_$KERNEL.efi" "$uki_cmdline"
  echo limine | tee "$target/usr/share/limine/BOOTAA64.EFI" >"$target/boot/efi/EFI/BOOT/BOOTAA64.EFI"
}
boot_layout() {
  rm -rf "$boot_root" "$scratch/boot-target"
  target=$scratch/boot-target
  mkdir -p "$boot_root/bin" "$boot_root/runtime/install/hardware/apple" "$target/usr/bin" "$logs"
  : >"$boot_root/ran"
  resolve_output=/usr/lib/omarchy/mac-boot/setup-boot resolve_status=0
  uki_cmdline="root=UUID=$ROOT_UUID rw rootfstype=btrfs" entry_tool_status=0
  entry_tool_output=$'root=UUID='"$ROOT_UUID"$' rw rootfstype=btrfs\n'
  local part
  for part in "$@"; do
    case $part in
      dispatcher) printf '#!/bin/bash\n' >"$target/usr/bin/omarchy-lifecycle-dispatch"; chmod +x "$target/usr/bin/omarchy-lifecycle-dispatch" ;;
      entry) mkdir -p "$target/usr/lib/omarchy/mac-boot"; : >"$target/usr/lib/omarchy/mac-boot/setup-boot" ;;
      leaves)
        for leaf in grub-console limine-boot; do
          printf 'echo "%s $([[ -e %s ]] && echo gate || echo no-gate) sudo=$(type -t sudo)" >>%s\n' \
            "$leaf" "$boot_root/gate" "$boot_root/ran" >"$boot_root/runtime/install/hardware/apple/$leaf.sh"
          mkdir -p "$target/usr/share/omarchy/install/hardware/apple"
          : >"$target/usr/share/omarchy/install/hardware/apple/$leaf.sh"
        done ;;
    esac
  done
  printf '#!/bin/bash\necho "$* $([[ -e %s ]] && echo gate || echo no-gate)" >>%s\n' "$boot_root/gate" "$boot_root/ran" \
    >"$boot_root/bin/omarchy-lifecycle-dispatch"
  chmod +x "$boot_root/bin/omarchy-lifecycle-dispatch"
}
# GNU sed's in-place edit, which the activation's tail uses, on BSD sed too.
portable_sed() {
  if [[ $1 == -i ]]; then
    shift
    command sed "${@:1:$#-1}" "${@: -1}" >"${@: -1}.new" && mv "${@: -1}.new" "${@: -1}"
  else
    command sed "$@"
  fi
}
activate() { (fail() { builder_fail "$@"; }; sed() { portable_sed "$@"; }; activate_limine); }

boot_layout dispatcher entry
activate
[[ $(<"$boot_root/ran") == $'setup-boot no-gate\nsetup-boot gate' ]] ||
  fail "setup-boot runs before the gate, then after it" "$(<"$boot_root/ran")"
[[ $(<"$logs/limine-boot.log") == "boot setup: dispatch" && ! -e $boot_root/by-uuid/$ROOT_UUID ]] ||
  fail "the boot setup says it dispatched and removes its device link" "$(<"$logs/limine-boot.log")"
pass "a runtime without Apple leaves (omacom/omarchy#13362) runs omarchy-mac-boot's setup-boot, before the Limine gate and after it"

boot_layout dispatcher entry leaves
activate
[[ $(<"$boot_root/ran") == $'setup-boot no-gate\nsetup-boot gate' ]] ||
  fail "a boot package with setup-boot wins over the runtime's shims" "$(<"$boot_root/ran")"
pass "a boot package with setup-boot is dispatched even when the runtime still carries its Apple leaves"

for layout in "leaves" "dispatcher leaves" "entry leaves" "dispatcher entry leaves:2"; do
  boot_layout ${layout%:*}
  [[ $layout != *:2 ]] || resolve_output="" resolve_status=2
  activate
  [[ $(<"$boot_root/ran") == $'grub-console no-gate sudo=function\nlimine-boot gate sudo=function' ]] ||
    fail "the runtime's leaves run as before ($layout)" "$(<"$boot_root/ran")"
done
pass "without a dispatchable setup-boot (no entrypoint, no dispatcher, or one without the operation) the runtime's Apple leaves run, the gate between them"

for layout in "dispatcher entry leaves:1" "dispatcher entry leaves:0:/usr/lib/omarchy/mac-boot/other" "dispatcher entry leaves:0:" \
  "dispatcher entry:2" "dispatcher" ""; do
  IFS=: read -r parts status output <<<"$layout"
  boot_layout $parts
  if [[ -n $status ]]; then
    resolve_status=$status resolve_output=$output
  fi
  if activate 2>"$scratch/boot-error"; then
    fail "the boot setup is refused ($layout)"
  fi
  [[ ! -s $boot_root/ran ]] || fail "nothing runs when the boot setup is refused ($layout)"
done
grep -Fq "neither omarchy-mac-boot's setup-boot operation nor the runtime's grub-console.sh" "$scratch/boot-error" ||
  fail "a runtime with neither boot setup names both" "$(<"$scratch/boot-error")"
pass "a dispatcher that fails or resolves setup-boot elsewhere stops the build, and so does a runtime with no boot setup at all"

boot_layout dispatcher entry
mkdir -p "$target/var/lib/omarchy"
: >"$target/var/lib/omarchy/limine.enabled"
if activate 2>/dev/null; then fail "a gate set before the boot setup is refused"; fi
pass "the Limine gate must not be set before the boot setup runs"

# The UKI carries what mkinitcpio embeds from the image's limine-entry-tool
# (runs of ASCII spaces squeezed by `tr -s '\n' ' '`, repeated words kept).
boot_layout dispatcher entry
uki_cmdline="root=UUID=$ROOT_UUID rw quiet b=2 a=1 quiet" entry_tool_output=$'root=UUID='"$ROOT_UUID"$' rw quiet  b=2  a=1  quiet\n'
activate || fail "a UKI with mkinitcpio-squeezed limine-entry-tool command line passes"
[[ $(<"$work/limine-cmdline") == "root=UUID=$ROOT_UUID rw quiet  b=2  a=1  quiet" && ! -e $target/boot/efi/limine-cmdline ]] ||
  fail "the tool's command line stays in the builder's work directory" "$(<"$work/limine-cmdline")"
for case in "order:root=UUID=$ROOT_UUID rw quiet a=1 b=2:0" "missing:root=UUID=$ROOT_UUID rw quiet b=2:0" \
  "deduped:root=UUID=$ROOT_UUID rw quiet b=2 a=1 quiet:0" \
  "failed:root=UUID=$ROOT_UUID rw quiet b=2 a=1:1" "empty::0"; do
  IFS=: read -r name output status <<<"$case"
  boot_layout dispatcher entry
  uki_cmdline="root=UUID=$ROOT_UUID rw quiet b=2 a=1" entry_tool_output=${output:+$output$'\n'} entry_tool_status=$status
  if activate 2>"$scratch/boot-error"; then
    fail "a UKI without limine-entry-tool's command line is refused ($name)"
  fi
  grep -Eq "limine-entry-tool cannot compose|does not carry limine-entry-tool's command line" "$scratch/boot-error" ||
    fail "the refusal names the command line ($name)" "$(<"$scratch/boot-error")"
done
pass "the build holds the UKI's command line to the image's limine-entry-tool --get-cmdline, word for word and in its order"
unset -f findmnt isolated_chroot

# ── lab access ─────────────────────────────────────────────────────────────
target=$scratch/lab-root
logs=$scratch
mkdir -p "$target/usr/lib/systemd/system" "$scratch/lab-access"
: >"$target/usr/lib/systemd/system/sshd.service"
printf 'ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIKm3ZIe3P3NW/VLwzdZ6vgFvk4OAabP02rnxiZKmXG2r lab\n' \
  >"$scratch/lab-access/authorized_keys"
isolated_chroot() { shift; printf '%s\n' "$*" >>"$scratch/chroot"; }
: >"$scratch/chroot"
(fail() { builder_fail "$@"; }; profile=release; apply_lab_access)
[[ ! -e $target/etc/sudoers.d/omarchy-lab && ! -s $scratch/chroot ]] || fail "a release image gets no lab access"
(fail() { builder_fail "$@"; }; profile=lab; lab_access_dir=$scratch/lab-access; apply_lab_access
  [[ $lab_access_sha256 =~ ^[0-9a-f]{64}$ ]] || fail "the lab access digest is recorded")
[[ $(<"$scratch/chroot") == "visudo -cf /etc/sudoers.d/omarchy-lab" ]] || fail "the lab sudoers rule is validated in the image"
python3 -c 'import importlib.util, sys; s = importlib.util.spec_from_file_location("l", sys.argv[1]); m = importlib.util.module_from_spec(s); s.loader.exec_module(m); m.check(__import__("pathlib").Path(sys.argv[2]), "the image", True)' \
  "$here/builder/lab_access.py" "$target" || fail "the builder writes exactly the lab overlay"
unset -f isolated_chroot
pass "a lab build writes the lab overlay and validates its sudoers rule; a release build writes none"

# ── sync databases the image keeps ─────────────────────────────────────────
target=$scratch/sync-root
sync=$target/var/lib/pacman/sync
mkdir -p "$sync" "$target/etc"
cat >"$target/etc/pacman.conf" <<'CONF'
[options]
SigLevel = Required DatabaseOptional

[omarchy]
Server = https://pkgs.omarchy.org/edge/$arch

  [core]
Include = /etc/pacman.d/mirrorlist
# [core-debug]
[extra]
Include = /etc/pacman.d/mirrorlist
[alarm]
Include = /etc/pacman.d/mirrorlist
[aur]
Include = /etc/pacman.d/mirrorlist
CONF
[[ $(pacman_repositories "$target/etc/pacman.conf" | paste -sd' ' -) == "omarchy core extra alarm aur" ]] ||
  fail "the installed configuration's repositories are read in order, comments and [options] skipped"
fill_sync() {
  rm -rf "$sync"
  mkdir -p "$sync"
  local name
  for name in omarchy-candidates core extra alarm aur omarchy omarchy-aarch64; do
    printf '%s database\n' "$name" >"$sync/$name.db"
  done
  : >"$sync/db.lck"
  mkdir "$sync/.stale"
}
fill_sync
pins=$(printf 'omarchy-candidates - -\n'
  for name in core extra alarm aur omarchy; do
    printf '%s %s https://%s.invalid\n' "$name" "$(sha256_of "$sync/$name.db")" "$name"
  done)
repositories() {
  printf '%s\n' "$pins"
}
(fail() { builder_fail "$@"; }; keep_installed_databases) || fail "the installed repositories' databases are kept"
[[ $(cd "$sync" && ls -A | sort | paste -sd' ' -) == "alarm.db aur.db core.db extra.db omarchy.db" ]] ||
  fail "only the installed repositories' databases are left: $(ls -A "$sync")"
fill_sync
printf 'moved\n' >"$sync/core.db"
if (fail() { builder_fail "$@"; }; keep_installed_databases) >/dev/null 2>&1; then
  fail "a kept database that is not the pinned one stops the build"
fi
fill_sync
rm "$sync/aur.db"
if (fail() { builder_fail "$@"; }; keep_installed_databases) >/dev/null 2>&1; then
  fail "a repository with no database stops the build"
fi
fill_sync
printf '\n[omarchy-candidates]\nServer = file:///repos\n' >>"$target/etc/pacman.conf"
if (fail() { builder_fail "$@"; }; keep_installed_databases) >/dev/null 2>&1; then
  fail "a repository the inputs pin no database for stops the build"
fi
unset -f repositories fill_sync
pass "the image keeps the pinned database of each repository its pacman.conf names, and nothing else"

# ── first-boot probe ───────────────────────────────────────────────────────
probe_pacman "$scratch/requests" "echo pacman" >"$scratch/probe-pacman"
: >"$scratch/requests"
for request in "-Q vulkan-asahi" "-Qi asahi-bless" "-T vulkan-driver" "-U /var/tmp/x.pkg.tar.zst" "--query --search Sy"; do
  read -ra words <<<"$request"
  [[ $("$BASH" "$scratch/probe-pacman" "${words[@]}") == "pacman ${words[*]}" ]] || fail "the probe's pacman runs $request"
done
[[ ! -s $scratch/requests ]] || fail "queries and local installs are not recorded"
for request in "-S --noconfirm --needed vulkan-asahi" "-Sy" "-Syu --noconfirm" "--sync foo" "-Fy" "--needed --refresh -S foo"; do
  read -ra words <<<"$request"
  if "$BASH" "$scratch/probe-pacman" "${words[@]}" >/dev/null; then
    fail "the probe's pacman refuses $request"
  fi
done
[[ $(wc -l <"$scratch/requests") -eq 6 && $(head -n 1 "$scratch/requests") == "-S --noconfirm --needed vulkan-asahi" ]] ||
  fail "every sync or refresh is recorded: $(<"$scratch/requests")"
pass "the first-boot probe's pacman refuses and records every sync or refresh, and runs everything else"

# ── channel mode ───────────────────────────────────────────────────────────
# A channel record names its set and the channel database instead of a
# candidate set; the set's -dev runtime fills the omarchy roles.
channel=$scratch/channel
mkdir -p "$channel/candidates" "$channel/target"
db_sha=$(printf '7%.0s' {1..64})
cat >"$channel/inputs" <<EOF2
format=3
resolved_at=2026-10-14T00:00:00Z
channel_set=omarchy-edge-${db_sha:0:12}
channel_signer=40DFB630FF42BCFFB047046CF0134EE680CAC571
channel_manifest_sha256=$(printf '8%.0s' {1..64})
omarchy_channel=edge
omarchy_server=https://pkgs.omarchy.org/edge/\$arch
omarchy_db_sha256=$db_sha
alarm_server=https://ca.us.mirror.archlinuxarm.org/\$arch/\$repo
alarm_core_db_sha256=$(printf '3%.0s' {1..64})
alarm_extra_db_sha256=$(printf '4%.0s' {1..64})
alarm_alarm_db_sha256=$(printf '5%.0s' {1..64})
alarm_aur_db_sha256=$(printf '6%.0s' {1..64})
alarm_rootfs_sha256=$(printf '9%.0s' {1..64})
EOF2
"$BASH" "$here/bin/mac-image-inputs" check "$channel/inputs" >/dev/null || fail "the channel fixture is a canonical record"
# A format 2 record, which pins asahi-alarm, loads but does not build here.
sed -e 's/^format=3$/format=2/' -e "s|^omarchy_db_sha256=.*|&\\
asahi_alarm_server=https://github.com/asahi-alarm/asahi-alarm/releases/download/aarch64\\
asahi_alarm_db_sha256=$(printf '2%.0s' {1..64})|" "$channel/inputs" >"$scratch/inputs-v2"
"$BASH" "$here/bin/mac-image-inputs" check "$scratch/inputs-v2" >/dev/null || fail "the format 2 fixture is a canonical record"
refusal=$( (for tool in docker curl gpg python3 bsdtar sha256sum; do eval "$tool() { :; }"; done
  fail() { builder_fail "$@"; }; host_main --inputs "$scratch/inputs-v2" "$scratch/out-v2") 2>&1 >/dev/null) &&
  fail "a format 2 record builds"
[[ $refusal == *"is a format 2 inputs record, which pins asahi-alarm: build it with the builder that resolved it"* ]] ||
  fail "a format 2 record is refused with its replay path: $refusal"
# The container refuses one too, whatever reached /inputs.
in_container() { # in_container <record>: build_payload's stop, reading RECORD as /inputs
  (prepare_toolchain() { :; }; bash() { :; }; read_repository_order() { fail "past the format check"; }
    field() { sed -n "s/^$1=//p" "$record"; }; fail() { builder_fail "$@"; }; build_payload) 2>&1 >/dev/null
}
refusal=$(record=$scratch/inputs-v2 in_container) && fail "a format 2 record builds in the container"
[[ $refusal == *"/inputs is a format 2 inputs record, which pins asahi-alarm: build it with the builder that resolved it"* ]] ||
  fail "the container refuses a format 2 record with its replay path: $refusal"
[[ $(record=$channel/inputs in_container) == *"past the format check"* ]] || fail "the container takes a format 3 record"
pass "a format 2 record checks, and the builder and its container send it to the builder that resolved it"
cat >"$channel/candidates/import.json" <<'EOF2'
{"kind": "channel", "candidate_only": false, "packages": [
  {"name": "omarchy-dev", "role": "omarchy", "version": "4.0.0.r6971.g492b883-1", "filename": "d.pkg.tar.zst", "group": "runtime"},
  {"name": "omarchy-settings-dev", "role": "omarchy-settings", "version": "4.0.0.r6971.g492b883-1", "filename": "s.pkg.tar.zst", "group": "runtime"},
  {"name": "omarchy-mac", "role": "omarchy-mac", "version": "0.1.4-1", "filename": "m.pkg.tar.zst", "group": "runtime", "source_commit": "bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb"},
  {"name": "uboot-aurora", "version": "2026.07-1", "filename": "u.pkg.tar.zst", "group": "boot"}
]}
EOF2
(
  candidates=$channel/candidates target=$channel/target profile=release
  field() { sed -n "s/^$1=//p" "$channel/inputs"; }
  fail() { builder_fail "$@"; }
  chown() { :; }
  [[ $(record_kind "$channel/inputs") == channel && $(record_kind "$scratch/inputs") == candidate ]] ||
    fail "a record with channel_set names a channel set, any other a candidate set"
  [[ $(set_kind) == channel && $(set_name) == "omarchy-edge-${db_sha:0:12}" ]] || fail "the container reads the channel set's name"
  [[ $(qualified omarchy omarchy-settings omarchy-mac uboot-aurora gum | paste -sd' ' -) == \
    "omarchy-candidates/omarchy-dev omarchy-candidates/omarchy-settings-dev omarchy-candidates/omarchy-mac omarchy-candidates/uboot-aurora gum" ]] ||
    fail "a runtime role installs the channel package that fills it: $(qualified omarchy omarchy-settings | paste -sd' ' -)"
  [[ $(candidate_archive omarchy) == d.pkg.tar.zst && $(candidate_archive omarchy-dev) == d.pkg.tar.zst ]] ||
    fail "the runtime's lists are read from the package that fills the omarchy role"
  [[ $(image_profile) == release ]] || fail "a channel image is a public (release) image"
  MAC_IMAGE_BUILDER_COMMIT=$builder_commit MAC_IMAGE_BUILDER_CLEAN=true write_image_target
  [[ $(<"$target/var/lib/omarchy/image/target") == "format=1
platform=apple-silicon
channel_set=omarchy-edge-${db_sha:0:12}
channel_db_sha256=$db_sha
builder_commit=$builder_commit
builder_tree_clean=true
image_profile=release" ]] || fail "a channel image's target names the channel set and database" "$(<"$target/var/lib/omarchy/image/target")"
  [[ $(sealed_body) == "format=2
channel_set=omarchy-edge-${db_sha:0:12}
channel_db_sha256=$db_sha" ]] || fail "@factory is sealed for the channel set and database"
  [[ $(image_inputs) == "channel_set channel_signer channel_manifest_sha256 omarchy_channel omarchy_db_sha256" ]] ||
    fail "IMAGE names the channel set, signer, manifest and database"
  if (profile=lab; write_image_target) >/dev/null 2>&1; then
    fail "a channel image target is never written for a lab image"
  fi
)
pass "a channel record installs the -dev runtime by its roles and records a release image of the channel set and database"

(
  candidates=$channel/candidates
  [[ $(jq -r '.packages[] | select(.group == "runtime" and .source_commit != null) | .name' "$candidates/import.json") == omarchy-mac ]] ||
    fail "only runtime packages with a source revision get candidate_source lines"
)
pass "PROVENANCE names a source commit only for runtime packages that ship one"

# ── rc lane ────────────────────────────────────────────────────────────────
# An rc record names its release tag and Mac revision: IMAGE carries them and
# the image its install receipt. An edge image carries no receipt.
rc=$scratch/rc
mkdir -p "$rc/target/var/lib/omarchy"
sed -e 's/^channel_set=omarchy-edge-/channel_set=omarchy-rc-/' -e 's/^omarchy_channel=edge$/omarchy_channel=rc/' \
  -e 's|pkgs.omarchy.org/edge/|pkgs.omarchy.org/rc/|' -e 's|^omarchy_db_sha256=.*|&\nrelease_tag=v4.5.0-rc2\nmac_revision=1|' \
  -e 's|^alarm_server=.*|alarm_server=https://arm-rc-mirror.omarchy.org/$arch/$repo|' "$channel/inputs" >"$rc/inputs"
"$BASH" "$here/bin/mac-image-inputs" check "$rc/inputs" >/dev/null || fail "the rc fixture is a canonical record"
(
  candidates=$channel/candidates target=$rc/target
  field() { sed -n "s/^$1=//p" "$rc/inputs"; }
  fail() { builder_fail "$@"; }
  chown() { :; }
  [[ $(image_inputs | paste -sd' ' -) == \
    "channel_set channel_signer channel_manifest_sha256 omarchy_channel omarchy_db_sha256 release_tag mac_revision" ]] ||
    fail "an rc IMAGE names its release tag and Mac revision: $(image_inputs | paste -sd' ' -)"
  if (package_set_digest="" built=""; write_install_receipt) >/dev/null 2>&1; then
    fail "the receipt is not written before the build recorded its identity"
  fi
  package_set_digest=$(printf 'a%.0s' {1..64}) built=2026-10-28T09:10:11Z
  write_install_receipt
  [[ $(<"$target/var/lib/omarchy/install-receipt") == "format=1
image=omarchy-mac-4.5.0-rc2-r1-2026.10.14-aaaaaaaaaaaa
release_tag=v4.5.0-rc2
mac_revision=1
lane=rc
catalog_channel=rc
omarchy_mirror=rc
omarchy_runtime_package=omarchy
omarchy_settings_package=omarchy-settings
omarchy_image_ref=v4.5.0-rc2
package_set_sha256=$package_set_digest
built=$built" ]] || fail "the rc receipt names the image, release, lane, contract and build" "$(<"$target/var/lib/omarchy/install-receipt")"
  [[ $(stat -c %a "$target/var/lib/omarchy/install-receipt" 2>/dev/null || stat -f %Lp "$target/var/lib/omarchy/install-receipt") == 644 ]] ||
    fail "the receipt is mode 644"
)
(
  target=$rc/edge-target
  mkdir -p "$target/var/lib/omarchy"
  field() { sed -n "s/^$1=//p" "$channel/inputs"; }
  fail() { builder_fail "$@"; }
  package_set_digest=$(printf 'a%.0s' {1..64}) built=2026-10-28T09:10:11Z
  write_install_receipt
  [[ ! -e $target/var/lib/omarchy/install-receipt ]] || fail "an edge image carries no install receipt"
  [[ $(image_inputs) == "channel_set channel_signer channel_manifest_sha256 omarchy_channel omarchy_db_sha256" ]] ||
    fail "an edge IMAGE names no release"
)
pass "an rc image names its release in IMAGE and its install receipt; an edge image names none"

mkdir -p "$scratch/lab"
for options in "--candidates $channel|takes no --candidates" "--lab-access $scratch/lab|built from a candidate set only"; do
  IFS='|' read -r option expected <<<"$options"
  read -ra words <<<"$option"
  refusal=$( (command() { return 0; }; host_main --inputs "$channel/inputs" "${words[@]}" "$scratch/out") 2>&1 >/dev/null) &&
    fail "a channel record refuses ${words[0]}"
  [[ $refusal == *"$expected"* ]] || fail "a channel record refuses ${words[0]}: $refusal"
done
[[ ! -e $scratch/out ]] || fail "a refused channel build writes nothing"
pass "a channel record refuses --candidates and --lab-access"

# The installer hands every public install to the native Recovery app, so a
# channel record that pins none is refused before any container or download.
refusal=$( (command() { return 0; }; host_main --inputs "$channel/inputs" "$scratch/out") 2>&1 >/dev/null) &&
  fail "a channel record without the native Recovery app builds"
[[ $refusal == *"a channel image needs the native Recovery app: resolve and build with --recovery-app" ]] ||
  fail "a channel record without the native Recovery app is refused: $refusal"
refusal=$( (command() { return 0; }; host_main --inputs "$channel/inputs" --dry-run "$scratch/out") 2>&1 >/dev/null) &&
  fail "a channel record without the native Recovery app passes a dry run"
[[ $refusal == *"needs the native Recovery app"* ]] || fail "a dry run refuses a channel record without Recovery: $refusal"
[[ ! -e $scratch/out ]] || fail "a refused channel build writes nothing"
pass "a channel record without the native Recovery app is refused, dry runs included"

# ── repository order ───────────────────────────────────────────────────────
# A channel image searches the repositories in the order of the Apple template
# its runtime settings package ships (omarchy-settings-dev on edge), which
# becomes the installed /etc/pacman.conf: [omarchy] first.
# (A test above replaced repositories; take the builder's back.)
# shellcheck source=/dev/null
source <(sed -n '/^repositories() {/,/^}/p' "$here/bin/build-mac-image")
runtime_template() {
  local tree=$scratch/runtime-tree
  rm -rf "$tree"
  mkdir -p "$tree/usr/share/omarchy/default/pacman/aarch64-apple"
  [[ -z $1 ]] || printf '%s' "$1" >"$tree/usr/share/omarchy/default/pacman/aarch64-apple/pacman-edge.conf"
  touch "$tree/usr/share/omarchy/.keep"
  bsdtar -cf "$channel/candidates/s.pkg.tar.zst" -C "$tree" usr
}
RUNTIME_TEMPLATE='[options]
SigLevel = Required DatabaseOptional
# [core-testing]
[omarchy]
Server = https://pkgs.omarchy.org/edge/$arch
[core]
Include = /etc/pacman.d/mirrorlist
[extra]
Include = /etc/pacman.d/mirrorlist
[alarm]
Include = /etc/pacman.d/mirrorlist
[aur]
Include = /etc/pacman.d/mirrorlist
'
runtime_template "$RUNTIME_TEMPLATE"
(
  candidates=$channel/candidates
  field() { sed -n "s/^$1=//p" "$channel/inputs"; }
  fail() { builder_fail "$@"; }
  read_repository_order
  sections=$(render_config /repos /cache | sed -n 's/^\[\(.*\)\]$/\1/p' | paste -sd' ' -)
  [[ $sections == "options omarchy-candidates omarchy core extra alarm aur omarchy-aarch64" ]] ||
    fail "a channel image searches its runtime's Apple template's order: $sections"
  [[ $(repositories | sed -n 2p) == "omarchy $db_sha https://pkgs.omarchy.org/edge/\$arch" ]] ||
    fail "[omarchy] keeps the record's database and server"
)
(
  candidates=$candidates
  fail() { builder_fail "$@"; }
  read_repository_order
  [[ ${repository_order[*]} == "omarchy core extra alarm aur" ]] ||
    fail "a candidate set keeps the pinned order: ${repository_order[*]}"
)
pass "a channel image searches its runtime's Apple template's order; a candidate set without a template keeps the pinned order"

# A candidate set builds with the order of the template its image installs.
candidate_order() { # candidate_order <dir>: the order read_repository_order gives that candidate set
  (candidates=$1; fail() { builder_fail "$@"; }; read_repository_order; echo "${repository_order[*]}")
}
template_archive() { # template_archive <set dir> <archive> <path:sections>...: a candidate archive shipping pacman templates
  local set=$1 archive=$2 tree=$1/tree-$2 entry path sections section
  shift 2
  mkdir -p "$tree"
  for entry in "$@"; do
    path=${entry%%:*} sections=${entry#*:}
    mkdir -p "$tree/${path%/*}"
    for section in $sections; do printf '[%s]\nServer = https://example.invalid\n\n' "$section"; done >"$tree/$path"
  done
  (cd "$tree" && bsdtar -czf "$set/$archive" -- *)
}
order_set=$scratch/candidate-order
mkdir -p "$order_set/historical" "$order_set/current" "$order_set/both" "$order_set/none" "$order_set/asahi"
printf '{"packages":[{"name":"omarchy-mac","filename":"omarchy-mac.pkg"}]}\n' >"$order_set/historical/import.json"
template_archive "$order_set/historical" omarchy-mac.pkg "usr/share/omarchy-mac/pacman/pacman-edge.conf:options core extra alarm omarchy"
[[ $(candidate_order "$order_set/historical") == "core extra alarm omarchy aur" ]] ||
  fail "an [omarchy]-last runtime template builds [omarchy] last: $(candidate_order "$order_set/historical")"
printf '{"packages":[{"name":"omarchy-settings","filename":"settings.pkg"}]}\n' >"$order_set/current/import.json"
template_archive "$order_set/current" settings.pkg \
  "usr/share/omarchy/default/pacman/aarch64-apple/pacman-edge.conf:options omarchy omarchy-aarch64 core extra alarm aur"
[[ $(candidate_order "$order_set/current") == "omarchy core extra alarm aur" ]] ||
  fail "an [omarchy]-first template builds [omarchy] first, ignoring unpinned names: $(candidate_order "$order_set/current")"
printf '{"packages":[{"name":"omarchy","filename":"omarchy.pkg"},{"name":"omarchy-settings","filename":"settings.pkg"}]}\n' >"$order_set/both/import.json"
template_archive "$order_set/both" omarchy.pkg "usr/share/omarchy/default/pacman/apple-silicon/pacman-edge.conf:asahi-alarm core extra alarm aur omarchy"
template_archive "$order_set/both" settings.pkg "usr/share/omarchy/default/pacman/aarch64-apple/pacman-edge.conf:omarchy core extra alarm aur"
[[ $(candidate_order "$order_set/both") == "omarchy core extra alarm aur" ]] ||
  fail "the aarch64-apple template wins over the legacy apple-silicon one, as write_installed_config's lookup: $(candidate_order "$order_set/both")"
printf '{"packages":[{"name":"omarchy","filename":"omarchy.pkg"}]}\n' >"$order_set/none/import.json"
template_archive "$order_set/none" omarchy.pkg "usr/share/omarchy/default/pacman/aarch64-apple/pacman-stable.conf:aur omarchy"
[[ $(candidate_order "$order_set/none") == "omarchy core extra alarm aur" ]] ||
  fail "a set with no template for its channel keeps the pinned order: $(candidate_order "$order_set/none")"
printf '{"packages":[{"name":"omarchy-settings","filename":"settings.pkg"}]}\n' >"$order_set/asahi/import.json"
template_archive "$order_set/asahi" settings.pkg \
  "usr/share/omarchy/default/pacman/aarch64-apple/pacman-edge.conf:options omarchy asahi-alarm core extra alarm aur"
refusal=$(candidate_order "$order_set/asahi" 2>&1) && fail "a candidate set whose template names [asahi-alarm] builds: $refusal"
[[ $refusal == *"pacman-edge.conf names [asahi-alarm], which no inputs record pins any more"* ]] ||
  fail "a candidate set whose template names [asahi-alarm] is refused by name: $refusal"
mkdir -p "$order_set/asahi-drop"
printf '{"packages":[{"name":"omarchy-settings","filename":"settings.pkg"},{"name":"omarchy-mac","filename":"omarchy-mac.pkg"}]}\n' >"$order_set/asahi-drop/import.json"
cp "$order_set/asahi/settings.pkg" "$order_set/asahi-drop/settings.pkg"
mkdir -p "$order_set/asahi-drop/tree-mac/usr/bin"
printf '#!/bin/bash\n' >"$order_set/asahi-drop/tree-mac/usr/bin/omarchy-mac-drop-asahi-alarm"
chmod 0755 "$order_set/asahi-drop/tree-mac/usr/bin/omarchy-mac-drop-asahi-alarm"
bsdtar -czf "$order_set/asahi-drop/omarchy-mac.pkg" -C "$order_set/asahi-drop/tree-mac" usr/bin/omarchy-mac-drop-asahi-alarm
[[ $(candidate_order "$order_set/asahi-drop") == "omarchy core extra alarm aur" ]] ||
  fail "a candidate set whose omarchy-mac ships omarchy-mac-drop-asahi-alarm strips [asahi-alarm]: $(candidate_order "$order_set/asahi-drop")"
chmod 0644 "$order_set/asahi-drop/tree-mac/usr/bin/omarchy-mac-drop-asahi-alarm"
bsdtar -czf "$order_set/asahi-drop/omarchy-mac.pkg" -C "$order_set/asahi-drop/tree-mac" usr/bin/omarchy-mac-drop-asahi-alarm
refusal=$(candidate_order "$order_set/asahi-drop" 2>&1) &&
  fail "a non-executable omarchy-mac-drop-asahi-alarm must not strip [asahi-alarm]: $refusal"
[[ $refusal == *"pacman-edge.conf names [asahi-alarm]"* ]] ||
  fail "a non-executable drop helper refuses [asahi-alarm] by name: $refusal"
pass "a candidate set builds with its runtime's installed template order, legacy paths included, else the pinned order; [asahi-alarm] is refused unless omarchy-mac carries its drop helper"

# The Apple tools are always the aurora builds: a runtime list naming asahi-alarm's names gets them.
[[ $(candidates=$order_set/none; qualified asahi-scripts asahi-fwextract aurora-scripts | paste -sd' ' -) == "aurora-scripts aurora-fwextract aurora-scripts" ]] ||
  fail "asahi-alarm's tool names are requested as the aurora builds"
pass "a runtime list's asahi-scripts and asahi-fwextract install as aurora-scripts and aurora-fwextract"

runtime_template "$(sed '/^\[aur\]/,$d' <<<"$RUNTIME_TEMPLATE")"
(
  candidates=$channel/candidates
  field() { sed -n "s/^$1=//p" "$channel/inputs"; }
  fail() { builder_fail "$@"; }
  read_repository_order
  [[ ${repository_order[*]} == "omarchy core extra alarm" ]] ||
    fail "a template without [aur] gives its own order: ${repository_order[*]}"
  sections=$(render_config /repos /cache | sed -n 's/^\[\(.*\)\]$/\1/p' | paste -sd' ' -)
  [[ $sections == "options omarchy-candidates omarchy core extra alarm omarchy-aarch64" ]] ||
    fail "a channel image whose template leaves out [aur] searches no [aur]: $sections"
)
runtime_template "$RUNTIME_TEMPLATE"
pass "a runtime template without [aur] builds an image that searches no [aur]"

refused_order() {
  local expected=$1 what=$2 refusal
  refusal=$( (candidates=$channel/candidates; field() { sed -n "s/^$1=//p" "$channel/inputs"; }
    fail() { builder_fail "$@"; }; read_repository_order) 2>&1 >/dev/null) && fail "$what is refused"
  [[ $refusal == *"$expected"* ]] || fail "$what is refused: $refusal"
}
runtime_template "$(sed '/^\[extra\]/,+1d' <<<"$RUNTIME_TEMPLATE")"
refused_order "names the repositories omarchy core alarm aur, not the pinned" "a template missing a pinned repository"
runtime_template "$(sed -e '/^\[extra\]/,+1d' -e '/^\[aur\]/,$d' <<<"$RUNTIME_TEMPLATE")"
refused_order "names the repositories omarchy core alarm, not the pinned" "a template missing [aur] and a pinned repository"
runtime_template "$RUNTIME_TEMPLATE"$'[omarchy-aarch64]\nServer = https://example.invalid\n'
refused_order "not the pinned" "a template with a repository the record does not pin"
runtime_template "$RUNTIME_TEMPLATE"$'[asahi-alarm]\nServer = https://github.com/asahi-alarm/asahi-alarm/releases/download/aarch64\n'
refused_order "names the repositories omarchy core extra alarm aur asahi-alarm, not the pinned" "a template that still names [asahi-alarm]"
# When the set's omarchy-mac ships omarchy-mac-drop-asahi-alarm (0.2.8+), the retired
# [asahi-alarm] stanza is stripped from both the build's repository order and /etc/pacman.conf.
drop_tree=$scratch/drop-asahi-mac
mkdir -p "$drop_tree/usr/bin"
printf '#!/bin/bash\n' >"$drop_tree/usr/bin/omarchy-mac-drop-asahi-alarm"
chmod 0644 "$drop_tree/usr/bin/omarchy-mac-drop-asahi-alarm"
bsdtar -czf "$channel/candidates/m.pkg.tar.zst" -C "$drop_tree" usr/bin/omarchy-mac-drop-asahi-alarm
refused_order "names the repositories omarchy core extra alarm aur asahi-alarm, not the pinned" "a non-executable drop helper"
chmod 0755 "$drop_tree/usr/bin/omarchy-mac-drop-asahi-alarm"
bsdtar -czf "$channel/candidates/m.pkg.tar.zst" -C "$drop_tree" usr/bin/omarchy-mac-drop-asahi-alarm
(
  candidates=$channel/candidates
  field() { sed -n "s/^$1=//p" "$channel/inputs"; }
  fail() { builder_fail "$@"; }
  read_repository_order
  [[ ${repository_order[*]} == "omarchy core extra alarm aur" ]] ||
    fail "a set whose omarchy-mac drops asahi-alarm strips [asahi-alarm] from its order: ${repository_order[*]}"
)
(
  candidates=$channel/candidates
  inputs_file=$channel/inputs
  target=$scratch/drop-asahi-target
  work=$scratch/drop-asahi-work
  rm -rf "$target" "$work"
  mkdir -p "$target/usr/share/omarchy/default/pacman/aarch64-apple" "$target/usr/bin" "$target/etc" "$work"
  printf '%s\n[asahi-alarm]\nServer = https://github.com/asahi-alarm/asahi-alarm/releases/download/aarch64\n\n[core]\nInclude = /etc/pacman.d/mirrorlist\n' \
    $'[options]\nArchitecture = auto\n\n[omarchy]\nServer = https://pkgs.omarchy.org/rc/$arch' \
    >"$target/usr/share/omarchy/default/pacman/aarch64-apple/pacman-edge.conf"
  printf 'Server = https://arm-rc-mirror.omarchy.org/$arch/$repo\n' \
    >"$target/usr/share/omarchy/default/pacman/aarch64-apple/mirrorlist-edge"
  printf '#!/bin/bash\n' >"$target/usr/bin/omarchy-mac-drop-asahi-alarm"
  chmod 0755 "$target/usr/bin/omarchy-mac-drop-asahi-alarm"
  field() { sed -n "s/^$1=//p" "$inputs_file"; }
  fail() { builder_fail "$@"; }
  write_installed_config
  ! grep -q 'asahi-alarm' "$target/etc/pacman.conf" ||
    fail "write_installed_config left [asahi-alarm] in /etc/pacman.conf"
  grep -q '^\[omarchy\]$' "$target/etc/pacman.conf" && grep -q '^\[core\]$' "$target/etc/pacman.conf" ||
    fail "write_installed_config dropped surrounding sections from /etc/pacman.conf"
  chmod 0644 "$target/usr/bin/omarchy-mac-drop-asahi-alarm"
  write_installed_config
  grep -q '^\[asahi-alarm\]$' "$target/etc/pacman.conf" ||
    fail "write_installed_config stripped [asahi-alarm] when the installed drop helper is not executable"
  rm -f "$target/usr/bin/omarchy-mac-drop-asahi-alarm"
  write_installed_config
  grep -q '^\[asahi-alarm\]$' "$target/etc/pacman.conf" ||
    fail "write_installed_config stripped [asahi-alarm] without the installed drop helper"
)
rm -f "$channel/candidates/m.pkg.tar.zst"
runtime_template ""
refused_order "the runtime ships no Apple pacman template for the channel" "a runtime without the template"
runtime_template "$RUNTIME_TEMPLATE"
pass "a runtime template that names other repositories than the pinned ones, or none, stops the build; retired [asahi-alarm] is stripped when omarchy-mac carries its drop helper"

# The resolution itself, where pacman exists (CI runs it in an Arch Linux
# container): a package both [omarchy] and Arch Linux ARM carry comes from
# [omarchy] in a channel image, as on the installed Mac.
if command -v pacman >/dev/null 2>&1; then
  sync_db() {
    local repository=$1 version=$2 tree=$scratch/db-$1
    mkdir -p "$tree/hyprland-$version" "$scratch/repos/$repository"
    printf '%%FILENAME%%\nhyprland-%s-aarch64.pkg.tar.zst\n\n%%NAME%%\nhyprland\n\n%%VERSION%%\n%s\n\n%%ARCH%%\naarch64\n\n%%CSIZE%%\n1\n' \
      "$version" "$version" >"$tree/hyprland-$version/desc"
    bsdtar -czf "$scratch/dbpath/sync/$repository.db" -C "$tree" "hyprland-$version"
  }
  mkdir -p "$scratch/dbpath/sync"
  sync_db omarchy 0.52.0-1
  sync_db extra 0.51.1-2
  for repository in omarchy-candidates core alarm aur omarchy-aarch64; do
    bsdtar -czf "$scratch/dbpath/sync/$repository.db" --files-from /dev/null
  done
  resolved() {
    pacman --config "$1" --dbpath "$scratch/dbpath" --noconfirm -Sp --print-format '%r %v' hyprland 2>/dev/null
  }
  (
    candidates=$channel/candidates
    field() { sed -n "s/^$1=//p" "$channel/inputs"; }
    fail() { builder_fail "$@"; }
    read_repository_order
    render_config "$scratch/repos" "$scratch/cache" >"$scratch/channel.conf"
    [[ $(resolved "$scratch/channel.conf") == "omarchy 0.52.0-1" ]] ||
      fail "a channel image takes hyprland from [omarchy]: $(resolved "$scratch/channel.conf")"
  )
  render_config "$scratch/repos" "$scratch/cache" >"$scratch/candidate.conf"
  [[ $(resolved "$scratch/candidate.conf") == "omarchy 0.52.0-1" ]] ||
    fail "a candidate set takes hyprland from [omarchy] too: $(resolved "$scratch/candidate.conf")"
  pass "pacman takes a package both [omarchy] and Arch Linux ARM carry from [omarchy], in a channel image and a candidate set"
elif [[ ${IMAGE_BUILDER_REQUIRE_PACMAN:-} == 1 ]]; then
  fail "pacman resolution of the repository order needs pacman (IMAGE_BUILDER_REQUIRE_PACMAN=1)"
else
  echo "skip - pacman resolution of the repository order (no pacman on this host)"
fi

# The boot transaction, where pacman exists, with omacom/omarchy-pkgs#1513's
# metadata: m1n1-aurora and uboot-aurora fill every virtual boot dependency
# themselves, so neither the packages m1n1-aurora replaces nor the stock Asahi
# ones are pulled in beside them, though every repository still carries them.
if command -v pacman >/dev/null 2>&1; then
  boot_db() {
    local repository=$1 tree=$scratch/boot-db-$1 entry name version fields
    shift
    rm -rf "$tree"
    mkdir -p "$tree" "$scratch/boot-dbpath/sync"
    for entry in "$@"; do
      IFS='|' read -r name version fields <<<"$entry"
      mkdir -p "$tree/$name-$version"
      {
        printf '%%FILENAME%%\n%s-%s-any.pkg.tar.zst\n\n%%NAME%%\n%s\n\n%%VERSION%%\n%s\n\n' "$name" "$version" "$name" "$version"
        printf '%%ARCH%%\nany\n\n%%CSIZE%%\n1\n\n%b' "$fields"
      } >"$tree/$name-$version/desc"
    done
    (cd "$tree" && bsdtar -czf "$scratch/boot-dbpath/sync/$repository.db" -- *)
  }
  boot_db omarchy-candidates \
    'm1n1-aurora|1.6.1.aurora20-3|%DEPENDS%\nasahi-scripts>=20260127.1\nuboot-asahi\n\n%PROVIDES%\nm1n1=1.6.1.aurora20\nm1n1-neo=1.6.1.aurora20\n\n%CONFLICTS%\nm1n1\naura\nm1n1-neo\n\n%REPLACES%\naura\nm1n1-neo\n\n' \
    'uboot-aurora|2026.07.aurora2-1|%PROVIDES%\nuboot-asahi=2026.07.aurora2\n\n%CONFLICTS%\nuboot-asahi\nuboot-asahi-j700\n\n' \
    'omarchy-mac-boot|20261023-1|%DEPENDS%\nasahi-scripts\nm1n1\nuboot-asahi\n\n'
  boot_db omarchy \
    'aura|0.1.0.r20261023-1|%PROVIDES%\nm1n1=1.6.1.aurora19\nm1n1-aurora=1.6.1.aurora19\nm1n1-neo=1.6.1.aurora19\n\n%CONFLICTS%\nm1n1\nm1n1-aurora\nm1n1-neo\n\n' \
    'm1n1-neo|1.6.1.aurora16-1|%PROVIDES%\nm1n1=1.6.1.aurora16\n\n%CONFLICTS%\nm1n1\n\n' \
    'aurora-scripts|20261023-1|%PROVIDES%\nasahi-scripts=20261023\n\n%CONFLICTS%\nasahi-scripts\n\n%REPLACES%\nasahi-scripts\n\n' \
    'aurora-fwextract|0.9.2-1|%DEPENDS%\naurora-scripts\n\n%PROVIDES%\nasahi-fwextract=0.9.2\n\n'
  {
    printf '[options]\nArchitecture = aarch64\nSigLevel = Never\n'
    for repository in omarchy-candidates omarchy; do
      printf '[%s]\nServer = file:///nonexistent/%s\n' "$repository" "$repository"
    done
  } >"$scratch/boot.conf"
  boot_resolved() {
    pacman --config "$scratch/boot.conf" --dbpath "$scratch/boot-dbpath" --noconfirm -Sp --print-format '%r %n' "$@" 2>&1 | sort
  }
  boot_set=(omarchy-candidates/m1n1-aurora omarchy-candidates/uboot-aurora omarchy-candidates/omarchy-mac-boot aurora-scripts)
  expected=$'omarchy aurora-scripts\nomarchy-candidates m1n1-aurora\nomarchy-candidates omarchy-mac-boot\nomarchy-candidates uboot-aurora'
  [[ $(boot_resolved "${boot_set[@]}") == "$expected" ]] ||
    fail "the boot transaction resolves to m1n1-aurora, uboot-aurora, aurora-scripts and nothing they replace: $(boot_resolved "${boot_set[@]}")"
  # No pinned repository carries the stock uboot-asahi: m1n1-aurora alone takes uboot-aurora.
  grep -Fxq 'omarchy-candidates uboot-aurora' <<<"$(boot_resolved omarchy-candidates/m1n1-aurora)" ||
    fail "m1n1-aurora alone pulls uboot-aurora: $(boot_resolved omarchy-candidates/m1n1-aurora)"
  pass "pacman resolves the boot set to m1n1-aurora, uboot-aurora and aurora-scripts, never aura, m1n1-neo, m1n1, uboot-asahi or asahi-scripts"
  # Edge (omacom/omarchy-pkgs#3025): [omarchy-candidates] holds aura, never m1n1-aurora, the Stage 1 source.
  rm -rf "$scratch/boot-dbpath" "$scratch"/boot-db-*
  boot_db omarchy-candidates \
    'aura|1.0.0b18.r20261203-2|%DEPENDS%\naurora-scripts>=20260127.1\nuboot-aurora\n\n%PROVIDES%\nm1n1=1.6.1.aurora23\nm1n1-aurora=1.6.1.aurora23\nm1n1-neo=1.6.1.aurora23\n\n%CONFLICTS%\nm1n1\nm1n1-aurora\nm1n1-neo\nlinux-aurora<7.3.0\n\n%REPLACES%\nm1n1-aurora\nm1n1-neo\n\n' \
    'linux-aurora|7.3.0.aurora0testedgeC-1|' \
    'uboot-aurora|2026.07.aurora6-1|%PROVIDES%\nuboot-asahi=2026.07.aurora6\n\n%CONFLICTS%\nuboot-asahi\nuboot-asahi-j700\n\n' \
    'omarchy-mac-boot|20261023-1|%DEPENDS%\nasahi-scripts\nm1n1\nuboot-asahi\n\n'
  boot_db omarchy \
    'm1n1-aurora|1.6.1.aurora23-4|%PROVIDES%\nm1n1=1.6.1.aurora23\nm1n1-neo=1.6.1.aurora23\n\n%CONFLICTS%\nm1n1\naura\nm1n1-neo\n\n%REPLACES%\nm1n1-neo\n\n' \
    'aurora-scripts|20260127.1-1|%PROVIDES%\nasahi-scripts=20260127.1\n\n'
  expected=$'omarchy aurora-scripts\nomarchy-candidates aura\nomarchy-candidates linux-aurora\nomarchy-candidates omarchy-mac-boot\nomarchy-candidates uboot-aurora'
  resolved=$(boot_resolved omarchy-candidates/aura omarchy-candidates/linux-aurora omarchy-candidates/uboot-aurora omarchy-candidates/omarchy-mac-boot)
  [[ $resolved == "$expected" ]] || fail "the edge boot transaction resolves to aura with the 7.3 kernel, never m1n1-aurora: $resolved"
  pass "pacman resolves the edge boot set to aura, the 7.3 kernel and uboot-aurora, never m1n1-aurora or m1n1"
elif [[ ${IMAGE_BUILDER_REQUIRE_PACMAN:-} == 1 ]]; then
  fail "pacman resolution of the boot transaction needs pacman (IMAGE_BUILDER_REQUIRE_PACMAN=1)"
else
  echo "skip - pacman resolution of the boot transaction (no pacman on this host)"
fi

# Every image stages the engine's matched J700 board contract from the authenticated m1n1-aurora package.
(
  candidates=$scratch/board-boot-inputs
  target=$scratch/board-boot-target
  mkdir -p "$candidates" "$target/usr/share/m1n1-aurora/stage1" "$target/usr/share/aura/stage1" "$target/boot/efi/m1n1"
  echo '{}' >"$candidates/import.json"
  printf 'authenticated raw Stage 1' >"$target/usr/share/m1n1-aurora/stage1/m1n1-raw.bin"
  printf 'legacy installer copy' >"$target/usr/share/aura/stage1/aura-raw.bin"
  printf 'assembled Stage 2' >"$target/boot/efi/m1n1/boot.bin"
  stage_board_boot_payloads
  cmp "$target/usr/share/m1n1-aurora/stage1/m1n1-raw.bin" "$target/boot/efi/aurora/stage1-j700.bin" || exit 1
  cmp "$target/boot/efi/m1n1/boot.bin" "$target/boot/efi/m1n1/boot-j700.bin" || exit 1
  rm "$target/usr/share/m1n1-aurora/stage1/m1n1-raw.bin"
  if (fail() { builder_fail "$@"; }; stage_board_boot_payloads) >/dev/null 2>&1; then
    exit 1
  fi
) || fail "the J700 boot payloads are missing or mismatched"
pass "every image stages matched J700 board payloads from the canonical Stage 1 and rejects a missing one"

# An edge set installs aura but stages the Neo's raw Stage 1 from m1n1-aurora's
# frozen archive (omacom/omarchy-pkgs#3025), never aura's own Stage 1.
(
  candidates=$scratch/edge-board-inputs
  target=$scratch/edge-board-target
  work=$scratch/edge-board-work
  mkdir -p "$candidates/archive/usr/share/m1n1-aurora/stage1" "$target/usr/share/aura/stage1" "$target/boot/efi/m1n1" "$work"
  printf 'm1n1-aurora raw Stage 1' >"$candidates/archive/usr/share/m1n1-aurora/stage1/m1n1-raw.bin"
  (cd "$candidates/archive" && bsdtar -cJf "$candidates/m1n1-aurora-1.6.1.aurora23-4-aarch64.pkg.tar.xz" usr)
  printf '%s\n' '{"boot_loader": {"stage2": "aura", "stage1": "m1n1-aurora"}, "packages": [' \
    '{"name": "aura", "version": "1.0.0b18.r20261203-2", "filename": "aura-1.0.0b18.r20261203-2-aarch64.pkg.tar.xz", "group": "boot"},' \
    '{"name": "m1n1-aurora", "version": "1.6.1.aurora23-4", "filename": "m1n1-aurora-1.6.1.aurora23-4-aarch64.pkg.tar.xz", "group": "stage1"}]}' \
    >"$candidates/import.json"
  printf 'aura raw Stage 1' >"$target/usr/share/aura/stage1/aura-raw.bin"
  printf 'aura Stage 2 bundle' >"$target/boot/efi/m1n1/boot.bin"
  stage_board_boot_payloads
  [[ $(<"$target/boot/efi/aurora/stage1-j700.bin") == "m1n1-aurora raw Stage 1" ]] || exit 1
  cmp "$target/boot/efi/m1n1/boot.bin" "$target/boot/efi/m1n1/boot-j700.bin" || exit 1
  [[ $(installed_set .name) == aura && $(candidate_names stage1) == m1n1-aurora ]] || exit 1
  refused=$(refused_names | paste -sd' ' -)
  [[ " $refused " == *" m1n1-aurora "* && " $refused " != *" aura "* ]] || exit 1
  jq '.packages |= map(select(.group != "stage1"))' "$candidates/import.json" >"$work/import.json"
  cp "$work/import.json" "$candidates/import.json"
  if (fail() { builder_fail "$@"; }; stage_board_boot_payloads) >/dev/null 2>&1; then
    exit 1
  fi
) || fail "an edge image stages the Neo's Stage 1 from m1n1-aurora's archive beside aura"
pass "an edge image installs aura, refuses m1n1-aurora, and stages the Neo's raw Stage 1 from m1n1-aurora's archive"
refused=$(refused_names | paste -sd' ' -)
[[ " $refused " == *" aura "* && " $refused " != *" m1n1-aurora "* ]] ||
  fail "a set without a boot loader record keeps m1n1-aurora and refuses aura: $refused"
pass "a set without a boot loader record (candidate sets) keeps m1n1-aurora and refuses aura"

# An image whose Stage 2 is aura stages its Mach-O Stage 1 and the confined Stage 2 for M4 and later.
(
  target=$scratch/confined-boot-target
  mkdir -p "$target/usr/share/aura/stage1" "$target/boot/efi/m1n1"
  kernel() { # kernel <version>: the installed linux-aurora
    rm -rf "$target"/var/lib/pacman/local/linux-aurora-*
    mkdir -p "$target/var/lib/pacman/local/linux-aurora-$1"
    printf '%%NAME%%\nlinux-aurora\n\n%%VERSION%%\n%s\n' "$1" >"$target/var/lib/pacman/local/linux-aurora-$1/desc"
  }
  kernel 7.3.0.aurora0testedgeC-1
  printf 'assembled Stage 2' >"$target/boot/efi/m1n1/boot.bin"
  stage_confined_boot_payloads
  [[ ! -e $target/boot/efi/aurora/stage1.macho && ! -e $target/boot/efi/m1n1/boot-ctxr.bin ]] || exit 1
  printf 'aura linker Mach-O' >"$target/usr/share/aura/stage1/aura.macho"
  printf 'aura Mach-O boot object' >"$target/usr/share/aura/stage1/aura-boot.macho"
  stage_confined_boot_payloads
  [[ ! -e $target/boot/efi/aurora/stage1.macho && ! -e $target/boot/efi/m1n1/boot-ctxr.bin ]] || exit 1
  if command -v vercmp >/dev/null 2>&1; then
    mkdir -p "$target/var/lib/pacman/local/aura-1.0.0b6-1"
    printf '%%NAME%%\naura\n\n%%VERSION%%\n1.0.0b6-1\n' >"$target/var/lib/pacman/local/aura-1.0.0b6-1/desc"
    stage_confined_boot_payloads
    [[ ! -e $target/boot/efi/m1n1/boot-ctxr.bin ]] || exit 1
    rm -r "$target/var/lib/pacman/local/aura-1.0.0b6-1"
    mkdir -p "$target/var/lib/pacman/local/aura-1.0.0b13.r20261118.edgeB2-1"
    printf '%%NAME%%\naura\n\n%%VERSION%%\n1.0.0b13.r20261118.edgeB2-1\n' \
      >"$target/var/lib/pacman/local/aura-1.0.0b13.r20261118.edgeB2-1/desc"
    stage_confined_boot_payloads
    cmp "$target/boot/efi/m1n1/boot.bin" "$target/boot/efi/m1n1/boot-ctxr.bin" || exit 1
    rm -r "$target/var/lib/pacman/local" "$target/boot/efi/m1n1/boot-ctxr.bin" "$target/boot/efi/aurora/stage1.macho"
  fi
  : >"$target/usr/share/aura/monitor-free"
  # A monitor-free aura beside a kernel older than 7.3 would boot an M4 on one CPU.
  for old in 7.2.11.aurora16-1 1:7.2.11-2; do
    kernel "$old"
    if (fail() { builder_fail "$@"; }; stage_confined_boot_payloads) >/dev/null 2>&1; then
      exit 1
    fi
  done
  rm -rf "$target"/var/lib/pacman/local/linux-aurora-*
  if (fail() { builder_fail "$@"; }; stage_confined_boot_payloads) >/dev/null 2>&1; then
    exit 1
  fi
  kernel 7.4.1.aurora2-1
  stage_confined_boot_payloads
  cmp "$target/usr/share/aura/stage1/aura-boot.macho" "$target/boot/efi/aurora/stage1.macho" || exit 1
  cmp "$target/boot/efi/m1n1/boot.bin" "$target/boot/efi/m1n1/boot-ctxr.bin" || exit 1
  truncate -s $(( (16 << 20) + 1 )) "$target/boot/efi/m1n1/boot.bin"
  if (fail() { builder_fail "$@"; }; stage_confined_boot_payloads) >/dev/null 2>&1; then
    exit 1
  fi
) || fail "the M4 boot payloads are missing, mismatched or oversized"
pass "a monitor-free aura image (marker or version) on linux-aurora 7.3 or later stages aura-boot.macho, never the linker aura.macho, and the confined Stage 2; others stage neither; an older kernel or over 16 MiB is refused"

# Base runtime requests must resolve to the same reviewed stack as Apple requests.
(
  candidates=$scratch/runtime-inputs
  mkdir -p "$candidates"
  printf '%s\n' '{"packages":[{"name":"mesa-aurora"},{"name":"vulkan-aurora"},{"name":"aurora-bless"}]}' >"$candidates/import.json"
  [[ $(qualified mesa vulkan-asahi asahi-bless | paste -sd' ' -) == "omarchy-candidates/mesa-aurora omarchy-candidates/vulkan-aurora omarchy-candidates/aurora-bless" ]] || exit 1
  runtime_lists() { printf '%s\n' mesa; }
  target_pacman() { [[ $* == "-Sp --print-format x omarchy-candidates/mesa-aurora" ]]; }
  available_base
  [[ ${base_names[*]} == "omarchy-candidates/mesa-aurora" ]]
) || fail "a base package request bypasses the reviewed Mesa archive"
pass "base and Apple runtime requests use the reviewed Mesa, Vulkan and bless packages"

# The runtime transaction carries the reviewed Mesa, so stock mesa never installs
# and the Apple set needs no conflict prompt.
(
  candidates=$scratch/runtime-mesa
  mkdir -p "$candidates"
  printf '%s\n' '{"packages":[{"name":"omarchy-dev","role":"omarchy"},{"name":"mesa-aurora"},{"name":"vulkan-aurora"}]}' >"$candidates/import.json"
  mount_api() { :; }
  unmount_api() { :; }
  target_pacman() { printf '%s\n' "$*" >"$scratch/runtime-transaction"; }
  base_names=(hyprland)
  install_runtime
  [[ $(<"$scratch/runtime-transaction") == "-S omarchy-candidates/omarchy-dev hyprland omarchy-candidates/mesa-aurora omarchy-candidates/vulkan-aurora" ]]
) || fail "the runtime transaction does not carry the reviewed Mesa"
pass "the runtime installs the reviewed Mesa and Vulkan"

# The container starts without python3; the inputs check (channel_set.py lane)
# runs only once the toolchain is in place.
! declare -f container_main | grep -q 'mac-image-inputs" check' ||
  fail "container_main checks /inputs before the toolchain has python3"
declare -f build_payload | awk '/prepare_toolchain/ { toolchain = NR } /mac-image-inputs" check/ { check = NR }
  END { exit !(toolchain && check > toolchain) }' ||
  fail "build_payload checks /inputs after prepare_toolchain"
pass "the in-container inputs check waits for the toolchain's python3"

# An edge candidate build refuses uboot-aurora below the edge floor during host
# import (including --dry-run) before any container or download, while aurora13
# on edge and aurora12 on rc still pass --dry-run.
cand_root=$scratch/cand-root
mkdir -p "$cand_root"
cp -R "$here/bin" "$here/builder" "$cand_root/"
python3 - "$here" "$scratch/cand-fixtures" "$cand_root/builder/candidate-trust" <<'PY'
import json, shutil, sys
from pathlib import Path
root, out, trust_dest = Path(sys.argv[1]), Path(sys.argv[2]), Path(sys.argv[3])
sys.path.insert(0, str(root / "test"))
import fixtures
signer = fixtures.Signer(out / "signer")
try:
    for label, version in (("aurora12", "2026.07.aurora12-1"), ("aurora13", "2026.07.aurora13-1")):
        d = out / label
        receipt_sha = fixtures.make_set(d, signer, versions={"uboot-aurora": version})
        receipt = json.loads((d / "signing.json").read_text())
        manifest = json.loads((d / "manifest.json").read_text())
        for lane, extra, omarchy_url, alarm_url in (
            ("edge", "", "https://pkgs.omarchy.org/edge/$arch", "https://ca.us.mirror.archlinuxarm.org/$arch/$repo"),
            ("rc", "release_tag=v4.5.0-rc2\nmac_revision=1\n", "https://pkgs.omarchy.org/rc/$arch",
             "https://arm-rc-mirror.omarchy.org/$arch/$repo"),
        ):
            (out / f"{label}-{lane}.inputs").write_text(
                f"format=3\n"
                f"resolved_at=2026-10-14T00:00:00Z\n"
                f"candidate_set={manifest['set']}\n"
                f"candidate_source_commit={fixtures.SOURCE}\n"
                f"candidate_signer={signer.fingerprint}\n"
                f"candidate_receipt_sha256={receipt_sha}\n"
                f"candidate_manifest_sha256={receipt['manifest_sha256']}\n"
                f"omarchy_channel={lane}\n"
                f"omarchy_server={omarchy_url}\n"
                f"omarchy_db_sha256={'1' * 64}\n"
                f"{extra}"
                f"alarm_server={alarm_url}\n"
                f"alarm_core_db_sha256={'3' * 64}\n"
                f"alarm_extra_db_sha256={'4' * 64}\n"
                f"alarm_alarm_db_sha256={'5' * 64}\n"
                f"alarm_aur_db_sha256={'6' * 64}\n"
                f"alarm_rootfs_sha256={'9' * 64}\n"
            )
    for item in ("policy.json", "public.asc"):
        shutil.copy2(signer.trust / item, trust_dest / item)
finally:
    signer.close()
PY
refusal=$( (ROOT=$cand_root; command() { return 0; }; fail() { builder_fail "$@"; }
  host_main --inputs "$scratch/cand-fixtures/aurora12-edge.inputs" \
    --candidates "$scratch/cand-fixtures/aurora12" --dry-run "$scratch/out-edge-old") 2>&1 >/dev/null) &&
  fail "build-mac-image --dry-run accepts an edge candidate set with uboot-aurora 2026.07.aurora12-1"
[[ $refusal == *"uboot-aurora 2026.07.aurora12-1 is below the minimum 2026.07.aurora13"* ]] ||
  fail "build-mac-image --dry-run names the edge uboot-aurora minimum on refusal: $refusal"
[[ ! -e $scratch/out-edge-old ]] || fail "a refused candidate dry-run creates no output directory"
ok_edge=$( (ROOT=$cand_root; command() { return 0; }; fail() { builder_fail "$@"; }
  host_main --inputs "$scratch/cand-fixtures/aurora13-edge.inputs" \
    --candidates "$scratch/cand-fixtures/aurora13" --dry-run "$scratch/out-edge-ok") 2>&1) ||
  fail "build-mac-image --dry-run accepts an edge candidate set with uboot-aurora 2026.07.aurora13-1: $ok_edge"
[[ $ok_edge == *"Would build the Apple Silicon image of"* ]] || fail "edge aurora13 dry-run output: $ok_edge"
ok_rc=$( (ROOT=$cand_root; command() { return 0; }; fail() { builder_fail "$@"; }
  host_main --inputs "$scratch/cand-fixtures/aurora12-rc.inputs" \
    --candidates "$scratch/cand-fixtures/aurora12" --dry-run "$scratch/out-rc-old") 2>&1) ||
  fail "build-mac-image --dry-run accepts an rc candidate set with uboot-aurora 2026.07.aurora12-1: $ok_rc"
[[ $ok_rc == *"Would build the Apple Silicon image of"* ]] || fail "rc aurora12 dry-run output: $ok_rc"
pass "build-mac-image --dry-run refuses an edge candidate set with uboot-aurora below 2026.07.aurora13 while allowing aurora13 on edge and aurora12 on rc"
