#!/bin/sh
[ -e /run/tripwire/hits ] || { [ "${HYPR_DE_SEALED-}" = build-root ] && [ ! -e /run/systemd/private ]; } || exec "$(dirname -- "$0")/run" "$0"
set -eu
root=$(CDPATH='' cd -- "$(dirname -- "$0")/.." && pwd)
fixtures="$root/tests/fixtures/lock-policy"
src="$root/dist/libexec/lock-cmd.sh"
work=$(mktemp -d)
poll_limit=1200
slow_bound=120
export LOCK_POLICY_HOLDERS="$work/holders"
: > "$LOCK_POLICY_HOLDERS"
gone() {
    case $(sed -n 's/^State:[[:space:]]*\([A-Z]\).*/\1/p' "/proc/$1/status" 2>/dev/null) in
        ''|Z|X) return 0 ;;
    esac
    return 1
}
stop_holders() {
    while read -r pid; do kill "$pid" 2>/dev/null || true; done < "$LOCK_POLICY_HOLDERS"
    while read -r pid; do
        i=0
        while ! gone "$pid" && [ "$i" -lt "$poll_limit" ]; do sleep 0.1; i=$((i + 1)); done
    done < "$LOCK_POLICY_HOLDERS"
    : > "$LOCK_POLICY_HOLDERS"
}
real_pgrep=/usr/bin/pgrep
[ -x "$real_pgrep" ] || real_pgrep=/bin/pgrep
stop_watchers() {
    "${real_pgrep%pgrep}pkill" -f "$work/lock-cmd.sh --watch" 2>/dev/null || true
}
trap 'stop_watchers; stop_holders; rm -rf "$work"' EXIT
display=wayland-test
start_holder() {
    WAYLAND_DISPLAY=$1 "$fixtures/vigil-lock" --hold </dev/null >/dev/null 2>&1 &
    echo $! >> "$LOCK_POLICY_HOLDERS"
    i=0
    until [ "$(cat "/proc/$!/comm" 2>/dev/null || true)" = vigil-lock ] || [ "$i" -ge "$poll_limit" ]; do sleep 0.1; i=$((i + 1)); done
}

export LOCK_POLICY_LOG="$work/log"
export LOCK_POLICY_JOURNAL="$work/journal"
export PATH="$fixtures:$PATH"
export XDG_RUNTIME_DIR="$work"
marker="$work/hypr-de-lock-failed"
respawns="$work/hypr-de-lock-respawns"
restore=$(sed -n 's/^[[:space:]]*allow_session_lock_restore[[:space:]]*=[[:space:]]*\([a-z]*\).*/\1/p' "$root/dist/hypr/main.lua")
export LOCK_POLICY_RESTORE="${restore:-false}"
fallback_fixtures="$root/tests/fixtures/lock-policy-fallback"
three_respawns=$(printf 'vigil-lock:--wait --no-warn --grace 0\n%.0s' 1 2 3 4 5 6)
lock_conf="$work/lock.conf"
journal_socket="$work/journal.sock"
python3 -c 'import socket, sys; socket.socket(socket.AF_UNIX).bind(sys.argv[1])' "$journal_socket"

grep -q '^PATH=/usr/local/bin:/usr/bin:/bin; export PATH$' "$src" || {
    echo "lock-cmd.sh must pin PATH to root-owned directories" >&2; exit 1; }
mk_lock() {
    sed -e "s|^PATH=.*|PATH=\${LOCK_POLICY_EXTRA_PATH:+\$LOCK_POLICY_EXTRA_PATH:}$fixtures:/usr/bin:/bin; export PATH|" \
        -e "s|^LOCK_CONF=.*|LOCK_CONF=$lock_conf|" \
        -e "s|^JOURNAL_SOCKET=.*|JOURNAL_SOCKET=${3:-$journal_socket}|" \
        -e "s|^FAILSAFE=.*|FAILSAFE=${2:-terminate}|" \
        -e "s|^FALLBACKS=.*|FALLBACKS='${1:-}'|" \
        -e "s|^VERIFY_TRIES=.*|VERIFY_TRIES=1|" \
        -e "s|^LOCK_TIMEOUT=.*|LOCK_TIMEOUT=${6:-$slow_bound}|" \
        -e "s|^FALLBACK_WAIT=.*|FALLBACK_WAIT=$slow_bound|" \
        -e "s|^RESPAWN_WINDOW=.*|RESPAWN_WINDOW=$slow_bound|" \
        -e "s|^PGREP_TIMEOUT=.*|PGREP_TIMEOUT=$slow_bound|" \
        -e "s|^PGREP_RETRY_TIMEOUT=.*|PGREP_RETRY_TIMEOUT=$slow_bound|" \
        -e "s|timeout 2 hyprctl|timeout ${5:-$slow_bound} hyprctl|g" \
        -e "s|timeout 2 logind-idle-control|timeout ${5:-$slow_bound} logind-idle-control|" \
        -e "s|timeout 5 |timeout $slow_bound |g" \
        -e "s|^WATCH=.*|WATCH=${4:-0}|" \
        -e "s|^WATCH_INTERVAL=.*|WATCH_INTERVAL=0.2|" \
        "$src" > "$work/lock-cmd.sh"
    grep -q "^PATH=.*$fixtures" "$work/lock-cmd.sh" || {
        echo "the PATH pin rewrite did not take; the cases below would run real commands" >&2; exit 1; }
    if ! grep -q "^PGREP_TIMEOUT=$slow_bound$" "$work/lock-cmd.sh" \
        || ! grep -q "^PGREP_RETRY_TIMEOUT=$slow_bound$" "$work/lock-cmd.sh" \
        || ! grep -q "timeout ${5:-$slow_bound} hyprctl locked" "$work/lock-cmd.sh"; then
        echo "the probe bound rewrite did not take; a loaded host would time out healthy probes" >&2; exit 1
    fi
    chmod +x "$work/lock-cmd.sh"
}

mk_libexec() {
    grep -q '^PATH=/usr/local/bin:/usr/bin:/bin; export PATH$' "$root/dist/libexec/$1" || {
        echo "$1 must pin PATH to root-owned directories" >&2; exit 1; }
    sed -e "s|^PATH=.*|PATH=$fixtures:/usr/bin:/bin; export PATH|" \
        "$root/dist/libexec/$1" > "$work/$1"
    chmod +x "$work/$1"
}
status=0
lock_shell=
run_lock() {
    status=0
    # shellcheck disable=SC2086  # deliberate: lock_shell may carry an option
    env -u XDG_SESSION_ID WAYLAND_DISPLAY="$display" $lock_shell "$work/lock-cmd.sh" "$@" 2>>"$work/stderr" || status=$?
}
assert_log() {
    expected=$1
    actual=$(cat "$LOCK_POLICY_LOG")
    [ "$actual" = "$expected" ] || {
        echo "expected: $expected" >&2
        echo "actual:   $actual" >&2
        exit 1
    }
}
assert_status() {
    [ "$status" = "$1" ] || { echo "expected exit $1, got $status" >&2; exit 1; }
}
assert_marker() {
    if [ "$1" = yes ] && [ ! -e "$marker" ]; then
        echo "expected the lock-failure marker to exist" >&2; exit 1
    fi
    if [ "$1" = no ] && [ -e "$marker" ]; then
        echo "expected no lock-failure marker" >&2; exit 1
    fi
}

mk_lock
: > "$LOCK_POLICY_LOG"
run_lock
assert_log 'vigil-lock:--wait --no-warn
logind-idle-control:disable
hyprctl:dispatch hl.dsp.dpms({ action = '\''on'\'' })'

: > "$LOCK_POLICY_LOG"
: > "$work/stderr"
VIGIL_IDLE_WARNING_SECONDS=7 run_lock --idle
assert_log 'vigil-lock:--wait --warn 10'
grep -q 'ignoring VIGIL_IDLE_WARNING_SECONDS: the idle warning is idle_warning in' "$work/stderr" || {
    echo "a set but ignored VIGIL_IDLE_WARNING_SECONDS must be logged" >&2; cat "$work/stderr" >&2; exit 1; }
echo "the session environment cannot change the idle warning"

: > "$LOCK_POLICY_LOG"
LOCK_POLICY_VIGIL_STATUS=3 run_lock --idle
assert_status 0
assert_log 'vigil-lock:--wait --warn 10'
assert_marker no

: > "$LOCK_POLICY_LOG"
LOCK_POLICY_SCOPE_STATUS=1 run_lock
assert_status 0
assert_log 'systemd-run:scope-failed
vigil-lock:--wait --no-warn
logind-idle-control:disable
hyprctl:dispatch hl.dsp.dpms({ action = '\''on'\'' })'
assert_marker no

mk_lock 'swaylock -f'
: > "$LOCK_POLICY_LOG"
LOCK_POLICY_VIGIL_STATUS=1 \
    LOCK_POLICY_EXTRA_PATH="$fallback_fixtures" run_lock
assert_status 0
assert_log 'vigil-lock:--wait --no-warn
vigil-lock:--wait --no-warn
swaylock:-f
logind-idle-control:disable
hyprctl:dispatch hl.dsp.dpms({ action = '\''on'\'' })'
assert_marker no

mk_lock
: > "$LOCK_POLICY_LOG"
LOCK_POLICY_VIGIL_STATUS=1 run_lock
assert_status 1
assert_log 'vigil-lock:--wait --no-warn
vigil-lock:--wait --no-warn
loginctl:terminate-session 7'
assert_marker yes

mk_lock '' warn
: > "$LOCK_POLICY_LOG"
rm -f "$marker"
LOCK_POLICY_VIGIL_STATUS=1 run_lock
assert_status 1
assert_log 'vigil-lock:--wait --no-warn
vigil-lock:--wait --no-warn
notify-send:-u critical -a hypr-de Screen NOT locked No screen locker could start. This session is unlocked.'
assert_marker yes

: > "$LOCK_POLICY_LOG"
run_lock
assert_status 0
assert_marker no

mk_lock
: > "$LOCK_POLICY_LOG"
rm -f "$marker" "$lock_conf"
HYPR_DE_LOCK_FAILSAFE=warn HYPR_DE_LOCK_FALLBACKS='true' \
    LOCK_POLICY_VIGIL_STATUS=1 run_lock
assert_status 1
assert_log 'vigil-lock:--wait --no-warn
vigil-lock:--wait --no-warn
loginctl:terminate-session 7'

: > "$LOCK_POLICY_LOG"
: > "$work/stderr"
rm -f "$marker"
printf 'failsafe=warn\n' > "$lock_conf"
if [ "$(id -u)" -eq 0 ]; then
    chown 65534:65534 "$lock_conf" 2>/dev/null \
        || chown nobody:nobody "$lock_conf" 2>/dev/null \
        || chown nobody "$lock_conf" 2>/dev/null || true
fi
if [ "$(stat -c '%u' "$lock_conf")" != 0 ]; then
    LOCK_POLICY_VIGIL_STATUS=1 run_lock
    assert_status 1
    assert_log 'vigil-lock:--wait --no-warn
vigil-lock:--wait --no-warn
loginctl:terminate-session 7'
    grep -q "must be owned by root" "$work/stderr" || {
        echo "expected a warning that the policy file was ignored" >&2; exit 1
    }
else
    echo "skip: cannot create a non-root-owned policy file in this environment"
fi

if [ "$(id -u)" -eq 0 ] || sudo -n true 2>/dev/null; then
    printf '# operator policy\nfailsafe = warn\n' > "$lock_conf"
    if [ "$(id -u)" -eq 0 ]; then chown 0:0 "$lock_conf"; else sudo -n chown 0:0 "$lock_conf"; fi
    chmod 644 "$lock_conf" 2>/dev/null || sudo -n chmod 644 "$lock_conf"
    : > "$LOCK_POLICY_LOG"
    : > "$work/stderr"
    rm -f "$marker"
    LOCK_POLICY_VIGIL_STATUS=1 run_lock
    cp "$work/stderr" "$work/stderr.tail"
    assert_status 1
    assert_log 'vigil-lock:--wait --no-warn
vigil-lock:--wait --no-warn
notify-send:-u critical -a hypr-de Screen NOT locked No screen locker could start. This session is unlocked.'
    grep -q "must be owned by root" "$work/stderr.tail" 2>/dev/null && {
        echo "root-owned policy file was still rejected" >&2; exit 1; }
    echo "operator policy honoured when root owns it (spaced syntax parsed)"
fi
rm -f "$lock_conf" 2>/dev/null || sudo -n rm -f "$lock_conf"

: > "$LOCK_POLICY_LOG"
run_lock
assert_log 'vigil-lock:--wait --no-warn
logind-idle-control:disable
hyprctl:dispatch hl.dsp.dpms({ action = '\''on'\'' })'

: > "$LOCK_POLICY_LOG"
run_lock --sleep
assert_log 'vigil-lock:--wait --no-warn
logind-idle-control:disable'

: > "$LOCK_POLICY_LOG"
run_lock --idle
assert_log 'vigil-lock:--wait --warn 10'

: > "$LOCK_POLICY_LOG"
: > "$work/stderr"
LOCK_POLICY_INHIBIT_STATUS=1 LOCK_POLICY_INHIBIT_STDERR='Error: Failed to disable idle inhibitor' run_lock
assert_status 0
grep -q 'could not release the idle inhibitor (Error: Failed to disable idle inhibitor); after an unlock the session may not lock on idle' "$work/stderr" || {
    echo "a failed idle inhibitor release must log the CLI's own error" >&2; cat "$work/stderr" >&2; exit 1; }

: > "$LOCK_POLICY_LOG"
: > "$work/stderr"
LOCK_POLICY_INHIBIT_STATUS=1 LOCK_POLICY_INHIBIT_STDERR='Error: Idle control daemon is not running' run_lock
assert_status 0
assert_log 'vigil-lock:--wait --no-warn
logind-idle-control:disable
hyprctl:dispatch hl.dsp.dpms({ action = '\''on'\'' })'
if grep -q 'idle inhibitor' "$work/stderr"; then
    echo "an idle control daemon that is not running must not be reported as a failed release" >&2; exit 1
fi
echo "a failed idle inhibitor release logs the CLI's error, and a stopped daemon is skipped silently"

: > "$work/stderr"
LOCK_POLICY_INHIBIT_STDOUT='not an error' LOCK_POLICY_INHIBIT_STATUS=1 LOCK_POLICY_INHIBIT_STDERR='Error: Failed to disable idle inhibitor

Caused by:
    disk full' run_lock
assert_status 0
grep -q 'could not release the idle inhibitor (Error: Failed to disable idle inhibitor Caused by:  *disk full);' "$work/stderr" || {
    echo "the CLI's error, and nothing it printed on stdout, must be logged on one line" >&2; cat "$work/stderr" >&2; exit 1; }
: > "$work/stderr"
LOCK_POLICY_INHIBIT_STATUS=7 run_lock
assert_status 0
grep -q 'could not release the idle inhibitor (exit 7);' "$work/stderr" || {
    echo "a release that fails without a message must log its exit code" >&2; cat "$work/stderr" >&2; exit 1; }
: > "$work/stderr"
run_lock
assert_status 0
[ ! -s "$work/stderr" ] || {
    echo "a lock whose release succeeds must log nothing" >&2; cat "$work/stderr" >&2; exit 1; }
echo "the release log puts the whole error on one line, falls back to the exit code, leaves stdout out, and stays silent on success"

