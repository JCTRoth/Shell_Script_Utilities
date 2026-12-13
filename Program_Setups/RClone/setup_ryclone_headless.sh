#!/usr/bin/env bash
# ==============================================================================
# Non-interactive wrapper for setup_ryclone.sh (used by systemd / launchd)
# - Skips interactive prompts (uses the saved remote, else the first remote)
# - Retries transient failures up to RCLONE_SYNC_RETRIES times
# - Writes rclone output and diagnostics to the log file only on failure
# ==============================================================================

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
CONFIG_FILE="$HOME/.config/rclone-sync/config"
LOG_FILE="$HOME/.rclone_sync.log"

# shellcheck source=rclone-sync-lib.sh
. "$SCRIPT_DIR/rclone-sync-lib.sh"

RETRIES="${RCLONE_SYNC_RETRIES:-3}"
RETRY_DELAY="${RCLONE_SYNC_RETRY_DELAY:-30}"
case "$RETRIES" in ''|*[!0-9]*|0) RETRIES=3 ;; esac
case "$RETRY_DELAY" in ''|*[!0-9]*) RETRY_DELAY=30 ;; esac

RCLONE_OPTS="--transfers 4 --low-level-retries 10"

BISYNC_OUT=$(mktemp "${TMPDIR:-/tmp}/rclone-bisync.XXXXXX")
MOVE_OUT=$(mktemp "${TMPDIR:-/tmp}/rclone-move.XXXXXX")
cleanup() { rm -f "$BISYNC_OUT" "$MOVE_OUT"; }
trap cleanup EXIT

OUTPUT=()
log() { OUTPUT+=("$*"); }
timestamp() { date "+%Y-%m-%d %H:%M:%S"; }

flush_log() {
    if [ "${#OUTPUT[@]}" -gt 0 ] || [ -s "$BISYNC_OUT" ] || [ -s "$MOVE_OUT" ]; then
        mkdir -p "$(dirname "$LOG_FILE")"
        if [ "${#OUTPUT[@]}" -gt 0 ]; then
            printf '%s\n' "${OUTPUT[@]}" >> "$LOG_FILE"
        fi
        if [ -s "$BISYNC_OUT" ]; then
            { printf '%s\n' "--- bisync output ---"; cat "$BISYNC_OUT"; } >> "$LOG_FILE"
        fi
        if [ -s "$MOVE_OUT" ]; then
            { printf '%s\n' "--- move output ---"; cat "$MOVE_OUT"; } >> "$LOG_FILE"
        fi
    fi
}

die() {
    log "ERROR: $*"
    flush_log
    exit 1
}

run_with_retries() {
    local description="$1"
    shift
    local attempt=1 rc=0
    while [ "$attempt" -le "$RETRIES" ]; do
        rc=0
        "$@" || rc=$?
        if [ "$rc" -eq 0 ]; then
            return 0
        fi
        log "  ✗ $description failed (attempt $attempt/$RETRIES, exit $rc)"
        attempt=$((attempt + 1))
        if [ "$attempt" -le "$RETRIES" ] && [ "$RETRY_DELAY" -gt 0 ]; then
            sleep "$RETRY_DELAY"
        fi
    done
    return "$rc"
}

# Load paths from the config written by setup_ryclone.sh, if present.
SYNC_LOCAL="$HOME/00_Sync"
UPLOAD_LOCAL="$HOME/00_Upload_Images"
SYNC_REMOTE_PATH="00_Sync"
UPLOAD_REMOTE_PATH="00_Upload_Images"

value=$(config_value sync_local)
if [ -n "$value" ]; then SYNC_LOCAL="$value"; fi
value=$(config_value upload_local)
if [ -n "$value" ]; then UPLOAD_LOCAL="$value"; fi
value=$(config_value sync_remote_path)
if [ -n "$value" ]; then SYNC_REMOTE_PATH="$value"; fi
value=$(config_value upload_remote_path)
if [ -n "$value" ]; then UPLOAD_REMOTE_PATH="$value"; fi
value=$(config_value log_file)
if [ -n "$value" ]; then LOG_FILE="$value"; fi

log ""
log "═══════════════════════════════════════════════════════════════"
log "  RCLONE SYNC (automatic – systemd / launchd)"
log "  $(timestamp)"
log "═══════════════════════════════════════════════════════════════"

# 1. Check rclone
if ! command -v rclone &> /dev/null; then
    die "rclone not found."
fi
RCLONE_VERSION=$(rclone version 2>/dev/null | head -1 || true)
log "✓ Rclone found: $RCLONE_VERSION"

