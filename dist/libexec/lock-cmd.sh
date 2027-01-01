#!/bin/sh
# Every locker, wrapper and probe below resolves from root-owned directories, so nothing in the
# session's environment can choose what claims a crashed lock screen.
PATH=/usr/local/bin:/usr/bin:/bin; export PATH
set -u

LOCK_CONF=/etc/hypr-de/lock.conf
FAILSAFE=terminate
FALLBACKS='swaylock -f|gtklock -d|hyprlock &'
VERIFY_TRIES=20
IDLE_WARNING=10
JOURNAL_SOCKET=/run/systemd/journal/stdout
LOCKERS='vigil-lock swaylock gtklock hyprlock waylock'
LOCK_TIMEOUT=10
FALLBACK_WAIT=30
RESPAWN_MAX=3
RESPAWN_WINDOW=30
WATCH=1
WATCH_INTERVAL=1
COMPOSITOR_TRIES=3
PGREP_TIMEOUT=2
PGREP_RETRY_TIMEOUT=5
RELAUNCH_WAIT=30
CRASHED_EXIT_WAIT=60
FOLLOWED_CRASHES_MAX=3

runtime_dir=${XDG_RUNTIME_DIR:-/run/user/$(id -u)}
fail_marker="$runtime_dir/hypr-de-lock-failed"
fallback_lock_file="$runtime_dir/hypr-de-lock.lock"
respawn_log="$runtime_dir/hypr-de-lock-respawns"
display_key=$(printf '%s' "${WAYLAND_DISPLAY:-}" | tr -c 'A-Za-z0-9._-' '_')
watch_lock_file="$runtime_dir/hypr-de-lock-watch-$display_key.lock"
restore_allowed_file="$runtime_dir/hypr-de-lock-restore-$display_key"
not_relaunched=
followed_crashes=0
crash_limit_reached=0
crashed_at_entry=0
started_locker=0
locker_gone=0
fallback_lock_state=none
pgrep_timeout=$PGREP_TIMEOUT

journal_ok() { [ -S "$JOURNAL_SOCKET" ] && command -v systemd-cat >/dev/null 2>&1; }

# Hyprland points a bind's stderr at /dev/null; a service's already reaches the journal.
log_to_journal=0
if journal_ok && [ "$(stat -L -c '%d:%i' "/proc/$$/fd/2" 2>/dev/null)" != "${JOURNAL_STREAM:-}" ]; then
    log_to_journal=1
fi

log() {
    printf 'hypr-de lock: %s\n' "$*" >&2
    [ "$log_to_journal" = 1 ] || return 0
    printf '%s\n' "$*" | systemd-cat -t hypr-de-lock -p warning >/dev/null 2>&1 || true
}

release_idle_inhibitor() {
    command -v logind-idle-control >/dev/null 2>&1 || return 0
    release_error=$(timeout 2 logind-idle-control disable 2>&1 >/dev/null) && return 0
    release_status=$?
    case $release_error in
        *'daemon is not running'*) return 0 ;;
        *) ;;
    esac
    [ "$release_status" -ne 124 ] || release_error="no answer within 2s"
    release_error=$(printf '%s' "${release_error:-exit $release_status}" | tr -s '\n' ' ')
    log "could not release the idle inhibitor ($release_error); after an unlock the session may not lock on idle"
    return 0
}

hyprland_dead() {
    ! grep -q '^CoreDumping:[[:space:]]*0$' "/proc/$1/status" 2>/dev/null
}

# Hyprland removes its instance's hyprland.lock when it exits and leaves a dead pid there when it
# crashes.
compositor_gone() {
    [ -n "${HYPRLAND_INSTANCE_SIGNATURE:-}" ] || return 1
    hypr_pid=$(sed -n 1p "$runtime_dir/hypr/$HYPRLAND_INSTANCE_SIGNATURE/hyprland.lock" 2>/dev/null)
    case $hypr_pid in ''|*[!0-9]*) return 0 ;; esac
    hyprland_dead "$hypr_pid"
}

compositor_crashed() {
    [ -s "$runtime_dir/hypr/$1/hyprland.lock" ] || return 1
    crashed_pid=$(sed -n 1p "$runtime_dir/hypr/$1/hyprland.lock" 2>/dev/null)
    hyprland_dead "${crashed_pid:-none}"
}