mk_lock '' terminate '' 0 2
started=$(date +%s)
: > "$LOCK_POLICY_LOG"
: > "$work/stderr"
LOCK_POLICY_INHIBIT_HANG=1 run_lock --sleep
assert_status 0
elapsed=$(( $(date +%s) - started ))
[ "$elapsed" -lt "$slow_bound" ] || {
    echo "a wedged toggle daemon delayed the lock by ${elapsed}s; the release must be bounded" >&2
    exit 1; }
grep -q 'could not release the idle inhibitor (no answer within 2s)' "$work/stderr" || {
    echo "a wedged toggle daemon must be reported as giving no answer" >&2; cat "$work/stderr" >&2; exit 1; }

mk_lock
start_holder "$display"
for mode in '' --idle --sleep; do
    : > "$LOCK_POLICY_LOG"
    LOCK_POLICY_COMPOSITOR_LOCKED=true run_lock $mode
    assert_status 0
    assert_log ''
done
stop_holders
echo "a request while a live locker holds the lock starts no second locker"

WAYLAND_DISPLAY=$display python3 -I -c '
import ctypes, time
libc = ctypes.CDLL(None)
libc.prctl(15, b"vigil-lock", 0, 0, 0)
libc.prctl(4, 0, 0, 0, 0)
print("ready", flush=True)
time.sleep(60)
' > "$work/undumpable" &
echo $! >> "$LOCK_POLICY_HOLDERS"
i=0
until grep -qx ready "$work/undumpable" || [ "$i" -ge "$poll_limit" ]; do sleep 0.1; i=$((i + 1)); done
grep -qx ready "$work/undumpable" || { echo "the non-dumpable locker never started" >&2; exit 1; }
: > "$LOCK_POLICY_LOG"
LOCK_POLICY_COMPOSITOR_LOCKED=true run_lock
assert_status 0
assert_log ''
stop_holders
echo "a live locker whose environment cannot be read still counts as alive"

mk_lock 'qs-lockscreen --lock \&'
WAYLAND_DISPLAY=$display python3 -I -c '
import ctypes, time
ctypes.CDLL(None).prctl(15, b"qs-lockscreen", 0, 0, 0)
print("ready", flush=True)
time.sleep(60)
' > "$work/third-party" &
echo $! >> "$LOCK_POLICY_HOLDERS"
i=0
until grep -qx ready "$work/third-party" || [ "$i" -ge "$poll_limit" ]; do sleep 0.1; i=$((i + 1)); done
grep -qx ready "$work/third-party" || { echo "the third-party locker never started" >&2; exit 1; }
rm -f "$respawns"
: > "$LOCK_POLICY_LOG"
LOCK_POLICY_COMPOSITOR_LOCKED=true run_lock
assert_status 0
assert_log ''
stop_holders
mk_lock
echo "a third-party lock screen listed in fallbacks counts as a live locker"

[ "$LOCK_POLICY_RESTORE" = true ] || {
    echo "main.lua must ship misc:allow_session_lock_restore = true so a crashed lock screen can be taken over" >&2
    exit 1; }

lockfile="$work/compositor-locked"
mkdir "$lockfile"
rm -f "$marker" "$respawns"
: > "$LOCK_POLICY_LOG"
LOCK_POLICY_LOCK_FILE=$lockfile LOCK_POLICY_VIGIL_HOLDS=1 run_lock
assert_status 0
assert_log 'vigil-lock:--wait --no-warn --grace 0
logind-idle-control:disable
hyprctl:dispatch hl.dsp.dpms({ action = '\''on'\'' })'
assert_marker no
[ -s "$LOCK_POLICY_HOLDERS" ] || { echo "no respawned locker is alive" >&2; exit 1; }
: > "$LOCK_POLICY_LOG"
LOCK_POLICY_LOCK_FILE=$lockfile run_lock
assert_status 0
assert_log ''
stop_holders
echo "a dead locker with the compositor locked respawns vigil-lock, and a later request finds it"

rm -f "$respawns" "$work/race".*
: > "$LOCK_POLICY_LOG"
respawn_race() {
    LOCK_POLICY_LOCK_FILE=$lockfile LOCK_POLICY_VIGIL_HOLDS=1 LOCK_POLICY_VIGIL_LAG=1 run_lock
    echo "$status" > "$work/race.$1"
}
respawn_race a & race_a=$!
respawn_race b & race_b=$!
wait "$race_a" "$race_b"
[ "$(grep -c '^vigil-lock:' "$LOCK_POLICY_LOG")" = 1 ] || {
    echo "two concurrent requests on a crashed lock screen must respawn exactly once:" >&2
    cat "$LOCK_POLICY_LOG" >&2; exit 1; }
if grep -q '^loginctl:' "$LOCK_POLICY_LOG"; then
    echo "a concurrent respawn ended the session:" >&2; cat "$LOCK_POLICY_LOG" >&2; exit 1
fi
[ "$(cat "$work/race.a") $(cat "$work/race.b")" = "0 0" ] || {
    echo "both requests must succeed, got $(cat "$work/race.a") $(cat "$work/race.b")" >&2; exit 1; }
stop_holders
echo "two concurrent requests on a crashed lock screen respawn vigil-lock exactly once"

rm -f "$marker" "$respawns"
: > "$LOCK_POLICY_LOG"
LOCK_POLICY_LOCK_FILE=$lockfile LOCK_POLICY_VIGIL_STATUS=1 run_lock
assert_status 1
assert_log "$three_respawns
loginctl:terminate-session 7"
assert_marker yes
: > "$LOCK_POLICY_LOG"
LOCK_POLICY_LOCK_FILE=$lockfile LOCK_POLICY_VIGIL_STATUS=1 run_lock
assert_status 1
assert_log 'loginctl:terminate-session 7'
echo "three failed respawns reach the failsafe, and a request inside the same 30 s goes straight there"

mkdir -p "$work/planted"
cat > "$work/planted/vigil-lock" <<'PLANTED'
#!/bin/sh
printf 'planted:%s\n' "$*" >> "$LOCK_POLICY_LOG"
exit 0
PLANTED
chmod +x "$work/planted/vigil-lock"
rm -f "$marker" "$respawns"
: > "$LOCK_POLICY_LOG"
PATH="$work/planted:$PATH" LOCK_POLICY_LOCK_FILE=$lockfile LOCK_POLICY_VIGIL_HOLDS=1 run_lock
assert_status 0
assert_log 'vigil-lock:--wait --no-warn --grace 0
logind-idle-control:disable
hyprctl:dispatch hl.dsp.dpms({ action = '\''on'\'' })'
stop_holders
echo "the respawn runs the pinned vigil-lock, never one from the caller's PATH"

rm -f "$marker" "$respawns"
: > "$LOCK_POLICY_LOG"
: > "$work/stderr"
LOCK_POLICY_RESTORE=false LOCK_POLICY_LOCK_FILE=$lockfile run_lock
assert_status 1
assert_log 'loginctl:terminate-session 7'
grep -q 'misc:allow_session_lock_restore is off' "$work/stderr" || {
    echo "with restore off the failsafe must say why no locker was started" >&2; exit 1; }
mk_lock '' warn
: > "$LOCK_POLICY_LOG"
LOCK_POLICY_RESTORE=false LOCK_POLICY_LOCK_FILE=$lockfile run_lock
assert_status 1
assert_log 'notify-send:-u critical -a hypr-de Lock screen crashed The session is still locked but nothing can unlock it. Switch to a TTY (Ctrl+Alt+F2) to recover.'
rm -rf "$lockfile"
mk_lock
echo "with misc:allow_session_lock_restore set false a crashed lock screen goes straight to the failsafe"

for lock_shell in 'bash --posix' dash; do
    command -v "${lock_shell%% *}" >/dev/null 2>&1 || { echo "skip: no ${lock_shell%% *} to run lock-cmd.sh under"; continue; }
    rm -f "$work/hypr-de-lock.lock"
    mkdir "$work/hypr-de-lock.lock"
    mk_lock 'swaylock -f'
    rm -f "$marker" "$respawns"
    : > "$LOCK_POLICY_LOG"
    : > "$work/stderr"
    LOCK_POLICY_VIGIL_STATUS=1 LOCK_POLICY_EXTRA_PATH="$fallback_fixtures" run_lock
    assert_status 0
    assert_log 'vigil-lock:--wait --no-warn
vigil-lock:--wait --no-warn
swaylock:-f
logind-idle-control:disable
hyprctl:dispatch hl.dsp.dpms({ action = '\''on'\'' })'
    grep -q 'going ahead without serialising' "$work/stderr" || {
        echo "$lock_shell: an unopenable fallback lock file must be logged, not end the run" >&2; exit 1; }
    mk_lock
    mkdir "$marker"
    : > "$LOCK_POLICY_LOG"
    LOCK_POLICY_VIGIL_STATUS=1 run_lock
    assert_status 1
    assert_log 'vigil-lock:--wait --no-warn
vigil-lock:--wait --no-warn
loginctl:terminate-session 7'
    rmdir "$marker"
    mkdir "$lockfile"
    : > "$LOCK_POLICY_LOG"
    LOCK_POLICY_LOCK_FILE=$lockfile LOCK_POLICY_VIGIL_HOLDS=1 run_lock
    assert_status 0
    [ "$(grep -c '^vigil-lock:' "$LOCK_POLICY_LOG")" = 1 ] || {
        echo "$lock_shell: a crashed lock screen with an unopenable lock file was not respawned:" >&2
        cat "$LOCK_POLICY_LOG" >&2; exit 1; }
    stop_holders
    rm -rf "$lockfile" "$work/hypr-de-lock.lock"
    mkdir "$work/hypr-de-lock-watch-$display.lock"
    : > "$work/stderr"
    run_lock --watch
    assert_status 0
    grep -q "cannot open $work/hypr-de-lock-watch-$display.lock" "$work/stderr" || {
        echo "$lock_shell: an unopenable watcher lock file must be logged, not end the watcher" >&2; cat "$work/stderr" >&2; exit 1; }
    rmdir "$work/hypr-de-lock-watch-$display.lock"
    echo "under $lock_shell an unopenable lock file or marker still reaches the fallbacks, the failsafe and the respawn, and the watcher says why it stops"
done
lock_shell=

watchers() {
    pids=$("$real_pgrep" -f "$work/lock-cmd.sh --watch" || true)
    n=0
    for pid in $pids; do
        parent=$(sed -n 's/^PPid:[[:space:]]*//p' "/proc/$pid/status" 2>/dev/null || true)
        [ -n "$parent" ] || continue
        printf '%s\n' "$pids" | grep -qx "$parent" || n=$((n + 1))
    done
    echo "$n"
}
no_scope='^hypr-de-lock: systemd-run cannot start a user scope; starting the lock watcher as a plain process'
mk_lock '' terminate '' 1
rm -rf "$lockfile" "$marker" "$respawns"
: > "$LOCK_POLICY_LOG"
: > "$LOCK_POLICY_JOURNAL"
LOCK_POLICY_LOCK_FILE=$lockfile LOCK_POLICY_VIGIL_LOCKS=1 LOCK_POLICY_VIGIL_HOLDS=1 run_lock
assert_status 0
i=0
until [ "$(watchers)" = 1 ] || [ "$i" -ge "$poll_limit" ]; do sleep 0.1; i=$((i + 1)); done
[ "$(watchers)" = 1 ] || { echo "a lock started no watcher for its locker" >&2; exit 1; }
if grep -q "$no_scope" "$LOCK_POLICY_JOURNAL"; then
    echo "a watcher started in its scope logged the plain-process fallback" >&2; exit 1
fi
first=$(head -n1 "$LOCK_POLICY_HOLDERS")
kill -9 "$first"
i=0
until [ "$(grep -c '^vigil-lock:' "$LOCK_POLICY_LOG")" = 2 ] || [ "$i" -ge "$poll_limit" ]; do sleep 0.1; i=$((i + 1)); done
[ "$(grep -c '^vigil-lock:' "$LOCK_POLICY_LOG")" = 2 ] || {
    echo "a locker killed while the session stayed locked was not respawned:" >&2
    cat "$LOCK_POLICY_LOG" >&2; exit 1; }
i=0
until [ "$(grep -cvx "$first" "$LOCK_POLICY_HOLDERS")" -ge 1 ] || [ "$i" -ge "$poll_limit" ]; do sleep 0.1; i=$((i + 1)); done
second=$(grep -vx "$first" "$LOCK_POLICY_HOLDERS" | head -n1)
[ -n "$second" ] && ! gone "$second" || { echo "no respawned locker is alive" >&2; exit 1; }
grep -q '^loginctl:' "$LOCK_POLICY_LOG" && { echo "the watcher ran the failsafe" >&2; exit 1; }
[ "$(watchers)" = 1 ] || { echo "expected exactly one watcher after the respawn, got $(watchers)" >&2; exit 1; }
rm -rf "$lockfile"
stop_holders
i=0
until [ "$(watchers)" = 0 ] || [ "$i" -ge "$poll_limit" ]; do sleep 0.1; i=$((i + 1)); done
[ "$(watchers)" = 0 ] || { echo "the watcher outlived an unlocked session" >&2; exit 1; }
[ "$(grep -c '^vigil-lock:' "$LOCK_POLICY_LOG")" = 2 ] || {
    echo "the watcher locked a session that had been unlocked" >&2; cat "$LOCK_POLICY_LOG" >&2; exit 1; }
mk_lock
echo "a locker killed while the session stays locked is respawned within seconds with no lock request"

mk_lock '' terminate '' 1
rm -rf "$lockfile" "$marker" "$respawns"
: > "$LOCK_POLICY_LOG"
: > "$LOCK_POLICY_JOURNAL"
LOCK_POLICY_NO_USER_MANAGER=1 LOCK_POLICY_LOCK_FILE=$lockfile LOCK_POLICY_VIGIL_LOCKS=1 LOCK_POLICY_VIGIL_HOLDS=1 run_lock
assert_status 0
i=0
until [ "$(watchers)" = 1 ] || [ "$i" -ge "$poll_limit" ]; do sleep 0.1; i=$((i + 1)); done
[ "$(watchers)" = 1 ] || { echo "with no user manager a lock started no watcher for its locker" >&2; exit 1; }
grep -q "$no_scope" "$LOCK_POLICY_JOURNAL" || {
    echo "the watcher started outside a scope without saying so in the journal:" >&2
    cat "$LOCK_POLICY_JOURNAL" >&2; exit 1; }
kill -9 "$(head -n1 "$LOCK_POLICY_HOLDERS")"
i=0
until [ "$(grep -c '^vigil-lock:' "$LOCK_POLICY_LOG")" = 2 ] || [ "$i" -ge "$poll_limit" ]; do sleep 0.1; i=$((i + 1)); done
[ "$(grep -c '^vigil-lock:' "$LOCK_POLICY_LOG")" = 2 ] || {
    echo "a watcher started with no user manager did not respawn a killed locker:" >&2
    cat "$LOCK_POLICY_LOG" >&2; exit 1; }
[ "$(watchers)" = 1 ] || { echo "expected exactly one plain-process watcher, got $(watchers)" >&2; exit 1; }
rm -rf "$lockfile"
stop_holders
i=0
until [ "$(watchers)" = 0 ] || [ "$i" -ge "$poll_limit" ]; do sleep 0.1; i=$((i + 1)); done
[ "$(watchers)" = 0 ] || { echo "the plain-process watcher outlived an unlocked session" >&2; exit 1; }
mk_lock
echo "with no user manager the watcher starts as a plain process, says so in the journal, and still respawns"

