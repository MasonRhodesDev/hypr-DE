#!/bin/bash
[ -e /run/tripwire/hits ] || { [ "${HYPR_DE_SEALED-}" = build-root ] && [ ! -e /run/systemd/private ]; } || exec "$(dirname -- "$0")/run" "$0"
set -uo pipefail
root=$(CDPATH='' cd -- "$(dirname -- "$0")/.." && pwd)
work=$(mktemp -d); trap 'rm -rf "$work"' EXIT
fail=0
ok()  { printf 'ok   %s\n' "$*"; }
bad() { printf 'FAIL %s\n' "$*"; fail=1; }

echo "== the wallpaper unit does not read the environment"
unit="$root/dist/systemd/user/swaybg.service"
if grep -q '^ExecStart=@LIBEXECDIR@/swaybg-launch$' "$unit"; then
    ok "ExecStart is the launcher"
else
    grep -n ExecStart "$unit"
    bad "ExecStart must be the launcher, not a \${WALLPAPER_PATH} expansion"
fi
grep -v '^[[:space:]]*#' "$unit" | grep -q 'ConditionEnvironment\|WALLPAPER_PATH' \
    && bad "swaybg.service still consults the environment" \
    || ok "no ConditionEnvironment, no WALLPAPER_PATH"

echo
echo "== a screenshot does not overwrite the user's swappy config"
datadir="$work/datadir"; mkdir -p "$datadir/swappy"
cp "$root/dist/swappy/config" "$datadir/swappy/config"
block=$(sed -n '/^SWAPPY_CFG=/,/^fi$/p' "$root/dist/bin/hypr-de-snip" | sed "s|@DATADIR@|$datadir|g")
if [ -z "$block" ]; then
    bad "could not find the swappy seeding block -- the cases below cannot run"
    block='false'
fi

home1="$work/h1"; mkdir -p "$home1"
HOME="$home1" XDG_CONFIG_HOME="$home1/.config" bash -c "$block"
if [ -e "$home1/.config/swappy/config" ]; then
    ok "seeded a config when the user had none"
    cmp -s "$home1/.config/swappy/config" "$datadir/swappy/config" \
        && ok "seeded from the packaged copy (one source of truth)" \
        || bad "seeded content differs from the packaged config"
else
    bad "no config seeded"
fi

home2="$work/h2"; mkdir -p "$home2/.config/swappy"
printf '[Default]\nsave_dir=%s/Elsewhere\nline_size=1\n' "$home2" > "$home2/.config/swappy/config"
before=$(cat "$home2/.config/swappy/config")
HOME="$home2" XDG_CONFIG_HOME="$home2/.config" bash -c "$block"
if [ "$block" = false ]; then
    bad "no seeding block ran, so 'left it alone' proves nothing"
elif [ "$(cat "$home2/.config/swappy/config")" = "$before" ]; then
    ok "left an existing config alone"
else
    bad "CLOBBERED the user's swappy config"
fi

grep -qE 'cat > *~?.*swappy/config' "$root/dist/bin/hypr-de-snip" \
    && bad "still writes the swappy config unconditionally" \
    || ok "no unconditional write"

echo
echo "== the colorpicker module always emits valid JSON"
cp_home="$work/cp"; mkdir -p "$cp_home/.cache/colorpicker"
emit() { HOME="$cp_home" bash "$root/dist/libexec/waybar-colorpicker.sh" -j 2>/dev/null; }

printf '#ff0000\n#00ff00\n' > "$cp_home/.cache/colorpicker/colors"
out=$(emit)
if printf '%s' "$out" | jq -e . >/dev/null 2>&1; then ok "valid colors -> valid JSON"; else printf '%s\n' "$out"; bad "valid colors -> invalid JSON"; fi
printf '%s' "$out" | jq -r .tooltip | grep -q '#00ff00' && ok "lists the saved colors" || bad "colors missing from the tooltip"

printf '#ff0000\n<b>&"junk\n\n#zz\n' > "$cp_home/.cache/colorpicker/colors"
out=$(emit)
if printf '%s' "$out" | jq -e . >/dev/null 2>&1; then
    ok "malformed cache -> still valid JSON"
else
    printf '%s\n' "$out"
    bad "malformed cache -> invalid JSON (waybar drops the module)"
fi
if ! printf '%s' "$out" | jq -e . >/dev/null 2>&1; then
    bad "cannot check the tooltip: the JSON did not parse"
elif printf '%s' "$out" | jq -r .tooltip | grep -q 'junk'; then
    bad "a non-color line reached the tooltip"
else
    ok "non-color lines are dropped"
fi

: > "$cp_home/.cache/colorpicker/colors"
emit | jq -e . >/dev/null 2>&1 && ok "empty cache -> valid JSON" || bad "empty cache -> invalid JSON"

