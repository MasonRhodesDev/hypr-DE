#!/bin/bash
[ -e /run/tripwire/hits ] || { [ "${HYPR_DE_SEALED-}" = build-root ] && [ ! -e /run/systemd/private ]; } || exec "$(dirname -- "$0")/run" "$0"
set -euo pipefail
root=$(CDPATH='' cd -- "$(dirname -- "$0")/.." && pwd)

work=$(mktemp -d)
trap 'rm -rf "${work}"' EXIT
mkdir -p "${work}/tests" "${work}/bin"
cp "${root}/tests/run" "${root}/tests/tripwire" "${work}/tests/"

cat > "${work}/tests/planted.sh" <<'PLANTED'
#!/bin/sh
: > "$(dirname -- "$0")/ran"
PLANTED

cat > "${work}/bin/bwrap" <<'BWRAP'
#!/bin/sh
case " $* " in
    *" --help "*) echo "--tmp-overlay DEST" ;;
    *" --proc "*)
        [ -e "$(dirname -- "$0")/proc-refused" ] || exit 0
        echo "bwrap: Can't mount proc on /proc: Operation not permitted" >&2
        exit 1
        ;;
    *) ;;
esac
BWRAP
chmod +x "${work}/tests/planted.sh" "${work}/bin/bwrap"

expect() {
    local label=$1 status=$2 ran=$3 text=$4 got=0 output
    shift 4
    rm -f "${work}/tests/ran"
    output=$(env "PATH=${work}/bin:${PATH}" "$@" "${work}/tests/run" "${work}/tests/planted.sh" 2>&1) || got=$?
    if [[ "${got}" -ne "${status}" ]]; then
        printf 'FAIL %s: expected exit %s, got %s\n%s\n' "${label}" "${status}" "${got}" "${output}"
        exit 1
    fi
    if [[ "${ran}" = yes && ! -e "${work}/tests/ran" ]] || [[ "${ran}" = no && -e "${work}/tests/ran" ]]; then
        printf 'FAIL %s: expected the test to run: %s\n%s\n' "${label}" "${ran}" "${output}"
        exit 1
    fi
    if [[ "${output}" != *"${text}"* ]]; then
        printf 'FAIL %s: expected "%s" in\n%s\n' "${label}" "${text}" "${output}"
        exit 1
    fi
    printf 'ok   %s\n' "${label}"
}

: > "${work}/bin/proc-refused"
expect "a package build whose sandbox cannot mount /proc runs unsealed and says why" \
    0 yes "Can't mount proc on /proc" HYPR_DE_ALLOW_UNSEALED=1
expect "without the package build's permission the same sandbox failure refuses" \
    2 no "refusing to run tests" HYPR_DE_ALLOW_UNSEALED=0
expect "a session within reach refuses even with that permission" \
    2 no "WAYLAND_DISPLAY is present; refusing" HYPR_DE_ALLOW_UNSEALED=1 WAYLAND_DISPLAY=wayland-1

rm "${work}/bin/proc-refused"
expect "a sandbox that starts but whose tripwire stays silent refuses even with that permission" \
    2 no "did not fire" HYPR_DE_ALLOW_UNSEALED=1