mk_lock '' terminate '' 1
rm -rf "$lockfile" "$marker" "$respawns"
: > "$LOCK_POLICY_LOG"
LOCK_POLICY_LOCK_FILE=$lockfile LOCK_POLICY_VIGIL_LOCKS=1 LOCK_POLICY_VIGIL_HOLDS=1 run_lock
assert_status 0
i=0
until [ "$(watchers)" = 1 ] || [ "$i" -ge "$poll_limit" ]; do sleep 0.1; i=$((i + 1)); done
stop_watchers
i=0
until [ "$(watchers)" = 0 ] || [ "$i" -ge "$poll_limit" ]; do sleep 0.1; i=$((i + 1)); done
: > "$LOCK_POLICY_LOG"
LOCK_POLICY_LOCK_FILE=$lockfile run_lock
assert_status 0
assert_log ''
i=0
until [ "$(watchers)" = 1 ] || [ "$i" -ge "$poll_limit" ]; do sleep 0.1; i=$((i + 1)); done
[ "$(watchers)" = 1 ] || { echo "a request on a locked session did not restart a lost watcher" >&2; exit 1; }
rm -rf "$lockfile"
stop_holders
i=0
until [ "$(watchers)" = 0 ] || [ "$i" -ge "$poll_limit" ]; do sleep 0.1; i=$((i + 1)); done
echo "a request while the lock is held restarts a lost watcher and starts no locker"

: > "$LOCK_POLICY_LOG"
: > "$LOCK_POLICY_JOURNAL"
LOCK_POLICY_WATCH_SCOPE_STATUS=1 LOCK_POLICY_LOCK_FILE=$lockfile LOCK_POLICY_VIGIL_LOCKS=1 LOCK_POLICY_VIGIL_HOLDS=1 run_lock
assert_status 0
i=0
until [ "$(watchers)" = 1 ] || [ "$i" -ge "$poll_limit" ]; do sleep 0.1; i=$((i + 1)); done
[ "$(watchers)" = 1 ] || { echo "a scoped watcher launch that failed left no watcher" >&2; exit 1; }
grep -q '^hypr-de-lock: systemd-run could not start the lock watcher in a scope (exit 1)' "$LOCK_POLICY_JOURNAL" || {
    echo "the watcher was relaunched outside a scope without saying so:" >&2
    cat "$LOCK_POLICY_JOURNAL" >&2; exit 1; }
kill -9 "$(head -n1 "$LOCK_POLICY_HOLDERS")"
i=0
until [ "$(grep -c '^vigil-lock:' "$LOCK_POLICY_LOG")" = 2 ] || [ "$i" -ge "$poll_limit" ]; do sleep 0.1; i=$((i + 1)); done
[ "$(grep -c '^vigil-lock:' "$LOCK_POLICY_LOG")" = 2 ] || {
    echo "the relaunched watcher did not respawn a killed locker:" >&2
    cat "$LOCK_POLICY_LOG" >&2; exit 1; }
rm -rf "$lockfile"
stop_holders
i=0
until [ "$(watchers)" = 0 ] || [ "$i" -ge "$poll_limit" ]; do sleep 0.1; i=$((i + 1)); done
mk_lock
echo "a scoped watcher launch that fails is relaunched as a plain process and says so"

mk_lock '' terminate '' 1
rm -rf "$lockfile" "$marker" "$respawns"
: > "$LOCK_POLICY_LOG"
LOCK_POLICY_LOCK_FILE=$lockfile LOCK_POLICY_VIGIL_LOCKS=1 LOCK_POLICY_VIGIL_HOLDS=1 run_lock
assert_status 0
i=0
until [ "$(watchers)" = 1 ] || [ "$i" -ge "$poll_limit" ]; do sleep 0.1; i=$((i + 1)); done
[ "$(watchers)" = 1 ] || { echo "a lock started no watcher for its locker" >&2; exit 1; }
env -u XDG_SESSION_ID WAYLAND_DISPLAY="$display" LOCK_POLICY_LOCK_FILE=$lockfile \
    "$work/lock-cmd.sh" --watch </dev/null >/dev/null 2>&1 &
sleep 0.5
i=0
until [ "$(watchers)" = 1 ] || [ "$i" -ge "$poll_limit" ]; do sleep 0.1; i=$((i + 1)); done
[ "$(watchers)" = 1 ] || { echo "a second watcher for the same display kept running" >&2; exit 1; }
display=wayland-other
LOCK_POLICY_LOCK_FILE=$lockfile LOCK_POLICY_VIGIL_HOLDS=1 run_lock
display=wayland-test
assert_status 0
i=0
until [ "$(watchers)" = 2 ] || [ "$i" -ge "$poll_limit" ]; do sleep 0.1; i=$((i + 1)); done
sleep 6
[ "$(watchers)" = 2 ] || { echo "a second session on another display got no watcher of its own" >&2; exit 1; }
rm -rf "$lockfile"
stop_holders
i=0
until [ "$(watchers)" = 0 ] || [ "$i" -ge "$poll_limit" ]; do sleep 0.1; i=$((i + 1)); done
[ "$(watchers)" = 0 ] || { echo "a watcher outlived an unlocked session" >&2; exit 1; }
mk_lock
echo "one watcher per Wayland display: a second one for the same display exits, another display gets its own"

pgrep_fail="$work/pgrep-fail"
: > "$pgrep_fail"
rm -f "$marker" "$respawns"
: > "$LOCK_POLICY_LOG"
LOCK_POLICY_PGREP_FAIL=$pgrep_fail LOCK_POLICY_COMPOSITOR_LOCKED=true run_lock
assert_status 0
assert_log ''
rm -f "$pgrep_fail"
echo "a pgrep that fails counts as a live locker: nothing is respawned"

mk_lock '' '' '' 0 2
pgrep_slow="$work/hyprctl-slow-for-pgrep"
: > "$pgrep_slow"
: > "$pgrep_fail"
rm -f "$marker" "$respawns"
: > "$LOCK_POLICY_LOG"
: > "$work/stderr"
LOCK_POLICY_PGREP_FAIL=$pgrep_fail LOCK_POLICY_HYPRCTL_SLOW=$pgrep_slow run_lock
assert_status 0
assert_log 'vigil-lock:--wait --no-warn --grace 0
logind-idle-control:disable
hyprctl:dispatch hl.dsp.dpms({ action = '\''on'\'' })'
grep -q 'asking pgrep again with more time' "$work/stderr" || {
    echo "pgrep was not asked again before failing closed" >&2; cat "$work/stderr" >&2; exit 1; }
asked=$(grep -c 'hyprctl locked gave no answer' "$work/stderr" || true)
[ "$asked" = 2 ] || {
    echo "with no answer from hyprctl and none from pgrep the request must ask hyprctl one more round, and no more, before locking:" >&2
    cat "$work/stderr" >&2; exit 1; }
if grep -q 'no locker is alive' "$work/stderr"; then
    echo "with no list from pgrep the recovery claimed no locker is alive" >&2; exit 1
fi
echo "with no answer from hyprctl, a pgrep that cannot tell twice does not stop a lock request from locking"

rm -f "$marker" "$respawns"
: > "$LOCK_POLICY_LOG"
: > "$lockfile"
LOCK_POLICY_PGREP_FAIL=$pgrep_fail LOCK_POLICY_HYPRCTL_SLOW=$pgrep_slow LOCK_POLICY_LOCK_FILE=$lockfile LOCK_POLICY_RESTORE=false \
    run_lock
assert_status 1
assert_log "$three_respawns
loginctl:terminate-session 7"
rm -f "$lockfile" "$pgrep_fail" "$pgrep_slow" "$marker" "$respawns"
echo "the cost: with no answer from hyprctl and no list from pgrep, a lock held by a locker vigil-lock cannot take over (restore off) reaches the failsafe, which ends the session"

: > "$pgrep_fail"
: > "$pgrep_slow"
rm -f "$marker"
: > "$LOCK_POLICY_LOG"
: > "$work/stderr"
LOCK_POLICY_PGREP_FAIL=$pgrep_fail LOCK_POLICY_HYPRCTL_SLOW=$pgrep_slow run_lock --failsafe
assert_status 1
assert_log 'loginctl:terminate-session 7'
grep -q 'asking pgrep again with more time' "$work/stderr" || {
    echo "the failsafe did not ask pgrep again before running" >&2; cat "$work/stderr" >&2; exit 1; }
rm -f "$pgrep_slow" "$marker"
: > "$LOCK_POLICY_LOG"
LOCK_POLICY_PGREP_FAIL=$pgrep_fail LOCK_POLICY_COMPOSITOR_LOCKED=true run_lock --failsafe
assert_status 0
assert_log ''
rm -f "$pgrep_fail"
mk_lock
echo "the deadline failsafe runs when neither hyprctl nor pgrep can tell, and leaves a lock hyprctl confirms alone"

mk_lock swaylock '' '' 0 '' 3
rm -f "$marker" "$respawns"
: > "$LOCK_POLICY_LOG"
: > "$work/stderr"
started=$(date +%s)
LOCK_POLICY_VIGIL_STATUS=1 LOCK_POLICY_SWAYLOCK_HOLD=47 LOCK_POLICY_EXTRA_PATH="$fallback_fixtures" run_lock
elapsed=$(( $(date +%s) - started ))
assert_status 1
assert_log 'vigil-lock:--wait --no-warn
vigil-lock:--wait --no-warn
swaylock:
loginctl:terminate-session 7'
grep -q 'swaylock did not return within 3s; leaving it running' "$work/stderr" || {
    echo "a fallback that never returned was not reported" >&2; cat "$work/stderr" >&2; exit 1; }
"${real_pgrep%pgrep}pkill" -x -f 'sleep 47' 2>/dev/null || true
[ "$elapsed" -lt 40 ] || {
    echo "a fallback that never returned held lock-cmd.sh for ${elapsed}s; its wait must be bounded" >&2; exit 1; }
rm -f "$marker"
mk_lock
echo "a synchronous fallback that never returns is left running after the lock timeout, not waited on"

mk_lock '' terminate '' 1
rm -rf "$lockfile"
: > "$LOCK_POLICY_LOG"
pgrep_calls="$work/pgrep-calls"
mkdir -p "$work/counting"
cat > "$work/counting/pgrep" <<COUNTING
#!/bin/sh
echo call >> "$pgrep_calls"
exec "$fixtures/pgrep" "\$@"
COUNTING
chmod +x "$work/counting/pgrep"
LOCK_POLICY_EXTRA_PATH="$work/counting" \
    LOCK_POLICY_PGREP_FAIL=$pgrep_fail LOCK_POLICY_LOCK_FILE=$lockfile LOCK_POLICY_VIGIL_LOCKS=1 LOCK_POLICY_VIGIL_HOLDS=1 run_lock
assert_status 0
i=0
until [ "$(watchers)" = 1 ] || [ "$i" -ge "$poll_limit" ]; do sleep 0.1; i=$((i + 1)); done
: > "$LOCK_POLICY_JOURNAL"
: > "$pgrep_fail"
: > "$pgrep_calls"
kill -9 "$(head -n1 "$LOCK_POLICY_HOLDERS")"
i=0
until sed -n 6p "$pgrep_calls" | grep -q . || [ "$i" -ge "$poll_limit" ]; do sleep 0.1; i=$((i + 1)); done
sed -n 6p "$pgrep_calls" | grep -q . || { echo "the watcher never probed for lockers after its locker died" >&2; exit 1; }
rm -rf "$lockfile"
rm -f "$pgrep_fail"
i=0
until [ "$(watchers)" = 0 ] || [ "$i" -ge "$poll_limit" ]; do sleep 0.1; i=$((i + 1)); done
[ "$(grep -c 'cannot list screen lockers' "$LOCK_POLICY_JOURNAL")" = 1 ] || {
    echo "a pgrep that keeps failing must be logged once, not every second:" >&2
    cat "$LOCK_POLICY_JOURNAL" >&2; exit 1; }
[ "$(grep -c '^vigil-lock:' "$LOCK_POLICY_LOG")" = 1 ] || {
    echo "the watcher respawned while pgrep could not tell:" >&2; cat "$LOCK_POLICY_LOG" >&2; exit 1; }
stop_holders
mk_lock
echo "a watcher whose pgrep keeps failing says so once and respawns nothing"

mkdir "$lockfile"
rm -f "$marker"
date +%s > "$respawns"
date +%s >> "$respawns"
date +%s >> "$respawns"
: > "$LOCK_POLICY_LOG"
LOCK_POLICY_LOCK_FILE=$lockfile LOCK_POLICY_VIGIL_HOLDS=1 run_lock
assert_status 0
assert_log 'vigil-lock:--wait --no-warn --grace 0
logind-idle-control:disable
hyprctl:dispatch hl.dsp.dpms({ action = '\''on'\'' })'
stop_holders
rm -rf "$lockfile" "$respawns"
echo "respawns stamped by the wall clock, which can step, do not use up the budget"

slow="$work/hyprctl-slow"
mk_lock '' terminate '' 1 2
rm -rf "$lockfile" "$marker" "$respawns" "$slow"
: > "$LOCK_POLICY_LOG"
: > "$LOCK_POLICY_JOURNAL"
LOCK_POLICY_HYPRCTL_SLOW=$slow LOCK_POLICY_LOCK_FILE=$lockfile LOCK_POLICY_VIGIL_LOCKS=1 LOCK_POLICY_VIGIL_HOLDS=1 run_lock
assert_status 0
i=0
until [ "$(watchers)" = 1 ] || [ "$i" -ge "$poll_limit" ]; do sleep 0.1; i=$((i + 1)); done
[ "$(watchers)" = 1 ] || { echo "a lock started no watcher for its locker" >&2; exit 1; }
: > "$slow"
kill -9 "$(head -n1 "$LOCK_POLICY_HOLDERS")"
i=0
until [ "$(grep -c '^vigil-lock:' "$LOCK_POLICY_LOG")" = 2 ] || [ "$i" -ge "$poll_limit" ]; do sleep 0.1; i=$((i + 1)); done
[ "$(grep -c '^vigil-lock:' "$LOCK_POLICY_LOG")" = 2 ] || {
    echo "a locker killed while hyprctl gave no answer was not respawned:" >&2
    cat "$LOCK_POLICY_LOG" >&2; cat "$LOCK_POLICY_JOURNAL" >&2; exit 1; }
respawned=$(grep '^vigil-lock:' "$LOCK_POLICY_LOG" | sed -n 2p)
[ "$respawned" = "vigil-lock:--wait --no-warn --grace 0" ] || {
    echo "the watcher's respawn opened a grace window: $respawned" >&2; exit 1; }
grep -q '^hypr-de-lock: hyprctl locked gave no answer' "$LOCK_POLICY_JOURNAL" || {
    echo "the watcher went on with no answer from hyprctl without saying so:" >&2
    cat "$LOCK_POLICY_JOURNAL" >&2; exit 1; }
grep -q '^loginctl:' "$LOCK_POLICY_LOG" && { echo "the watcher ran the failsafe" >&2; exit 1; }
rm -f "$slow"
rm -rf "$lockfile"
stop_holders
i=0
until [ "$(watchers)" = 0 ] || [ "$i" -ge "$poll_limit" ]; do sleep 0.1; i=$((i + 1)); done
[ "$(watchers)" = 0 ] || { echo "the watcher outlived an unlocked session" >&2; exit 1; }
mk_lock
echo "a locker killed while hyprctl gives no answer is still respawned, and the watcher says why"

