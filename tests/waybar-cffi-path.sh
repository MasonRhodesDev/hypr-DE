#!/bin/bash
[ -e /run/tripwire/hits ] || { [ "${HYPR_DE_SEALED-}" = build-root ] && [ ! -e /run/systemd/private ]; } || exec "$(dirname -- "$0")/run" "$0"
set -uo pipefail
root=$(CDPATH='' cd -- "$(dirname -- "$0")/.." && pwd)
fail=0
ok()  { printf 'ok   %s\n' "$*"; }
bad() { printf 'FAIL %s\n' "$*"; fail=1; }
same() { if [[ "$2" = "$3" ]]; then ok "$1 $3"; else bad "$1 ${2:-nothing}, not $3"; fi; }

module=waybar/workspace_buttons.so
fedora=/usr/lib64/$module
arch=/usr/lib/$module

rpm=$(sed -n 's/^WAYBAR_CFFI=\([^ ]*\).*/\1/p' "$root/packaging/hypr-de.spec")
case $rpm in
    *%\{_libdir\}* | *%\{_lib\}* | *%_libdir* | *%_lib/*)
        bad "hypr-de's RPM has no architecture, so $rpm expands to /usr/lib and misses the module in /usr/lib64" ;;
    '') bad "hypr-de's RPM does not say where the waybar module is"; exit 1 ;;
    *)  ok "hypr-de's RPM names the waybar module by a path that does not depend on its build architecture" ;;
esac
pkgbuild=$(sed -n 's/^ *WAYBAR_CFFI=\([^ ]*\).*/\1/p' "$root/packaging/PKGBUILD")
source_install=$(sed -n 's/^WAYBAR_CFFI="[$]{WAYBAR_CFFI:-\([^}]*\)}"$/\1/p' "$root/packaging/paths.conf")
same "hypr-de's RPM names the module, where waybar-workspace-buttons installs it on 64-bit Fedora, at" \
    "${rpm/\%\{_prefix\}//usr}" "$fedora"
same "hypr-de's Arch package names it, where Arch's libdir puts it, at" "$pkgbuild" "$arch"
same "an install from source names it at" "$source_install" "$fedora"

stage=$(mktemp -d)
trap 'rm -rf "$stage"' EXIT
mkdir -p "$stage/waybar"
cp "$root/dist/waybar/config.jsonc" "$stage/waybar/"
for want in "$fedora" "$arch"; do
    if WAYBAR_CFFI=$want "$root/packaging/substitute.sh" "$stage" >/dev/null \
        && grep -qF "\"module_path\": \"$want\"" "$stage/waybar/config.jsonc"; then
        ok "the waybar config loads the module from $want when the package names it there"
    else
        bad "the waybar config does not load the module from $want"
    fi
    cp "$root/dist/waybar/config.jsonc" "$stage/waybar/"
done

exit "$fail"