printf 'not-a-color\n' > "$cp_home/.cache/colorpicker/colors"
emit | jq -e . >/dev/null 2>&1 && ok "junk first line -> valid JSON" || bad "junk first line -> invalid JSON"

echo
echo "== the game focus service patches Steam's webhelper wrapper in one rename"
res=$(cd "$root" && WORK="$work" python3 - <<'PY'
import errno, importlib.util, os, subprocess, sys, time, types
work = os.environ["WORK"]
os.environ["XDG_RUNTIME_DIR"] = work
os.environ["HYPRLAND_INSTANCE_SIGNATURE"] = "test"
sys.modules["evdev"] = types.SimpleNamespace(ecodes=types.SimpleNamespace(BTN_MODE=316))
spec = importlib.util.spec_from_file_location("gf", "dist/gaming/bp-game-focus.py")
m = importlib.util.module_from_spec(spec)
spec.loader.exec_module(m)

def check(cond, what):
    print(("ok   " if cond else "FAIL ") + what)

steam = os.path.join(work, "steam")
os.makedirs(steam)
wrap = os.path.join(steam, "steamwebhelper_sniper_wrap.sh")
with open(wrap, "w") as f:
    f.write('#!/bin/sh\nexec ./steamwebhelper "$@"\n')
os.chmod(wrap, 0o755)
link = os.path.join(work, "wrap-link")
os.symlink(wrap, link)
m.WEBHELPER_WRAP = link
before = os.stat(wrap).st_ino
m.ensure_webhelper_patch()
after = os.stat(wrap)
with open(wrap) as f:
    patched = f.read()
check(patched == '#!/bin/sh\nexec ./steamwebhelper "$@" --disable-gpu-process-crash-limit\n', "the flag is added to the exec line")
check(after.st_ino != before, "the wrapper is replaced by a rename, not truncated in place")
check(after.st_mode & 0o7777 == 0o755, "the wrapper keeps its mode")
check(os.path.islink(link), "a symlinked wrapper stays a symlink")
check(os.listdir(steam) == ["steamwebhelper_sniper_wrap.sh"], "no temporary file is left behind")
m.ensure_webhelper_patch()
check(os.stat(wrap).st_ino == after.st_ino, "a patched wrapper is left alone")

def failing_fsync(_fd):
    raise OSError(errno.ENOSPC, "No space left on device")

def failing_unlink(_path):
    raise OSError(errno.EACCES, "Permission denied")

def temp_files():
    return [n for n in os.listdir(steam) if n.startswith(".steamwebhelper_sniper_wrap.sh.")]

original = '#!/bin/sh\nexec ./steamwebhelper "$@"\n'
with open(wrap, "w") as f:
    f.write(original)
before = os.stat(wrap).st_ino
real_fsync, real_unlink = os.fsync, os.unlink
os.fsync = failing_fsync
try:
    m.ensure_webhelper_patch()
finally:
    os.fsync = real_fsync
with open(wrap) as f:
    check(f.read() == original, "a failed write leaves the wrapper as it was")
check(os.stat(wrap).st_ino == before, "a failed write does not replace the wrapper")
check(temp_files() == [], "a failed write leaves no temporary file")

os.fsync, os.unlink = failing_fsync, failing_unlink
try:
    m.replace_file(wrap, "x", 0o755)
    raised = None
except OSError as e:
    raised = e.errno
finally:
    os.fsync, os.unlink = real_fsync, real_unlink
check(raised == errno.ENOSPC, "a failed cleanup does not hide the write's error")
for name in temp_files():
    os.unlink(os.path.join(steam, name))

def sleeper(*argv):
    process = subprocess.Popen([sys.executable, "-c", "import time; time.sleep(30)", *argv])
    deadline = time.monotonic() + 30
    while time.monotonic() < deadline:
        with open(f"/proc/{process.pid}/cmdline", "rb") as cmdline:
            if argv[-1].encode() in cmdline.read().split(b"\0"):
                return process
        time.sleep(0.01)
    process.kill()
    raise RuntimeError(f"the command line of {argv} never appeared")

launched, mentioned = sleeper("SteamLaunch", "AppId=1"), sleeper("--title=SteamLaunch")
try:
    check(m.under_steam_launch(launched.pid), "a process with SteamLaunch as an argument is under Steam")
    check(not m.under_steam_launch(mentioned.pid), "SteamLaunch inside another argument is not")
finally:
    launched.kill()
    mentioned.kill()
print("checked webhelper and classifier")
PY
)
printf '%s\n' "$res"
case "$res" in
    *FAIL*) fail=1 ;;
    *"checked webhelper and classifier") ;;
    *) bad "the game focus checks did not finish" ;;
esac

echo
[ "$fail" -eq 0 ] && { echo "user config is safe"; exit 0; }
exit 1