gone="$work/hyprctl-gone"
mkdir -p "$work/hypr/live-instance"
sleep 300 &
compositor_pid=$!
printf '%s\nwayland-1\n' "$compositor_pid" > "$work/hypr/live-instance/hyprland.lock"
for instance in gone-instance live-instance; do
    mk_lock '' terminate '' 1
    rm -rf "$lockfile" "$marker" "$respawns" "$gone"
    : > "$LOCK_POLICY_LOG"
    : > "$LOCK_POLICY_JOURNAL"
    HYPRLAND_INSTANCE_SIGNATURE=$instance LOCK_POLICY_HYPRCTL_GONE=$gone LOCK_POLICY_LOCK_FILE=$lockfile \
        LOCK_POLICY_VIGIL_LOCKS=1 LOCK_POLICY_VIGIL_HOLDS=1 run_lock
    assert_status 0
    i=0
    until [ "$(watchers)" = 1 ] || [ "$i" -ge "$poll_limit" ]; do sleep 0.1; i=$((i + 1)); done
    : > "$gone"
    kill -9 "$(head -n1 "$LOCK_POLICY_HOLDERS")"
    if [ "$instance" = gone-instance ]; then
        i=0
        until [ "$(watchers)" = 0 ] || [ "$i" -ge "$poll_limit" ]; do sleep 0.1; i=$((i + 1)); done
        [ "$(watchers)" = 0 ] || { echo "the watcher kept running after Hyprland exited" >&2; exit 1; }
        [ "$(grep -c '^vigil-lock:' "$LOCK_POLICY_LOG")" = 1 ] || {
            echo "a watcher whose Hyprland has exited respawned a locker:" >&2; cat "$LOCK_POLICY_LOG" >&2; exit 1; }
        grep -q '^loginctl:' "$LOCK_POLICY_LOG" && { echo "a watcher whose Hyprland has exited ran the failsafe" >&2; exit 1; }
    else
        i=0
        until [ "$(grep -c '^vigil-lock:' "$LOCK_POLICY_LOG")" = 2 ] || [ "$i" -ge "$poll_limit" ]; do sleep 0.1; i=$((i + 1)); done
        [ "$(grep -c '^vigil-lock:' "$LOCK_POLICY_LOG")" = 2 ] || {
            echo "a locker killed while a live Hyprland gave no answer was not respawned:" >&2
            cat "$LOCK_POLICY_LOG" >&2; cat "$LOCK_POLICY_JOURNAL" >&2; exit 1; }
    fi
    rm -rf "$lockfile" "$gone"
    stop_holders
    i=0
    until [ "$(watchers)" = 0 ] || [ "$i" -ge "$poll_limit" ]; do sleep 0.1; i=$((i + 1)); done
done
kill "$compositor_pid"
mk_lock
echo "a hyprctl that cannot connect means Hyprland is gone when its instance is, and stops the watcher; with Hyprland alive it is no answer"

mk_lock '' terminate '' 0 2
start_holder "$display"
: > "$slow"
: > "$LOCK_POLICY_LOG"
LOCK_POLICY_HYPRCTL_SLOW=$slow LOCK_POLICY_COMPOSITOR_LOCKED=true run_lock
assert_status 0
assert_log 'vigil-lock:--wait --no-warn --grace 0'
: > "$pgrep_fail"
: > "$LOCK_POLICY_LOG"
LOCK_POLICY_PGREP_FAIL=$pgrep_fail LOCK_POLICY_HYPRCTL_SLOW=$slow LOCK_POLICY_COMPOSITOR_LOCKED=true run_lock
assert_status 0
assert_log 'vigil-lock:--wait --no-warn --grace 0
logind-idle-control:disable
hyprctl:dispatch hl.dsp.dpms({ action = '\''on'\'' })'
rm -f "$pgrep_fail"
stop_holders
mkdir "$lockfile"
rm -f "$marker" "$respawns"
: > "$LOCK_POLICY_LOG"
: > "$work/stderr"
LOCK_POLICY_HYPRCTL_SLOW=$slow LOCK_POLICY_LOCK_FILE=$lockfile LOCK_POLICY_VIGIL_HOLDS=1 run_lock
assert_status 0
assert_log 'vigil-lock:--wait --no-warn --grace 0
logind-idle-control:disable
hyprctl:dispatch hl.dsp.dpms({ action = '\''on'\'' })'
asked=$(grep -c 'hyprctl locked gave no answer' "$work/stderr" || true)
[ "$asked" = 2 ] || {
    echo "a first lock with no answer from hyprctl must ask it one more round, and no more, before starting a locker:" >&2
    cat "$work/stderr" >&2; exit 1; }
stop_holders
rm -rf "$lockfile" "$slow"
mk_lock
echo "with no answer from hyprctl a live vigil-lock is asked to lock again, a pgrep that cannot tell means a respawn with no grace, and so does no locker, after a second round of asking"

mk_lock '' terminate '' 1
rm -rf "$lockfile" "$marker" "$respawns"
: > "$LOCK_POLICY_LOG"
piped=0
LOCK_POLICY_LOCK_FILE=$lockfile LOCK_POLICY_VIGIL_LOCKS=1 LOCK_POLICY_VIGIL_HOLDS=1 \
    env -u XDG_SESSION_ID WAYLAND_DISPLAY="$display" "$work/lock-cmd.sh" 2>&1 >/dev/null \
    | timeout 20 cat >/dev/null || piped=$?
i=0
until "$real_pgrep" -f "$work/lock-cmd.sh --watch" >/dev/null || [ "$i" -ge 50 ]; do sleep 0.1; i=$((i + 1)); done
"$real_pgrep" -f "$work/lock-cmd.sh --watch" >/dev/null || { echo "the stderr case started no watcher for its locker" >&2; exit 1; }
[ "$piped" -ne 124 ] || {
    echo "the lock watcher's launcher kept the caller's stderr open for as long as the watcher ran" >&2; exit 1; }
rm -rf "$lockfile"
stop_holders
stop_watchers
mk_lock
echo "the lock watcher's launcher lets go of the caller's stderr"

mkdir -p "$work/glob"
: > "$work/glob/1"
: > "$pgrep_fail"
(cd "$work/glob" && LOCK_POLICY_PGREP_FAIL=$pgrep_fail run_lock --watch) &
glob_watcher=$!
sleep 2
rm -f "$pgrep_fail"
i=0
while kill -0 "$glob_watcher" 2>/dev/null && [ "$i" -lt 150 ]; do sleep 0.1; i=$((i + 1)); done
if kill -0 "$glob_watcher" 2>/dev/null; then
    stop_watchers
    echo "a watcher whose pgrep could not tell read its marker as a file name and never looked again" >&2; exit 1
fi
rm -rf "$work/glob"
echo "a watcher whose pgrep cannot tell never globs its marker against the working directory"

mk_lock '' warn '' 0 2
stalls="$work/hyprctl-stalls"
printf 'stall\nstall\nstall\n' > "$stalls"
rm -f "$marker" "$respawns"
: > "$LOCK_POLICY_LOG"
: > "$work/stderr"
LOCK_POLICY_HYPRCTL_STALLS=$stalls LOCK_POLICY_RESTORE=false run_lock
assert_status 0
assert_log 'vigil-lock:--wait --no-warn
logind-idle-control:disable
hyprctl:dispatch hl.dsp.dpms({ action = '\''on'\'' })'
grep -q 'allow_session_lock_restore is off' "$work/stderr" && {
    echo "with restore off a stale no-answer reached the failsafe, though hyprctl answered unlocked when asked again" >&2
    cat "$work/stderr" >&2; exit 1; }
rm -f "$stalls" "$marker"
echo "with restore off, a first lock whose hyprctl stalled asks again before the failsafe and locks the unlocked session"

for restore_setting in false true; do
    mk_lock '' terminate '' 0 2
    printf 'stall\nstall\nstall\n' > "$stalls"
    rm -rf "$lockfile" "$marker" "$respawns"
    : > "$LOCK_POLICY_LOG"
    LOCK_POLICY_HYPRCTL_STALLS=$stalls LOCK_POLICY_RESTORE=$restore_setting LOCK_POLICY_LOCK_FILE=$lockfile \
        LOCK_POLICY_VIGIL_LOCKS=1 LOCK_POLICY_VIGIL_HOLDS=1 LOCK_POLICY_VIGIL_STATUS=2 run_lock
    assert_status 0
    assert_log 'vigil-lock:--wait --no-warn
vigil-lock:--wait --no-warn
logind-idle-control:disable
hyprctl:dispatch hl.dsp.dpms({ action = '\''on'\'' })'
    assert_marker no
    stop_holders
    rm -rf "$lockfile" "$stalls"
    echo "with restore set $restore_setting, a vigil-lock that locks but exits nonzero after a stalled first answer keeps the session"

    mk_lock 'swaylock \&' terminate '' 0 2
    printf 'stall\nstall\nstall\n' > "$stalls"
    rm -f "$marker" "$respawns"
    : > "$LOCK_POLICY_LOG"
    LOCK_POLICY_HYPRCTL_STALLS=$stalls LOCK_POLICY_RESTORE=$restore_setting LOCK_POLICY_VIGIL_STATUS=1 \
        LOCK_POLICY_SWAYLOCK_HOLD=10 LOCK_POLICY_EXTRA_PATH="$fallback_fixtures" run_lock
    assert_status 0
    assert_log 'vigil-lock:--wait --no-warn
vigil-lock:--wait --no-warn
swaylock:
logind-idle-control:disable
hyprctl:dispatch hl.dsp.dpms({ action = '\''on'\'' })'
    assert_marker no
    rm -f "$stalls"
    echo "with restore set $restore_setting, a backgrounded fallback after a stalled first answer locks the unlocked session"
done

for refused_before in 0 1; do
    mk_lock 'swaylock \&' terminate '' 0 2
    printf 'stall\n%.0s' 1 2 3 4 5 6 > "$stalls"
    refused=
    if [ "$refused_before" = 1 ]; then
        printf 'stall\n%.0s' 1 2 3 >> "$stalls"
        refused='swaylock:
'
    fi
    rm -f "$marker" "$respawns"
    : > "$LOCK_POLICY_LOG"
    LOCK_POLICY_HYPRCTL_STALLS=$stalls LOCK_POLICY_VIGIL_STATUS=1 \
        LOCK_POLICY_SWAYLOCK_HOLD=10 LOCK_POLICY_EXTRA_PATH="$fallback_fixtures" run_lock
    assert_status 0
    assert_log "$three_respawns
${refused}vigil-lock:--wait --no-warn
vigil-lock:--wait --no-warn
swaylock:
logind-idle-control:disable
hyprctl:dispatch hl.dsp.dpms({ action = 'on' })"
    assert_marker no
    rm -f "$stalls"
done
mk_lock
echo "a hyprctl that answers unlocked only after the respawns or the fallbacks ends the crash rules before the failsafe"

mk_lock '' terminate '' 0 2
printf 'stall\n%.0s' 1 2 3 4 5 6 > "$stalls"
rm -f "$marker" "$respawns"
: > "$LOCK_POLICY_LOG"
LOCK_POLICY_HYPRCTL_STALLS=$stalls LOCK_POLICY_RESTORE=false run_lock
assert_status 0
assert_log 'vigil-lock:--wait --no-warn
logind-idle-control:disable
hyprctl:dispatch hl.dsp.dpms({ action = '\''on'\'' })'
assert_marker no
rm -f "$stalls"
mk_lock
echo "with restore off, a hyprctl that answers unlocked only on the third round still locks instead of reaching the failsafe"

mkdir -p "$work/scripted"
cat > "$work/scripted/pgrep" <<SCRIPTED
#!/bin/sh
if [ -s "\$XDG_RUNTIME_DIR/pgrep-answers" ]; then
    answer=\$(sed -n 1p "\$XDG_RUNTIME_DIR/pgrep-answers")
    sed -i 1d "\$XDG_RUNTIME_DIR/pgrep-answers"
    case \$answer in
        fail) exit 2 ;;
        alive*) echo "\${answer#alive }"; exit 0 ;;
    esac
fi
exec "$fixtures/pgrep" "\$@"
SCRIPTED
chmod +x "$work/scripted/pgrep"
kept='logind-idle-control:disable
hyprctl:dispatch hl.dsp.dpms({ action = '\''on'\'' })'
ended='loginctl:terminate-session 7'
unproven='notify-send:-u critical -a hypr-de Lock screen may have crashed The session is still locked. If nothing can unlock it, switch to a TTY (Ctrl+Alt+F2) to recover.'
late_answer() {
    restore_setting=$1 budget=$2 fallback=$3 pgrep_lists=$4 silent_asks=$5 pgrep_failures=$6 want_status=$7 want_log=$8
    work="$work/late-$9"
    mkdir "$work"
    export XDG_RUNTIME_DIR="$work" LOCK_POLICY_LOG="$work/log" LOCK_POLICY_JOURNAL="$work/journal"
    marker="$work/hypr-de-lock-failed"
    respawns="$work/hypr-de-lock-respawns"
    : > "$LOCK_POLICY_LOG"
    refused=1
    case $fallback in
        -) fallback= ;;
        background) fallback='swaylock \&' ;;
        takes-over) fallback=swaylock refused=0 ;;
        *) ;;
    esac
    mk_lock "$fallback" terminate '' 0 2
    unasked=${silent_asks#"${silent_asks%:*}"}
    unasked=${unasked#:}
    turn=stall
    for asks in $(printf '%s' "${silent_asks%:*}" | tr , ' '); do
        yes "$turn" | head -n "$asks"
        if [ "$turn" = stall ]; then turn=answer; else turn=stall; fi
    done > "$work/stalls"
    { yes list | head -n "$pgrep_lists"; yes fail | head -n "${pgrep_failures%,alive}"; } > "$work/pgrep-answers"
    survivor=
    if [ "${pgrep_failures%,alive}" != "$pgrep_failures" ]; then
        WAYLAND_DISPLAY=$display sleep 60 &
        survivor=$!
        yes "alive $survivor" | head -n 5 >> "$work/pgrep-answers"
    fi
    if [ "$budget" = contended ]; then
        sed -i 's/^FALLBACK_WAIT=.*/FALLBACK_WAIT=1/' "$work/lock-cmd.sh"
        flock "$work/hypr-de-lock.lock" sleep 45 &
        while flock -n "$work/hypr-de-lock.lock" true; do sleep 0.1; done
    fi
    if [ "$budget" != free ]; then
        read -r uptime _ < /proc/uptime
        printf '%s\n' "${uptime%.*}" "${uptime%.*}" "${uptime%.*}" > "$respawns"
    fi
    case $want_log in
        kept) want_log=$kept ;;
        notified) want_log="$unproven
$kept" ;;
        fallback-kept) want_log="swaylock:
$kept" ;;
        fallback-twice-notified) want_log="swaylock:
swaylock:
$unproven
$kept" ;;
        fallback-ended) want_log="swaylock:
$ended" ;;
        fallback-twice-ended) want_log="swaylock:
swaylock:
$ended" ;;
        respawns-ended) want_log="$three_respawns
