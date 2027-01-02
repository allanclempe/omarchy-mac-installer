#!/bin/bash

set -euo pipefail

source "$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)/base-test.sh"
source "$ROOT/Packaging/identity.conf"
helper_id=$INSTALLER_HELPER_IDENTIFIER
app_id=$INSTALLER_APP_IDENTIFIER

test_tmp=$(mktemp -d)
trap 'rm -rf "$test_tmp"' EXIT

pkg_dir=$ROOT/Packaging/pkg
derive=$pkg_dir/derive-daemon-plist

make_app() {
  local app=$1 bundle_program=$2 helper=${3:-Contents/Library/LaunchServices/$helper_id}
  mkdir -p "$app/Contents/Library/LaunchDaemons" "$app/$(dirname "$helper")"
  printf '#!/bin/sh\n' >"$app/$helper"
  python3 - "$app/Contents/Library/LaunchDaemons/$helper_id.plist" "$bundle_program" "$helper_id" "$app_id" <<'PY'
import plistlib, sys
plistlib.dump({
    "Label": sys.argv[3],
    "BundleProgram": sys.argv[2],
    "MachServices": {sys.argv[3]: True},
    "UserName": "root",
    "KeepAlive": False,
    "AssociatedBundleIdentifiers": [sys.argv[4]],
    "EnvironmentVariables": {"OMARCHY_CLIENT_CODE_SIGNING_REQUIREMENT": "anchor apple generic"},
}, open(sys.argv[1], "wb"))
PY
}

read_plist() {
  python3 -c 'import plistlib, sys, json; print(json.dumps(plistlib.load(open(sys.argv[1], "rb")), sort_keys=True))' "$1"
}

app="$test_tmp/$INSTALLER_APP_NAME.app"
make_app "$app" Contents/Library/LaunchServices/$helper_id
out=$test_tmp/daemon.plist
program=$("$derive" "$app" "$out" /Applications)
[[ $program == "/Applications/$INSTALLER_APP_NAME.app/Contents/Library/LaunchServices/$helper_id" ]] ||
  fail "the derived daemon Program is the helper's absolute path under /Applications"
derived=$(read_plist "$out")
grep -Fq "\"Program\": \"/Applications/$INSTALLER_APP_NAME.app/Contents/Library/LaunchServices/$helper_id\"" <<<"$derived" ||
  fail "the derived plist records the absolute Program"
! grep -Fq '"BundleProgram"' <<<"$derived" || fail "the derived plist drops the bundle-relative BundleProgram"
grep -Fq "\"Label\": \"$helper_id\"" <<<"$derived" || fail "the derived plist keeps the Label"
grep -Fq "\"$helper_id\": true" <<<"$derived" || fail "the derived plist keeps the Mach service"
grep -Fq '"UserName": "root"' <<<"$derived" || fail "the derived plist keeps the root UserName"
grep -Fq 'OMARCHY_CLIENT_CODE_SIGNING_REQUIREMENT' <<<"$derived" || fail "the derived plist keeps the client requirement"
grep -Fq "\"AssociatedBundleIdentifiers\": [\"$app_id\"]" <<<"$derived" ||
  fail "the derived plist keeps AssociatedBundleIdentifiers"
pass "the system daemon plist is derived with an absolute Program inside the installed app"

app_missing="$test_tmp/Missing.app"
make_app "$app_missing" Contents/Library/LaunchServices/$helper_id
rm "$app_missing/Contents/Library/LaunchServices/$helper_id"
if "$derive" "$app_missing" "$test_tmp/missing.plist" /Applications >/dev/null 2>&1; then
  fail "derivation rejects a helper that is missing inside the app"
fi
app_escape="$test_tmp/Escape.app"
make_app "$app_escape" ../../../usr/bin/true
if "$derive" "$app_escape" "$test_tmp/escape.plist" /Applications >/dev/null 2>&1; then
  fail "derivation rejects a BundleProgram that escapes the bundle"
fi
app_absolute="$test_tmp/Absolute.app"
make_app "$app_absolute" /usr/bin/true
if "$derive" "$app_absolute" "$test_tmp/absolute.plist" /Applications >/dev/null 2>&1; then
  fail "derivation rejects an absolute BundleProgram"
fi
pass "derivation fails closed on missing, escaping, or absolute helper paths"

! grep -Eq 'launchctl bootstrap system "\$PLIST" 2>/dev/null \|\|' "$pkg_dir/scripts/postinstall" ||
  fail "postinstall no longer hides launchctl bootstrap failures"
grep -Fq 'exit 1' "$pkg_dir/scripts/postinstall" || fail "postinstall fails the package when the daemon cannot load"
grep -Fq 'derive-daemon-plist' "$pkg_dir/build-pkg.sh" || fail "build-pkg.sh derives the daemon plist"
grep -Fq 'daemon Program must be an absolute path' "$pkg_dir/build-pkg.sh" || fail "build-pkg.sh fails on a non-absolute daemon Program"
pass "the package builder and postinstall fail closed on an unloadable daemon"

dev_pkg=$ROOT/Packaging/build-developer-pkg.sh
grep -Fq '/Library/PrivilegedHelperTools/$INSTALLER_HELPER_IDENTIFIER' "$dev_pkg" ||
  fail "build-developer-pkg.sh installs the developer helper under /Library/PrivilegedHelperTools"
grep -Fq 'chmod 0755 "$work/root/Library/PrivilegedHelperTools"' "$dev_pkg" ||
  fail "build-developer-pkg.sh sets 0755 on /Library/PrivilegedHelperTools"
