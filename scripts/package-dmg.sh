#!/bin/bash
set -euo pipefail

cd "$(dirname "$0")/.."

configuration="${CONFIGURATION:-release}"
sign_identity="${SIGN_IDENTITY:--}"
notary_profile="${NOTARY_PROFILE:-}"

if [[ -n "$notary_profile" && "$sign_identity" == "-" ]]; then
  echo "NOTARY_PROFILE requires SIGN_IDENTITY: notarization needs a Developer ID signature" >&2
  exit 1
fi

bash scripts/build-app.sh "$configuration"

app="build/Stat3.app"
if [[ ! -d "$app" ]]; then
  echo "missing app bundle: $app" >&2
  exit 1
fi
version="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$app/Contents/Info.plist")"
dmg_version="${RELEASE_VERSION:-$version}"
if [[ ! "$dmg_version" =~ ^[0-9]+\.[0-9]+(\.[0-9]+)?(-[0-9A-Za-z-]+(\.[0-9A-Za-z-]+)*)?$ ]]; then
  echo "RELEASE_VERSION must be a semver string such as 0.1.0 or 0.1.0-beta.1 (got: $dmg_version)" >&2
  exit 1
fi
dmg="build/Stat3-${dmg_version}.dmg"

work_dir="$(mktemp -d)"
staging="$work_dir/staging"
staged_dmg="$work_dir/Stat3-${dmg_version}.dmg"
tmp_dmg=""
mkdir -p "$staging"
trap 'rm -rf "$work_dir" ${tmp_dmg:+"$tmp_dmg"}' EXIT
# Copy without resource forks or Finder metadata: codesign rejects both inside a mounted image.
ditto --norsrc --noextattr --noacl "$app" "$staging/Stat3.app"
xattr -cr "$staging/Stat3.app"
codesign --verify --deep --strict "$staging/Stat3.app" >/dev/null

if [[ -n "$notary_profile" ]]; then
  app_zip="$work_dir/Stat3.zip"
  ditto -c -k --keepParent "$staging/Stat3.app" "$app_zip"
  if ! xcrun notarytool submit "$app_zip" --keychain-profile "$notary_profile" --wait; then
    echo "notarization submission failed; the app bundle is not notarized" >&2
    exit 1
  fi
  xcrun stapler staple "$staging/Stat3.app"
  xcrun stapler validate "$staging/Stat3.app"
  xcrun stapler staple "$app"
  xcrun stapler validate "$app"
fi

ln -s /Applications "$staging/Applications"

dmg_created=0
for attempt in 1 2 3; do
  if hdiutil create -volname "Stat3" -srcfolder "$staging" -ov -format UDZO "$staged_dmg"; then
    dmg_created=1
    break
  fi
  rm -f "$staged_dmg"
  if [[ "$attempt" -lt 3 ]]; then
    echo "hdiutil create failed (attempt $attempt/3); retrying..." >&2
    sleep 3
  fi
done
if [[ "$dmg_created" -ne 1 ]]; then
  echo "hdiutil create failed after 3 attempts" >&2
  exit 1
fi
hdiutil verify "$staged_dmg" >/dev/null

if [[ "$sign_identity" != "-" ]]; then
  codesign --force --timestamp --sign "$sign_identity" "$staged_dmg" >/dev/null
  codesign --verify --verbose=2 "$staged_dmg"
fi

if [[ -n "$notary_profile" ]]; then
  if ! xcrun notarytool submit "$staged_dmg" --keychain-profile "$notary_profile" --wait; then
    echo "notarization submission failed; the DMG is not notarized" >&2
    exit 1
  fi
  xcrun stapler staple "$staged_dmg"
  xcrun stapler validate "$staged_dmg"
fi

mkdir -p build
tmp_dmg="$(mktemp "build/.Stat3-${dmg_version}.dmg.XXXXXX")"
cp -p "$staged_dmg" "$tmp_dmg"
mv -f "$tmp_dmg" "$dmg"
tmp_dmg=""

if [[ -n "$notary_profile" ]]; then
  echo "notarized and stapled: $app and $dmg"
else
  echo "built $dmg"
  if [[ "$sign_identity" == "-" ]]; then
    echo "status: locally built, ad-hoc signed app, not notarized"
    echo "for distribution set SIGN_IDENTITY and NOTARY_PROFILE; see docs/RELEASE.md"
  else
    echo "status: signed with $sign_identity, not notarized"
    echo "set NOTARY_PROFILE to submit and staple; see docs/RELEASE.md"
  fi
fi
