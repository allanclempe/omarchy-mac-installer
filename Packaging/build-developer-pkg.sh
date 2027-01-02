#!/bin/bash
# Package an explicitly marked local developer app without production keys.
set -euo pipefail

fail() { echo "build-developer-pkg: $*" >&2; exit 1; }
[[ $# == 2 ]] || fail "usage: build-developer-pkg.sh APP OUTPUT.pkg"
directory="$(cd "$(dirname "$0")" && pwd -P)"
source "$directory/identity.conf"
app="$(cd "$1" && pwd -P)"
output="$2"
[[ $output == /* ]] || output="$PWD/$output"
[[ ! -e $output ]] || fail "output already exists"
[[ $(/usr/bin/plutil -extract OmarchyDeveloperBuild raw -o - "$app/Contents/Info.plist") == true ]] \
  || fail "app is not an explicit developer build"
[[ $(/usr/bin/plutil -extract CFBundleIdentifier raw -o - "$app/Contents/Info.plist") == "$INSTALLER_APP_IDENTIFIER" ]] \
  || fail "unexpected app identifier"
/usr/bin/codesign --verify --deep --strict "$app"
version="$(/usr/bin/plutil -extract CFBundleShortVersionString raw -o - "$app/Contents/Info.plist")"
work="$(mktemp -d "${TMPDIR:-/tmp}/omarchy-developer-pkg.XXXXXX")"
trap 'rm -rf "$work"' EXIT
mkdir -p "$work/root/Applications" "$work/root/Library/LaunchDaemons" \
  "$work/root/Library/PrivilegedHelperTools"
chmod 0755 "$work/root/Library/PrivilegedHelperTools"
/usr/bin/ditto "$app" "$work/root/Applications/$INSTALLER_APP_NAME.app"
helper_source="$app/Contents/Library/LaunchServices/$INSTALLER_HELPER_IDENTIFIER"
helper_installed_path="/Library/PrivilegedHelperTools/$INSTALLER_HELPER_IDENTIFIER"
[[ -f $helper_source ]] || fail "app is missing bundled helper"
# Older team-signed helpers ignore OMARCHY_HELPER_INSTALLED_BY_PACKAGE and
# would self-uninstall from /Library/PrivilegedHelperTools after a removal,
# deleting their pinned decoder requirement.
LC_ALL=C /usr/bin/grep -aFq OMARCHY_HELPER_INSTALLED_BY_PACKAGE "$helper_source" \
  || fail "bundled helper does not support OMARCHY_HELPER_INSTALLED_BY_PACKAGE; rebuild the app from this checkout"
/usr/bin/install -m 0544 "$helper_source" "$work/root$helper_installed_path"
/usr/bin/codesign --verify --strict "$work/root$helper_installed_path"
plist="$work/root/Library/LaunchDaemons/$INSTALLER_HELPER_IDENTIFIER.plist"
"$directory/pkg/derive-daemon-plist" "$app" "$plist" /Applications >/dev/null
# Install the developer helper in /Library/PrivilegedHelperTools instead of
# pointing Program into /Applications: dragging a newer signed .dmg into
# /Applications then leaves the older developer binary at Program so SMJobBless
# sees a lower build and replaces both the binary and this LaunchDaemon plist
# once the developer daemon is stopped (for example after a restart).
/usr/bin/plutil -replace Program -string "$helper_installed_path" "$plist"
requirement="$(/usr/bin/plutil -extract EnvironmentVariables.OMARCHY_CLIENT_CODE_SIGNING_REQUIREMENT raw -o - "$plist")"
[[ -n $requirement && $requirement != *REPLACED_DURING_PACKAGING* ]] \
  || fail "app has no completed client requirement"
/usr/bin/codesign --verify --strict -R="$requirement" "$app"
# Ad-hoc identifiers do not identify a particular build. Bind the root daemon
# to the copied, already-signed application's exact code hash.
client_hash=$(/usr/bin/codesign --display --verbose=4 "$app" 2>&1 | sed -n 's/^CDHash=//p')
[[ $client_hash =~ ^[0-9a-f]{40,64}$ ]] || fail "cannot read the developer app code hash"
requirement="$requirement and cdhash H\"$client_hash\""
/usr/bin/plutil -replace EnvironmentVariables.OMARCHY_CLIENT_CODE_SIGNING_REQUIREMENT \
  -string "$requirement" "$plist"
/usr/bin/codesign --verify --strict -R="$requirement" "$app"
# Likewise the restore-image decoder the root daemon hands the engine.
decoder="$app/Contents/Helpers/omarchy-restore-image"
decoder_hash=$(/usr/bin/codesign --display --verbose=4 "$decoder" 2>&1 | sed -n 's/^CDHash=//p')
[[ $decoder_hash =~ ^[0-9a-f]{40,64}$ ]] || fail "cannot read the developer decoder code hash"
decoder_requirement="identifier \"$INSTALLER_RESTORE_IMAGE_IDENTIFIER\" and cdhash H\"$decoder_hash\""
/usr/bin/codesign --verify --strict -R="$decoder_requirement" "$decoder"
/usr/bin/plutil -replace EnvironmentVariables.OMARCHY_RESTORE_IMAGE_REQUIREMENT \
  -string "$decoder_requirement" "$plist"
# Mark the LaunchDaemon job as package-installed so team-signed developer
# packages keep their helper (and pinned decoder requirement) registered after
# a removal instead of self-uninstalling like an SMJobBless-installed helper.
/usr/bin/plutil -replace EnvironmentVariables.OMARCHY_HELPER_INSTALLED_BY_PACKAGE \
  -string "1" "$plist"
chmod 0644 "$plist"
# Verify the finished LaunchDaemon plist before packaging.
verified_program="$(/usr/bin/plutil -extract Program raw -o - "$plist")"
[[ $verified_program == "$helper_installed_path" ]] \
  || fail "finished daemon plist Program mismatch: $verified_program"
verified_pkg_marker="$(/usr/bin/plutil -extract EnvironmentVariables.OMARCHY_HELPER_INSTALLED_BY_PACKAGE raw -o - "$plist")"
[[ $verified_pkg_marker == "1" ]] \
  || fail "finished daemon plist missing package-installed marker"
verified_client_req="$(/usr/bin/plutil -extract EnvironmentVariables.OMARCHY_CLIENT_CODE_SIGNING_REQUIREMENT raw -o - "$plist")"
[[ $verified_client_req == "$requirement" && $verified_client_req == *"cdhash H\"$client_hash\""* ]] \
  || fail "finished daemon plist client requirement missing cdhash pin"
verified_decoder_req="$(/usr/bin/plutil -extract EnvironmentVariables.OMARCHY_RESTORE_IMAGE_REQUIREMENT raw -o - "$plist")"
[[ $verified_decoder_req == "$decoder_requirement" && $verified_decoder_req == *"cdhash H\"$decoder_hash\""* ]] \
  || fail "finished daemon plist decoder requirement missing cdhash pin"
/usr/bin/ditto "$directory/pkg/scripts" "$work/scripts"
install -m 0644 "$directory/identity.conf" "$work/scripts/identity.conf"
/usr/bin/pkgbuild --analyze --root "$work/root" "$work/components.plist"
component_index=0
while /usr/bin/plutil -extract "$component_index.RootRelativeBundlePath" raw -o - "$work/components.plist" >/dev/null 2>&1; do
  /usr/bin/plutil -replace "$component_index.BundleIsRelocatable" -bool false "$work/components.plist"
  component_index=$((component_index + 1))
done
(( component_index > 0 )) || fail "package contains no application bundles"
mkdir -p "$(dirname "$output")"
/usr/bin/pkgbuild \
  --root "$work/root" --component-plist "$work/components.plist" \
  --scripts "$work/scripts" --identifier "$INSTALLER_PKG_IDENTIFIER.developer" \
  --version "$version" --install-location / --ownership recommended "$output"
printf 'Built unsigned local developer package: %s\n' "$output"
/usr/bin/shasum -a 256 "$output"
