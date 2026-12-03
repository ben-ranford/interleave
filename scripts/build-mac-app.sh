#!/bin/sh
set -eu

if [ "$(uname -s)" != Darwin ]; then
    printf '%s\n' 'Building Interleave.app requires macOS.' >&2
    exit 1
fi

root=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
package="$root/native"
output="$root/dist"
target="$output/Interleave.app"

set -- --build-system native
if [ -n "${INTERLEAVE_MAC_SDK:-}" ]; then
    export SDKROOT="$INTERLEAVE_MAC_SDK"
    set -- "$@" --sdk "$SDKROOT"
fi
swift build --package-path "$package" --configuration release "$@" --product InterleaveMac
binary_dir=$(swift build --package-path "$package" --configuration release "$@" --show-bin-path)
mkdir -p "$output"
staging=$(mktemp -d "$output/.mac-build.XXXXXXXX")
trap 'rm -rf "$staging"' EXIT
bundle="$staging/Interleave.app"
mkdir -p "$bundle/Contents/MacOS"
install -m 755 "$binary_dir/InterleaveMac" "$bundle/Contents/MacOS/InterleaveMac"

cat > "$bundle/Contents/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "https://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleDisplayName</key>
    <string>Interleave</string>
    <key>CFBundleExecutable</key>
    <string>InterleaveMac</string>
    <key>CFBundleIdentifier</key>
    <string>com.github.ben-ranford.interleave</string>
    <key>CFBundleName</key>
    <string>Interleave</string>
    <key>CFBundlePackageType</key>
    <string>APPL</string>
    <key>LSMinimumSystemVersion</key>
    <string>14.0</string>
    <key>NSAppTransportSecurity</key>
    <dict>
        <key>NSExceptionDomains</key>
        <dict>
            <key>127.0.0.1</key>
            <dict>
                <key>NSExceptionAllowsInsecureHTTPLoads</key>
                <true/>
            </dict>
        </dict>
    </dict>
    <key>NSHighResolutionCapable</key>
    <true/>
</dict>
</plist>
PLIST

plutil -lint "$bundle/Contents/Info.plist"
codesign --force --sign - "$bundle"
codesign --verify "$bundle"
if [ -e "$target" ]; then
    mv "$target" "$staging/previous.app"
fi
if ! mv "$bundle" "$target"; then
    if [ -e "$staging/previous.app" ]; then
        mv "$staging/previous.app" "$target"
    fi
    exit 1
fi
printf '%s\n' "$target"
