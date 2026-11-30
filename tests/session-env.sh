#!/bin/bash
[ -e /run/tripwire/hits ] || { [ "${HYPR_DE_SEALED-}" = build-root ] && [ ! -e /run/systemd/private ]; } || exec "$(dirname -- "$0")/run" "$0"
set -uo pipefail
root=$(CDPATH='' cd -- "$(dirname -- "$0")/.." && pwd)
fail=0
ok()  { printf 'ok   %s\n' "$*"; }
bad() { printf 'FAIL %s\n' "$*"; fail=1; }
check() {
    if [[ "$1" == "$2" ]]; then ok "$3"; else bad "$4 (got '$1')"; fi
}

echo "== uwsm's settle pause stays off the Hyprland login"
envh="$root/dist/uwsm/env-hyprland"
lines=$(grep -E '^export UWSM_WAIT_VARNAMES_SETTLETIME=' "$envh")
count=$(grep -c . <<<"${lines}")
check "${count}" 1 "env-hyprland sets UWSM_WAIT_VARNAMES_SETTLETIME once" \
    "env-hyprland must set UWSM_WAIT_VARNAMES_SETTLETIME exactly once"
report="printf %s \"\${UWSM_WAIT_VARNAMES_SETTLETIME}\""
fresh=$(env -i sh -c "${lines}; ${report}")
check "${fresh}" 0 "a Hyprland session waits 0 s after its variables appear" \
    "env-hyprland leaves uwsm's settle above 0"
preset=$(env -i UWSM_WAIT_VARNAMES_SETTLETIME=0.5 sh -c "${lines}; ${report}")
check "${preset}" 0.5 "a settle already in the environment wins" \
    "env-hyprland overrides a settle the user already set"
common=$(grep -c UWSM_WAIT_VARNAMES_SETTLETIME "$root/dist/uwsm/env")
check "${common}" 0 "other compositors keep uwsm's settle" \
    "the common uwsm env sets the settle for every compositor, not only Hyprland"

echo
echo "== the session's variables arrive with the ones uwsm waits for"
exports=$(grep -E '^\s*hl\.exec_cmd\("dbus-update-activation-environment --systemd ' "$root/dist/hypr/main.lua")
together=$(grep -w WAYLAND_DISPLAY <<<"${exports}" | grep -w HYPRLAND_INSTANCE_SIGNATURE | grep -w XDG_CURRENT_DESKTOP |
    grep -w XDG_SESSION_TYPE | grep -w XDG_SESSION_ID | grep -cw XDG_SESSION_DESKTOP)
check "$(( together > 0 ))" 1 "one export carries every session variable uwsm hands on" \
    "main.lua exports the session's variables in separate calls, so with no settle one can land after uwsm stops waiting"

echo
echo "== the compositor never sees a parent Wayland display"
wm="$root/dist/systemd/user/wayland-wm@.service.d"
unset_in_service=$(awk '
    /^\[/ { section = $0; next }
    section == "[Service]" && /^UnsetEnvironment=/ {
        sub(/^UnsetEnvironment=/, "")
        for (i = 1; i <= NF; i++) if ($i == "WAYLAND_DISPLAY") found = 1
    }
    END { print found + 0 }
' "$wm"/*.conf)
check "${unset_in_service}" 1 "wayland-wm@ unsets WAYLAND_DISPLAY before Hyprland starts" \
    "no wayland-wm@ drop-in has UnsetEnvironment=WAYLAND_DISPLAY in [Service], so aquamarine can nest inside a parent compositor"
reset=$(awk '/^(Environment|EnvironmentFile|PassEnvironment)=.*WAYLAND_DISPLAY/ { n++ } END { print n + 0 }' "$wm"/*.conf)
check "${reset}" 0 "no wayland-wm@ drop-in sets WAYLAND_DISPLAY back" \
    "a wayland-wm@ drop-in hands WAYLAND_DISPLAY to the compositor"
preload=$(awk '/^[[:space:]]*(export[[:space:]]+)?WAYLAND_DISPLAY=/ { n++ } END { print n + 0 }' "$root"/dist/uwsm/env*)
check "${preload}" 0 "uwsm's env preload does not export WAYLAND_DISPLAY" \
    "a uwsm env file exports WAYLAND_DISPLAY into the compositor's environment"

exit "$fail"