relaunched_instance() {
    relaunched=
    own_uid=$(id -u)
    for instance_lock in "$runtime_dir"/hypr/*/hyprland.lock; do
        [ -f "$instance_lock" ] || continue
        candidate=${instance_lock%/hyprland.lock}
        candidate=${candidate##*/}
        [ "$candidate" != "${HYPRLAND_INSTANCE_SIGNATURE:-}" ] || continue
        candidate_pid=$(sed -n 1p "$instance_lock" 2>/dev/null)
        candidate_display=$(sed -n 2p "$instance_lock" 2>/dev/null)
        case $candidate_pid in ''|*[!0-9]*) continue ;; *) ;; esac
        if hyprland_dead "$candidate_pid" || [ "$candidate_display" != "${WAYLAND_DISPLAY:-}" ]; then
            continue
        fi
        candidate_uid=$(sed -n 's/^Uid:[[:space:]]*\([0-9]*\).*/\1/p' "/proc/$candidate_pid/status" 2>/dev/null) || continue
        [ "$candidate_uid" = "$own_uid" ] || continue
        candidate_comm=$(cat "/proc/$candidate_pid/comm" 2>/dev/null) || continue
        [ "$candidate_comm" = Hyprland ] || continue
        [ -S "$runtime_dir/hypr/$candidate/.socket.sock" ] || continue
        [ -z "$relaunched" ] || return 1
        relaunched=$candidate
    done
    [ -n "$relaunched" ]
}

follow_relaunched_hyprland() {
    [ "$not_relaunched" != "$HYPRLAND_INSTANCE_SIGNATURE" ] || return 1
    if [ "$followed_crashes" -ge "$FOLLOWED_CRASHES_MAX" ]; then
        [ "$crash_limit_reached" = 1 ] || log "Hyprland crashed again after this run followed $followed_crashes crashes; not following it any further"
        crash_limit_reached=1
        crashed_at_entry=2
        return 1
    fi
    at_now=$(now)
    give_up_at=$((at_now + RELAUNCH_WAIT))
    exit_by=$((at_now + CRASHED_EXIT_WAIT))
    wait_logged=0
    until relaunched_instance; do
        at_now=$(now)
        if ! compositor_crashed "$HYPRLAND_INSTANCE_SIGNATURE" || [ "$at_now" -ge "$give_up_at" ]; then
            not_relaunched=$HYPRLAND_INSTANCE_SIGNATURE
            return 1
        fi
        if [ "$wait_logged" = 0 ]; then
            log "Hyprland instance $HYPRLAND_INSTANCE_SIGNATURE crashed; waiting for it to come back"
            wait_logged=1
        fi
        if [ -d "/proc/$crashed_pid" ] && [ "$at_now" -lt "$exit_by" ]; then
            give_up_at=$((at_now + RELAUNCH_WAIT))
        fi
        sleep 0.2
    done
    log "Hyprland runs again on $WAYLAND_DISPLAY as instance $relaunched; asking it instead"
    HYPRLAND_INSTANCE_SIGNATURE=$relaunched
    followed_crashes=$((followed_crashes + 1))
}

# Returns 0 when the compositor answers locked, 1 when it answers unlocked or is gone, and 2 when a
# live compositor gives no answer, which no caller may read as unlocked: a slow compositor is
# likeliest just as a locker dies.
compositor_locked() {
    asks=$COMPOSITOR_TRIES
    instance_gone=0
    while :; do
        case $(timeout 2 hyprctl locked 2>/dev/null) in
            true) return 0 ;;
            false) return 1 ;;
        esac
        if compositor_gone; then
            instance_gone=1
            if follow_relaunched_hyprland; then
                asks=$COMPOSITOR_TRIES
                continue
            fi
            [ "$crash_limit_reached" = 0 ] || return 2
            log "Hyprland instance $HYPRLAND_INSTANCE_SIGNATURE is gone, so there is no lock to hold"
            return 1
        fi
        asks=$((asks - 1))
        [ "$asks" -gt 0 ] || break
        sleep 1
    done
    log "hyprctl locked gave no answer in $COMPOSITOR_TRIES tries"
    return 2
}

locker_names() {
    names=$LOCKERS
    saved_ifs=$IFS
    IFS='|'
    for entry in $FALLBACKS; do
        IFS=$saved_ifs
        # shellcheck disable=SC2086  # deliberate: entry is a command line
        set -- ${entry%&}
        [ "$#" -gt 0 ] && names="$names ${1##*/}"
    done
    IFS=$saved_ifs
    # shellcheck disable=SC2086  # deliberate: one name per word
    printf '%s\n' $names | cut -c1-15 | sort -u | paste -sd'|'
}

