#!/bin/bash
set -euo pipefail

cd "$(dirname "$0")/.."

configuration="${1:-debug}"
version="${VERSION:-0.1.0}"
build_number="${BUILD_NUMBER:-1}"
sign_identity="${SIGN_IDENTITY:--}"

if [[ "$configuration" != "debug" && "$configuration" != "release" ]]; then
  echo "configuration must be 'debug' or 'release' (got: $configuration)" >&2
  exit 1
fi

# Bundle versions are short dotted numbers; reject anything that would produce a malformed plist.
if [[ ! "$version" =~ ^[0-9]+\.[0-9]+(\.[0-9]+)?$ ]]; then
  echo "VERSION must be a dotted version such as 0.1.0 (got: $version)" >&2
  exit 1
fi
if [[ ! "$build_number" =~ ^[0-9]+$ ]]; then
  echo "BUILD_NUMBER must be an unsigned integer (got: $build_number)" >&2
  exit 1
fi

swift build --arch arm64 -c "$configuration" --product Stat3

bin_dir="$(swift build --arch arm64 -c "$configuration" --show-bin-path)"
binary="$bin_dir/Stat3"
if [[ ! -x "$binary" ]]; then
  echo "missing executable: $binary" >&2
  exit 1
fi

preset="Sources/Stat3Model/Resources/local-ai-agent.json"
if [[ ! -f "$preset" ]]; then
  echo "missing built-in preset: $preset" >&2
  exit 1
fi

# The app icon is a compiled asset: an iconless bundle must fail here, not ship.
if ! xcrun --find actool >/dev/null 2>&1; then
  echo "missing actool: install Xcode command line tools, or run 'xcrun actool --help' to check" >&2
  exit 1
fi

# Stage the complete bundle before replacing build/Stat3.app so a failed build never wipes it.
mkdir -p build
stage_tmp="$(mktemp -d build/.stat3-stage.XXXXXX)"
trap 'rm -rf "$stage_tmp"' EXIT
staged_app="$stage_tmp/Stat3.app"
mkdir -p "$staged_app/Contents/MacOS" "$staged_app/Contents/Resources"

cp "$binary" "$staged_app/Contents/MacOS/Stat3"
shopt -s nullglob
localization_files=(Sources/Stat3UI/Resources/*.json)
shopt -u nullglob
if [[ ${#localization_files[@]} -eq 0 ]]; then
  echo "missing localization resources in Sources/Stat3UI/Resources/*.json" >&2
  exit 1
fi
for loc_file in "${localization_files[@]}"; do
  cp "$loc_file" "$staged_app/Contents/Resources/$(basename "$loc_file")"
done
cp "$preset" "$staged_app/Contents/Resources/local-ai-agent.json"

xcrun actool \
  --compile "$staged_app/Contents/Resources" \
  --platform macosx \
  --minimum-deployment-target 14.0 \
  --app-icon Stat3 \
  --output-partial-info-plist "$stage_tmp/partial.plist" \
  Resources/Stat3.icon
for asset in Assets.car Stat3.icns; do
  if [[ ! -f "$staged_app/Contents/Resources/$asset" ]]; then
    echo "actool did not produce $staged_app/Contents/Resources/$asset" >&2
    exit 1
  fi
done

# No NS*UsageDescription keys and no entitlements: the app asks for no protected resource.
cat > "$staged_app/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleDevelopmentRegion</key>
    <string>en</string>
    <key>CFBundleDisplayName</key>
    <string>Stat3</string>
    <key>CFBundleExecutable</key>
    <string>Stat3</string>
    <key>CFBundleIconFile</key>
    <string>Stat3</string>
    <key>CFBundleIconName</key>
    <string>Stat3</string>
    <key>CFBundleIdentifier</key>
    <string>com.stn3.stat3</string>
    <key>CFBundleInfoDictionaryVersion</key>
    <string>6.0</string>
    <key>CFBundleLocalizations</key>
    <array>
        <string>en</string>
        <string>zh-Hans</string>
    </array>
    <key>CFBundleName</key>
    <string>Stat3</string>
    <key>CFBundlePackageType</key>
    <string>APPL</string>
    <key>CFBundleShortVersionString</key>
    <string>${version}</string>
    <key>CFBundleVersion</key>
    <string>${build_number}</string>
    <key>LSApplicationCategoryType</key>
    <string>public.app-category.utilities</string>
    <key>LSMinimumSystemVersion</key>
    <string>14.0</string>
    <key>LSMultipleInstancesProhibited</key>
    <true/>
    <key>LSUIElement</key>
    <true/>
    <key>NSHighResolutionCapable</key>
    <true/>
    <key>NSHumanReadableCopyright</key>
    <string>Copyright © 2026 stn3-lab. MIT License.</string>
</dict>
</plist>
PLIST

cat > "$staged_app/Contents/Resources/PrivacyInfo.xcprivacy" <<'PRIVACY'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>NSPrivacyTracking</key>
    <false/>
    <key>NSPrivacyTrackingDomains</key>
    <array/>
    <key>NSPrivacyCollectedDataTypes</key>
    <array/>
    <key>NSPrivacyAccessedAPITypes</key>
    <array>
        <dict>
            <key>NSPrivacyAccessedAPIType</key>
            <string>NSPrivacyAccessedAPICategorySystemBootTime</string>
            <key>NSPrivacyAccessedAPITypeReasons</key>
            <array>
                <string>35F9.1</string>
            </array>
        </dict>
        <dict>
            <key>NSPrivacyAccessedAPIType</key>
            <string>NSPrivacyAccessedAPICategoryFileTimestamp</string>
            <key>NSPrivacyAccessedAPITypeReasons</key>
            <array>
                <string>C617.1</string>
            </array>
        </dict>
        <dict>
            <key>NSPrivacyAccessedAPIType</key>
            <string>NSPrivacyAccessedAPICategoryDiskSpace</string>
            <key>NSPrivacyAccessedAPITypeReasons</key>
            <array>
                <string>85F4.1</string>
            </array>
        </dict>
    </array>
</dict>
</plist>
PRIVACY

if [[ "$sign_identity" == "-" ]]; then
  codesign --force --sign - "$staged_app/Contents/MacOS/Stat3" >/dev/null
  codesign --force --sign - "$staged_app" >/dev/null
else
  codesign --force --options runtime --timestamp --sign "$sign_identity" "$staged_app/Contents/MacOS/Stat3" >/dev/null
  codesign --force --options runtime --timestamp --sign "$sign_identity" "$staged_app" >/dev/null
fi
codesign --verify --deep --strict "$staged_app" >/dev/null

app="build/Stat3.app"
rm -rf "$app"
mv "$staged_app" "$app"

echo "built $app ($version build $build_number)"
if [[ "$sign_identity" == "-" ]]; then
  echo "signature: ad-hoc (local development)"
else
  echo "signature: $sign_identity"
fi
