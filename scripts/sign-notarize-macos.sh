#!/bin/bash
set -euo pipefail

app=$1
version=$2
output=$3
intermediate=$4

[[ "$(/usr/bin/uname -s)" == Darwin ]]
[[ "$version" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]]
: "${DEVELOPER_ID_P12_BASE64:?Set the Developer ID certificate in macos-signing}"
: "${DEVELOPER_ID_P12_PASSWORD:?Set the certificate password in macos-signing}"
: "${NOTARY_KEY_P8_BASE64:?Set the notarization key in macos-signing}"
: "${NOTARY_KEY_ID:?Set the notarization key ID in macos-signing}"
: "${NOTARY_ISSUER_ID:?Set the notarization issuer ID in macos-signing}"

umask 077
scratch=$(mktemp -d "${RUNNER_TEMP:?}/interleave-notary.XXXXXXXX")
keychain="$scratch/signing.keychain-db"
cleanup() {
    /usr/bin/security delete-keychain "$keychain" >/dev/null 2>&1 || true
    rm -rf "$scratch"
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

printf '%s' "$DEVELOPER_ID_P12_BASE64" | /usr/bin/base64 -D > "$scratch/identity.p12"
printf '%s' "$NOTARY_KEY_P8_BASE64" | /usr/bin/base64 -D > "$scratch/notary-key.p8"
unset DEVELOPER_ID_P12_BASE64 NOTARY_KEY_P8_BASE64

password=$(/usr/bin/openssl rand -hex 32)
/usr/bin/security create-keychain -p "$password" "$keychain"
/usr/bin/security set-keychain-settings -lut 21600 "$keychain"
/usr/bin/security unlock-keychain -p "$password" "$keychain"
/usr/bin/security list-keychains -d user -s "$keychain"
/usr/bin/security import "$intermediate" -k "$keychain" >/dev/null
/usr/bin/security import "$scratch/identity.p12" -k "$keychain" -P "$DEVELOPER_ID_P12_PASSWORD" -T /usr/bin/codesign >/dev/null
unset DEVELOPER_ID_P12_PASSWORD
rm "$scratch/identity.p12"
/usr/bin/security set-key-partition-list -S apple-tool:,apple: -s -k "$password" "$keychain" >/dev/null
unset password

identity=$(/usr/bin/security find-identity -v -p codesigning "$keychain" |
    /usr/bin/awk '/"Developer ID Application: / {print $2}')
if [[ ! "$identity" =~ ^[0-9A-F]{40}$ ]]; then
    printf '%s\n' 'Import exactly one valid Developer ID Application identity.' >&2
    exit 1
fi
/usr/bin/codesign --force --options runtime --timestamp --keychain "$keychain" --sign "$identity" "$app"
/usr/bin/codesign --verify --deep --strict "$app"
signature=$(/usr/bin/codesign --display --verbose=4 "$app" 2>&1)
grep -q '^Authority=Developer ID Application:' <<< "$signature"
grep -q '^Timestamp=' <<< "$signature"
grep -q '^CodeDirectory .*flags=.*(runtime)' <<< "$signature"
/usr/bin/security delete-keychain "$keychain"

notary=(--key "$scratch/notary-key.p8" --key-id "$NOTARY_KEY_ID" --issuer "$NOTARY_ISSUER_ID")
/usr/bin/ditto -c -k --keepParent "$app" "$scratch/submission.zip"
/usr/bin/xcrun notarytool submit "$scratch/submission.zip" "${notary[@]}" --output-format json > "$scratch/submission.json"
identifier=$(/usr/bin/plutil -extract id raw "$scratch/submission.json")
[[ "$identifier" =~ ^[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}$ ]]
printf 'Apple notarization submission %s\n' "$identifier"
if ! /usr/bin/xcrun notarytool wait "$identifier" "${notary[@]}" --timeout 90m --output-format json > "$scratch/result.json"; then
    /usr/bin/xcrun notarytool info "$identifier" "${notary[@]}" --output-format json > "$scratch/result.json"
fi
status=$(/usr/bin/plutil -extract status raw "$scratch/result.json")
case "$status" in
    Accepted|Invalid|Rejected)
        /usr/bin/xcrun notarytool log "$identifier" "${notary[@]}" "$scratch/notary-log.json"
        # Print the result and any warnings or errors from Apple's response.
        /usr/bin/jq '{status, issues: ((.issues // []) | map({severity, message, path}))}' "$scratch/notary-log.json"
        ;;
esac
if [[ "$status" != Accepted ]]; then
    printf 'Apple did not accept submission %s. Check its status in notarytool.\n' "$identifier" >&2
    exit 1
fi
rm "$scratch/notary-key.p8"
unset NOTARY_KEY_ID NOTARY_ISSUER_ID notary

/usr/bin/xcrun stapler staple "$app"
mkdir "$output"
archive="Interleave-$version-macOS.zip"
/usr/bin/ditto -c -k --sequesterRsrc --keepParent "$app" "$output/$archive"
mkdir "$scratch/final"
/usr/bin/ditto -x -k "$output/$archive" "$scratch/final"
final="$scratch/final/Interleave.app"
/usr/bin/xcrun stapler validate "$final"
/usr/bin/codesign --verify --deep --strict "$final"
/usr/bin/syspolicy_check distribution "$final"
/usr/sbin/spctl --assess --type execute --verbose=4 "$final"
(cd "$output" && /usr/bin/shasum -a 256 "$archive" > "$archive.sha256" && /usr/bin/shasum -a 256 -c "$archive.sha256")