# pgrep lists zombies, and a zombie's environ is unreadable, so without this a dead locker that
# nothing reaped yet reads as a live one that cannot be probed.
zombie() {
    case $(sed -n 's/^State:[[:space:]]*\([A-Z]\).*/\1/p' "/proc/$1/status" 2>/dev/null) in
        Z|X) return 0 ;;
    esac
    return 1
}

# Sets lockers to each live locker of this user on this Wayland display, so a lock held by another
# session's locker never counts. Only a clean "no such process" means dead: the compositor is locked
# either way, so a probe that cannot tell gives "?" rather than send a healthy lock to the failsafe or
# a respawn.
pgrep_failing=0
live_lockers() {
    lockers=
    pids=$(timeout "$pgrep_timeout" pgrep -u "$(id -u)" -x "$(locker_names)" 2>/dev/null)
    case $? in
        0|1)
            [ "$pgrep_failing" = 0 ] || log "can list screen lockers again"
            pgrep_failing=0
            ;;
        *)
            [ "$pgrep_failing" = 1 ] || log "cannot list screen lockers; assuming one is alive"
            pgrep_failing=1
            lockers='?'
            return 0
            ;;
    esac
    for pid in $pids; do
        zombie "$pid" && continue
        if [ -z "${WAYLAND_DISPLAY:-}" ]; then
            lockers="$lockers $pid"
            continue
        fi
        if ! environ=$(tr '\0' '\n' < "/proc/$pid/environ" 2>/dev/null); then
            [ -d "/proc/$pid" ] && lockers="$lockers $pid"
            continue
        fi
        printf '%s\n' "$environ" | grep -qxF "WAYLAND_DISPLAY=$WAYLAND_DISPLAY" && lockers="$lockers $pid"
    done
    return 0
}

relist_lockers() {
    log "hyprctl gives no answer and pgrep could not list screen lockers; asking pgrep again with more time"
    pgrep_timeout=$PGREP_RETRY_TIMEOUT
    live_lockers
    pgrep_timeout=$PGREP_TIMEOUT
}

locker_alive() {
    live_lockers
    [ -n "$lockers" ]
}

only_vigil_lock() {
    [ "$lockers" != '?' ] || return 1
    for pid in $lockers; do
        comm=$(cat "/proc/$pid/comm" 2>/dev/null) || return 1
        [ "$comm" = vigil-lock ] || return 1
    done
    return 0
}

# Hyprland keeps a session locked after its locker dies, so a locked compositor alone proves nothing.
# In a run that began on that crashed screen, a locker that was just denied can still be alive, so only
# a locker's own success counts there.
lock_held() {
    [ "$crashed_at_entry" = 0 ] && locker_alive && compositor_locked
}

locked_hint() {
    hint=$(exec loginctl show-session "${XDG_SESSION_ID:-auto}" -p LockedHint --value 2>/dev/null)
    [ "$hint" = yes ]
}

load_policy() {
    [ -f "$LOCK_CONF" ] || return 0
    owner=$(stat -c '%u' "$LOCK_CONF" 2>/dev/null || echo 1)
    perms=$(stat -c '%a' "$LOCK_CONF" 2>/dev/null || echo 777)
    case "$owner:$perms" in
        0:[0-7][024][024]) ;;
        *)
            log "ignoring $LOCK_CONF: it must be owned by root and not writable by anyone else"
            return 0
            ;;
    esac
    while IFS='=' read -r key value; do
        key=$(printf '%s' "$key" | tr -d '[:space:]')
        value=$(printf '%s' "$value" | sed 's/^[[:space:]]*//; s/[[:space:]]*$//')
        case "$key" in
            ''|\#*) continue ;;
            failsafe)     case "$value" in terminate|warn|none) FAILSAFE=$value ;; esac ;;
            fallbacks)    FALLBACKS=$value ;;
            verify_tries) case "$value" in ''|*[!0-9]*) ;; *) VERIFY_TRIES=$value ;; esac ;;
            idle_warning)
                case "$value" in
                    [0-9]|[1-5][0-9]|60) IDLE_WARNING=$value ;;
                    *) log "ignoring idle_warning=$value in $LOCK_CONF: not a whole number of seconds from 0 to 60" ;;
                esac
                ;;
        esac
    done < "$LOCK_CONF"
}

