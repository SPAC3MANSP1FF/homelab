#!/usr/bin/env bash

# Exit immediately if a command fails (individual rsync failures are handled
# explicitly below so one bad folder doesn't abort the whole run)
set -e

# --- Parse Flags ---
DRY_RUN=false
RSYNC_DRY_FLAG=""

for arg in "$@"; do
    case "$arg" in
        --dry-run|-n)
            DRY_RUN=true
            RSYNC_DRY_FLAG="--dry-run"
            ;;
    esac
done

# Helper function to execute or echo container lifecycle commands
run_cmd() {
    if [ "$DRY_RUN" = true ]; then
        echo "[DRY-RUN] $*"
    else
        "$@"
    fi
}

# --- Prevent overlapping runs ---
exec 9>/tmp/backup.sh.lock
if ! flock -n 9; then
    echo "[ERROR] Another backup is already running, exiting."
    exit 1
fi

# --- Environment Configuration ---
SCRIPT_DIR="$(cd "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")" && pwd)"
CONFIG_FILE="${SCRIPT_DIR}/.config/backup.env"

if [ -f "$CONFIG_FILE" ]; then
    # shellcheck disable=SC1090
    source "$CONFIG_FILE"
else
    echo "[ERROR] Configuration file not found at ${CONFIG_FILE}"
    exit 1
fi

REAL_USER="${SUDO_USER:-$USER}"
REAL_HOME="$(eval echo "~${REAL_USER}")"
RESOLVED_DIRS="${DOCKER_STACK_DIRS//\/root/$REAL_HOME}"
IFS=' ' read -r -a DOCKER_DIRS <<< "${RESOLVED_DIRS:-$REAL_HOME/homelab/docker-apps $REAL_HOME/medialab/docker-apps}"

# Safety net: refuse to let rsync --delete remove more than this many files
# from the offsite media copy in one run (override with MAX_DELETE in backup.env)
MAX_DELETE="${MAX_DELETE:-500}"

FAILED=0

# --- Helpers ---

# True only if the path lives on its own mounted filesystem (not the system disk)
is_on_data_mount() {
    local target
    target="$(findmnt -n -o TARGET -T "$1" 2>/dev/null || true)"
    [ -n "$target" ] && [ "$target" != "/" ]
}

# True if the directory has no entries at all
dir_is_empty() {
    [ -z "$(ls -A "$1" 2>/dev/null | head -n 1)" ]
}

# Run rsync; record failure instead of aborting. Exit 24 (files vanished
# during transfer) is harmless and not counted as a failure.
safe_rsync() {
    local rc=0
    rsync "$@" || rc=$?
    if [ "$rc" -ne 0 ] && [ "$rc" -ne 24 ]; then
        echo "  [ERROR] rsync exited with code ${rc}"
        FAILED=1
    fi
}

DBS_STOPPED=false
resume_dbs() {
    if [ "$DBS_STOPPED" = true ]; then
        echo ""
        echo "Restarting database services..."
        for COMPOSE_DIR in "${DOCKER_DIRS[@]}"; do
            STACK_NAME="$(basename "$(dirname "$COMPOSE_DIR")")"
            if [ -f "${COMPOSE_DIR}/compose.yaml" ]; then
                echo "  -> Starting database containers in ${STACK_NAME}..."
                run_cmd docker compose -f "${COMPOSE_DIR}/compose.yaml" start lamp-db nextcloud-db 2>/dev/null || true
            fi
        done
        DBS_STOPPED=false
    fi
}
# Databases come back however the script ends (success, rsync failure, Ctrl-C)
trap resume_dbs EXIT

echo "=================================================="
if [ "$DRY_RUN" = true ]; then
    echo " Starting Multi-Stack Offsite Backup Process (DRY RUN)"
else
    echo " Starting Multi-Stack Offsite Backup Process"
fi
echo " Date: $(date)"
echo " Target Remote Host: ${REMOTE_USER}@${REMOTE_HOST}"
echo "=================================================="

