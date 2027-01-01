#!/bin/bash
[ -e /etc/hypr-de-qemu-fresh ] || { echo "$0: runs only inside the qemu-fresh VM" >&2; exit 2; }
set -uo pipefail

fail=0
ok()  { printf 'ok   %s\n' "$*"; }
bad() { printf 'FAIL %s\n' "$*"; fail=1; }

XDG_RUNTIME_DIR="/run/user/$(id -u)"
export XDG_RUNTIME_DIR
eval "$(systemctl --user show-environment 2>/dev/null \
    | grep -E '^(HYPRLAND_INSTANCE_SIGNATURE|WAYLAND_DISPLAY)=' | sed 's/^/export /')"

locker_up() { pgrep -u "$USER" -x vigil-lock >/dev/null 2>&1; }

echo "== preconditions"
pgrep -u "$USER" -x Hyprland >/dev/null || { bad "no live Hyprland session"; echo "LOCK: FAIL"; exit 1; }
ok "Hyprland session is live"
if locker_up; then
    echo "   a locker was already running; clearing it first"
    pkill -u "$USER" -x vigil-lock 2>/dev/null
    for _ in $(seq 1 10); do locker_up || break; sleep 1; done
fi

echo "== the idle driver cannot be shadowed from ~/.local/bin"
execline=$(systemctl --user cat hypridle.service 2>/dev/null | grep -E '^ExecStart=.' | tail -1)
if printf '%s' "$execline" | grep -qE 'command -v|which '; then
    bad "hypridle.service resolves its binary through \$PATH: $execline"
else
    ok "hypridle.service names absolute paths"
fi

mkdir -p "$HOME/.local/bin"
cat > "$HOME/.local/bin/hypridle" <<'STUB'
#!/bin/sh
# Stands in for a hostile shadow: looks alive, enforces no idle policy at all.
exec sleep infinity
STUB
chmod +x "$HOME/.local/bin/hypridle"
systemctl --user restart hypridle.service 2>/dev/null
sleep 2
hpid=$(systemctl --user show -p MainPID --value hypridle.service 2>/dev/null)
hexe=$(readlink -f "/proc/${hpid:-0}/exe" 2>/dev/null)
case "$hexe" in
    "$HOME"/*)
        bad "hypridle resolved to '$hexe' -- the ~/.local/bin shadow won"
        ;;
    /usr/bin/hypridle|/usr/local/bin/hypridle)
        ok "still running $hexe with the shadow in place"
        ;;
    *)
        bad "hypridle resolved to '${hexe:-<none>}', which is neither the packaged nor the local build"
        ;;
esac
rm -f "$HOME/.local/bin/hypridle"
systemctl --user restart hypridle.service 2>/dev/null
sleep 2

echo "== lock the session the way any tool does (loginctl lock-session -> hypr-de-lock.service, and hypridle if it runs)"
gsid=""
for s in $(loginctl list-sessions --no-legend | awk '{print $1}'); do
    [ -n "$(loginctl show-session "$s" -p Seat --value 2>/dev/null)" ] || continue
    gsid="$s"; break
done
if [ -n "$gsid" ]; then
    ok "graphical session is $gsid (seat $(loginctl show-session "$gsid" -p Seat --value 2>/dev/null))"
else
    bad "could not find a seat session to lock"; echo "LOCK: FAIL"; exit 1
fi
loginctl lock-session "$gsid" 2>/dev/null || true
for _ in $(seq 1 20); do locker_up && break; sleep 1; done
if locker_up; then
    ok "locker is running after loginctl lock-session"
else
    bad "no locker appeared after lock-session"
    echo "LOCK: FAIL"; exit 1
fi

echo "== which cgroup did the locker land in?"
lpid=$(pgrep -u "$USER" -x vigil-lock | head -1)
cg=$(cat "/proc/$lpid/cgroup" 2>/dev/null | head -1)
echo "   $cg"
if printf '%s' "$cg" | grep -qE 'hypridle\.service|hypr-de-lock\.service'; then
    bad "locker is inside a lock requester's cgroup (restarting it would kill the locker)"
else
    ok "locker is outside hypridle.service's and hypr-de-lock.service's cgroups"
fi

for unit in hypridle.service hypr-de-lock.service; do
    echo "== restart $unit while the session is locked"
    systemctl --user restart "$unit" 2>/dev/null
    sleep 3
    if locker_up; then
        ok "locker survived the $unit restart (session stays locked)"
    else
        bad "locker was killed by the $unit restart -- session stranded on the compositor's lock-died screen"
    fi
done

echo "== cleanup: release the lock"
pkill -u "$USER" -x vigil-lock 2>/dev/null
for _ in $(seq 1 10); do locker_up || break; sleep 1; done
locker_up && bad "could not clear the locker" || ok "locker cleared"

password=${1:?the password of the guest user}
crash_cases=${2:-alone lock-request locker-too}
started=$(date '+%F %T')
samples=$(mktemp)
stop_sampling=$(mktemp -u)
trap 'touch "${stop_sampling}"; wait; rm -f "${samples}" "${stop_sampling}"' EXIT
give_up() { bad "$*"; echo "LOCK: FAIL"; exit 1; }

live_instance() {
    local lock pid comm
    for lock in "${XDG_RUNTIME_DIR}"/hypr/*/hyprland.lock; do
        pid=$(sed -n 1p "${lock}" 2>/dev/null) || continue
        comm=$(cat "/proc/${pid}/comm" 2>/dev/null) || continue
        [[ ${comm} = Hyprland && ${lock} != */"${1:-}"/hyprland.lock ]] || continue
        lock=${lock%/hyprland.lock}
        printf '%s\n' "${lock##*/}"
        return 0
    done
    return 1
}
locked() { timeout 2 hyprctl -i "$1" locked 2>/dev/null; }
lockers() { pgrep -u "${USER}" -x vigil-lock; }
seat_session() { loginctl list-sessions --no-legend | awk '$4 == "seat0" { print $1; exit }'; }