# Seconds since boot: the respawn budget and the deadlines must not move when the wall clock steps.
now() {
    read -r up _ < /proc/uptime
    echo "${up%.*}"
}

locked_within() {
    tries=$VERIFY_TRIES
    give_up=$(( $(now) + 3 ))
    while [ "$tries" -gt 0 ] && [ "$(now)" -lt "$give_up" ]; do
        lock_held && return 0
        tries=$((tries - 1))
        if [ "$tries" -gt 0 ]; then sleep 0.1; fi
    done
    return 1
}

# vigil-lock --wait returns once the lock is up; its locker daemon has its own session, so the
# timeout ends only the wait, never the lock.
lock() {
    started_locker=1
    bound=$1
    shift
    wrapped=0
    if journal_ok; then
        set -- systemd-cat -t vigil-lock vigil-lock "$@"
        wrapped=1
    else
        set -- vigil-lock "$@"
    fi
    if command -v systemd-run >/dev/null 2>&1 \
        && systemd-run --user --scope --quiet --collect true >/dev/null 2>&1
    then
        timeout -k 2 "$bound" systemd-run --user --scope --quiet --collect -- "$@" 8>&- 9>&-
        status=$?
        wrapped=1
    else
        timeout -k 2 "$bound" "$@" 8>&- 9>&-
        status=$?
    fi
    [ "$status" -eq 124 ] && log "vigil-lock did not confirm the lock within ${bound}s"
    if [ "$wrapped" = 1 ] && [ "$status" -ne 0 ] && [ "$status" -ne 3 ] && ! locked_hint; then
        [ "$1" = systemd-cat ] && shift 3
        log "locker exited $status; retrying it bare, outside the transient scope and the journal"
        timeout -k 2 "$bound" "$@" 8>&- 9>&-
        status=$?
    fi
    return "$status"
}

bounded() {
    bounded_name=$1
    shift
    "$@" 8>&- 9>&- &
    bounded_pid=$!
    polls=$((LOCK_TIMEOUT * 5))
    while kill -0 "$bounded_pid" 2>/dev/null && ! zombie "$bounded_pid" && [ "$polls" -gt 0 ]; do
        sleep 0.2
        polls=$((polls - 1))
    done
    if kill -0 "$bounded_pid" 2>/dev/null && ! zombie "$bounded_pid"; then
        log "$bounded_name did not return within ${LOCK_TIMEOUT}s; leaving it running"
        return 124
    fi
    wait "$bounded_pid"
}

fallback_lock() {
    saved_ifs=$IFS
    IFS='|'
    for entry in $FALLBACKS; do
        IFS=$saved_ifs
        case "$entry" in
            *'&')
                # shellcheck disable=SC2086  # deliberate: entry is a command line
                set -- ${entry%&}
                [ "$#" -gt 0 ] && command -v "$1" >/dev/null 2>&1 || continue
                started_locker=1
                if journal_ok; then
                    systemd-cat -t "$1" "$@" 8>&- 9>&- &
                else
                    "$@" >/dev/null 2>&1 8>&- 9>&- &
                fi
                pid=$!
                sleep 1
                if [ "$crashed_at_entry" != 0 ]; then
                    log "$1 started, but on a crashed lock screen a running locker proves nothing"
                elif kill -0 "$pid" 2>/dev/null; then
                    log "locked with $1 (fallback)"
                    return 0
                fi
                lock_held && return 0
                ;;
            *)
                # shellcheck disable=SC2086  # deliberate: entry is a command line
                set -- $entry
                [ "$#" -gt 0 ] && command -v "$1" >/dev/null 2>&1 || continue
                started_locker=1
                fallback_status=1
                if journal_ok; then
                    bounded "$1" systemd-cat -t "$1" "$@"
                    fallback_status=$?
                fi
                if [ "$fallback_status" -ne 0 ] && [ "$fallback_status" -ne 124 ]; then
                    bounded "$1" "$@"
                    fallback_status=$?
                fi
                if [ "$fallback_status" -eq 0 ]; then
                    log "locked with $1 (fallback)"
                    return 0
                fi
                lock_held && return 0
                ;;
        esac
    done
    IFS=$saved_ifs
    return 1
}

