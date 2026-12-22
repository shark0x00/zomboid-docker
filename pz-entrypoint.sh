#!/bin/bash
# Project Zomboid server entrypoint — enforces the JVM heap, then starts the server.
#
# Why this exists:
#   The heap lives in ProjectZomboid64.json ("vmArgs" -> "-Xmx..."), which SteamCMD
#   REWRITES on every app_update, silently resetting the value to the stock 8g.
#   Because zomboidupdater.sh updates the game automatically, any hand-tuned heap
#   would be reverted on its own schedule. Running this wrapper as the container
#   command re-applies the configured heap on every start, so the setting survives
#   both manual and auto-updater driven updates.
#
# Heap value comes from $PZ_HEAP (set in steamcmd.yml). Default: 6g.
# Arguments are passed straight through to start-server.sh (e.g. -servername PZWestSide).

set -euo pipefail

INSTDIR="/home/steam/Steam/servers/projectzomboid"
JSON="$INSTDIR/ProjectZomboid64.json"
HEAP="${PZ_HEAP:-6g}"

log() { echo "[pz-entrypoint] $*"; }

if ! [[ "$HEAP" =~ ^[0-9]+[mg]$ ]]; then
    log "ERROR: invalid PZ_HEAP='$HEAP' (expected e.g. 6g or 6144m)" >&2
    exit 1
fi

if [ ! -f "$JSON" ]; then
    # First boot before SteamCMD has installed the server: nothing to patch yet.
    log "WARNING: $JSON not found — skipping heap enforcement (fresh install?)" >&2
elif ! grep -qE '"-Xmx[0-9]+[mg]"' "$JSON"; then
    log "WARNING: no -Xmx entry found in $(basename "$JSON") — leaving it untouched" >&2
else
    current=$(grep -oE '"-Xmx[0-9]+[mg]"' "$JSON" | head -n1 | tr -d '"')
    if [ "$current" = "-Xmx$HEAP" ]; then
        log "heap already $current"
    else
        log "heap $current -> -Xmx$HEAP (SteamCMD reset it, or PZ_HEAP changed)"
        sed -i -E "s/\"-Xmx[0-9]+[mg]\"/\"-Xmx$HEAP\"/" "$JSON"
    fi
fi

# A fresh install prompts interactively for an admin password. A detached
# container has no stdin, so the server reads EOF and exits, and the restart
# policy turns that into an endless loop. Passing -adminpassword avoids the
# prompt. The value is redacted from the log line below because docker logs
# would otherwise record it in plain text.
ARGS=("$@")
if [ -n "${PZ_ADMIN_PASSWORD:-}" ]; then
    ARGS+=(-adminpassword "$PZ_ADMIN_PASSWORD")
    log "starting server: start-server.sh $* -adminpassword <redacted>"
else
    log "starting server: start-server.sh $*"
fi

exec "$INSTDIR/start-server.sh" "${ARGS[@]}"
