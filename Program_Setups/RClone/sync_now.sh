#!/usr/bin/env bash
# ==============================================================================
# Rclone Direct Sync — run the sync immediately, no interactive setup
# ==============================================================================
# Job 1 is the same two-way `rclone bisync` used by setup_ryclone.sh.
# Job 2 moves files from the upload folder to the remote and deletes them locally.
#
# Usage:
#   ./sync_now.sh                      # saved remote, else first configured
#   ./sync_now.sh <remote_name>        # use specified remote
#   ./sync_now.sh <remote_name> --dry-run
# ==============================================================================

set -euo pipefail

# ── Configuration ─────────────────────────────────────────────────────────────
SYNC_LOCAL="$HOME/00_Sync"
UPLOAD_LOCAL="$HOME/00_Upload_Images"
SYNC_REMOTE_PATH="00_Sync"
UPLOAD_REMOTE_PATH="00_Upload_Images"

RCLONE_OPTS="--transfers 4 --low-level-retries 10"
DRY_RUN=false

CONFIG_FILE="$HOME/.config/rclone-sync/config"

# ── Helpers ───────────────────────────────────────────────────────────────────

info()  { printf "  \e[36m▶\e[0m %s\n" "$*"; }
ok()    { printf "  \e[32m✓\e[0m %s\n" "$*"; }
fail()  { printf "  \e[31m✗\e[0m %s\n" "$*"; }
header(){ printf "\n\e[1;34m─── %s ───\e[0m\n" "$*"; }

usage() {
    cat <<'EOF'
Usage:
  ./sync_now.sh                      # saved remote, else first configured
  ./sync_now.sh <remote_name>        # use specified remote
  ./sync_now.sh <remote_name> --dry-run
EOF
}

config_value() {
    local key="$1"
    if [ -f "$CONFIG_FILE" ]; then
        grep -m1 "^${key}=" "$CONFIG_FILE" 2>/dev/null | cut -d= -f2- || true
    fi
}

list_remotes() {
    rclone listremotes 2>/dev/null | sed 's/:$//' || true
}

remote_is_configured() {
    local remote="$1"
    [ -n "$remote" ] && list_remotes | grep -Fxq -- "$remote"
}

rclone_cache_dir() {
    local dir
    dir=$(rclone config paths 2>/dev/null | sed -n 's/^Cache dir:[[:space:]]*//p' | head -1 || true)
    if [ -z "$dir" ]; then
        dir="${XDG_CACHE_HOME:-$HOME/.cache}/rclone"
    fi
    printf '%s' "$dir"
}

session_component() {
    printf '%s' "$1" \
        | sed 's|^[/\\]*||; s|[/\\]*$||' \
        | sed 's/[[:space:]\\/:?*]/_/g' \
        | sed 's/{[^}]*}//'
}

apply_config_paths() {
    local value
    value=$(config_value sync_local)
    if [ -n "$value" ]; then SYNC_LOCAL="$value"; fi

    value=$(config_value upload_local)
    if [ -n "$value" ]; then UPLOAD_LOCAL="$value"; fi

    value=$(config_value sync_remote_path)
    if [ -n "$value" ]; then SYNC_REMOTE_PATH="$value"; fi

    value=$(config_value upload_remote_path)
    if [ -n "$value" ]; then UPLOAD_REMOTE_PATH="$value"; fi
}

# ── Main ─────────────────────────────────────────────────────────────────────

echo "╔══════════════════════════════════════════════════════════════╗"
echo "║              RCLONE DIRECT SYNC                             ║"
echo "╚══════════════════════════════════════════════════════════════╝"

apply_config_paths
saved_remote=$(config_value remote)

# Parse arguments
REMOTE=""
while [ $# -gt 0 ]; do
    case "$1" in
        --dry-run) DRY_RUN=true ;;
        -h|--help)
            usage
            exit 0
            ;;
        -*)
            fail "Unknown option: $1"
            usage
            exit 1
            ;;
        *)
            if [ -n "$REMOTE" ]; then
                fail "Multiple remotes specified: $REMOTE and $1"
                exit 1
            fi
            REMOTE="$1"
            ;;
    esac
    shift
done

# 1. Check rclone
header "Checking Rclone"
if ! command -v rclone &>/dev/null; then
    fail "rclone not found — install it first: sudo apt install rclone"
    exit 1
fi
if ! rclone help 2>/dev/null | grep -c "bisync" >/dev/null; then
    fail "This rclone build has no bisync support — update rclone."
    exit 1
fi
rclone_version=$(rclone version 2>/dev/null | head -1 || true)
ok "rclone found: $rclone_version"

# 2. Select remote
header "Selecting Remote"
if [ -z "$REMOTE" ]; then
    REMOTE="$saved_remote"
fi
if [ -z "$REMOTE" ]; then
    REMOTE=$(list_remotes | head -1)
fi
if [ -z "$REMOTE" ]; then
    fail "No rclone remotes configured. Run: rclone config"
    exit 1
fi
if ! remote_is_configured "$REMOTE"; then
    fail "Remote '$REMOTE' is not configured."
    echo "   Available remotes:"
    list_remotes | sed 's/^/     /'
    exit 1
fi
ok "Remote: $REMOTE"

SYNC_REMOTE="$REMOTE:$SYNC_REMOTE_PATH"
UPLOAD_REMOTE="$REMOTE:$UPLOAD_REMOTE_PATH"