$ended" ;;
        *) want_log=$ended ;;
    esac
    LOCK_POLICY_HYPRCTL_STALLS="$work/stalls" LOCK_POLICY_RESTORE=$restore_setting LOCK_POLICY_COMPOSITOR_LOCKED=true \
        LOCK_POLICY_VIGIL_STATUS=1 LOCK_POLICY_SWAYLOCK_STATUS=$refused \
        LOCK_POLICY_EXTRA_PATH="$scripted:$fallback_fixtures" run_lock
    [ -z "$survivor" ] || kill "$survivor" 2>/dev/null || true
    assert_status "$want_status"
    assert_log "$want_log"
    left=$(wc -l < "$work/stalls")
    [ "$left" -eq "${unasked:-0}" ] || {
        echo "hyprctl was not asked as often as the case needs, so it proves nothing" >&2; exit 1; }
    claimed=0
    grep -q 'could not take over the crashed lock screen within' "$work/stderr" && claimed=1
    tried=0
    grep -q '^vigil-lock:' "$LOCK_POLICY_LOG" && tried=1
    [ "$claimed" -le "$tried" ] || {
        echo "the log claims respawn attempts that this run did not make" >&2; cat "$work/stderr" >&2; exit 1; }
}
scripted="$work/scripted"
rows=0
late_runs=
while read -r restore_setting budget fallback pgrep_lists silent_asks pgrep_failures want_status want_log; do
    rows=$((rows + 1))
    (late_answer "$restore_setting" "$budget" "$fallback" "$pgrep_lists" "$silent_asks" "$pgrep_failures" \
        "$want_status" "$want_log" "$rows") > "$work/late-$rows.out" 2>&1 &
    late_runs="$late_runs $!"
done <<'LATE_ANSWERS'
false free - 0 6 20 0 kept
false free - 0 6 2 1 ended
false free - 0 6 0 1 ended
false free - 0 9 20 1 ended
false free - 2 6 20 0 notified
true used - 0 6 20 0 kept
true used - 0 6 2 1 ended
true used - 0 9 20 0 kept
true used swaylock 0 9 20 1 fallback-twice-ended
true used background 0 9 20 1 fallback-ended
true free - 0 6 20 1 respawns-ended
true used takes-over 2 6 20 0 fallback-kept
true used - 2 6 20 0 notified
true contended takes-over 2 6 20 0 kept
true used swaylock 2 6 20 0 fallback-twice-notified
true used swaylock 2 6 1,alive 0 fallback-twice-notified
true used swaylock 2 6 1 1 fallback-twice-ended
true used - 2 6,1,3:3 20 0 notified
true used swaylock 2 6,1,3 20 1 fallback-twice-ended
LATE_ANSWERS
row=0
failed_rows=0
for pid in $late_runs; do
    row=$((row + 1))
    wait "$pid" || { echo "late answer row $row failed:" >&2; cat "$work/late-$row.out" >&2; failed_rows=1; }
done
[ "$failed_rows" = 0 ] && [ "$row" = 19 ] || { echo "of 19 late answer rows, $row ran and not all passed" >&2; exit 1; }
echo "a lock that hyprctl confirms late is left alone while pgrep cannot tell and the run has started no locker, with restore off or the respawns used up; it reaches the failsafe once pgrep lists no locker, a fallback was refused with no earlier list of pgrep, or vigil-lock failed to confirm it"
echo "a lock screen that pgrep showed to be gone goes on to a fallback when pgrep can no longer tell, and with no fallback, or one that is refused, the session stays locked and the user is told; it ends only if pgrep lists no locker again or Hyprland stops answering after the refusal"

mk_lock '' terminate '' 0 2
sed -i 's/^FALLBACK_WAIT=.*/FALLBACK_WAIT=1/' "$work/lock-cmd.sh"
flock "$work/hypr-de-lock.lock" sleep 120 &
busy=$!
i=0
while flock -n "$work/hypr-de-lock.lock" true && [ "$i" -lt "$poll_limit" ]; do sleep 0.1; i=$((i + 1)); done
rm -f "$marker"
: > "$LOCK_POLICY_LOG"
: > "$work/stderr"
LOCK_POLICY_COMPOSITOR_LOCKED=true run_lock --failsafe
assert_status 0
assert_log ''
assert_marker no
grep -q 'leaving the failsafe to that attempt' "$work/stderr" || {
    echo "the deadline failsafe did not say that it left a locked session to the running attempt" >&2; cat "$work/stderr" >&2; exit 1; }
LOCK_POLICY_COMPOSITOR_LOCKED=false run_lock --failsafe
assert_status 1
assert_log 'loginctl:terminate-session 7'
: > "$slow"
: > "$LOCK_POLICY_LOG"
LOCK_POLICY_HYPRCTL_SLOW=$slow run_lock --failsafe
assert_status 1
assert_log 'loginctl:terminate-session 7'
rm -f "$slow"
: > "$LOCK_POLICY_LOG"
"${real_pgrep%pgrep}pkill" -P "$busy" 2>/dev/null || true
kill "$busy" 2>/dev/null || true
wait "$busy" 2>/dev/null || true
rm -f "$marker"
: > "$LOCK_POLICY_LOG"
LOCK_POLICY_COMPOSITOR_LOCKED=true run_lock --failsafe
assert_status 1
assert_log 'loginctl:terminate-session 7'
rm -f "$marker"
echo "the deadline failsafe does not end a locked session that another attempt is still recovering, and ends an unlocked one and one that Hyprland does not answer for"

for attempt_shell in sh bash dash; do
    command -v "$attempt_shell" >/dev/null 2>&1 || {
        echo "skip: no $attempt_shell to run lock-cmd.sh under"; continue; }
    set -- "$attempt_shell"
    [ "$attempt_shell" != bash ] || set -- bash --posix
    for helper in systemd-run systemd-cat loginctl-hint loginctl-id; do
        mk_lock
        sed -i 's/^FALLBACK_WAIT=.*/FALLBACK_WAIT=1/' "$work/lock-cmd.sh"
        rm -f "$marker" "$respawns" "$work/hung"
        : > "$LOCK_POLICY_LOG"
        LOCK_POLICY_HANG=$helper LOCK_POLICY_HUNG="$work/hung" LOCK_POLICY_COMPOSITOR_LOCKED=true LOCK_POLICY_VIGIL_STATUS=1 \
            env -u XDG_SESSION_ID WAYLAND_DISPLAY="$display" "$@" "$work/lock-cmd.sh" 2>>"$work/stderr" &
        attempt=$!
        i=0
        while [ ! -s "$work/hung" ] && [ "$i" -lt "$poll_limit" ]; do sleep 0.1; i=$((i + 1)); done
        orphan=$(cat "$work/hung")
        echo "$orphan" >> "$LOCK_POLICY_HOLDERS"
        : > "$LOCK_POLICY_LOG"
        LOCK_POLICY_COMPOSITOR_LOCKED=true run_lock --failsafe
        assert_status 0
        assert_log ''
        kill -9 "$attempt"
        wait "$attempt" 2>/dev/null || true
        LOCK_POLICY_COMPOSITOR_LOCKED=true run_lock --failsafe
        [ -d "/proc/$orphan" ] || { echo "$helper did not outlive its run, so the case proves nothing" >&2; exit 1; }
        [ "$status" = 1 ] || {
            echo "$attempt_shell: a hung $helper that outlived its run still counts as a running recovery" >&2; exit 1; }
        assert_log 'loginctl:terminate-session 7'
        stop_holders
    done
done
set --
rm -f "$marker" "$respawns" "$work/hung"
echo "a live attempt keeps the lock file while one of its helpers hangs, and a helper that outlives a killed attempt does not"

await_watchers() {
    i=0
    running=$(watchers)
    while [ "$running" != "$1" ] && [ "$i" -lt "$poll_limit" ]; do
        sleep 0.1
        i=$((i + 1))
        running=$(watchers)
    done
}
mk_lock '' terminate '' 1 2
rm -rf "$lockfile" "$marker" "$respawns" "$stalls"
: > "$LOCK_POLICY_LOG"
: > "$LOCK_POLICY_JOURNAL"
LOCK_POLICY_EXTRA_PATH="$scripted" LOCK_POLICY_HYPRCTL_STALLS=$stalls LOCK_POLICY_LOCK_FILE=$lockfile \
    LOCK_POLICY_VIGIL_LOCKS=1 LOCK_POLICY_VIGIL_HOLDS=1 run_lock
assert_status 0
await_watchers 1
read -r uptime _ < /proc/uptime
printf '%s\n' "${uptime%.*}" "${uptime%.*}" > "$respawns"
first=$(head -n1 "$LOCK_POLICY_HOLDERS")
printf 'stall\n%.0s' 1 2 3 > "$stalls"
kill -9 "$first"
second=
i=0
while [ -z "$second" ] && [ "$i" -lt "$poll_limit" ]; do
    sleep 0.1
    i=$((i + 1))
    second=$(sed "/^$first\$/d" "$LOCK_POLICY_HOLDERS")
done
sleep 2
if [ -s "$stalls" ] || ! grep -q 'no live locker was found and the compositor gives no answer' "$LOCK_POLICY_JOURNAL"; then
    echo "the first pass of the watcher did not see a silent Hyprland, so the second proves nothing" >&2; exit 1
fi
printf 'stall\n%.0s' 1 2 3 4 5 6 > "$stalls"
{ echo list; yes fail | head -n 8; } > "$work/pgrep-answers"
kill -9 "$second"
i=0
until grep -q '^loginctl:' "$LOCK_POLICY_LOG" || [ "$i" -ge "$poll_limit" ]; do sleep 0.1; i=$((i + 1)); done
grep -q 'does not show that its locker is gone; leaving the lock alone' "$LOCK_POLICY_JOURNAL" || {
    echo "on its second pass the watcher took a locker of its first pass for one that Hyprland had just refused:" >&2
    cat "$LOCK_POLICY_JOURNAL" >&2; exit 1; }
started=$(grep -c '^vigil-lock:' "$LOCK_POLICY_LOG" || true)
[ "$started" = 2 ] || {
    echo "the watcher respawned past its budget:" >&2; cat "$LOCK_POLICY_LOG" >&2; exit 1; }
rm -rf "$lockfile" "$marker" "$respawns" "$stalls" "$work/pgrep-answers"
await_watchers 0
stop_holders
mk_lock
echo "each pass of the watcher forgets the lockers that an earlier pass started or found gone"

start_holder wayland-other
rm -f "$marker" "$respawns"
: > "$LOCK_POLICY_LOG"
LOCK_POLICY_COMPOSITOR_LOCKED=true LOCK_POLICY_VIGIL_STATUS=1 run_lock
assert_status 1
assert_log "$three_respawns
loginctl:terminate-session 7"
stop_holders
echo "a locker on another display does not count as this session's"

python3 -I -c '
import ctypes, os, sys, time
pid = os.fork()
if pid == 0:
    ctypes.CDLL(None).prctl(15, b"vigil-lock", 0, 0, 0)
    os._exit(0)
print(pid, flush=True)
time.sleep(60)
' > "$work/zombie" &
echo $! >> "$LOCK_POLICY_HOLDERS"
i=0
until [ -s "$work/zombie" ] && gone "$(cat "$work/zombie")" || [ "$i" -ge "$poll_limit" ]; do sleep 0.1; i=$((i + 1)); done
cat "$work/zombie" >> "$LOCK_POLICY_HOLDERS"
rm -f "$marker" "$respawns"
: > "$LOCK_POLICY_LOG"
LOCK_POLICY_COMPOSITOR_LOCKED=true LOCK_POLICY_VIGIL_STATUS=1 run_lock
assert_status 1
assert_log "$three_respawns
loginctl:terminate-session 7"
stop_holders
echo "a dead locker nothing has reaped yet is not a live locker"

rm -f "$respawns"
: > "$LOCK_POLICY_LOG"
LOCK_POLICY_COMPOSITOR_LOCKED=true LOCK_POLICY_VIGIL_STATUS=1 LOCK_POLICY_VIGIL_HOLDS=1 run_lock
assert_status 1
assert_log "$three_respawns
loginctl:terminate-session 7"
stop_holders
echo "a denied locker still alive in a crashed-lock run does not count as the lock"

mk_lock 'swaylock'
rm -f "$marker" "$respawns"
: > "$LOCK_POLICY_LOG"
LOCK_POLICY_COMPOSITOR_LOCKED=true LOCK_POLICY_VIGIL_STATUS=1 LOCK_POLICY_VIGIL_HOLDS=1 LOCK_POLICY_SWAYLOCK_STATUS=1 \
    LOCK_POLICY_EXTRA_PATH="$fallback_fixtures" run_lock
assert_status 1
assert_log "$three_respawns
swaylock:
swaylock:
loginctl:terminate-session 7"
stop_holders
mk_lock
echo "after a failed fallback on a crashed lock screen, a denied locker still alive is not the lock"

mk_lock 'swaylock \&'
rm -f "$marker" "$respawns"
: > "$LOCK_POLICY_LOG"
LOCK_POLICY_COMPOSITOR_LOCKED=true LOCK_POLICY_VIGIL_STATUS=1 LOCK_POLICY_SWAYLOCK_HOLD=3 \
    LOCK_POLICY_EXTRA_PATH="$fallback_fixtures" run_lock
assert_status 1
assert_log "$three_respawns
swaylock:
loginctl:terminate-session 7"
echo "on a crashed lock screen a backgrounded fallback that is merely alive is not a lock"

mk_lock '' warn
rm -f "$marker" "$respawns"
: > "$LOCK_POLICY_LOG"
LOCK_POLICY_COMPOSITOR_LOCKED=true LOCK_POLICY_VIGIL_STATUS=1 run_lock
assert_status 1
assert_log "$three_respawns
notify-send:-u critical -a hypr-de Lock screen crashed The session is still locked but nothing can unlock it. Switch to a TTY (Ctrl+Alt+F2) to recover."
echo "failsafe=warn names the crashed lock screen and the way back"

mk_lock 'swaylock -f'
rm -rf "$lockfile" "$marker"
: > "$LOCK_POLICY_LOG"
LOCK_POLICY_LOCK_FILE=$lockfile LOCK_POLICY_VIGIL_LOCKS=1 LOCK_POLICY_VIGIL_HOLDS=1 LOCK_POLICY_VIGIL_STATUS=2 \
    LOCK_POLICY_EXTRA_PATH="$fallback_fixtures" run_lock
assert_status 0
assert_log 'vigil-lock:--wait --no-warn
vigil-lock:--wait --no-warn
logind-idle-control:disable
hyprctl:dispatch hl.dsp.dpms({ action = '\''on'\'' })'
assert_marker no
: > "$LOCK_POLICY_LOG"
LOCK_POLICY_LOCK_FILE=$lockfile run_lock
assert_status 0
assert_log ''
stop_holders
rm -rf "$lockfile"
echo "a locker that exits non-zero after the compositor locked is not a failure: no fallback, no failsafe"

mk_lock 'swaylock -f'
rm -rf "$lockfile" "$lockfile.claim" "$marker" "$work/barrier"
: > "$LOCK_POLICY_LOG"
race() {
    LOCK_POLICY_LOCK_FILE=$lockfile LOCK_POLICY_VIGIL_STATUS=1 LOCK_POLICY_SWAYLOCK_BARRIER="$work/barrier" \
        LOCK_POLICY_SWAYLOCK_LAG=0.5 \
        LOCK_POLICY_EXTRA_PATH="$fallback_fixtures" run_lock
    echo "$status" > "$work/race.$1"
}
: > "$work/stderr"
race a & race_a=$!
race b & race_b=$!
wait "$race_a" "$race_b"
if grep -q '^loginctl:' "$LOCK_POLICY_LOG"; then
    echo "two concurrent lock runs ended a locked session:" >&2; cat "$LOCK_POLICY_LOG" >&2; exit 1