within() {
    local deadline=$((SECONDS + $1))
    shift
    until "$@"; do
        [[ ${SECONDS} -lt ${deadline} ]] || return 1
        sleep 0.1
    done
}
answers() {
    local answer
    answer=$(locked "$1")
    [[ ${answer} = "$2" ]]
}
locker_other_than() {
    local pid
    pid=$(lockers | head -n1)
    [[ -n ${pid} && ${pid} != "$1" ]]
}

type_line() {
    sudo modprobe uinput
    sudo python3 -I - "$1" <<'PY'
import fcntl, os, struct, sys, time
SHIFT, ENTER = 42, 28
plain = {2: "1234567890-=", 16: "qwertyuiop[]", 30: "asdfghjkl;'`", 43: "\\zxcvbnm,./", 57: " "}
shifted = {2: "!@#$%^&*()_+", 16: "QWERTYUIOP{}", 30: 'ASDFGHJKL:"~', 43: "|ZXCVBNM<>?"}
keys = {
    char: (first + offset, rows is shifted)
    for rows in (plain, shifted) for first, row in rows.items() for offset, char in enumerate(row)
}
strokes = [keys[char] for char in sys.argv[1]] + [(ENTER, False)]
fd = os.open("/dev/uinput", os.O_WRONLY)
fcntl.ioctl(fd, 0x40045564, 1)
for code in range(1, 120):
    fcntl.ioctl(fd, 0x40045565, code)
os.write(fd, struct.pack("80sHHHHi1024x", b"crash-check keyboard", 3, 1, 1, 1, 0))
fcntl.ioctl(fd, 0x5501)
time.sleep(1.5)
for code, shift in strokes:
    press = [(1, SHIFT, 1), (0, 0, 0)] if shift else []
    release = [(1, SHIFT, 0), (0, 0, 0)] if shift else []
    for event in (*press, (1, code, 1), (0, 0, 0), (1, code, 0), (0, 0, 0), *release):
        os.write(fd, struct.pack("llHHi", 0, 0, *event))
    time.sleep(0.05)
time.sleep(0.5)
PY
}

sample_lock_state() {
    local current
    while [[ ! -e ${stop_sampling} ]]; do
        current=$(live_instance "$1") && locked "${current}" >> "${samples}"
        sleep 0.05
    done
}

for case in ${crash_cases}; do
    echo "== Hyprland crashes while the session is locked: ${case}"
    sudo faillock --user "${USER}" --reset
    crashed=$(live_instance) || give_up "no live Hyprland session"
    session=$(seat_session)
    loginctl lock-session "${session}"
    within 20 answers "${crashed}" true || give_up "the session did not lock"
    within 10 lockers >/dev/null || give_up "no locker holds the lock"
    sleep 3
    old_locker=$(lockers | head -n1)
    rm -f "${stop_sampling}"
    : > "${samples}"
    sample_lock_state "${crashed}" &
    [[ ${case} != locker-too ]] || kill -KILL "${old_locker}"
    compositor_pid=$(sed -n 1p "${XDG_RUNTIME_DIR}/hypr/${crashed}/hyprland.lock")
    kill -SEGV "${compositor_pid}"
    [[ ${case} != lock-request ]] || loginctl lock-session "${session}"

    within 60 live_instance "${crashed}" >/dev/null || give_up "Hyprland did not come back"
    instance=$(live_instance "${crashed}")
    [[ ${case} != lock-request ]] || loginctl lock-session "${session}"
    compositor_pid=$(sed -n 1p "${XDG_RUNTIME_DIR}/hypr/${instance}/hyprland.lock")
    arguments=$(tr '\0' ' ' < "/proc/${compositor_pid}/cmdline")
    case ${arguments} in
        *--safe-mode*--locked*) ok "start-hyprland brought it back locked, in safe mode" ;;
        *) bad "expected a locked safe mode relaunch, got: ${arguments}" ;;
    esac
    if within 15 locker_other_than "${old_locker}"; then
        ok "a new locker is running"
    else
        bad "no locker came back within 15 s"
    fi
    sleep 5
    if locker_other_than "${old_locker}" && answers "${instance}" true; then
        ok "the new locker holds the lock"
    else
        bad "no locker holds the lock"
    fi
    session=$(seat_session)
    [[ -n ${session} ]] || give_up "the session was ended"
    [[ ${fail} = 0 ]] || break

    type_line wrong || give_up "cannot type on a virtual keyboard"
    sleep 4
    if answers "${instance}" true; then ok "a wrong password leaves it locked"; else bad "a wrong password unlocked it"; fi
    touch "${stop_sampling}"
    wait
    answered=$(grep -xE 'true|false' "${samples}" | sort | uniq -c | xargs)
    if [[ ${answered} =~ ^[0-9]+\ true$ ]]; then
        ok "Hyprland answered locked every time before the password (${answered})"
    else
        bad "Hyprland was not locked throughout: ${answered}"
    fi
    type_line "${password}" || give_up "cannot type on a virtual keyboard"
    if within 15 answers "${instance}" false; then ok "the password unlocks it"; else bad "the password did not unlock it"; fi
    sleep 2
done

echo "== journal"
journalctl --user -b -t hypr-de-lock --since "${started}" -o short-monotonic --no-pager | tail -n 40

echo
if [ "$fail" -eq 0 ]; then echo "LOCK: PASS"; exit 0; fi
echo "LOCK: FAIL"; exit 1