grep -Fq '/usr/bin/install -m 0544 "$helper_source" "$work/root$helper_installed_path"' "$dev_pkg" ||
  fail "build-developer-pkg.sh copies the bundled helper with 0544 permissions"
grep -Fq '/usr/bin/plutil -replace Program -string "$helper_installed_path" "$plist"' "$dev_pkg" ||
  fail "build-developer-pkg.sh points the developer daemon Program at /Library/PrivilegedHelperTools"
grep -Fq 'EnvironmentVariables.OMARCHY_HELPER_INSTALLED_BY_PACKAGE' "$dev_pkg" ||
  fail "build-developer-pkg.sh marks the LaunchDaemon job as package-installed"
grep -Fq 'grep -aFq OMARCHY_HELPER_INSTALLED_BY_PACKAGE "$helper_source"' "$dev_pkg" ||
  fail "build-developer-pkg.sh rejects older helpers that predate the package-installed marker"
verify_line=$(grep -n 'verified_decoder_req=' "$dev_pkg" | head -n 1 | cut -d: -f1)
pkgbuild_line=$(grep -n '/usr/bin/pkgbuild ' "$dev_pkg" | head -n 1 | cut -d: -f1)
[[ -n $verify_line && -n $pkgbuild_line ]] && (( verify_line < pkgbuild_line )) ||
  fail "build-developer-pkg.sh verifies the finished plist before invoking pkgbuild"
grep -Fq 'verified_program == "$helper_installed_path"' "$dev_pkg" ||
  fail "build-developer-pkg.sh verifies finished plist Program"
grep -Fq 'verified_pkg_marker == "1"' "$dev_pkg" ||
  fail "build-developer-pkg.sh verifies finished plist package-installed marker"
grep -Fq 'verified_client_req == "$requirement"' "$dev_pkg" ||
  fail "build-developer-pkg.sh verifies finished plist client requirement"
grep -Fq 'verified_decoder_req == "$decoder_requirement"' "$dev_pkg" ||
  fail "build-developer-pkg.sh verifies finished plist decoder requirement"
pass "build-developer-pkg.sh source checks cover helper isolation, marker guard, and finished-plist verification"

# Exercise the documented manual cleanup command with a stub launchctl so
# deletions only happen when launchctl print confirms the job is absent (113),
# and verify PlainLanguage.helperCleanupCommand matches Packaging/README.md.
readme_cmd=$(python3 - "$ROOT/Packaging/README.md" "$ROOT/Sources/OmarchyInstallerUXCore/PlainLanguage.swift" "$helper_id" <<'PY'
import re, sys
readme = open(sys.argv[1], encoding="utf-8").read()
m = re.search(r"`sudo sh -c '([^']+)'`", readme)
assert m, "cleanup command not found in Packaging/README.md"
readme_cmd = m.group(1)

swift = open(sys.argv[2], encoding="utf-8").read()
sm = re.search(r'public static let helperCleanupCommand =\s*\n\s*"((?:[^"\\]|\\.)*)"', swift)
assert sm, "helperCleanupCommand not found in PlainLanguage.swift"
helper_id = sys.argv[3]
swift_cmd = sm.group(1)
swift_cmd = swift_cmd.replace(r'\(InstallerProductIdentity.helperIdentifier)', helper_id)
swift_cmd = swift_cmd.replace(
    r'\(InstallerProductIdentity.systemLaunchDaemonPath)',
    f'/Library/LaunchDaemons/{helper_id}.plist',
)
swift_cmd = swift_cmd.replace(r'\"', '"')
expected = f"sudo sh -c '{readme_cmd}'"
assert swift_cmd == expected, f"Swift/README cleanup command drift:\n  swift:  {swift_cmd}\n  readme: {expected}"
print(readme_cmd)
PY
)

run_cleanup_case() {
  local mode=$1 expect_rc=$2 expect_removed=$3
  local case_dir="$test_tmp/cleanup $mode"
  mkdir -p "$case_dir/bin" "$case_dir/Library/LaunchDaemons" "$case_dir/Library/PrivilegedHelperTools"
  local plist_file="$case_dir/Library/LaunchDaemons/$helper_id.plist"
  local bin_file="$case_dir/Library/PrivilegedHelperTools/$helper_id"
  printf 'plist\n' >"$plist_file"
  printf 'bin\n' >"$bin_file"
  cat >"$case_dir/bin/launchctl" <<EOF
#!/bin/sh
if [ "\$1" = "bootout" ]; then
  case "$mode" in
    unloaded) exit 0 ;;
    absent) exit 113 ;;
    still_loaded) exit 1 ;;
  esac
elif [ "\$1" = "print" ]; then
  case "$mode" in
    unloaded|absent) exit 113 ;;
    still_loaded) exit 0 ;;
  esac
fi
exit 2
EOF
  chmod +x "$case_dir/bin/launchctl"
  local rewritten="${readme_cmd//\/Library\//./Library/}"
  local rc=0
  (cd "$case_dir" && PATH="./bin:$PATH" sh -c "$rewritten") >/dev/null 2>&1 || rc=$?
  [[ $rc == "$expect_rc" ]] || fail "cleanup ($mode) exited $rc, expected $expect_rc"
  if [[ $expect_removed == "yes" ]]; then
    [[ ! -e $plist_file && ! -e $bin_file ]] || fail "cleanup ($mode) left files behind"
  else
    [[ -e $plist_file && -e $bin_file ]] || fail "cleanup ($mode) deleted files while service remained loaded"
  fi
}

run_cleanup_case unloaded 0 yes
run_cleanup_case absent 0 yes
run_cleanup_case still_loaded 1 no
pass "manual cleanup command deletes service files only after launchctl print confirms exit 113"