# 3. Check local folders
header "Checking Local Folders"
for dir in "$SYNC_LOCAL" "$UPLOAD_LOCAL"; do
    if [ ! -d "$dir" ]; then
        mkdir -p "$dir"
        info "Created: $dir"
    else
        ok "$dir"
    fi
done

# 4. Check remote connectivity
header "Testing Remote Connectivity"
if ! rclone lsd "$REMOTE:" &>/dev/null; then
    fail "Cannot reach remote '$REMOTE' — check credentials or network"
    exit 1
fi
ok "Connection OK"

# 5. Ensure remote directories exist
header "Ensuring Remote Directories"
for path in "$SYNC_REMOTE_PATH" "$UPLOAD_REMOTE_PATH"; do
    full="$REMOTE:$path"
    if ! rclone lsf "$full" &>/dev/null; then
        rclone mkdir "$full"
        info "Created remote: $full"
    else
        ok "Exists: $full"
    fi
done

# 6. Bidirectional sync
header "Job 1: Bidirectional Sync (bisync)"
echo "   Local:  $SYNC_LOCAL"
echo "   Remote: $SYNC_REMOTE"
echo ""

# Build tracking file path using rclone's own naming rules
safe_local=$(session_component "$SYNC_LOCAL")
safe_remote=$(session_component "$SYNC_REMOTE")
BISYNC_DIR="$(rclone_cache_dir)/bisync"
bisync_prefix="${safe_local}..${safe_remote}"
bisync_track="$BISYNC_DIR/${bisync_prefix}.path1.lst"
bisync_track2="$BISYNC_DIR/${bisync_prefix}.path2.lst"

needs_resync=false
if [ -f "${bisync_track}-err" ]; then
    info "Stale bisync error state detected — cleaning and forcing --resync"
    rm -f "$BISYNC_DIR/${bisync_prefix}.path1.lst-err" \
          "$BISYNC_DIR/${bisync_prefix}.path2.lst-err"
    rm -f "$bisync_track" "$BISYNC_DIR/${bisync_prefix}.path2.lst"
    needs_resync=true
fi

BISYNC_ARGS=("$SYNC_LOCAL" "$SYNC_REMOTE" $RCLONE_OPTS "--stats-one-line" "--stats" "5s")
if [ "$needs_resync" = true ] || [ ! -f "$bisync_track" ] || [ ! -f "$bisync_track2" ]; then
    info "No valid tracking state — using --resync"
    BISYNC_ARGS+=("--resync")
else
    info "Tracking state found — running incremental bisync"
fi

job1_rc=0
if [ "$DRY_RUN" = true ]; then
    BISYNC_ARGS+=("--dry-run")
    info "DRY-RUN: rclone bisync ${BISYNC_ARGS[*]}"
else
    rclone bisync "${BISYNC_ARGS[@]}" 2>&1 || job1_rc=$?
    if [ "$job1_rc" -ne 0 ]; then
        fail "bisync failed (exit: $job1_rc)"
    fi
fi
echo ""

# 7. Upload & delete
header "Job 2: Upload & Delete Local"
echo "   Local:  $UPLOAD_LOCAL"
echo "   Remote: $UPLOAD_REMOTE"
echo ""

job2_rc=0
if [ ! -d "$UPLOAD_LOCAL" ] || [ -z "$(ls -A "$UPLOAD_LOCAL" 2>/dev/null)" ]; then
    info "Nothing to upload — local folder is empty or does not exist"
else
    MOVE_ARGS=("$UPLOAD_LOCAL" "$UPLOAD_REMOTE" $RCLONE_OPTS "--delete-empty-src-dirs" "-P" "--stats-one-line" "--stats" "5s")
    if [ "$DRY_RUN" = true ]; then
        MOVE_ARGS+=("--dry-run")
        info "DRY-RUN: rclone move ${MOVE_ARGS[*]}"
    else
        rclone move "${MOVE_ARGS[@]}" 2>&1 || job2_rc=$?
        if [ "$job2_rc" -ne 0 ]; then
            fail "Upload failed (exit: $job2_rc)"
        fi
    fi
fi

# ── Summary ───────────────────────────────────────────────────────────────────
result1="ok"
result2="ok"
OVERALL_RC=0
if [ "$job1_rc" -ne 0 ]; then
    result1="failed ($job1_rc)"
    OVERALL_RC=$job1_rc
fi
if [ "$job2_rc" -ne 0 ]; then
    result2="failed ($job2_rc)"
    [ "$OVERALL_RC" -eq 0 ] && OVERALL_RC=$job2_rc
fi

echo ""
echo "╔══════════════════════════════════════════════════════════════╗"
echo "║                      SYNC COMPLETE                          ║"
echo "╠══════════════════════════════════════════════════════════════╣"
printf "║ Remote: %-52s ║\n" "$REMOTE"
printf "║ Job 1 (bisync):  %-46s ║\n" "$result1"
printf "║ Job 2 (upload):  %-46s ║\n" "$result2"
if [ "$DRY_RUN" = true ]; then
    printf "║ %-60s ║\n" "⚠ DRY-RUN — no files were actually transferred"
fi
echo "╚══════════════════════════════════════════════════════════════╝"
echo ""

exit "$OVERALL_RC"

# vim: set ts=4 sw=4 et:
