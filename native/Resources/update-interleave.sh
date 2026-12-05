#!/bin/bash
set -uo pipefail
umask 077

bundle_id=com.github.ben-ranford.interleave
tap=ben-ranford/tap
cask="$tap/interleave"
export HOMEBREW_NO_ANALYTICS=1 HOMEBREW_NO_SUDO=1 HOMEBREW_NO_ASK=1
export HOMEBREW_NO_AUTO_UPDATE=1 HOMEBREW_NO_INSTALL_CLEANUP=1 HOMEBREW_NO_ENV_HINTS=1
export GIT_TERMINAL_PROMPT=0

# Put Homebrew and its children in one process group so a lost network cannot
# leave the updater waiting for an interactive or orphaned command.
bounded() (
    local seconds=$1 job timer result
    shift
    set -m
    "$@" &
    job=$!
    (
        /bin/sleep "$seconds"
        kill -TERM -- "-$job" 2>/dev/null
        /bin/sleep 5
        kill -KILL -- "-$job" 2>/dev/null
    ) </dev/null >/dev/null 2>&1 &
    timer=$!
    wait "$job" 2>/dev/null
    result=$?
    if [[ "$result" == 143 ]]; then
        kill -KILL -- "-$job" 2>/dev/null || true
    fi
    kill -TERM -- "-$timer" 2>/dev/null || true
    wait "$timer" 2>/dev/null || true
    exit "$result"
)

field() {
    /usr/bin/plutil -extract "$1" raw -o - "$2" 2>/dev/null
}

canonical_directory() (
    cd -P -- "$1" && pwd -P
)

version_is_valid() {
    [[ "$1" =~ ^(0|[1-9][0-9]{0,9})\.(0|[1-9][0-9]{0,9})\.(0|[1-9][0-9]{0,9})$ ]]
}

bundle_team() {
    /usr/bin/codesign --display --verbose=4 "$1" 2>&1 | /usr/bin/sed -n 's/^TeamIdentifier=//p'
}

verify_app() {
    local target=$1 wanted=$2 expected_team=$3 plist assessment requirement
    plist="$target/Contents/Info.plist"
    [[ -d "$target" && ! -L "$target" && "$expected_team" =~ ^[0-9A-Z]{10}$ ]] || return 1
    [[ "$(field CFBundleIdentifier "$plist")" == "$bundle_id" ]] || return 1
    [[ "$(field CFBundleExecutable "$plist")" == InterleaveMac ]] || return 1
    [[ "$(field CFBundleShortVersionString "$plist")" == "$wanted" ]] || return 1
    [[ "$(field CFBundleVersion "$plist")" == "$wanted" ]] || return 1
    requirement="identifier \"$bundle_id\" and anchor apple generic and certificate leaf[subject.OU] = \"$expected_team\" and certificate leaf[field.1.2.840.113635.100.6.1.13] exists"
    /usr/bin/codesign --verify --deep --strict --all-architectures -R="$requirement" "$target" || return 1
    assessment=$(bounded 30 /usr/sbin/spctl --assess --type execute --verbose=4 "$target" 2>&1) || return 1
    /usr/bin/grep -Fxq 'source=Notarized Developer ID' <<< "$assessment"
}