# A failed redirection on a special builtin such as ":" ends a POSIX shell, so every probe that
# may fail to open its file runs in a subshell.
fail_closed() {
    ( : > "$fail_marker" ) 2>/dev/null || log "cannot write $fail_marker"
    case "$FAILSAFE:$crashed_at_entry" in
        warn:1|none:1)
            log "the lock screen crashed and no locker could take over; $LOCK_CONF sets failsafe=$FAILSAFE, so the session stays up, locked, with nothing to unlock it"
            timeout 5 notify-send -u critical -a hypr-de "Lock screen crashed" \
                "The session is still locked but nothing can unlock it. Switch to a TTY (Ctrl+Alt+F2) to recover." >/dev/null 2>&1 || true
            ;;
        warn:2|none:2)
            log "no locker could take over and hyprctl gives no answer, so the session may be locked with nothing to unlock it, or unlocked; $LOCK_CONF sets failsafe=$FAILSAFE, so the session stays up"
            timeout 5 notify-send -u critical -a hypr-de "Screen lock failed" \
                "No screen locker could start and the compositor does not answer. The session may be unlocked, or locked with nothing to unlock it. Switch to a TTY (Ctrl+Alt+F2) to recover." >/dev/null 2>&1 || true
            ;;
        warn:*|none:*)
            log "no locker succeeded; $LOCK_CONF sets failsafe=$FAILSAFE, so the session stays up and UNLOCKED. Outputs are kept lit so it cannot pass for a locked screen."
            timeout 5 notify-send -u critical -a hypr-de "Screen NOT locked" \
                "No screen locker could start. This session is unlocked." >/dev/null 2>&1 || true
            ;;
        *)
            log "no locker succeeded; terminating the session rather than leaving it exposed or stuck (an operator can set failsafe=warn in $LOCK_CONF to keep it)"
            sid=${XDG_SESSION_ID:-}
            [ -n "$sid" ] || sid=$(exec loginctl show-session "${XDG_SESSION_ID:-auto}" -p Id --value 2>/dev/null)
            if [ -n "$sid" ]; then
                loginctl terminate-session "$sid"
            else
                loginctl terminate-user "$(id -u)"
            fi
            ;;
    esac
}

fallback_or_fail_closed() {
    if lock_held; then
        log "another lock attempt locked the session meanwhile"
        return 0
    fi
    fallback_lock && return 0
    if lock_held; then
        log "another lock attempt locked the session meanwhile"
        return 0
    fi
    fail_closed
    return 1
}

# Only one run at a time may fall back or respawn: a second fallback locker is refused while the first
# holds the lock, and that refusal must not reach the failsafe. vigil-lock serialises itself, so this
# lock covers only the fallbacks, the respawn and the failsafe, and a Super+L never waits behind an
# idle warning.
serialised() {
    if command -v flock >/dev/null 2>&1 && ( : >> "$fallback_lock_file" ) 2>/dev/null; then
        {
            if flock -w "$FALLBACK_WAIT" 9; then
                fallback_lock_state=held
            else
                fallback_lock_state=busy
                log "another lock attempt held $fallback_lock_file for ${FALLBACK_WAIT}s; not waiting for it any longer"
            fi
            "$@" 9>&-
        } 9>> "$fallback_lock_file"
    else
        log "cannot take $fallback_lock_file; going ahead without serialising"
        "$@"
    fi
}

report_unproven_crash() {
    log "the session is locked and its lock screen was gone earlier in this run, but pgrep does not confirm that now; leaving the session locked"
    timeout 5 notify-send -u critical -a hypr-de "Lock screen may have crashed" \
        "The session is still locked. If nothing can unlock it, switch to a TTY (Ctrl+Alt+F2) to recover." >/dev/null 2>&1 || true
}

settled_after_no_answer() {
    [ "$crashed_at_entry" = 2 ] || return 1
    compositor_locked
    case $? in
        0)
            if { [ "$started_locker" = 0 ] || [ "${1:-}" = crash_unproven ]; } && locker_alive; then
                if [ "${1:-}" = crash_unproven ] || { [ "$lockers" = '?' ] && [ "$locker_gone" = 1 ]; }; then
                    [ "${1:-}" != before_fallback ] || return 3
                    report_unproven_crash
                    return 0
                fi
                log "hyprctl now answers that the session is locked, and pgrep does not show that its locker is gone; leaving the lock alone"
                return 0
            fi
            crashed_at_entry=1
            return 1
            ;;
        1) crashed_at_entry=0; return 2 ;;
        *) return 1 ;;
    esac
}

