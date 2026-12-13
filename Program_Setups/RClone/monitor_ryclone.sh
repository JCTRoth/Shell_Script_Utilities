#!/usr/bin/env bash
# ==============================================================================
# Rclone Sync Monitor – continuously shows rclone sync activity
# Run alongside setup_ryclone.sh or setup_ryclone_headless.sh.
# Use --once for a single snapshot (scripts / tests).
# ==============================================================================

set -euo pipefail

REFRESH_INTERVAL=2  # seconds between refreshes
ONCE=false
CONFIG_FILE="$HOME/.config/rclone-sync/config"

usage() {
    cat <<'EOF'
Usage:
  ./monitor_ryclone.sh          # refresh every 2 seconds (Ctrl+C to stop)
  ./monitor_ryclone.sh --once   # print one snapshot and exit
EOF
}

case "${1:-}" in
    --once) ONCE=true ;;
    -h|--help) usage; exit 0 ;;
    "") ;;
    *) usage; exit 1 ;;
esac

# ------------------------------------------------------------------------------
# Read the runtime configuration written by setup_ryclone.sh
# ------------------------------------------------------------------------------
config_value() {
    local key="$1"
    if [ -f "$CONFIG_FILE" ]; then
        grep -m1 "^${key}=" "$CONFIG_FILE" 2>/dev/null | cut -d= -f2- || true
    fi
}

SYNC_LOCAL_DIR="$HOME/00_Sync"
UPLOAD_LOCAL_DIR="$HOME/00_Upload_Images"
SYNC_REMOTE_PATH="00_Sync"
UPLOAD_REMOTE_PATH="00_Upload_Images"
LOG_FILE="$HOME/.rclone_sync.log"

value=$(config_value sync_local)
if [ -n "$value" ]; then SYNC_LOCAL_DIR="$value"; fi
value=$(config_value upload_local)
if [ -n "$value" ]; then UPLOAD_LOCAL_DIR="$value"; fi
value=$(config_value sync_remote_path)
if [ -n "$value" ]; then SYNC_REMOTE_PATH="$value"; fi
value=$(config_value upload_remote_path)
if [ -n "$value" ]; then UPLOAD_REMOTE_PATH="$value"; fi
value=$(config_value log_file)
if [ -n "$value" ]; then LOG_FILE="$value"; fi

# ------------------------------------------------------------------------------
# Helpers
# ------------------------------------------------------------------------------
header() {
    local label="$1"
    printf "\e[1;34m─── %s ─────────────────────────────────────────────\e[0m\n" "$label"
}

show_recent_activity() {
    local max_lines=8
    if [ -f "$LOG_FILE" ] && [ -s "$LOG_FILE" ]; then
        echo ""
        header "Recent Activity"
        tail -"$max_lines" "$LOG_FILE" | sed 's/^/  /'
    fi
}

detect_remote() {
    local configured
    configured=$(config_value remote)
    if [ -n "$configured" ] && rclone listremotes 2>/dev/null | grep -Fxq -- "${configured}:"; then
        printf '%s\n' "$configured"
        return 0
    fi
    rclone listremotes 2>/dev/null | head -1 | sed 's/:$//' || true
}

# ------------------------------------------------------------------------------
# MAIN DISPLAY LOOP
# ------------------------------------------------------------------------------
cleanup() {
    tput cnorm 2>/dev/null || true
    exit 0
}
trap cleanup SIGINT SIGTERM

if [ "$ONCE" = false ]; then
    tput civis 2>/dev/null || true  # hide cursor
fi

while true; do
    clear 2>/dev/null || true

    printf "\e[1;36m╔══════════════════════════════════════════════════════════════╗\n"
    printf "\e[1;36m║  \e[1;37mRCLONE SYNC MONITOR\e[0m  \e[36m%-48s\e[1;36m║\n" "$(date "+%Y-%m-%d %H:%M:%S")"
    printf "\e[1;36m╚══════════════════════════════════════════════════════════════╝\e[0m\n"

    # -- Active Jobs --
    procs=$(ps aux 2>/dev/null | grep "[r]clone" || true)
    if [ -n "$procs" ]; then
        echo ""
        header "Active Jobs"
        while IFS= read -r line; do
            pid=$(echo "$line" | awk '{print $2}')
            cmd=$(echo "$line" | awk '{$1=$2=$3=$4=$5=$6=$7=$8=$9=$10=""; print substr($0,11)}' | sed 's/^ *//')
            printf "  \e[33mPID %-6s\e[0m %s\n" "$pid" "$cmd"
        done <<< "$procs"
    else
        echo ""
        header "Active Jobs"
        echo "  (none – no active rclone process)"
    fi

    # -- Local Storage --
    echo ""
    header "Local Storage"
    if [ -d "$SYNC_LOCAL_DIR" ]; then
        size=$(du -sh "$SYNC_LOCAL_DIR" 2>/dev/null | cut -f1 || true)
        printf "  \e[1m%-22s\e[0m %s (%s)\n" "Sync folder" "$SYNC_LOCAL_DIR" "${size:-?}"
    fi
    if [ -d "$UPLOAD_LOCAL_DIR" ]; then
        size=$(du -sh "$UPLOAD_LOCAL_DIR" 2>/dev/null | cut -f1 || true)
        printf "  \e[1m%-22s\e[0m %s (%s)\n" "Upload folder" "$UPLOAD_LOCAL_DIR" "${size:-?}"
    fi

    # -- Remote Storage --
    remote=$(detect_remote)
    if [ -n "$remote" ]; then
        echo ""
        header "Cloud Storage  ($remote)"
        about=$(rclone about "${remote}:" 2>/dev/null || true)
        if [ -n "$about" ]; then
            echo "$about" | sed 's/^/  /'
        else
            echo "  (quota unavailable)"
        fi

        for sub in "$SYNC_REMOTE_PATH" "$UPLOAD_REMOTE_PATH"; do
            full="${remote}:${sub}"
            count=$(rclone lsf "$full" 2>/dev/null | wc -l | tr -d ' ' || true)
            printf "  \e[1m%-22s\e[0m %s items\n" "$full" "${count:-0}"
        done
    fi

    # -- Last lines of log --
    show_recent_activity

    echo ""
    printf "  \e[2mPress Ctrl+C to stop monitoring (refreshes every ${REFRESH_INTERVAL}s)\e[0m\n"

    if [ "$ONCE" = true ]; then
        tput cnorm 2>/dev/null || true
        break
    fi
    sleep "$REFRESH_INTERVAL"
done
