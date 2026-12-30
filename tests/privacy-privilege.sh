#!/bin/bash
[ -e /run/tripwire/hits ] || { [ "${HYPR_DE_SEALED-}" = build-root ] && [ ! -e /run/systemd/private ]; } || exec "$(dirname -- "$0")/run" "$0"
set -uo pipefail
root=$(CDPATH='' cd -- "$(dirname -- "$0")/.." && pwd)
work=$(mktemp -d); trap 'rm -rf "$work"' EXIT
fail=0
ok()  { printf 'ok   %s\n' "$*"; }
bad() { printf 'FAIL %s\n' "$*"; fail=1; }

echo "== the activation environment is enumerated, not wholesale"
lua="$root/dist/hypr/main.lua"
grep -q 'dbus-update-activation-environment --all' "$lua" \
    && bad "--all pushes the whole session environment into every activated service" \
    || ok "no --all"
grep -q 'dbus-update-activation-environment --systemd .*HYPRLAND_INSTANCE_SIGNATURE' "$lua" \
    && ok "the enumerated set still carries HYPRLAND_INSTANCE_SIGNATURE" \
    || bad "activated services (xdph) need HYPRLAND_INSTANCE_SIGNATURE"

echo
echo "== a locked screen does not announce what is playing"
stub="$work/stub"; mkdir -p "$stub"
cat > "$stub/playerctl" <<'P'
#!/bin/sh
case "$*" in
    *status*)          echo Playing ;;
    *"metadata title"*) echo "Some Confidential Demo" ;;
    *"metadata artist"*) echo "A Band" ;;