# --- 1. Database Pause ---
echo ""
echo "[1/5] Pausing database services across stacks..."
DBS_STOPPED=true
for COMPOSE_DIR in "${DOCKER_DIRS[@]}"; do
    STACK_NAME="$(basename "$(dirname "$COMPOSE_DIR")")"
    if [ -f "${COMPOSE_DIR}/compose.yaml" ]; then
        echo "  -> Stopping database containers in ${STACK_NAME}..."
        run_cmd docker compose -f "${COMPOSE_DIR}/compose.yaml" stop lamp-db nextcloud-db 2>/dev/null || true
    fi
done

# --- 2. Docker Appdata Backup ---
echo ""
echo "[2/5] Syncing Docker persistent appdata..."
if [ -d "${DOCKER_APPDATA_PATH}" ]; then
    echo "  -> ${DOCKER_APPDATA_PATH} -> ${REMOTE_USER}@${REMOTE_HOST}:${DOCKER_BACKUP_DEST}"
    safe_rsync -avhP ${RSYNC_DRY_FLAG} --delete \
        --usermap=*:${BACKUP_USER} --groupmap=*:${BACKUP_GROUP} \
        -e "ssh -p ${REMOTE_SSH_PORT:-22} -i ${SSH_KEY_PATH}" \
        "${DOCKER_APPDATA_PATH}/" \
        "${REMOTE_USER}@${REMOTE_HOST}:${DOCKER_BACKUP_DEST}/"
fi

# --- 3. Home Directories Backup ---
echo ""
echo "[3/5] Syncing local Home directories..."
IFS=',' read -r -a HOME_PATHS <<< "${HOME_SOURCES}"
for SRC in "${HOME_PATHS[@]}"; do
    if [ -d "$SRC" ]; then
        echo "  -> Syncing ${SRC}..."
        safe_rsync -avhP ${RSYNC_DRY_FLAG} --delete \
            -e "ssh -p ${REMOTE_SSH_PORT:-22} -i ${SSH_KEY_PATH}" \
            "${SRC}" \
            "${REMOTE_USER}@${REMOTE_HOST}:${HOME_DEST}/"
    fi
done

# --- 4. Media Folders Backup ---
echo ""
echo "[4/5] Syncing Media directories..."
IFS=',' read -r -a FOLDERS <<< "${MEDIA_FOLDERS}"
for FOLDER in "${FOLDERS[@]}"; do
    SRC="${MEDIA_BASE}/${FOLDER}"
    if [ ! -d "$SRC" ]; then
        continue
    fi

    # Guard 1: the source must be on its own mounted drive, not an empty
    # mount point on the system disk (rsync --delete would wipe the offsite copy)
    if ! is_on_data_mount "$SRC"; then
        echo "  [ERROR] ${SRC} is not on a mounted drive, skipping."
        FAILED=1
        continue
    fi

    # Guard 2: never sync a completely empty source with --delete
    if dir_is_empty "$SRC"; then
        echo "  [ERROR] ${SRC} is empty, skipping to protect the offsite copy."
        FAILED=1
        continue
    fi

    echo "  -> Syncing ${SRC}..."
    safe_rsync -avhP ${RSYNC_DRY_FLAG} --delete --max-delete="${MAX_DELETE}" \
        -e "ssh -p ${REMOTE_SSH_PORT:-22} -i ${SSH_KEY_PATH}" \
        "${SRC}/" \
        "${REMOTE_USER}@${REMOTE_HOST}:${MEDIA_DEST}/${FOLDER}/"
done

# --- 5. Database Resume ---
echo ""
echo "[5/5] Restarting database services..."
resume_dbs

echo ""
echo "=================================================="
if [ "$FAILED" -eq 0 ]; then
    echo " Backup Process Completed Successfully!"
else
    echo " Backup Process Completed WITH ERRORS (see [ERROR] lines above)"
fi
echo " Finished at: $(date)"
echo "=================================================="

exit "$FAILED"