owns_installation() {
    local wanted=$1 brew_root receipt config receipt_directory measured
    brew_root=$(bounded 15 "$brew" --caskroom) || return 1
    [[ "$brew_root" == /* && -d "$brew_root" ]] || return 1
    receipt="$brew_root/interleave/.metadata/INSTALL_RECEIPT.json"
    config="$brew_root/interleave/.metadata/config.json"
    receipt_directory=$(field explicit.appdir "$config" || field env.appdir "$config" || field default.appdir "$config") || return 1
    measured=$(canonical_directory "$receipt_directory") || return 1
    [[ "$measured/Interleave.app" == "$app" ]] || return 1
    [[ "$(field source.tap "$receipt")" == "$tap" && "$(field source.version "$receipt")" == "$wanted" ]] || return 1
    [[ "$(field CFBundleIdentifier "$app/Contents/Info.plist")" == "$bundle_id" ]] || return 1
    [[ "$(field CFBundleShortVersionString "$app/Contents/Info.plist")" == "$wanted" ]]
}

read_cask() {
    local count index target found=0
    bounded 30 "$brew" info --json=v2 --cask "$cask" > "$state/cask.json" || return 1
    [[ "$(field casks "$state/cask.json")" == 1 ]] || return 1
    [[ "$(field casks.0.full_token "$state/cask.json")" == "$cask" ]] || return 1
    [[ "$(field casks.0.tap "$state/cask.json")" == "$tap" ]] || return 1
    [[ "$(field casks.0.installed "$state/cask.json")" == "$current" ]] || return 1
    count=$(field casks.0.artifacts "$state/cask.json") || return 1
    [[ "$count" =~ ^[0-9]{1,2}$ ]] || return 1
    for (( index=0; index<count; index++ )); do
        if [[ "$(field "casks.0.artifacts.$index.app.0" "$state/cask.json")" == Interleave.app ]]; then
            target=$(field "casks.0.artifacts.$index.target" "$state/cask.json") || return 1
            [[ "$target" == "$app" || "$target" == /Applications/Interleave.app ]] || return 1
            found=$((found + 1))
        fi
    done
    [[ "$found" == 1 ]]
}

matches_offer() {
    local url
    url="https://github.com/ben-ranford/interleave/releases/download/v$version/Interleave-$version-macOS.zip"
    [[ "$(field casks.0.version "$state/cask.json")" == "$version" &&
       "$(field casks.0.url "$state/cask.json")" == "$url" &&
       "$(field casks.0.sha256 "$state/cask.json")" == "$expected_hash" ]]
}

offer_cache() {
    local actual archive
    archive=$(bounded 30 "$brew" --cache --cask "$cask") || return 1
    [[ "$archive" == /* && -f "$archive" ]] || return 1
    actual=$(/usr/bin/shasum -a 256 "$archive") || return 1
    [[ ${actual%% *} == "$expected_hash" ]] || return 1
    printf '%s\n' "$archive"
}

prepare_failure() {
    printf '%s\n' "$1" > "$state/preparation"
    return 1
}

prepare() {
    local archive team
    owns_installation "$current" && [[ -w "$appdir" && -w "$app" ]] || { prepare_failure owner; return 1; }
    team=$(bundle_team "$app")
    verify_app "$app" "$current" "$team" || { prepare_failure owner; return 1; }
    read_cask || { prepare_failure owner; return 1; }
    if ! matches_offer; then
        # Homebrew has no per-tap update command. Refresh metadata only when stale.
        if ! bounded 90 "$brew" update --quiet || ! read_cask || ! matches_offer; then
            prepare_failure tap
            return 1
        fi
    fi
    if ! bounded 180 "$brew" fetch --cask "$cask" || ! archive=$(offer_cache); then
        prepare_failure download
        return 1
    fi
    # Extract only after the archive matches both the release digest and the cask.
    if ! /usr/bin/ditto -x -k "$archive" "$state/candidate" ||
       ! verify_app "$state/candidate/Interleave.app" "$version" "$team"; then
        prepare_failure signature
        return 1
    fi
    printf '%s\n' "$team" > "$state/ready"
    /bin/rm -rf -- "$state/candidate"
}

record_result() {
    printf '%s\n%s\n' "$version" "$1" > "$state/result"
    /bin/mv -f -- "$state/result" "$storage/last-result"
}

interleave_is_closed() {
    local status=0
    /usr/bin/pgrep -x -u "$(/usr/bin/id -u)" InterleaveMac >/dev/null || status=$?
    [[ "$status" == 1 ]]
}

open_app() {
    bounded 20 /usr/bin/open "$app"
}

show_failure() {
    /usr/bin/osascript -e 'display alert "Interleave could not finish the update" message "Open Interleave from Applications to try again. If it is missing, run brew reinstall --cask ben-ranford/tap/interleave in Terminal." as warning' >/dev/null 2>&1
}

finish_install() {
    local outcome=$1 verified_version=$2
    record_result "$outcome"
    /bin/rm -rf -- "$lock" "$state"
    # Publish the result before Launch Services opens Settings in the next instance.
    if [[ -z "$verified_version" ]] || ! verify_app "$app" "$verified_version" "$team" || ! open_app; then
        show_failure
    fi
}

install() {
    local parent=$1 seconds outcome=install verified_version=
    team=$(/bin/cat "$state/ready") || return 1
    # The app publishes this helper's PID before it commits to quitting.
    for (( seconds=0; seconds<10; seconds++ )); do
        [[ -d "$lock" ]] || return 1
        [[ "$(/bin/cat "$lock/pid" 2>/dev/null)" == "$$" ]] && break
        kill -0 "$parent" 2>/dev/null || return 1
        /bin/sleep 1
    done
    [[ "$(/bin/cat "$lock/pid" 2>/dev/null)" == "$$" ]] || return 1
    # The app decides when it is safe to quit. Never quit it from the installer.
    for (( seconds=0; seconds<45; seconds++ )); do
        kill -0 "$parent" 2>/dev/null || break
        /bin/sleep 1
    done
    if kill -0 "$parent" 2>/dev/null; then
        record_result interrupted
        /bin/rm -rf -- "$lock" "$state"
        return 1
    fi
    trap 'record_result interrupted; /bin/rm -rf -- "$lock" "$state"; exit 1' HUP INT TERM
    if owns_installation "$version" && verify_app "$app" "$version" "$team"; then
        verified_version=$version
        outcome=installed
    elif owns_installation "$current" && read_cask && matches_offer && offer_cache >/dev/null; then
        if ! interleave_is_closed; then
            record_result anotherInstance
            /bin/rm -rf -- "$lock" "$state"
            return 1
        fi
        # Let Homebrew finish the transaction and any rollback before checking the installed app.
        "$brew" upgrade --cask --appdir "$appdir" --no-quit --require-sha "$cask"
        if owns_installation "$version" && verify_app "$app" "$version" "$team"; then
            verified_version=$version
            outcome=installed
        elif owns_installation "$current" && verify_app "$app" "$current" "$team"; then
            verified_version=$current
        fi
    elif owns_installation "$current" && verify_app "$app" "$current" "$team"; then
        verified_version=$current
        outcome=tap
    fi
    trap - HUP INT TERM
    finish_install "$outcome" "$verified_version"
}

main() {
    local mode=$1
    shift
    if [[ "$mode" == check ]]; then
        [[ $# == 3 ]] || return 1
        app=$1 current=$2 brew=$3
    else
        [[ $# == 6 || $# == 7 ]] || return 1
        state=$1 app=$2 current=$3 version=$4 expected_hash=$5 brew=$6
        storage=$(/usr/bin/dirname -- "$state")
        lock="$storage/updating"
        [[ -d "$state" && ! -L "$state" ]] || return 1
        version_is_valid "$version" && [[ "$expected_hash" =~ ^[a-f0-9]{64}$ ]] || return 1
    fi
    [[ "$app" == /*/Interleave.app && ! -L "$app" ]] || return 1
    [[ "$mode" == install || -d "$app" ]] || return 1
    appdir=$(canonical_directory "$(/usr/bin/dirname -- "$app")") || return 1
    app="$appdir/Interleave.app"
    version_is_valid "$current" || return 1
    case $mode in
        check) owns_installation "$current" ;;
        prepare) prepare ;;
        install) [[ ${7:-} =~ ^[1-9][0-9]{0,9}$ && -d "$lock" && ! -L "$lock" ]] && install "$7" ;;
        *) return 1 ;;
    esac
}

if [[ ${BASH_SOURCE[0]} == "$0" ]]; then
    main "$@"
fi