esac
exit 0
P
cat > "$stub/notify-send" <<'N'
#!/bin/sh
printf 'notify %s\n' "$*" >> "$NOTIFY_LOG"
N
cat > "$stub/session-locked.sh" <<'L'
#!/bin/sh
[ "${FAKE_LOCKED:-0}" = 1 ]
L
chmod +x "$stub"/*
osd="$work/media-osd.sh"
sed "s|@LIBEXECDIR@|$stub|g" "$root/dist/libexec/osd/media-osd.sh" > "$osd"; chmod +x "$osd"
export NOTIFY_LOG="$work/notify.log"

: > "$NOTIFY_LOG"
FAKE_LOCKED=1 PATH="$stub:$PATH" bash "$osd" next
if grep -q "Some Confidential Demo" "$NOTIFY_LOG"; then
    cat "$NOTIFY_LOG"
    bad "the track title was announced over a locked screen"
else
    ok "locked: no title or artist in the notification"
fi
grep -q "Next" "$NOTIFY_LOG" && ok "locked: the control still works and still confirms" || bad "locked: no feedback at all"

: > "$NOTIFY_LOG"
FAKE_LOCKED=0 PATH="$stub:$PATH" bash "$osd" previous
grep -q "Some Confidential Demo" "$NOTIFY_LOG" \
    && ok "unlocked: metadata is still shown" \
    || { cat "$NOTIFY_LOG"; bad "unlocked: metadata should still be shown"; }

echo
echo "== the update click cannot be pointed at an arbitrary program"
# shellcheck disable=SC1090
source <(sed -n '/^resolve_terminal()/,/^}/p' "$root/dist/libexec/waybar-updates-check")
if ! declare -F resolve_terminal >/dev/null; then
    bad "there is no resolve_terminal: \$TERMINAL is used as-is"
    resolve_terminal() { printf '%s' "${TERMINAL:-kitty}"; }
fi
shadow="$work/shadowbin"; mkdir -p "$shadow"
printf '#!/bin/sh\necho pwned\n' > "$shadow/kitty"; chmod +x "$shadow/kitty"
got=$(PATH="$shadow:$PATH" TERMINAL=kitty resolve_terminal)
case "$got" in
    /usr/bin/*|/usr/local/bin/*|/bin/*) ok "a PATH shadow is ignored: $got" ;;
    "") echo "   (no terminal installed here; skipping)" ;;
    *)  bad "resolved outside a root-owned directory: $got" ;;
esac
got=$(TERMINAL="$shadow/kitty" resolve_terminal)
case "$got" in
    "$shadow"*) bad "an absolute \$TERMINAL was honoured: $got" ;;
    *)          ok "an absolute \$TERMINAL is not honoured" ;;
esac
grep -q 'This will ask for your password' "$root/dist/libexec/waybar-updates-check" \
    && ok "the command is shown before the password prompt" \
    || bad "a click goes straight to a root password prompt"

echo
echo "== the power menu is named for what it does"
pm="$root/dist/libexec/power-menu.sh"
if grep -q "Suspend)" "$pm" && grep -q 'Suspend).*lock-session' "$pm"; then
    bad "a menu entry called Suspend only locks the session"
else
    ok "no entry promises a suspend it does not perform"
fi
grep -q "Lock)" "$pm" && ok "the lock entry exists" || bad "the lock action disappeared"

echo
echo "== the reload helper only talks to sockets the uid owns"
helper="$work/reload"
fixture="$work/run"; mkdir -p "$fixture/1000/hypr/sig"
sed -e "s|/run/user/\*|$fixture/*|" -e "s|\${run#/run/user/}|\${run#$fixture/}|" \
    "$root/dist/libexec/hypr-de-reload-sessions" > "$helper"
chmod +x "$helper"
python3 -c "
import socket, sys
s = socket.socket(socket.AF_UNIX); s.bind('$fixture/1000/hypr/sig/.socket.sock')
"
rbin="$work/rbin"; mkdir -p "$rbin"
printf '#!/bin/sh\necho \"%s\" > \"$STAT_OUT\"\nexit 0\n' "runuser-called" > "$rbin/runuser"
printf '#!/bin/sh\nexit 0\n' > "$rbin/pgrep"
printf '#!/bin/sh\necho notmyuser\n' > "$rbin/id"
printf '#!/bin/sh\necho 4242\n' > "$rbin/stat"
chmod +x "$rbin"/*
export STAT_OUT="$work/runuser.out"; : > "$STAT_OUT"
PATH="$rbin:$PATH" bash "$helper" >/dev/null 2>&1
if [ -s "$STAT_OUT" ]; then
    bad "ran as a user for a socket that uid does not own"
else
    ok "a socket owned by someone else is skipped"
fi
grep -q 'stat -c %u' "$root/dist/libexec/hypr-de-reload-sessions" \
    && ok "ownership is checked before acting" || bad "no ownership check"

if grep -qF "\${run#$fixture/}" "$helper"; then
    ok "the fixture rewrite took"
else
    bad "the fixture rewrite did not take; the reload cases pass vacuously"
fi

echo
echo "== the reload helper walks a bounded number of sockets per uid, each under a timeout"
max=$(sed -n 's/^MAX_SOCKETS=//p' "$root/dist/libexec/hypr-de-reload-sessions")
rm -rf "$fixture"
python3 -c '
import os, socket, sys
base, count = sys.argv[1], int(sys.argv[2])
for uid, n in (("1000", count + 1), ("1001", 1)):
    for i in range(n):
        d = os.path.join(base, uid, "hypr", "sig%d" % i)
        os.makedirs(d)
        socket.socket(socket.AF_UNIX).bind(os.path.join(d, ".socket.sock"))
' "$fixture" "${max:-0}"
fbin="$work/fbin"; mkdir -p "$fbin"
cat > "$fbin/timeout" <<'STUB'
#!/bin/sh
printf 'timeout %s\n' "$*" >> "$RELOAD_OUT"
while [ $# -gt 0 ]; do
    case "$1" in -k) shift 2 ;; -*|[0-9]*) shift ;; *) break ;; esac
done
exec "$@"
STUB
cat > "$fbin/runuser" <<'STUB'
#!/bin/sh
printf 'runuser %s\n' "$*" >> "$RELOAD_OUT"
exit 0
STUB
cat > "$fbin/stat" <<'STUB'
#!/bin/sh
for a in "$@"; do p=$a; done
p=${p#"$RELOAD_FIXTURE"/}
echo "${p%%/*}"
STUB
cat > "$fbin/id" <<'STUB'
#!/bin/sh
for a in "$@"; do u=$a; done
echo "user$u"
STUB
printf '#!/bin/sh\nexit 0\n' > "$fbin/pgrep"
chmod +x "$fbin"/*
export RELOAD_OUT="$work/reload.out" RELOAD_FIXTURE="$fixture"
socks=$(find "$fixture" -type s | wc -l)
if [[ -n "$max" && "$socks" -eq $((max + 2)) ]]; then
    ok "the fixture holds $((max + 1)) sockets for one uid and 1 for another"
else
    bad "no MAX_SOCKETS cap, or the flood fixture did not build; the cases below pass vacuously"
fi

: > "$RELOAD_OUT"
PATH="$fbin:$PATH" bash "$helper" >/dev/null 2>&1
flooded=$(grep -c "^runuser .*XDG_RUNTIME_DIR=$fixture/1000 " "$RELOAD_OUT")
other=$(grep -c "^runuser .*XDG_RUNTIME_DIR=$fixture/1001 " "$RELOAD_OUT")
if [[ "$flooded" -eq 0 ]]; then
    ok "a uid with more than $max sockets gets no reload at all"
else
    bad "a uid with more than $max sockets got $flooded reloads"
fi
if [[ "$other" -eq 1 ]]; then
    ok "a flooded uid does not stop another uid's reload"
else
    bad "the other uid got $other reloads, not 1"
fi

rm -rf "$fixture/1000/hypr/sig0"
: > "$RELOAD_OUT"
PATH="$fbin:$PATH" bash "$helper" >/dev/null 2>&1
flooded=$(grep -c "^runuser .*XDG_RUNTIME_DIR=$fixture/1000 " "$RELOAD_OUT")
calls=$(grep -c '^runuser ' "$RELOAD_OUT")
bounded=$(grep -cE '^timeout -k [0-9]+ [0-9]+ runuser ' "$RELOAD_OUT")
if [[ "$flooded" -eq "$max" ]]; then
    ok "a uid at the $max-socket cap gets every instance reloaded"
else
    bad "a uid at the $max-socket cap got $flooded reloads"
fi
if [[ "$calls" -gt 0 && "$bounded" -eq "$calls" ]]; then
    ok "every reload runs under timeout"
else
    bad "$calls reloads ran but only $bounded under timeout"
fi

mkdir -p "$fixture/linked"
mv "$fixture/1000/hypr/sig1" "$fixture/linked/sig1"
ln -s "$fixture/linked/sig1" "$fixture/1000/hypr/sig1"
: > "$RELOAD_OUT"
PATH="$fbin:$PATH" bash "$helper" >/dev/null 2>&1
calls=$(grep -c "^runuser .*XDG_RUNTIME_DIR=$fixture/1000 " "$RELOAD_OUT")
if [[ "$calls" -eq $((max - 1)) ]] \
    && ! grep -q 'SIGNATURE=sig1 ' "$RELOAD_OUT"; then
    ok "a symlinked instance directory is not followed"
else
    bad "a symlinked instance directory was followed"
fi
mv "$fixture/1000/hypr" "$fixture/linked/hypr"
ln -s "$fixture/linked/hypr" "$fixture/1000/hypr"
: > "$RELOAD_OUT"
PATH="$fbin:$PATH" bash "$helper" >/dev/null 2>&1
if grep -q "^runuser .*XDG_RUNTIME_DIR=$fixture/1000 " "$RELOAD_OUT"; then
    bad "a symlinked hypr directory was followed"
else
    ok "a symlinked hypr directory is not followed"
fi
rm "$fixture/1000/hypr"
mv "$fixture/linked/hypr" "$fixture/1000/hypr"

rm "$fbin/timeout"
printf '#!/bin/sh\ncase "$*" in *"/1000/"*) exec sleep 600 ;; esac\nexec /usr/bin/find "$@"\n' > "$fbin/find"
chmod +x "$fbin/find"
: > "$RELOAD_OUT"
SECONDS=0
out=$(PATH="$fbin:$PATH" bash "$helper" 2>&1)
if [[ "$SECONDS" -lt 60 && "$out" == *"could not list the Hyprland sockets of user1000"* ]] \
    && ! grep -q "XDG_RUNTIME_DIR=$fixture/1000 " "$RELOAD_OUT" \
    && grep -q "XDG_RUNTIME_DIR=$fixture/1001 " "$RELOAD_OUT"; then
    ok "a socket listing that never ends is cut off, and the next uid is still reloaded"
else
    bad "a socket listing that never ends took ${SECONDS}s, or stopped the next uid: $out"
fi

echo
[ "$fail" -eq 0 ] && { echo "privacy and privilege boundaries hold"; exit 0; }
exit 1
