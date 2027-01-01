#!/bin/bash

ATTEMPTS=20
CONFIG="${XDG_CONFIG_HOME:-$HOME/.config}/hypr-de/xwayland-primary"
MODEL="${HYPR_DE_XWAYLAND_PRIMARY_MODEL:-}"
if [[ -z "$MODEL" && -r "$CONFIG" ]]; then
    MODEL=$(head -n1 "$CONFIG" | tr -d '[:space:]')
fi

[[ -z "$MODEL" ]] && exit 0

session_x_display() {
    local compositor server arguments argument
    read -r compositor 2>/dev/null <"${XDG_RUNTIME_DIR:-}/hypr/${HYPRLAND_INSTANCE_SIGNATURE:-}/hyprland.lock"
    server=$(pgrep -o -P "${compositor:-none}" -x Xwayland 2>/dev/null) || return 1
    mapfile -d '' -t arguments 2>/dev/null <"/proc/$server/cmdline"
    for argument in "${arguments[@]}"; do
        [[ "$argument" =~ ^:[0-9]+$ ]] && { echo "$argument"; return 0; }
    done
    return 1
}

set_primary() {
    local outputs
    DISPLAY=$(session_x_display) || { echo "no X server runs under this Hyprland"; return 1; }
    export DISPLAY
    timeout 2 xrandr --output "$1" --primary 2>&1 || return 1
    outputs=$(timeout 2 xrandr --query 2>/dev/null) || return 1
    [[ $'\n'"$outputs" == *$'\n'"$1 connected primary "* ]] || { echo "X did not take it"; return 1; }
}

OUTPUT=$(hyprctl monitors -j | jq -r --arg m "$MODEL" 'first(.[] | select(.model | contains($m)) | .name)')

if [[ -z "$OUTPUT" ]]; then
    echo "$(date): XWayland-primary monitor (model ~ $MODEL) not connected"
    exit 0
fi

for (( attempt = 0; attempt < ATTEMPTS; attempt++ )); do
    if problem=$(set_primary "$OUTPUT"); then
        echo "$(date): Set $OUTPUT as XWayland primary"
        exit 0
    fi
    sleep 0.25
done

echo "Could not set $OUTPUT as XWayland primary: $problem" >&2
exit 1
