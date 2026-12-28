#!/bin/bash
# An `msb` that boots nothing. It runs the command of a box right here, with
# the box's folders at their places on this computer.
echo "$*" >> "$MSB_HOME/asked"

tree() { for child in $(pgrep -P "$1"); do tree "$child"; done; echo "$1"; }

case "$1" in
pull)
    mkdir -p "$MSB_HOME/cache"
    head -c 3000000 /dev/zero > "$MSB_HOME/cache/layer"
    if [ -f "$MSB_HOME/no-connection" ]; then
        echo "error: dns error: failed to lookup address: Could not resolve host" >&2
        exit 1
    fi
    sleep "$(cat "$MSB_HOME/pull-takes" 2>/dev/null || echo 0)"
    exit 0
    ;;
stop | rm)
    name="${*: -1}"
    if [ ! -f "$MSB_HOME/$name.pid" ]; then
        echo "error: sandbox not found: $name" >&2
        exit 1
    fi
    # shellcheck disable=SC2046 # One word per process.
    [ ! -s "$MSB_HOME/$name.pid" ] || kill -9 $(tree "$(cat "$MSB_HOME/$name.pid")") 2>/dev/null
    # A real box is gone in one go. Here a program may have started just now.
    pkill -KILL -f "copies/${name#rv-}/"
    : > "$MSB_HOME/$name.pid"
    [ "$1" = stop ] || rm -f "$MSB_HOME/$name.pid"
    exit 0
    ;;
exec)
    # Beside the agent only the browser's service runs, as root.
    case "$*" in
    "exec --quiet --stream --user 0:0 --workdir / rv-"*" -- /usr/bin/env -i "*" /usr/bin/python3 -I -c "*)
        exec python3 "$MSB_HOME/browser.py" --keeps
        ;;
    esac
    exit 64
    ;;
run) shift ;;
*) exit 64 ;;
esac

if [ -f "$MSB_HOME/does-not-boot" ]; then
    echo "error: the hypervisor said no" >&2
    exit 1
fi
variables=()
while [ $# -gt 0 ]; do
    case "$1" in
    --name) echo $$ > "$MSB_HOME/$2.pid"; shift ;;
    --mount-dir | --mount-file)
        from="${2%%:*}"
        to="${2#*:}"
        case "${to%%:*}" in
        /work) work="$from" ;;
        /home/rv) home="$from" ;;
        /rv/talk) talk="$from" ;;
        /etc/rv/trusted.pem) trusted="$from" ;;
        /opt/rv/browser) ;;
        */bin/rv) guard="$from" ;;
        /etc/*) echo "${to%%:*}" | cat - "$from" > "$MSB_HOME/above-projects" ;;
        esac
        shift
        ;;
    --workdir) start="$2"; shift ;;
    --env) variables+=("$2"); shift ;;
    --) shift; break ;;
    esac
    shift
done
here() {
    local text="${1//\/home\/rv/$home}"
    text="${text//\/rv\/talk/$talk}"
    text="${text//\/etc\/rv\/trusted.pem/$trusted}"
    printf '%s' "$text"
}
if ! cmp -s "$guard" "$home/.rv/bin/rv"; then
    # Another box may be starting it right now.
    cp "$guard" "$home/.rv/bin/rv.$$"
    mv "$home/.rv/bin/rv.$$" "$home/.rv/bin/rv"
fi
words=()
for word in "$@"; do words+=("$(here "$word")"); done
set --
for variable in "${variables[@]}"; do set -- "$@" "$(here "$variable")"; done
cd "$work/${start#/work}" || exit 1
env -i "$@" "$home/.rv/bin/rv" "${words[@]}"
