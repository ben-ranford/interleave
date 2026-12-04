#!/bin/sh
set -eu

if [ "$#" -ne 2 ]; then
    printf '%s\n' 'Usage: build-cask-host.sh /absolute/python3 /path/to/package' >&2
    exit 1
fi
python=$1
case "$python" in
    /*) ;;
    *) printf '%s\n' 'Use an absolute path to Python.' >&2; exit 1 ;;
esac
if [ ! -x "$python" ] || [ -d "$python" ]; then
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
exec "$python" -I -B -S -c 'import runpy, sys
sys.path.insert(0, sys.argv.pop(1))
runpy.run_module("interleave", run_name="__main__", alter_sys=True)' "$host" "$@"
LAUNCHER
chmod 755 "$host/bin/interleave"