ask_restore_setting() {
    restore_asks=$1
    while :; do
        restore_answer=$(timeout 2 hyprctl getoption misc:allow_session_lock_restore 2>/dev/null)
        case $restore_answer in
            'int: 1'*|'bool: true'*|'bool: 1'*) restore_setting=on; return 0 ;;
            'int: 0'*|'bool: false'*|'bool: 0'*)
                restore_setting=off
                case $restore_answer in *'set: false'*) restore_setting=defaulted ;; *) ;; esac
                return 0
                ;;
            *) ;;
        esac
        restore_asks=$((restore_asks - 1))
        [ "$restore_asks" -gt 0 ] || return 1
        sleep 1
    done
}

record_restore_setting() {
    ask_restore_setting 1 || return 1
    if [ "$restore_setting" = on ]; then
        ( printf '%s\n' "${HYPRLAND_INSTANCE_SIGNATURE:-}" > "$restore_allowed_file" ) 2>/dev/null \
            || log "cannot write $restore_allowed_file; if Hyprland crashes, no locker can take over the lock"
    else
        rm -f "$restore_allowed_file" 2>/dev/null
    fi
    return 0
}

restored_before_crash() {
    allowed_instance=$(sed -n 1p "$restore_allowed_file" 2>/dev/null)
    [ -n "$allowed_instance" ] || return 1
    compositor_crashed "$allowed_instance"
}

restore_forbidden() {
    restore_tries=1
    [ "$compositor" -ne 0 ] || restore_tries=$COMPOSITOR_TRIES
    ask_restore_setting "$restore_tries" || return 1
    [ "$restore_setting" != on ] || return 1
    [ "$restore_setting" = defaulted ] && restored_before_crash || return 0
    log "Hyprland crashed and came back without the config that lets a new locker take over; turning misc:allow_session_lock_restore on again"
    timeout 2 hyprctl eval 'hl.config({ misc = { allow_session_lock_restore = true } })' >/dev/null 2>&1
    return 1
}

give_up_without_restore() {
    settled_after_no_answer
    settled=$?
    [ "$settled" -eq 1 ] || return "$settled"
    log "misc:allow_session_lock_restore is off in the Hyprland config, so no locker can take over the crashed lock screen"
    fail_closed
    return 1
}

# Counts every respawn, failed or not, across runs, so a locker that keeps crashing reaches the
# failsafe instead of looping. A stamp later than now is not this boot's (an older version wrote the
# wall clock), so it is dropped.
claim_respawn() {
    at_now=$(now)
    kept=
    if [ -f "$respawn_log" ]; then
        while read -r at; do
            case $at in ''|*[!0-9]*) continue ;; esac
            [ "$at" -le "$at_now" ] && [ "$at" -gt $((at_now - RESPAWN_WINDOW)) ] && kept="$kept$at
"
        done < "$respawn_log"
    fi
    attempt=$(( $(printf '%s' "$kept" | grep -c .) + 1 ))
    [ "$attempt" -le "$RESPAWN_MAX" ] || return 1
    printf '%s%s\n' "$kept" "$at_now" > "$respawn_log" 2>/dev/null || \
        log "cannot record the respawn in $respawn_log"
    return 0
}