# 2. Determine remote
REMOTES=$(rclone listremotes 2>/dev/null | sed 's/:$//' || true)
if [ -z "$REMOTES" ]; then
    die "No remotes configured (or 'rclone listremotes' failed)."
fi
REMOTE=$(config_value remote)
if [ -n "$REMOTE" ]; then
    if ! printf '%s\n' "$REMOTES" | grep -Fxq -- "$REMOTE"; then
        die "Configured remote '$REMOTE' no longer exists. Run setup_ryclone.sh again."
    fi
    log "✓ Remote (saved): $REMOTE"
else
    REMOTE=$(printf '%s\n' "$REMOTES" | head -1)
    log "✓ Remote (first configured): $REMOTE"
fi

# 3. Paths
SYNC_REMOTE="$REMOTE:$SYNC_REMOTE_PATH"
UPLOAD_REMOTE="$REMOTE:$UPLOAD_REMOTE_PATH"

# 4. Check local folders
for dir in "$SYNC_LOCAL" "$UPLOAD_LOCAL"; do
    if [ ! -d "$dir" ]; then
        log "  Creating: $dir"
        mkdir -p "$dir"
    fi
done

# 5. Connection test (retried: covers the boot/network race)
if ! run_with_retries "Connectivity check" rclone lsd "$REMOTE:" >/dev/null 2>&1; then
    die "Read access FAILED – remote unreachable after $RETRIES attempts"
fi

# 6. Check remote folders
for path in "$SYNC_REMOTE_PATH" "$UPLOAD_REMOTE_PATH"; do
    full="$REMOTE:$path"
    if ! rclone lsf "$full" &> /dev/null; then
        if ! run_with_retries "Create remote directory $full" rclone mkdir "$full" >/dev/null 2>&1; then
            die "Cannot create remote directory: $full"
        fi
    fi
done

# 7. Bisync state using rclone's own naming rules
BISYNC_DIR="$(rclone_cache_dir)/bisync"
safe_local=$(session_component "$SYNC_LOCAL")
safe_remote=$(session_component "$SYNC_REMOTE")
bisync_prefix="${safe_local}..${safe_remote}"
bisync_track="$BISYNC_DIR/${bisync_prefix}.path1.lst"
bisync_track2="$BISYNC_DIR/${bisync_prefix}.path2.lst"

needs_resync=false

prepare_bisync_error_state() {
    if [ -f "${bisync_track}-err" ] || [ -f "${bisync_track2}-err" ]; then
        log "  Cleaning bisync error state – will use --resync"
        rm -f "${bisync_track}-err" "${bisync_track2}-err"
        rm -f "$bisync_track" "$bisync_track2"
        needs_resync=true
    fi
}

# 8. Bisync with retries. Valid tracking state is kept across a transient
#    failure; state is discarded only when rclone marks it erroneous (-err)
#    or when one of the listing files is missing.
job1_rc=1
attempt=1
while [ "$attempt" -le "$RETRIES" ]; do
    prepare_bisync_error_state

    bisync_args=("$SYNC_LOCAL" "$SYNC_REMOTE" $RCLONE_OPTS "--stats-one-line" "--stats" "5s")
    if [ "$needs_resync" = true ] || [ ! -f "$bisync_track" ] || [ ! -f "$bisync_track2" ]; then
        bisync_args+=("--resync")
    fi

    rc=0
    rclone bisync "${bisync_args[@]}" >>"$BISYNC_OUT" 2>&1 || rc=$?
    if [ "$rc" -eq 0 ]; then
        job1_rc=0
        break
    fi

    job1_rc=$rc
    log "  ✗ Bisync failed (attempt $attempt/$RETRIES, exit $rc)"
    attempt=$((attempt + 1))
    if [ "$attempt" -le "$RETRIES" ] && [ "$RETRY_DELAY" -gt 0 ]; then
        sleep "$RETRY_DELAY"
    fi
done

# 9. Move/Upload with retries
job2_rc=0
UPLOAD_FILES=$(ls -A "$UPLOAD_LOCAL" 2>/dev/null || true)
if [ -n "$UPLOAD_FILES" ]; then
    run_with_retries "Upload" rclone move "$UPLOAD_LOCAL" "$UPLOAD_REMOTE" $RCLONE_OPTS \
        --delete-empty-src-dirs -P --stats-one-line --stats 5s >>"$MOVE_OUT" 2>&1 || job2_rc=$?
fi

# 10. Write the log file only on failure
if [ "$job1_rc" -ne 0 ] || [ "$job2_rc" -ne 0 ]; then
    log "⚠️  Errors: bisync=$job1_rc  move=$job2_rc"
    flush_log
    exit 1
fi

exit 0
