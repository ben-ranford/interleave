#!/bin/sh
set -eu

if [ "$#" -ne 2 ]; then
    printf '%s\n' 'Usage: build-cask-host.sh /absolute/python3|--homebrew-macos /path/to/package' >&2
    exit 1
fi
python=$1
case "$python" in
    --homebrew-macos) ;;
    /*) ;;
    *) printf '%s\n' 'Use an absolute path to Python.' >&2; exit 1 ;;
esac
if [ "$python" != --homebrew-macos ] && { [ ! -x "$python" ] || [ -d "$python" ]; }; then
    printf '%s\n' 'The selected Python executable is unavailable.' >&2
    exit 1
fi

root=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
host=$2
mkdir -p "$host/bin" "$host/interleave/static"
cp "$root"/interleave/*.py "$root/interleave/pdf_render.swift" "$host/interleave/"
cp "$root"/interleave/static/*.css "$root"/interleave/static/*.html \
    "$root"/interleave/static/*.js "$host/interleave/static/"
printf '%s\n' "$python" > "$host/python-path"

cat > "$host/bin/interleave" <<'LAUNCHER'
#!/bin/sh
set -eu

# Homebrew links the CLI to this launcher. Resolve that link before looking for its resources.
launcher=$0
while [ -L "$launcher" ]; do
    link=$(/usr/bin/readlink "$launcher")
    case "$link" in
        /*) launcher=$link ;;
        *) launcher=$(/usr/bin/dirname "$launcher")/$link ;;
    esac
done
host=$(CDPATH= cd -P -- "$(/usr/bin/dirname "$launcher")/.." && pwd -P)
IFS= read -r python < "$host/python-path"
if [ "$python" = --homebrew-macos ]; then
    case "$(/usr/bin/uname -m)" in
        arm64) set -- /opt/homebrew /usr/local "$@" ;;
        *) set -- /usr/local /opt/homebrew "$@" ;;
    esac
    for prefix in "$1" "$2"; do
        candidate="$prefix/opt/python@3.13/bin/python3.13"
        if [ -x "$candidate" ]; then
            python=$candidate
            break
        fi
    done
    shift 2
    if [ "$python" = --homebrew-macos ]; then
        printf '%s\n' 'Install python@3.13 with Homebrew to run Interleave.' >&2
        exit 1
    fi
fi
exec "$python" -I -B -S -c 'import runpy, sys
sys.path.insert(0, sys.argv.pop(1))
runpy.run_module("interleave", run_name="__main__", alter_sys=True)' "$host" "$@"
LAUNCHER
chmod 755 "$host/bin/interleave"