# With misc:allow_session_lock_restore on, Hyprland hands a crashed lock screen to the next locker.
# It also hands a healthy one to a newcomer, so this respawns only once no locker is left, and only
# the pinned vigil-lock, then the root-configured fallbacks, may claim it.
# The respawn never opens a grace window: lock.grace_secs lets any input unlock, and a crash must not
# hand that to whoever is at the keyboard.
# Returns 0 when a locker holds the lock, 1 after the failsafe, 2 when the compositor is not locked.
recover_crashed_lock() {
    started_locker=0
    locker_gone=0
    compositor_locked
    compositor=$?
    if [ "$compositor" -eq 0 ] && locker_alive; then
        log "another lock attempt restored the lock meanwhile"
        return 0
    fi
    case $compositor in
        0)
            log "the compositor is locked but no locker is alive: the lock screen crashed"
            crashed_at_entry=1
            ;;
        1) crashed_at_entry=0; return 2 ;;
        *)
            log "no live locker was found and the compositor gives no answer; recovering as if the lock screen crashed"
            crashed_at_entry=2
            live_lockers
            [ -n "$lockers" ] || [ "$fallback_lock_state" != held ] || locker_gone=1
            ;;
    esac
    if restore_forbidden; then
        give_up_without_restore
        return
    fi
    deadline=$(( $(now) + RESPAWN_WINDOW ))
    while claim_respawn; do
        left=$(( deadline - $(now) ))
        [ "$left" -ge 1 ] || break
        [ "$left" -lt "$LOCK_TIMEOUT" ] || left=$LOCK_TIMEOUT
        log "respawning vigil-lock to take over the crashed lock screen (attempt $attempt of $RESPAWN_MAX in ${RESPAWN_WINDOW}s)"
        if lock "$left" --wait --no-warn --grace 0; then
            log "vigil-lock took over the crashed lock screen"
            rm -f "$fail_marker" 2>/dev/null || true
            return 0
        fi
        log "the respawned vigil-lock exited $status without taking the lock"
        if compositor_gone && follow_relaunched_hyprland; then
            recover_crashed_lock
            return
        fi
        [ "$crash_limit_reached" = 0 ] || break
        if restore_forbidden; then
            give_up_without_restore
            return
        fi
    done
    if [ "$started_locker" = 1 ]; then
        log "vigil-lock could not take over the crashed lock screen within $RESPAWN_MAX attempts in ${RESPAWN_WINDOW}s"
    else
        log "vigil-lock was already respawned $RESPAWN_MAX times in the last ${RESPAWN_WINDOW}s; this run does not respawn it again"
    fi
    settled_after_no_answer before_fallback
    settled=$?
    case $settled in
        1) evidence= ;;
        3) evidence=crash_unproven ;;
        *) return "$settled" ;;
    esac
    if fallback_lock; then
        rm -f "$fail_marker" 2>/dev/null || true
        return 0
    fi
    if [ "$evidence" = crash_unproven ] && [ "$started_locker" = 0 ]; then
        report_unproven_crash
        return 0
    fi
    settled_after_no_answer "$evidence"
    settled=$?
    [ "$settled" -eq 1 ] || return "$settled"
    fail_closed
    return 1
}

# Outlives the run that started it, in its own scope like the locker, so a crashed lock screen
# recovers at once instead of waiting for a lock request nobody at the keyboard can make.
# The scoped launch runs the watcher in the foreground, so its status is the watcher's own: only a
# failure that is not a signal (the watcher itself always exits 0) means the scope never started.
start_watcher() {
    [ "$WATCH" = 1 ] || return 0
    if ! command -v systemd-run >/dev/null 2>&1 \
        || ! systemd-run --user --scope --quiet --collect true >/dev/null 2>&1
    then
        log "systemd-run cannot start a user scope; starting the lock watcher as a plain process in this caller's cgroup"
        setsid "$0" --watch </dev/null >/dev/null 2>&1 8>&- 9>&- &
        return 0
    fi
    (
        journal_ok && log_to_journal=1
        setsid systemd-run --user --scope --quiet --collect -- "$0" --watch </dev/null >/dev/null 2>&1
        scoped=$?
        [ "$scoped" -ge 1 ] && [ "$scoped" -le 125 ] || exit 0
        log "systemd-run could not start the lock watcher in a scope (exit $scoped); starting it as a plain process in this caller's cgroup"
        exec setsid "$0" --watch </dev/null >/dev/null 2>&1
    ) </dev/null >/dev/null 2>/dev/null 8>&- 9>&- &
}

watch_lockers() {
    if ! ( : >> "$watch_lock_file" ) 2>/dev/null; then
        log "cannot open $watch_lock_file; no lock watcher runs, so a crashed lock screen recovers only on the next lock request"
        exit 0
    fi
    exec 8>> "$watch_lock_file"
    # A killed watcher's last sleep or probe holds its flock for a few seconds after it.
    flock -w 5 8 || exit 0
    while :; do
        live_lockers
        if [ "$lockers" = '?' ]; then
            sleep "$WATCH_INTERVAL"
        else
            restore_recorded=0
            for pid in $lockers; do
                while [ -d "/proc/$pid" ] && ! zombie "$pid"; do
                    if [ "$restore_recorded" = 0 ] && record_restore_setting; then restore_recorded=1; fi
                    sleep "$WATCH_INTERVAL"
                done
            done
        fi
        locker_alive && continue
        crashed_at_entry=0
        followed_crashes=0
        serialised recover_crashed_lock
        [ "$?" -eq 0 ] || exit 0
    done
}

