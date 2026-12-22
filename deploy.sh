#!/usr/bin/env bash
# Deploy this repo's files to the Project Zomboid server.
#
# The repo is deliberately flat; this script holds the file -> destination mapping,
# because the files land in four different places on the server:
#
#   /root/gaming/                                              container + updater files
#   /etc/systemd/system/                                       systemd units
#   <volume>/Steam/servers/projectzomboid/                     SteamCMD runscript
#   (live configs holding secrets are NEVER written - see below)
#
# Usage:
#   ./deploy.sh --dry-run      show what would change, touch nothing   (do this first)
#   ./deploy.sh                deploy changed files
#   ./deploy.sh --all          deploy every file, even if unchanged
#
# Connection settings come from .deploy.env (untracked) or the environment, so that
# no host address lives in this public repo. Create .deploy.env as:
#
#   PZ_HOST=your.server.address
#   PZ_PORT=22
#   PZ_USER=root
#   PZ_KEY=~/.ssh/id_rsa

set -euo pipefail

cd "$(dirname "$0")"

# ── configuration ────────────────────────────────────────────────────────────
[ -f .deploy.env ] && . ./.deploy.env

PZ_HOST="${PZ_HOST:-}"
PZ_PORT="${PZ_PORT:-22}"
PZ_USER="${PZ_USER:-root}"
PZ_KEY="${PZ_KEY:-$HOME/.ssh/id_rsa}"
PZ_KEY="${PZ_KEY/#\~/$HOME}"

GAMING_DIR="/root/gaming"
VOLUME="$GAMING_DIR/mount/steamcmd_b42_volume"
PZ_INSTALL="$VOLUME/Steam/servers/projectzomboid"

if [ -z "$PZ_HOST" ]; then
    echo "ERROR: PZ_HOST is not set. Create .deploy.env (see the header of this script)." >&2
    exit 1
fi

DRY_RUN=false
FORCE_ALL=false
for arg in "$@"; do
    case "$arg" in
        --dry-run) DRY_RUN=true ;;
        --all)     FORCE_ALL=true ;;
        -h|--help) sed -n '2,25p' "$0"; exit 0 ;;
        *) echo "unknown option: $arg" >&2; exit 1 ;;
    esac
done

SSH=(ssh -p "$PZ_PORT" -i "$PZ_KEY" -o BatchMode=yes -o ConnectTimeout=15 "$PZ_USER@$PZ_HOST")

# ── what goes where: "local|destination dir|mode" ────────────────────────────
MANIFEST=(
    "Dockerfile|$GAMING_DIR|644"
    "steamcmd.yml|$GAMING_DIR|644"
    "rcon.yml|$GAMING_DIR|644"
    "pz-entrypoint.sh|$GAMING_DIR|755"
    "zomboidupdater.sh|$GAMING_DIR|755"
    "zomboid-updater.service|/etc/systemd/system|644"
    "zomboid-updater.timer|/etc/systemd/system|644"
    "update_zomboid.txt|$PZ_INSTALL|644"
)

# Deliberately NOT deployed:
#   README.md, LICENSE          documentation only
#   deploy.sh                   this script
#   mount/rcon/rcon.yaml.example      template -> live rcon.yaml holds the RCON password
#   mount/server/*.ini.example        template -> live .ini holds RCONPassword and Password
# The live versions of those two are edited on the server by hand. Overwriting them
# from a template would wipe working credentials, so this script never touches them.

sha_local()  { shasum -a 256 "$1" 2>/dev/null | cut -d' ' -f1; }

# A fresh volume has none of the destination directories, and anything created
# under it must be owned by uid 1000 (the container runs as the steam user) or
# SteamCMD cannot write there.
ensure_dirs() {
    local dirs
    dirs=$(printf '%s\n' "${MANIFEST[@]}" | cut -d'|' -f2 | sort -u | tr '\n' ' ')
    # shellcheck disable=SC2029
    "${SSH[@]}" "mkdir -p $dirs && chown -R 1000:1000 '$VOLUME' 2>/dev/null || true"
}

echo "Target: $PZ_USER@$PZ_HOST:$PZ_PORT"
$DRY_RUN && echo "Mode:   DRY RUN (nothing will be written)"
echo

# Fetch all remote checksums in a single round trip.
remote_paths=""
for entry in "${MANIFEST[@]}"; do
    IFS='|' read -r f dest _ <<< "$entry"
    remote_paths+=" '$dest/$f'"
done
remote_sums=$("${SSH[@]}" "sha256sum$remote_paths 2>/dev/null || true")

[ "$DRY_RUN" = false ] && ensure_dirs

changed=0
unchanged=0
units_changed=false

for entry in "${MANIFEST[@]}"; do
    IFS='|' read -r f dest mode <<< "$entry"
    lsum=$(sha_local "$f")
    rsum=$(printf '%s\n' "$remote_sums" | awk -v p="$dest/$f" '$2==p {print $1}')

    if [ -z "$rsum" ]; then
        status="NEW  "
    elif [ "$lsum" = "$rsum" ]; then
        status="same "
    else
        status="DIFF "
    fi

    if [ "$status" = "same " ] && [ "$FORCE_ALL" = false ]; then
        unchanged=$((unchanged+1))
        printf "  %s %-26s %s\n" "$status" "$f" "$dest/"
        continue
    fi

    changed=$((changed+1))
    printf "  %s %-26s %s\n" "$status" "$f" "$dest/"

    if [ "$DRY_RUN" = false ]; then
        scp -q -P "$PZ_PORT" -i "$PZ_KEY" -o BatchMode=yes "$f" "$PZ_USER@$PZ_HOST:$dest/$f"
        "${SSH[@]}" "chmod $mode '$dest/$f'"
        [ "$dest" = "/etc/systemd/system" ] && units_changed=true
    fi
done

echo
echo "changed: $changed   unchanged: $unchanged"

if [ "$DRY_RUN" = true ]; then
    echo
    echo "Dry run only. Re-run without --dry-run to apply."
    exit 0
fi

if [ "$units_changed" = true ]; then
    echo "systemd units changed - reloading"
    "${SSH[@]}" "systemctl daemon-reload"
fi

# The updater fires every 10 minutes; a run that starts mid-deploy can use a
# half-updated set of files. Warn rather than silently changing service state.
if "${SSH[@]}" "systemctl is-active --quiet zomboid-updater.timer"; then
    echo
    echo "NOTE: zomboid-updater.timer is ACTIVE and fires every 10 minutes."
    echo "      For anything beyond a trivial change, stop it first:"
    echo "        ssh ... 'systemctl stop zomboid-updater.timer'"
    echo "      and start it again when finished."
fi

echo
echo "Done. Changes to steamcmd.yml or pz-entrypoint.sh need a container restart:"
echo "  docker compose -f $GAMING_DIR/steamcmd.yml up -d steamcmd"