fi
[ "$(grep -c '^swaylock:locked$' "$LOCK_POLICY_LOG")" = 1 ] || {
    echo "expected exactly one fallback lock:" >&2; cat "$LOCK_POLICY_LOG" >&2; exit 1; }
[ "$(cat "$work/race.a") $(cat "$work/race.b")" = "0 0" ] || {
    echo "both racing runs must succeed, got $(cat "$work/race.a") $(cat "$work/race.b")" >&2; exit 1; }
if grep -q 'not waiting for it any longer' "$work/stderr"; then
    echo "the second run timed out on the fallback lock file: a locker kept it held" >&2; exit 1
fi
stop_holders
rm -rf "$lockfile" "$lockfile.claim"
echo "two concurrent runs whose vigil-lock fails fall back once and terminate nothing"

mk_lock
rm -f "$lockfile" "$marker"
: > "$LOCK_POLICY_LOG"
LOCK_POLICY_LOCK_FILE=$lockfile LOCK_POLICY_VIGIL_LOCKS=1 LOCK_POLICY_VIGIL_STATUS=2 run_lock
assert_status 1
assert_log 'vigil-lock:--wait --no-warn
vigil-lock:--wait --no-warn
loginctl:terminate-session 7'
rm -f "$lockfile"
echo "a locker that locked and then died is not a lock: the failsafe runs"

mk_lock '' terminate '' 0 "$slow_bound" 3
rm -f "$marker"
: > "$LOCK_POLICY_LOG"
started=$(date +%s)
LOCK_POLICY_VIGIL_HANG=1 run_lock
elapsed=$(( $(date +%s) - started ))
assert_status 1
assert_log 'vigil-lock:--wait --no-warn
vigil-lock:--wait --no-warn
loginctl:terminate-session 7'
[ "$elapsed" -lt "$slow_bound" ] || {
    echo "a vigil-lock that never confirmed held lock-cmd.sh for ${elapsed}s; the wait must be bounded" >&2
    exit 1; }
echo "a vigil-lock that never confirms is bounded and reaches the failsafe"

mk_lock
: > "$LOCK_POLICY_LOG"
: > "$LOCK_POLICY_JOURNAL"
run_lock
assert_status 0
grep -qx 'vigil-lock: exec vigil-lock --wait --no-warn' "$LOCK_POLICY_JOURNAL" || {
    echo "vigil-lock was not started with its output on the journal as vigil-lock" >&2
    cat "$LOCK_POLICY_JOURNAL" >&2; exit 1; }

: > "$LOCK_POLICY_LOG"
: > "$LOCK_POLICY_JOURNAL"
LOCK_POLICY_SCOPE_STATUS=1 run_lock
assert_status 0
grep -q '^hypr-de-lock: locker exited 1; retrying it bare' "$LOCK_POLICY_JOURNAL" || {
    echo "lock-cmd.sh's own log lines did not reach the journal from a bind's /dev/null stderr" >&2
    cat "$LOCK_POLICY_JOURNAL" >&2; exit 1; }

: > "$LOCK_POLICY_LOG"
: > "$LOCK_POLICY_JOURNAL"
LOCK_POLICY_JOURNAL_STATUS=1 run_lock
assert_status 0
assert_log 'vigil-lock:--wait --no-warn
logind-idle-control:disable
hyprctl:dispatch hl.dsp.dpms({ action = '\''on'\'' })'
assert_marker no
echo "a journal wrapper that cannot start does not count as a lock failure"

mk_lock 'swaylock -f'
: > "$LOCK_POLICY_LOG"
: > "$LOCK_POLICY_JOURNAL"
LOCK_POLICY_VIGIL_STATUS=1 \
    LOCK_POLICY_EXTRA_PATH="$fallback_fixtures" run_lock
assert_status 0
grep -qx 'swaylock: exec swaylock -f' "$LOCK_POLICY_JOURNAL" || {
    echo "a fallback locker was not started with its output on the journal" >&2; exit 1; }

mk_lock 'swaylock \&'
: > "$LOCK_POLICY_LOG"
: > "$LOCK_POLICY_JOURNAL"
LOCK_POLICY_VIGIL_STATUS=1 LOCK_POLICY_SWAYLOCK_HOLD=3 \
    LOCK_POLICY_EXTRA_PATH="$fallback_fixtures" run_lock
assert_status 0
grep -qx 'swaylock: exec swaylock' "$LOCK_POLICY_JOURNAL" || {
    echo "a backgrounded fallback locker was not started with its output on the journal" >&2; exit 1; }

mk_lock '' terminate "$work/no-journal.sock"
: > "$LOCK_POLICY_LOG"
: > "$LOCK_POLICY_JOURNAL"
run_lock
assert_status 0
assert_log 'vigil-lock:--wait --no-warn
logind-idle-control:disable
hyprctl:dispatch hl.dsp.dpms({ action = '\''on'\'' })'
[ ! -s "$LOCK_POLICY_JOURNAL" ] || {
    echo "with no journal socket the locker must run directly" >&2; exit 1; }

mk_lock
: > "$LOCK_POLICY_JOURNAL"
JOURNAL_STREAM=$(stat -L -c '%d:%i' "$work/stderr") LOCK_POLICY_SCOPE_STATUS=1 run_lock
if grep -q '^hypr-de-lock:' "$LOCK_POLICY_JOURNAL"; then
    echo "stderr already on the journal: log lines must not be written twice" >&2; exit 1
fi
echo "the locker's output and lock-cmd.sh's own lines reach the journal on every launch path"

mk_lock '' warn
start_holder "$display"
: > "$LOCK_POLICY_LOG"
LOCK_POLICY_COMPOSITOR_LOCKED=true run_lock --failsafe
assert_status 0
assert_log ''
: > "$LOCK_POLICY_LOG"
LOCK_POLICY_COMPOSITOR_LOCKED=false run_lock --failsafe
assert_status 1
assert_log 'notify-send:-u critical -a hypr-de Screen NOT locked No screen locker could start. This session is unlocked.'
stop_holders
: > "$LOCK_POLICY_LOG"
LOCK_POLICY_COMPOSITOR_LOCKED=true run_lock --failsafe
assert_status 1
assert_log 'notify-send:-u critical -a hypr-de Lock screen crashed The session is still locked but nothing can unlock it. Switch to a TTY (Ctrl+Alt+F2) to recover.'
mk_lock '' warn '' 0 2
: > "$slow"
: > "$LOCK_POLICY_LOG"
LOCK_POLICY_HYPRCTL_SLOW=$slow run_lock --failsafe
assert_status 1
assert_log 'notify-send:-u critical -a hypr-de Screen lock failed No screen locker could start and the compositor does not answer. The session may be unlocked, or locked with nothing to unlock it. Switch to a TTY (Ctrl+Alt+F2) to recover.'
rm -f "$slow"
: > "$slow"
: > "$pgrep_fail"
start_holder "$display"
: > "$LOCK_POLICY_LOG"
: > "$work/stderr"
LOCK_POLICY_PGREP_FAIL=$pgrep_fail LOCK_POLICY_HYPRCTL_SLOW=$slow run_lock --failsafe
assert_status 1
assert_log 'notify-send:-u critical -a hypr-de Screen lock failed No screen locker could start and the compositor does not answer. The session may be unlocked, or locked with nothing to unlock it. Switch to a TTY (Ctrl+Alt+F2) to recover.'
grep -q 'neither hyprctl nor pgrep can tell whether the session is locked' "$work/stderr" || {
    echo "the failsafe ran without saying that neither hyprctl nor pgrep could tell" >&2; cat "$work/stderr" >&2; exit 1; }
rm -f "$slow"
: > "$LOCK_POLICY_LOG"
LOCK_POLICY_PGREP_FAIL=$pgrep_fail LOCK_POLICY_COMPOSITOR_LOCKED=true run_lock --failsafe
assert_status 0
assert_log ''
rm -f "$pgrep_fail"
stop_holders
mk_lock
: > "$LOCK_POLICY_LOG"
run_lock --failsafe
assert_status 1
assert_log 'loginctl:terminate-session 7'
: > "$gone"
start_holder "$display"
: > "$LOCK_POLICY_LOG"
rm -f "$marker"
HYPRLAND_INSTANCE_SIGNATURE=stale-instance LOCK_POLICY_HYPRCTL_GONE=$gone run_lock --failsafe
assert_status 1
assert_log 'loginctl:terminate-session 7'
fake_hyprland() {
    mkdir -p "$work/hypr/$1"
    python3 -I -c '
import ctypes, socket, sys, time
ctypes.CDLL(None).prctl(15, sys.argv[2].encode(), 0, 0, 0)
if sys.argv[3] == "socket":
    socket.socket(socket.AF_UNIX).bind(sys.argv[1] + "/.socket.sock")
time.sleep(300)
' "$work/hypr/$1" "$2" "$3" &
    fake_pid=$!
    echo "$fake_pid" >> "$work/fake-hyprlands"
    printf '%s\n%s\n' "$fake_pid" "$display" > "$work/hypr/$1/hyprland.lock"
    i=0
    until grep -qx "$2" "/proc/$fake_pid/comm" 2>/dev/null || [ "$i" -ge 50 ]; do sleep 0.1; i=$((i + 1)); done
    if [ "$3" = socket ]; then
        i=0
        until [ -S "$work/hypr/$1/.socket.sock" ] || [ "$i" -ge 50 ]; do sleep 0.1; i=$((i + 1)); done
    fi
}
stop_fake_hyprlands() {
    while read -r pid; do kill "$pid" 2>/dev/null || true; done < "$work/fake-hyprlands"
    : > "$work/fake-hyprlands"
    rm -rf "$work/hypr/relaunched-instance" "$work/hypr/second-instance"
}
relaunched_failsafe() {
    : > "$LOCK_POLICY_LOG"
    rm -f "$marker"
    HYPRLAND_INSTANCE_SIGNATURE=stale-instance LOCK_POLICY_HYPRCTL_GONE=$gone LOCK_POLICY_HYPRCTL_LIVE=relaunched-instance \
        run_lock --failsafe
}
: > "$work/fake-hyprlands"

fake_hyprland relaunched-instance swaylock socket
LOCK_POLICY_COMPOSITOR_LOCKED=true relaunched_failsafe
assert_status 1
assert_log 'loginctl:terminate-session 7'
stop_fake_hyprlands
echo "a hyprland.lock that names a live process other than Hyprland does not stand in for a relaunched Hyprland"

fake_hyprland relaunched-instance Hyprland nosocket
LOCK_POLICY_COMPOSITOR_LOCKED=true relaunched_failsafe
assert_status 1
assert_log 'loginctl:terminate-session 7'
stop_fake_hyprlands

fake_hyprland relaunched-instance Hyprland socket
LOCK_POLICY_COMPOSITOR_LOCKED=true relaunched_failsafe
assert_status 0
assert_log ''
LOCK_POLICY_COMPOSITOR_LOCKED=false relaunched_failsafe
assert_status 1
assert_log 'loginctl:terminate-session 7'
mk_lock '' '' '' 0 2
: > "$slow"
LOCK_POLICY_HYPRCTL_SLOW=$slow LOCK_POLICY_COMPOSITOR_LOCKED=true relaunched_failsafe
assert_status 1
assert_log 'loginctl:terminate-session 7'
rm -f "$slow"
mk_lock
fake_hyprland second-instance Hyprland socket
LOCK_POLICY_COMPOSITOR_LOCKED=true relaunched_failsafe
assert_status 1
assert_log 'loginctl:terminate-session 7'
stop_fake_hyprlands
stop_holders
rm -f "$gone"
rm -f "$marker"
echo "the deadline failsafe leaves a held lock alone, runs on a stale Hyprland instance unless the one Hyprland relaunched on this display, socket and all, answers locked, says when it cannot tell whether the session is locked, does not take a pgrep that cannot tell for a live locker when hyprctl gives no answer, and otherwise runs the configured failsafe, starting no locker"

restore_unset="$work/restore-unset"
kept_restore="$work/hypr-de-lock-restore-$display"
setting_stalls="$work/setting-stalls"
take_over='hyprctl:eval hl.config({ misc = { allow_session_lock_restore = true } })
vigil-lock:--wait --no-warn --grace 0'
await() {
    complaint=$1
    shift
    i=0
    until "$@"; do
        if [ "$i" -ge "$poll_limit" ]; then
            [ -n "$complaint" ] || return 0
            echo "$complaint" >&2
            cat "$LOCK_POLICY_LOG" "$LOCK_POLICY_JOURNAL" >&2
            exit 1
        fi
        sleep 0.1
        i=$((i + 1))
    done
}
watcher_count_is() {
    count=$(watchers)
    [ "$count" = "$1" ]
}
lock_from() {
    status=0
    env HYPRLAND_INSTANCE_SIGNATURE="$1" LOCK_POLICY_HYPRCTL_GONE="$gone" LOCK_POLICY_HYPRCTL_LIVE=relaunched-instance \
        LOCK_POLICY_LOCK_FILE="$lockfile" LOCK_POLICY_RESTORE_UNSET="$restore_unset" \
        LOCK_POLICY_SETTING_STALLS="$setting_stalls" \
        LOCK_POLICY_RESTORE="${2:-$LOCK_POLICY_RESTORE}" LOCK_POLICY_VIGIL_LOCKS=1 LOCK_POLICY_VIGIL_HOLDS=1 \
        WAYLAND_DISPLAY="$display" "$work/lock-cmd.sh" 2>>"$work/stderr" || status=$?
}
lock_then_crash() {
    mk_lock '' terminate '' 1
    sed -i "s|^RELAUNCH_WAIT=.*|RELAUNCH_WAIT=$2|" "$work/lock-cmd.sh"
    rm -rf "$lockfile" "$marker" "$respawns" "$gone" "$restore_unset" "$kept_restore"
    : > "$LOCK_POLICY_LOG"
    : > "$LOCK_POLICY_JOURNAL"
    fake_hyprland crashed-instance Hyprland socket
    crashed_pid=$fake_pid
    lock_from crashed-instance
    assert_status 0
    await "the lock before the crash started no watcher" watcher_count_is 1
    await '' test -s "$kept_restore"
    if [ "$1" = unwatched ]; then
        stop_watchers
        await "the watcher could not be stopped" watcher_count_is 0
    fi
    : > "$LOCK_POLICY_LOG"
    : > "$gone"
    : > "$restore_unset"
    kill -9 "$crashed_pid"
    wait "$crashed_pid" 2>/dev/null || true
    stop_holders
}
end_crash_case() {
    stop_watchers
    stop_holders
    stop_fake_hyprlands
    rm -rf "$lockfile" "$marker" "$respawns" "$gone" "$restore_unset" "$kept_restore" "$work/hypr/crashed-instance" "$setting_stalls"
}

lock_then_crash watched "$slow_bound"
sleep 1
fake_hyprland relaunched-instance Hyprland socket
await "no locker came back after Hyprland crashed while locked:" grep -q '^vigil-lock:' "$LOCK_POLICY_LOG"
assert_log "$take_over"
await "the relaunched Hyprland refused the new locker" test -s "$LOCK_POLICY_HOLDERS"
await "nothing watches the locker that came back" watcher_count_is 1
end_crash_case
echo "when Hyprland crashes while locked and comes back in safe mode, the watcher puts a locker on the new instance"