deadline_failsafe() {
    compositor_locked
    compositor=$?
    if [ "$instance_gone" = 1 ]; then
        [ "$compositor" -eq 0 ] && locker_alive && return 0
    elif [ "$compositor" -ne 1 ]; then
        live_lockers
        [ "$compositor" -ne 2 ] || [ "$lockers" != '?' ] || relist_lockers
        if [ "$compositor" -eq 2 ] && [ "$lockers" = '?' ]; then
            log "neither hyprctl nor pgrep can tell whether the session is locked, so no locker counts as the lock"
        elif [ -n "$lockers" ]; then
            return 0
        fi
    fi
    if [ "$compositor" -eq 0 ] && [ "$fallback_lock_state" = busy ]; then
        log "the session is locked and another lock attempt is still recovering it; leaving the failsafe to that attempt"
        return 0
    fi
    [ "$compositor" -eq 0 ] && crashed_at_entry=1
    [ "$compositor" -eq 2 ] && crashed_at_entry=2
    log "a lock request did not finish within the lock listener's deadline and no locker holds the lock"
    fail_closed
    return 1
}

lock_or_fail_closed() {
    lock "$@"
    status=$?
    [ "$status" -eq 3 ] && return 3
    if [ "$status" -eq 0 ] || locked_within; then
        rm -f "$fail_marker" 2>/dev/null || true
        return 0
    fi
    if compositor_gone && follow_relaunched_hyprland; then
        log "Hyprland crashed while vigil-lock was starting; locking the instance that came back"
        serialised recover_crashed_lock
        status=$?
        [ "$status" -eq 2 ] || return "$status"
        lock_or_fail_closed "$@"
        return
    fi
    log "vigil-lock failed (exit $status) and the session is not locked"
    serialised fallback_or_fail_closed || return 1
    rm -f "$fail_marker" 2>/dev/null || true
    return 0
}

load_policy

case "${1:-}" in
    --watch)
        watch_lockers
        ;;
    --failsafe)
        serialised deadline_failsafe
        exit
        ;;
    --idle)
        [ -z "${VIGIL_IDLE_WARNING_SECONDS:-}" ] || \
            log "ignoring VIGIL_IDLE_WARNING_SECONDS: the idle warning is idle_warning in $LOCK_CONF"
        set -- --idle $((LOCK_TIMEOUT + IDLE_WARNING)) --wait --warn "$IDLE_WARNING"
        ;;
    --sleep)
        set -- --sleep "$LOCK_TIMEOUT" --wait --no-warn
        ;;
    *)
        set -- '' "$LOCK_TIMEOUT" --wait --no-warn
        ;;
esac
mode=$1
shift

compositor_locked
compositor=$?
status=2
if [ "$compositor" -ne 1 ]; then
    live_lockers
    [ "$compositor" -ne 2 ] || [ "$lockers" != '?' ] || relist_lockers
    if [ "$compositor" -eq 2 ] && [ "$lockers" = '?' ]; then
        log "neither hyprctl nor pgrep can tell whether the session is locked; recovering as if the lock screen crashed"
    elif [ -n "$lockers" ]; then
        if [ "$compositor" -eq 2 ] && only_vigil_lock; then
            log "hyprctl gives no answer and only vigil-lock is alive; asking it to lock, which joins a lock it already holds"
            lock "$LOCK_TIMEOUT" --wait --no-warn --grace 0 || log "vigil-lock exited $status; the live vigil-lock stays the lock"
        else
            log "a locker is alive; not starting another"
        fi
        start_watcher
        exit 0
    fi
    serialised recover_crashed_lock
    status=$?
fi
if [ "$status" -eq 2 ]; then
    record_restore_setting
    lock_or_fail_closed "$@"
    status=$?
    [ "$status" -eq 3 ] && [ "$mode" = --idle ] && exit 0
fi
[ "$status" -eq 0 ] || exit "$status"

start_watcher
[ "$mode" = --idle ] && exit 0
release_idle_inhibitor
[ "$mode" = --sleep ] && exit 0
exec timeout 5 hyprctl dispatch "hl.dsp.dpms({ action = 'on' })"
