#!/bin/sh
set -eu

if [ "$(uname -s)" != Darwin ]; then
    printf '%s\n' 'Building Interleave.app requires macOS.' >&2
    exit 1
fi

root=$(CDPATH='' cd -- "$(dirname -- "$0")/.." && pwd)
package="$root/native"
output=${INTERLEAVE_MAC_OUTPUT_DIR:-"$root/dist"}
target="$output/Interleave.app"
universal=${INTERLEAVE_MAC_UNIVERSAL:-0}

version=$(sed -nE 's/^__version__ = "([0-9]+[.][0-9]+[.][0-9]+)"$/\1/p' "$root/interleave/__init__.py")
if [ -z "$version" ]; then
    printf '%s\n' 'Read a three-part version from interleave/__init__.py.' >&2
    exit 1
fi

mkdir -p "$output"
staging=$(mktemp -d "$output/.mac-build.XXXXXXXX")
trap 'rm -rf "$staging"' EXIT

# Some Command Line Tools SDKs declare SwiftUI macros but omit the macro plugin.
# Check SDKs from the selected tools so a local source install can still build.
sdk=${INTERLEAVE_MAC_SDK:-}
if [ -z "$sdk" ]; then
    cat > "$staging/probe.swift" <<'SWIFT'
import SwiftUI
struct Probe: View {
    @State private var counter = 0
    var body: some View { Text(counter, format: .number) }
}
SWIFT
    sdk=$(xcrun --sdk macosx --show-sdk-path)
    if ! swiftc -sdk "$sdk" -typecheck "$staging/probe.swift" >"$staging/probe.log" 2>&1; then
        sdk_dir=$(dirname "$sdk")
        sdk=
        for candidate in "$sdk_dir"/MacOSX[0-9]*.sdk; do
            if [ -d "$candidate" ] && swiftc -sdk "$candidate" -typecheck "$staging/probe.swift" >/dev/null 2>&1; then
                sdk=$candidate
                break
            fi
        done
        if [ -z "$sdk" ]; then
            cat "$staging/probe.log" >&2
            printf '%s\n' 'Select Xcode or Command Line Tools with an SDK that supports SwiftUI.' >&2
            exit 1
        fi
    fi
fi

export SDKROOT="$sdk"
set -- --build-system native --sdk "$SDKROOT"
if [ "${INTERLEAVE_MAC_HOMEBREW:-0}" = 1 ] || [ -n "${INTERLEAVE_MAC_CASK_PYTHON:-}" ]; then
    # Homebrew already sandboxes the build; macOS cannot nest the SwiftPM sandbox.
    set -- "$@" --disable-sandbox
fi
if [ -n "${INTERLEAVE_MAC_CASK_PYTHON:-}" ]; then
    set -- "$@" --scratch-path "$staging/swift-build"
fi
bundle="$staging/Interleave.app"
mkdir -p "$bundle/Contents/MacOS" "$bundle/Contents/Resources"
app_binary="$bundle/Contents/MacOS/InterleaveMac"
if [ "$universal" = 1 ]; then
    for architecture in arm64 x86_64; do
        triple="$architecture-apple-macosx14.0"
        scratch="$staging/swift-$architecture"
        swift build --package-path "$package" --configuration release "$@" \
            --triple "$triple" --scratch-path "$scratch" --product InterleaveMac
        binary_dir=$(swift build --package-path "$package" --configuration release "$@" \
            --triple "$triple" --scratch-path "$scratch" --show-bin-path)
        install -m 755 "$binary_dir/InterleaveMac" "$staging/InterleaveMac-$architecture"
    done
    xcrun lipo -create "$staging/InterleaveMac-arm64" "$staging/InterleaveMac-x86_64" -output "$app_binary"
    architectures=$(xcrun lipo -archs "$app_binary")
    case "$architectures" in
        "arm64 x86_64"|"x86_64 arm64") ;;
        *) printf '%s\n' 'Expected an app for Apple silicon and Intel Macs.' >&2; exit 1 ;;
    esac
else
    swift build --package-path "$package" --configuration release "$@" --product InterleaveMac
    binary_dir=$(swift build --package-path "$package" --configuration release "$@" --show-bin-path)
    install -m 755 "$binary_dir/InterleaveMac" "$app_binary"
fi
install -m 644 "$package/Resources/Interleave.icns" "$bundle/Contents/Resources/Interleave.icns"
install -m 644 "$package/Resources/update-interleave.sh" "$bundle/Contents/Resources/update-interleave.sh"

cat > "$bundle/Contents/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "https://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleDisplayName</key>
    <string>Interleave</string>
    <key>CFBundleExecutable</key>
    <string>InterleaveMac</string>
    <key>CFBundleIconFile</key>
    <string>Interleave.icns</string>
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

plist="$bundle/Contents/Info.plist"
plutil -insert CFBundleShortVersionString -string "$version" "$plist"
plutil -insert CFBundleVersion -string "$version" "$plist"
if [ "$universal" = 1 ]; then
    /bin/sh "$root/scripts/build-cask-host.sh" --homebrew-macos "$bundle/Contents/Resources/host"
    plutil -insert InterleaveBundledHost -bool YES "$plist"
elif [ -n "${INTERLEAVE_MAC_CASK_PYTHON:-}" ]; then
    /bin/sh "$root/scripts/build-cask-host.sh" "$INTERLEAVE_MAC_CASK_PYTHON" "$bundle/Contents/Resources/host"
    plutil -insert InterleaveBundledHost -bool YES "$plist"
elif [ "${INTERLEAVE_MAC_HOMEBREW:-0}" = 1 ]; then
    plutil -insert InterleaveHomebrew -bool YES "$plist"
fi
plutil -lint "$plist"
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