for request in crashed-instance relaunched-instance; do
    lock_then_crash unwatched "$slow_bound"
    if [ "$request" = crashed-instance ]; then
        (sleep 1; fake_hyprland relaunched-instance Hyprland socket) &
    else
        fake_hyprland relaunched-instance Hyprland socket
    fi
    lock_from "$request"
    assert_status 0
    assert_log "$take_over
logind-idle-control:disable
hyprctl:dispatch hl.dsp.dpms({ action = 'on' })"
    end_crash_case
done
echo "a lock request that comes while Hyprland is down, or from the new instance, recovers the lock and keeps the session"

lock_then_crash unwatched "$slow_bound"
fake_hyprland relaunched-instance Hyprland socket
rm -f "$kept_restore"
lock_from relaunched-instance
assert_status 1
assert_log 'loginctl:terminate-session 7'
end_crash_case
lock_then_crash unwatched "$slow_bound"
fake_hyprland relaunched-instance Hyprland socket
rm -f "$restore_unset"
lock_from relaunched-instance false
assert_status 1
assert_log 'loginctl:terminate-session 7'
end_crash_case
echo "a session that did not allow a new locker before the crash, or a new config that forbids one, still reaches the failsafe"

lock_then_crash watched 1
await "the watcher kept waiting for a Hyprland that never came back" watcher_count_is 0
assert_log ''
end_crash_case
mk_lock
echo "a watcher whose crashed Hyprland never comes back stops and starts no locker"

printf 'stall\nstall\nstall\n' > "$setting_stalls"
lock_then_crash unwatched "$slow_bound"
fake_hyprland relaunched-instance Hyprland socket
lock_from relaunched-instance
assert_status 0
logged_takeover=$(head -n 2 "$LOCK_POLICY_LOG")
[ "$logged_takeover" = "$take_over" ] || {
    echo "a watcher that got no answer about the restore option did not ask again" >&2; cat "$LOCK_POLICY_LOG" >&2; exit 1; }
end_crash_case
lock_then_crash unwatched "$slow_bound"
fake_hyprland relaunched-instance Hyprland socket
printf 'stall\nstall\nstall\nstall\n' > "$setting_stalls"
lock_from relaunched-instance
assert_status 0
assert_log "vigil-lock:--wait --no-warn --grace 0
vigil-lock:--wait --no-warn --grace 0
$take_over
logind-idle-control:disable
hyprctl:dispatch hl.dsp.dpms({ action = 'on' })"
end_crash_case
echo "a missed answer about the restore option is asked again, before the crash and after it"

locker_crashes_hyprland() {
    mk_lock '' warn
    fake_hyprland crashed-instance Hyprland socket
    : > "$LOCK_POLICY_LOG"
    (
        i=0
        until [ -e "$gone" ] || [ "$i" -ge "$poll_limit" ]; do sleep 0.1; i=$((i + 1)); done
        sleep 1
        fake_hyprland relaunched-instance Hyprland socket
    ) &
    export LOCK_POLICY_VIGIL_CRASHES="$1" LOCK_POLICY_VIGIL_STATUS="$2"
    lock_from crashed-instance
    unset LOCK_POLICY_VIGIL_CRASHES LOCK_POLICY_VIGIL_STATUS
}
locker_crashes_hyprland unlocked 0
assert_status 0
assert_log "vigil-lock:--wait --no-warn
vigil-lock:--wait --no-warn
vigil-lock:--wait --no-warn
logind-idle-control:disable
hyprctl:dispatch hl.dsp.dpms({ action = 'on' })"
[ -e "$lockfile" ] || { echo "the Hyprland that came back was left unlocked" >&2; exit 1; }
end_crash_case
locker_crashes_hyprland locked 0
assert_status 0
assert_log "vigil-lock:--wait --no-warn
vigil-lock:--wait --no-warn
$take_over
logind-idle-control:disable
hyprctl:dispatch hl.dsp.dpms({ action = 'on' })"
end_crash_case
echo "when Hyprland crashes while vigil-lock starts, the one that comes back gets locked, whether it came back locked or not"

: > "$lockfile"
locker_crashes_hyprland unlocked 1
assert_status 1
last_logged=$(tail -n 1 "$LOCK_POLICY_LOG")
[ "$last_logged" = 'notify-send:-u critical -a hypr-de Screen NOT locked No screen locker could start. This session is unlocked.' ] || {
    echo "a Hyprland that came back unlocked was reported as locked: $last_logged" >&2; exit 1; }
end_crash_case
echo "a session that lost its crashed lock with Hyprland is reported as unlocked when no locker starts"

crash_log="$work/crash-log"
every_start_crashes_hyprland() {
    mk_lock '' "$1"
    sed -i -e "s|^RESPAWN_WINDOW=.*|RESPAWN_WINDOW=2|" -e 's|^RELAUNCH_WAIT=.*|RELAUNCH_WAIT=10|' "$work/lock-cmd.sh"
    : > "$crash_log"
    : > "$gone"
    : > "$LOCK_POLICY_LOG"
    fake_hyprland crashed-instance Hyprland socket
    (
        relaunches=0
        while [ "$relaunches" -lt 6 ]; do
            i=0
            crashes=$(grep -c . "$crash_log" || true)
            while [ "$crashes" -le "$relaunches" ] && [ "$i" -lt "$poll_limit" ]; do
                sleep 0.1
                i=$((i + 1))
                crashes=$(grep -c . "$crash_log" || true)
            done
            [ "$crashes" -gt "$relaunches" ] || exit 0
            sleep "$2"
            relaunches=$((relaunches + 1))
            fake_hyprland "relaunched-$relaunches" Hyprland socket
        done
    ) &
    relauncher=$!
    status=0
    LOCK_POLICY_CRASH_LOG="$crash_log" lock_from crashed-instance
    kill "$relauncher" 2>/dev/null || true
    wait "$relauncher" 2>/dev/null || true
    assert_status 1
    crashes=$(grep -c . "$crash_log" || true)
    [ "$crashes" = 4 ] || {
        echo "expected the lock to give up after 4 crashes, got $crashes" >&2; cat "$LOCK_POLICY_LOG" >&2; exit 1; }
}
end_repeated_crashes() {
    end_crash_case
    rm -rf "$crash_log" "$work"/hypr/relaunched-*
}
every_start_crashes_hyprland terminate 0.5
last_logged=$(tail -n 1 "$LOCK_POLICY_LOG")
[ "$last_logged" = 'loginctl:terminate-session 7' ] || {
    echo "a Hyprland that crashes on every lock did not reach the failsafe: $last_logged" >&2; exit 1; }
end_repeated_crashes
: > "$lockfile"
every_start_crashes_hyprland warn 2.5
last_logged=$(tail -n 1 "$LOCK_POLICY_LOG")
case $last_logged in
    'notify-send:-u critical -a hypr-de Screen lock failed '*) ;;
    *) echo "a Hyprland that comes back locked and crashes on every respawn did not reach the failsafe: $last_logged" >&2; exit 1 ;;
esac
end_repeated_crashes
echo "a Hyprland that crashes each time vigil-lock starts reaches the failsafe, whether it comes back unlocked or locked"

mk_lock
sed -i -e 's|^RELAUNCH_WAIT=.*|RELAUNCH_WAIT=3|' -e 's|^CRASHED_EXIT_WAIT=.*|CRASHED_EXIT_WAIT=2|' "$work/lock-cmd.sh"
mkdir -p "$work/hypr/crashed-instance"
python3 -I -c '
import os, signal, sys, time
child = os.fork()
if child == 0:
    time.sleep(300)
os.kill(child, signal.SIGKILL)
with open(sys.argv[1], "w") as lock:
    lock.write(f"{child}\n{sys.argv[2]}\n")
time.sleep(300)
' "$work/hypr/crashed-instance/hyprland.lock" "$display" &
echo $! >> "$work/fake-hyprlands"
await "the unreaped Hyprland never appeared" test -s "$work/hypr/crashed-instance/hyprland.lock"
: > "$gone"
: > "$LOCK_POLICY_LOG"
status=0
env HYPRLAND_INSTANCE_SIGNATURE=crashed-instance LOCK_POLICY_HYPRCTL_GONE="$gone" WAYLAND_DISPLAY="$display" \
    timeout "$((slow_bound / 4))" "$work/lock-cmd.sh" --failsafe 2>>"$work/stderr" || status=$?
assert_status 1
assert_log 'loginctl:terminate-session 7'
end_crash_case
mk_lock
echo "a crashed Hyprland whose process never goes away does not hold the failsafe back for good"

mk_libexec session-locked.sh
mk_libexec dpms-off-if-locked.sh
LOCK_POLICY_COMPOSITOR_LOCKED=true "$work/session-locked.sh" || {
    echo "session-locked.sh must pass while the compositor is locked" >&2; exit 1; }
if LOCK_POLICY_COMPOSITOR_LOCKED=false LOCK_POLICY_LOCKED_HINT=yes "$work/session-locked.sh"; then
    echo "session-locked.sh: a stale LockedHint must not authorise a blank" >&2; exit 1
fi

LOCK_POLICY_COMPOSITOR_LOCKED=true LOCK_POLICY_INHIBIT_ENABLED=1 "$work/session-locked.sh" || {
    echo "session-locked.sh: a locked screen must blank even with the toggle held" >&2; exit 1; }

mkdir -p "$work/no-toggle"
cp "$fixtures/hyprctl" "$work/no-toggle/hyprctl"
cp "$(command -v timeout)" "$work/no-toggle/timeout"

started=$(date +%s)
LOCK_POLICY_COMPOSITOR_HANG=1 "$work/session-locked.sh" && {
    echo "session-locked.sh: an unanswered compositor must not authorise a blank" >&2; exit 1; }
: > "$LOCK_POLICY_LOG"
LOCK_POLICY_COMPOSITOR_HANG=1 "$work/dpms-off-if-locked.sh"
assert_log ''
elapsed=$(( $(date +%s) - started ))
[ "$elapsed" -lt 15 ] || {
    echo "a wedged compositor stalled the scripts for ${elapsed}s; both must bound it" >&2
    exit 1; }
: > "$LOCK_POLICY_LOG"
LOCK_POLICY_COMPOSITOR_LOCKED=true "$work/dpms-off-if-locked.sh"
assert_log 'hyprctl:dispatch hl.dsp.dpms({ action = '\''off'\'' })'
: > "$LOCK_POLICY_LOG"
LOCK_POLICY_COMPOSITOR_LOCKED=false LOCK_POLICY_LOCKED_HINT=yes "$work/dpms-off-if-locked.sh"
assert_log ''
mkdir -p "$work/planted" "$work/system"
printf '#!/bin/sh\necho true\n' > "$work/planted/hyprctl"
printf '#!/bin/sh\necho false\n' > "$work/system/hyprctl"
ln -s "$(command -v timeout)" "$work/system/timeout"
chmod +x "$work/planted/hyprctl" "$work/system/hyprctl"
sed -e "s|^PATH=/usr/local/bin:/usr/bin:/bin;|PATH=$work/system;|" \
    "$root/dist/libexec/session-locked.sh" > "$work/session-locked-pinned.sh"
grep -q "^PATH=$work/system;" "$work/session-locked-pinned.sh" || {
    echo "session-locked.sh must pin PATH to root-owned directories" >&2; exit 1; }
if PATH="$work/planted:$PATH" sh "$work/session-locked-pinned.sh" 2>/dev/null; then
    echo "session-locked.sh consulted a PATH-planted hyprctl" >&2; exit 1
fi

mk_libexec no-keep-awake.sh
"$work/no-keep-awake.sh" || {
    echo "no-keep-awake.sh: with no claims, ladder entry must be allowed" >&2; exit 1; }
if out=$(LOCK_POLICY_INHIBIT_CLIENT=chromium "$work/no-keep-awake.sh"); then
    echo "no-keep-awake.sh: a Wayland client claim must block ladder entry" >&2; exit 1
else
    [ "$out" = "wayland:chromium" ] || {
        echo "no-keep-awake.sh must name the Wayland holder, got '$out'" >&2; exit 1; }
fi
if LOCK_POLICY_INHIBIT_ENABLED=1 "$work/no-keep-awake.sh" >/dev/null; then
    echo "no-keep-awake.sh: the toggle must block ladder entry" >&2; exit 1
fi
if LOCK_POLICY_LOGIND_IDLE_BLOCK=1 "$work/no-keep-awake.sh" >/dev/null; then
    echo "no-keep-awake.sh: a logind idle block must block ladder entry" >&2; exit 1
fi
if LOCK_POLICY_GAME=steam "$work/no-keep-awake.sh" >/dev/null; then
    echo "no-keep-awake.sh: a running Steam game must block ladder entry" >&2; exit 1
fi
if LOCK_POLICY_GAME=gamescope "$work/no-keep-awake.sh" >/dev/null; then
    echo "no-keep-awake.sh: a gamescope session must block ladder entry" >&2; exit 1
fi
started=$(date +%s)
LOCK_POLICY_COMPOSITOR_HANG=1 "$work/no-keep-awake.sh" || {
    echo "no-keep-awake.sh: a wedged compositor alone must not read as a claim" >&2; exit 1; }
elapsed=$(( $(date +%s) - started ))
[ "$elapsed" -lt 10 ] || {
    echo "no-keep-awake.sh waited ${elapsed}s on a wedged compositor" >&2; exit 1; }

conf="$root/dist/hypr/hypridle.conf"
[ "$(grep -cE '^[[:space:]]*ignore_inhibit=true$' "$conf")" = 2 ] || {
    echo "hypridle.conf: exactly the two lock-gated listeners ignore inhibitors" >&2; exit 1; }
has_line() {
    printf '%s' "$1" | grep -q "^  $(printf '%s' "$2" | sed 's/[$]/\\$/g')"
}
knob() { sed -n "s/^\$$1[[:space:]]*=[[:space:]]*\([0-9]*\).*/\1/p" "$conf"; }
[ "$(knob blank_timeout)" = 30 ] || {
    echo "hypridle.conf: \$blank_timeout no longer defaults to 30" >&2; exit 1; }
block=$(awk '/^listener \{/{inb=1;b="";next} inb&&/^\}/{inb=0; if (b ~ /session-locked\.sh/) print b; next} inb{b=b $0 "\n"}' "$conf")
for want in 'timeout=$blank_timeout' 'condition_cmd=@LIBEXECDIR@/session-locked.sh' 'condition_retry=' \
            'on-timeout=@LIBEXECDIR@/dpms-off-if-locked.sh'; do
    has_line "$block" "$want" || {
        echo "hypridle.conf: the locked-screen listener lost '$want'" >&2; exit 1; }
done
if grep -F "action = 'off'" "$conf" | grep -q .; then
    echo "hypridle.conf: a raw dpms-off dispatch bypasses the lock checks" >&2; exit 1
fi
want_cmds='after_sleep_cmd=@LIBEXECDIR@/dpms-on.sh
before_sleep_cmd=@LIBEXECDIR@/lock-cmd.sh --sleep
lock_cmd=@LIBEXECDIR@/lock-cmd.sh
on-resume=@LIBEXECDIR@/dpms-on.sh
on-resume=@LIBEXECDIR@/idle-suspend.sh --cancel
on-timeout=@LIBEXECDIR@/dpms-off-if-locked.sh
on-timeout=@LIBEXECDIR@/idle-suspend.sh
on-timeout=@LIBEXECDIR@/lock-cmd.sh --idle'
got_cmds=$(sed -n 's/^[[:space:]]*\(on-timeout\|on-resume\|after_sleep_cmd\|before_sleep_cmd\|lock_cmd\)=/\1=/p' \
    "$conf" | LC_ALL=C sort)
[ "$got_cmds" = "$want_cmds" ] || {
    echo "hypridle.conf: the set of commands hypridle runs changed" >&2
    printf 'expected:\n%s\nactual:\n%s\n' "$want_cmds" "$got_cmds" >&2
    exit 1; }

unpinned=$(sed -n 's/^[[:space:]]*\(on-timeout\|on-resume\|after_sleep_cmd\|before_sleep_cmd\|lock_cmd\|condition_cmd\)=//p' "$conf" \
    | grep -v '^@LIBEXECDIR@/' || true)
[ -z "$unpinned" ] || {
    echo "hypridle.conf: every command must be a libexec script that pins PATH, not resolved on hypridle's PATH:" >&2
    printf '%s\n' "$unpinned" >&2; exit 1; }
grep -o '@LIBEXECDIR@/[^ ]*' "$conf" | sed 's|^@LIBEXECDIR@/||' | sort -u > "$work/hypridle-scripts"
while read -r script; do
    grep -q '^PATH=/usr/local/bin:/usr/bin:/bin; export PATH$' "$root/dist/libexec/$script" || {
        echo "hypridle.conf runs $script, which must pin PATH to root-owned directories" >&2; exit 1; }
done < "$work/hypridle-scripts"
mk_libexec dpms-on.sh
: > "$LOCK_POLICY_LOG"
"$work/dpms-on.sh"
assert_log 'hyprctl:dispatch hl.dsp.dpms({ action = '\''on'\'' })'

mk_libexec idle-suspend.sh
: > "$LOCK_POLICY_LOG"
"$work/idle-suspend.sh"
assert_log 'hyprstate:suspend request'
: > "$LOCK_POLICY_LOG"
"$work/idle-suspend.sh" --cancel
assert_log 'hyprstate:suspend cancel'
: > "$LOCK_POLICY_LOG"
sed -e "s|^PATH=.*|PATH=$work/no-toggle; export PATH|" \
    "$root/dist/libexec/idle-suspend.sh" > "$work/idle-suspend-no-hyprstate.sh"
chmod +x "$work/idle-suspend-no-hyprstate.sh"
"$work/idle-suspend-no-hyprstate.sh" || {
    echo "idle-suspend.sh must exit 0 when hyprstate is absent" >&2; exit 1; }
if [ -s "$LOCK_POLICY_LOG" ]; then
    echo "idle-suspend.sh ran something with hyprstate absent" >&2; exit 1
fi
[ "$(knob lock_timeout)" = 180 ] || {
    echo "hypridle.conf: \$lock_timeout no longer defaults to 180" >&2; exit 1; }
lblock=$(awk '/^listener \{/{inb=1;b="";next} inb&&/^\}/{inb=0; if (b ~ /lock-cmd\.sh --idle/) print b; next} inb{b=b $0 "\n"}' "$conf")
for want in 'timeout=$lock_timeout' 'condition_cmd=@LIBEXECDIR@/no-keep-awake.sh' 'condition_retry='; do
    has_line "$lblock" "$want" || {
        echo "hypridle.conf: the idle-lock listener lost '$want'" >&2; exit 1; }
done
if printf '%s' "$lblock" | grep -qE '^[[:space:]]*ignore_inhibit'; then
    echo "hypridle.conf: the idle-lock listener must keep the inhibitor ledger as its second belt" >&2; exit 1
fi

[ "$(knob suspend_timeout)" = 900 ] || {
    echo "hypridle.conf: \$suspend_timeout no longer defaults to 900" >&2; exit 1; }
sblock=$(awk '/^listener \{/{inb=1;b="";next} inb&&/^\}/{inb=0; if (b ~ /idle-suspend\.sh/) print b; next} inb{b=b $0 "\n"}' "$conf")
for want in 'timeout=$suspend_timeout' 'ignore_inhibit=true' \
            'condition_cmd=@LIBEXECDIR@/session-locked.sh' 'condition_retry=' \
            'on-timeout=@LIBEXECDIR@/idle-suspend.sh' \
            'on-resume=@LIBEXECDIR@/idle-suspend.sh --cancel'; do
    has_line "$sblock" "$want" || {
        echo "hypridle.conf: the idle-suspend listener lost '$want'" >&2; exit 1; }
done

blanker() {
    : > "$LOCK_POLICY_LOG"
    LOCK_POLICY_COMPOSITOR_LOCKED=$1 LOCK_POLICY_LOCKED_HINT=$2 "$work/session-locked.sh" \
        && LOCK_POLICY_COMPOSITOR_LOCKED=$1 LOCK_POLICY_LOCKED_HINT=$2 "$work/dpms-off-if-locked.sh"
    if [ -s "$LOCK_POLICY_LOG" ]; then echo locked; else echo none; fi
    : > "$LOCK_POLICY_LOG"
}
for case in "true yes locked" "true no locked" "false no none" "false yes none"; do
    set -- $case
    got=$(blanker "$1" "$2")
    [ "$got" = "$3" ] || {
        echo "compositor_locked=$1 hint=$2: expected the $3 listener to blank, got $got" >&2
        exit 1; }
done

restarter="$root/dist/libexec/hypr-de-restart-session-units"
[ -x "$restarter" ] || {
    echo "the post-transaction unit restarter is missing or not executable" >&2; exit 1; }

rfix="$work/runfix"; mkdir -p "$rfix/1000/systemd"
rhelper="$work/restarter"
sed -e "s|/run/user/\*|$rfix/*|" -e "s|\${run#/run/user/}|\${run#$rfix/}|" \
    "$restarter" > "$rhelper"
chmod +x "$rhelper"
grep -q "$rfix" "$rhelper" || {
    echo "the restarter fixture rewrite did not take; the cases below would pass vacuously" >&2
    exit 1; }

rbin="$work/rbin2"; mkdir -p "$rbin"
cat > "$rbin/runuser" <<'STUB'
#!/bin/sh
printf '%s\n' "$*" >> "$RESTART_OUT"
while [ $# -gt 0 ]; do
    case "$1" in --) shift; break ;; *) shift ;; esac
done
exec "$@"
STUB
cat > "$rbin/hyprctl" <<'STUB'
#!/bin/sh
# The real hyprctl refuses without a signature: prints to stdout, exits 1.
[ -n "${HYPRLAND_INSTANCE_SIGNATURE:-}" ] || {
    echo "HYPRLAND_INSTANCE_SIGNATURE not set! (is hyprland running?)"; exit 1; }
[ "${FIXTURE_HYPRCTL_BROKEN:-0}" = 1 ] && { echo "error"; exit 1; }
[ "$1" = locked ] && { printf '%s\n' "${FIXTURE_LOCKED:-false}"; exit 0; }
exit 0
STUB
cat > "$rbin/systemctl" <<'STUB'
#!/bin/sh
for a in "$@"; do case "$a" in
    show) printf '%s\n' "$([ -f "$RESTART_OUT.did" ] && echo 222 || echo 111)"; exit 0 ;;
    try-restart) : > "$RESTART_OUT.did"
        printf 'systemctl try-restart\n' >> "$RESTART_OUT"; exit 0 ;;
    is-active) [ -f "$RESTART_OUT.did" ] && [ "${FIXTURE_ACTIVE:-0}" = 0 ]; exit $? ;;
    is-failed) exit "${FIXTURE_FAILED:-1}" ;;
esac; done
exit 0
STUB
printf '#!/bin/sh\necho fixtureuser\n' > "$rbin/id"
printf '#!/bin/sh\necho 1000\n' > "$rbin/stat"
chmod +x "$rbin"/*
export RESTART_OUT="$work/restart.out"
mkdir -p "$rfix/1000/hypr/testsig"
python3 -c "
import socket
s = socket.socket(socket.AF_UNIX); s.bind('$rfix/1000/hypr/testsig/.socket.sock')
" 2>/dev/null || true

run_restarter() {
    : > "$RESTART_OUT"; rm -f "$RESTART_OUT.did"
    env "$@" PATH="$rbin:$PATH" RESTART_OUT="$RESTART_OUT" bash "$rhelper" 2>&1
}

grep -qE 'timeout( -k [0-9]+)? [0-9]+ runuser' "$restarter" || {
    echo "the restarter must bound runuser: a user-owned socket can hang systemctl for ever" >&2
    exit 1; }

out=$(run_restarter FIXTURE_LOCKED=false || true)
grep -q 'systemctl try-restart' "$RESTART_OUT" || {
    echo "an unlocked session did not get its unit restarted" >&2; exit 1; }
grep -q 'HYPRLAND_INSTANCE_SIGNATURE=testsig' "$RESTART_OUT" || {
    echo "the lock check ran without a signature; the guard could never fire" >&2; exit 1; }
printf '%s' "$out" | grep -q 'restarted 1' || {
    echo "a real restart was not reported" >&2; exit 1; }

run_restarter FIXTURE_LOCKED=true >/dev/null || true
grep -q 'systemctl try-restart' "$RESTART_OUT" && {
    echo "a locked session was restarted; that can kill the locker" >&2; exit 1; }
grep -q 'systemctl --user stop .*wayland-env-guard.timer' "$RESTART_OUT" || {
    echo "an upgrade left the retired wayland-env-guard.timer running" >&2; exit 1; }

run_restarter FIXTURE_LOCKED=false FIXTURE_HYPRCTL_BROKEN=1 >/dev/null || true
grep -q 'systemctl try-restart' "$RESTART_OUT" && {
    echo "lock state was unreadable and it restarted anyway; that must fail closed" >&2
    exit 1; }

out=$(run_restarter FIXTURE_LOCKED=false FIXTURE_ACTIVE=1 FIXTURE_FAILED=0 || true)
printf '%s' "$out" | grep -q 'failed state' || {
    echo "a unit that died on restart was not reported as failed" >&2; exit 1; }
printf '%s' "$out" | grep -q 'restarted 1' && {
    echo "a unit that died on restart was counted as a success" >&2; exit 1; }

max=$(sed -n 's/^MAX_SOCKETS=//p' "$restarter")
[ -n "$max" ] || { echo "the restarter names no MAX_SOCKETS cap" >&2; exit 1; }
python3 -c '
import os, socket, sys
base, count = sys.argv[1], int(sys.argv[2])
for i in range(count):
    d = os.path.join(base, "flood%d" % i)
    os.makedirs(d)
    socket.socket(socket.AF_UNIX).bind(os.path.join(d, ".socket.sock"))
' "$rfix/1000/hypr" "$max"
n=$(find "$rfix/1000/hypr" -type s -printf x)
[ "${#n}" -eq "$((max + 1))" ] || {
    echo "the flood fixture holds ${#n} sockets, not $((max + 1)); the cap cases would pass vacuously" >&2
    exit 1; }

run_restarter FIXTURE_LOCKED=false >/dev/null
grep -q 'hyprctl locked' "$RESTART_OUT" && {
    echo "more than $max sockets still ran hyprctl as the user; the walk is unbounded" >&2; exit 1; }
grep -q 'systemctl try-restart' "$RESTART_OUT" && {
    echo "more than $max sockets restarted the unit; that must fail closed as locked" >&2; exit 1; }

rm -rf "$rfix/1000/hypr/flood0"
run_restarter FIXTURE_LOCKED=false >/dev/null
asked=$(grep -c 'hyprctl locked' "$RESTART_OUT" || true)
[ "$asked" -eq "$max" ] || {
    echo "with $max sockets the restarter asked $asked instances, not every one" >&2; exit 1; }
grep -q 'systemctl try-restart' "$RESTART_OUT" || {
    echo "a session at the $max-socket cap was not restarted" >&2; exit 1; }
rm -rf "$rfix"/1000/hypr/flood*

ln -s testsig "$rfix/1000/hypr/linked"
run_restarter FIXTURE_LOCKED=false >/dev/null
grep -q 'systemctl try-restart' "$RESTART_OUT" && {
    echo "a symlinked instance directory was not treated as locked" >&2; exit 1; }
rm -f "$rfix/1000/hypr/linked"
mv "$rfix/1000/hypr" "$rfix/1000/moved"
ln -s moved "$rfix/1000/hypr"
run_restarter FIXTURE_LOCKED=false >/dev/null
grep -q 'systemctl try-restart' "$RESTART_OUT" && {
    echo "a symlinked hypr directory was not treated as locked" >&2; exit 1; }
rm -f "$rfix/1000/hypr"
run_restarter FIXTURE_LOCKED=false >/dev/null
grep -q 'systemctl try-restart' "$RESTART_OUT" || {
    echo "a user with no Hyprland directory did not get the unit restarted" >&2; exit 1; }
mv "$rfix/1000/moved" "$rfix/1000/hypr"

printf '#!/bin/sh\nexec sleep 600\n' > "$rbin/find"
chmod +x "$rbin/find"
started=$(date +%s)
out=$(run_restarter FIXTURE_LOCKED=false)
elapsed=$(( $(date +%s) - started ))
rm -f "$rbin/find"
[ "$elapsed" -lt "$slow_bound" ] || {
    echo "a socket listing that never ends held the restarter for ${elapsed}s" >&2; exit 1; }
printf '%s' "$out" | grep -q 'could not list the Hyprland sockets' || {
    echo "a socket listing that never ends was not reported" >&2; exit 1; }
grep -q 'systemctl try-restart' "$RESTART_OUT" && {
    echo "a socket listing that never ends restarted the unit; that must fail closed as locked" >&2; exit 1; }
echo "the restarter reads a bounded number of sockets in bounded time, follows no symlink, and treats anything else as locked"

printf '#!/bin/sh\necho 4242\n' > "$rbin/stat"
run_restarter FIXTURE_LOCKED=false >/dev/null || true
[ -s "$RESTART_OUT" ] && {
    echo "ran as a user for a runtime dir that uid does not own" >&2; exit 1; }
printf '#!/bin/sh\necho 1000\n' > "$rbin/stat"

if ! run_restarter FIXTURE_LOCKED=true >/dev/null 2>&1; then
    echo "the restarter must never fail the transaction" >&2; exit 1
fi

grep -q 'hypr-de-restart-session-units' "$root/dist/pacman/96-hypr-de-restart-units.hook" || {
    echo "the restarter has no pacman hook of its own" >&2; exit 1; }
grep -q 'hypr-de-restart-session-units' "$root/packaging/hypr-de.spec" || {
    echo "the rpm scriptlet does not run the restarter" >&2; exit 1; }
for hook in "$root"/dist/pacman/*.hook; do
    n=$(grep -c '^Exec' "$hook" || true)
    [ "$n" = 1 ] || {
        echo "$(basename "$hook") has $n Exec lines; alpm keeps only the last" >&2; exit 1; }
done
grep -q 'hypr-de-reload-sessions' "$root/dist/pacman/95-hypr-de-reload.hook" || {
    echo "hook 95 no longer runs the config reload it exists for" >&2; exit 1; }
for hook in 95-hypr-de-reload 96-hypr-de-restart-units; do
    grep -q "$hook" "$root/packaging/PKGBUILD" || {
        echo "$hook is not installed by the PKGBUILD" >&2; exit 1; }
done

echo "lock policy routing is correct"
