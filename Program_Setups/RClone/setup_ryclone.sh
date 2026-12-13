#!/usr/bin/env bash
# Universal Rclone Sync Manager
# Neutral naming, interactive remote selection, sync summary

set -euo pipefail

# ==============================================================================
# CONFIGURATION
# ==============================================================================
BASE_DIR="$HOME"
SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"

# Local folders
SYNC_LOCAL="$BASE_DIR/00_Sync"
UPLOAD_LOCAL="$BASE_DIR/00_Upload_Images"

# Remote paths (provider-agnostic)
SYNC_REMOTE_PATH="00_Sync"
UPLOAD_REMOTE_PATH="00_Upload_Images"

# Shared runtime configuration (read by the headless script, sync_now.sh,
# and the monitor). Created after a remote has been selected.
CONFIG_DIR="$HOME/.config/rclone-sync"
CONFIG_FILE="$CONFIG_DIR/config"

# Log file for the monitor script – deliberately outside ~/00_Sync so a
# failure log is not itself synchronised to the cloud.
LOG_FILE="$HOME/.rclone_sync.log"

# How often the systemd timer runs. The launchd plist uses 2 hours (7200s).
SYNC_INTERVAL="${SYNC_INTERVAL:-2h}"

# Shared rclone optimization flags (applied to all rclone commands)
# --transfers 4:          4 parallel file transfers
# --low-level-retries 10:  survive minor network drops without failing
RCLONE_OPTS="--transfers 4 --low-level-retries 10"

# Helper: log a message with timestamp
log_msg() {
    local msg="$1"
    local ts
    ts=$(date "+%Y-%m-%d %H:%M:%S")
    echo "[$ts] $msg" >> "$LOG_FILE"
}

# Helper: persist the selected remote and paths for the headless script,
# sync_now.sh, and the monitor.
save_config() {
    mkdir -p "$CONFIG_DIR"
    {
        printf 'remote=%s\n' "$REMOTE"
        printf 'sync_local=%s\n' "$SYNC_LOCAL"
        printf 'upload_local=%s\n' "$UPLOAD_LOCAL"
        printf 'sync_remote_path=%s\n' "$SYNC_REMOTE_PATH"
        printf 'upload_remote_path=%s\n' "$UPLOAD_REMOTE_PATH"
        printf 'log_file=%s\n' "$LOG_FILE"
    } > "$CONFIG_FILE"
}

# Helper: return rclone's cache directory (respects platform and --cache-dir).
rclone_cache_dir() {
    local dir
    dir=$(rclone config paths 2>/dev/null | sed -n 's/^Cache dir:[[:space:]]*//p' | head -1 || true)
    if [ -z "$dir" ]; then
        dir="${XDG_CACHE_HOME:-$HOME/.cache}/rclone"
    fi
    printf '%s' "$dir"
}

# Helper: reproduce rclone's bisync session-name normalization.
session_component() {
    printf '%s' "$1" \
        | sed 's|^[/\\]*||; s|[/\\]*$||' \
        | sed 's/[[:space:]\\/:?*]/_/g' \
        | sed 's/{[^}]*}//'
}

# Helper: run an rclone command with live output.
run_and_log() {
    "$@" --stats-one-line --stats 5s 2>&1
}

# ==============================================================================
# FUNCTIONS
# ==============================================================================

setup_sync_timer() {
    local interval="${1:-2h}"
    local script_dir
    script_dir="$(cd "$(dirname "$0")" && pwd)"
    local headless_script="$script_dir/setup_ryclone_headless.sh"
    local service_dir="$HOME/.config/systemd/user"
    local service_file="$service_dir/rclone-sync.service"
    local timer_file="$service_dir/rclone-sync.timer"

    if ! command -v systemctl &> /dev/null; then
        echo "   ℹ systemctl not found – skipping automatic timer setup"
        return 0
    fi

    echo "   Setting up automatic sync every $interval..."

    # Ensure headless script exists and is executable
    if [ ! -f "$headless_script" ]; then
        echo "   ✗ Headless script not found: $headless_script"
        return 1
    fi
    chmod +x "$headless_script"

    # Create systemd user directory if needed
    mkdir -p "$service_dir"

    # Create service file
    cat > "$service_file" << EOF
[Unit]
Description=Rclone Sync Service

[Service]
Type=oneshot
Environment=HOME=%h
ExecStart=$headless_script
WorkingDirectory=$script_dir
StandardOutput=journal
StandardError=journal
EOF

    # Create timer file
    cat > "$timer_file" << EOF
[Unit]
Description=Run Rclone Sync Every $interval

[Timer]
OnBootSec=2min
OnUnitActiveSec=$interval
Persistent=true

[Install]
WantedBy=timers.target
EOF

    # Reload, enable, and start
    systemctl --user daemon-reload
    systemctl --user enable rclone-sync.timer 2>/dev/null || true
    systemctl --user start rclone-sync.timer

    # Verify
    if systemctl --user is-active --quiet rclone-sync.timer; then
        echo "   ✓ Timer active – sync will run every $interval"
        echo "   ✓ Service: $service_file"
        echo "   ✓ Timer:   $timer_file"
    else
        echo "   ✗ Timer failed to start. Check: systemctl --user status rclone-sync.timer"
        return 1
    fi
}

check_rclone() {
    if ! command -v rclone &> /dev/null; then
        echo "ERROR: rclone not found. Install it first:"
        echo "  sudo apt install rclone   # Ubuntu/Debian"
        echo "  sudo dnf install rclone   # Fedora"
        exit 1
    fi
    
    if ! rclone help 2>/dev/null | grep "bisync" > /dev/null 2>&1; then
        echo "ERROR: Your rclone version is too old (bisync missing)."
        echo "Run this to update:"
        echo "  curl https://rclone.org/install.sh | sudo bash"
        exit 1
    fi
    echo "✓ Rclone ready (bisync supported)"
}

load_remotes() {
    remotes=()
    local name
    while IFS= read -r name; do
        if [ -n "$name" ]; then
            remotes+=("$name")
        fi
    done < <(rclone listremotes 2>/dev/null | sed 's/:$//' || true)
}

select_remote() {
    load_remotes

    if [ ${#remotes[@]} -eq 0 ]; then
        echo "No remotes configured. Starting rclone config..."
        rclone config
        load_remotes
        if [ ${#remotes[@]} -eq 0 ]; then
            echo "ERROR: still no remotes configured."
            exit 1
        fi
    fi

    if [ ${#remotes[@]} -eq 1 ]; then
        REMOTE="${remotes[0]}"
        echo "✓ Auto-selected remote: $REMOTE"
    else
        echo ""
        echo "Available remotes:"
        for i in "${!remotes[@]}"; do
            printf "  [%d] %s\n" "$((i+1))" "${remotes[$i]}"
        done
        printf "  [N] Add new remote\n"
        echo ""
        while true; do
            read -rp "Select remote [1-${#remotes[@]}] or [N]: " choice
            if [[ "$choice" == [Nn] ]]; then
                rclone config
                load_remotes
                if [ ${#remotes[@]} -eq 0 ]; then
                    echo "ERROR: still no remotes configured."
                    exit 1
                fi
                REMOTE="${remotes[$((${#remotes[@]} - 1))]}"
                break
            elif [[ "$choice" =~ ^[0-9]+$ ]] && [ "$choice" -ge 1 ] && [ "$choice" -le ${#remotes[@]} ]; then
                REMOTE="${remotes[$((choice-1))]}"
                break
            fi
            echo "Invalid selection."
        done
    fi
}

test_connection() {
    echo "   Testing connection to $REMOTE ..."
    echo ""

    # Test 1: Read access (list directories)
    echo -n "   [1/2] Read access ... "
    if rclone lsd "$REMOTE:" &> /dev/null; then
        echo "OK"
    else
        echo "FAILED"
        _show_connection_error
        return 1
    fi

    # Test 2: Write access (copy a test file to remote – mimics bisync behavior)
    echo -n "   [2/2] Write access ... "
    local test_dir=".rclone_test"
    local test_file="connectivity_test_$$_$(date +%s).txt"
    local test_src
    test_src=$(mktemp)
    echo "rclone connectivity test $(date)" > "$test_src"
    if rclone mkdir "$REMOTE:$test_dir" &> /dev/null && \
       rclone copyto "$test_src" "$REMOTE:$test_dir/$test_file" &> /dev/null; then
        # Verify we can read it back
        if rclone cat "$REMOTE:$test_dir/$test_file" &> /dev/null; then
            echo "OK"
        else
            echo "WARN (write OK but read-back failed)"
        fi
        # Clean up
        rclone delete "$REMOTE:$test_dir/$test_file" &> /dev/null || true
        rclone rmdir "$REMOTE:$test_dir" &> /dev/null || true
    else
        # Clean up partial test artifacts
        rclone delete "$REMOTE:$test_dir/$test_file" &> /dev/null || true
        rclone rmdir "$REMOTE:$test_dir" &> /dev/null || true
        rm -f "$test_src"
        echo "FAILED"
        echo ""
        echo "   Your remote credentials may be invalid or expired."
        echo "   The listing API worked, but file uploads are blocked."
        echo "   You may need to re-authenticate:"
        echo "     rclone config update $REMOTE"
        _show_connection_error
        return 1
    fi
    rm -f "$test_src"

    # Show quota info if available
    local about
    about=$(rclone about "$REMOTE:" 2>/dev/null || true)
    if [ -n "$about" ]; then
        echo ""
        echo "   Quota info:"
        echo "$about" | sed 's/^/     /'
    fi

    echo ""
    echo "   ✓ Connection OK (read + write verified)"
    return 0
}

_show_connection_error() {
    echo ""
    echo "   ✗ Connection test failed for remote: $REMOTE"
    echo ""
    echo "   Possible causes:"
    echo "     - Wrong credentials or expired token"
    echo "     - Network connectivity issues"
    echo "     - Remote misconfiguration"
    echo "     - Insufficient write permissions"
    echo ""
    while true; do
        read -rp "   [E]dit remote config  [R]etry connection  [Q]uit: " choice
        case "$choice" in
            [Ee])
                echo ""
                echo "   Opening rclone config editor..."
                rclone config
                echo ""
                echo "   Retesting connection..."
                test_connection
                return $?
                ;;
            [Rr])
                echo ""
                test_connection
                return $?
                ;;
            [Qq])
                echo "   Quitting."
                exit 1
                ;;
            *)
                echo "   Invalid selection."
                ;;
        esac
    done
}

ensure_local() {
    local dir="$1"
    if [ ! -d "$dir" ]; then
        mkdir -p "$dir"
        echo "  Created: $dir"
    else
        local count
        count=$(find "$dir" -maxdepth 1 -type f 2>/dev/null | wc -l)
        local dcount
        dcount=$(find "$dir" -maxdepth 1 -type d 2>/dev/null | wc -l)
        dcount=$((dcount - 1))  # exclude self
        echo "  ✓ $dir  ($count files, $dcount folders)"
    fi
}

ensure_remote_dir() {
    local path="$1"
    local full="$REMOTE:$path"
    if ! rclone lsf "$full" &> /dev/null; then
        echo "  Creating remote: $full"
        rclone mkdir "$full"
    else
        echo "  ✓ Remote exists: $full"
    fi
}

count_remote_items() {
    local path="$1"
    local full="$REMOTE:$path"
    local files dirs
    files=$(rclone lsf "$full" --max-depth 1 --files-only 2>/dev/null | wc -l | tr -d ' ' || true)
    dirs=$(rclone lsf "$full" --max-depth 1 --dirs-only 2>/dev/null | wc -l | tr -d ' ' || true)
    echo "${files:-0} files, ${dirs:-0} folders"
}

show_tree() {
    local path="$1"
    local full="$REMOTE:$path"
    echo ""
    echo "  📁 $full"
    local items
    items=$(rclone lsf "$full" --max-depth 1 2>/dev/null | head -15 || true)
    if [ -z "$items" ]; then
        echo "     (empty)"
    else
        echo "$items" | sed 's/^/     /'
        local total
        total=$(rclone lsf "$full" --max-depth 1 2>/dev/null | wc -l | tr -d ' ' || true)
        if [ "${total:-0}" -gt 15 ]; then
            echo "     ... and $((total - 15)) more items"
        fi
    fi
}

# ==============================================================================
# MAIN
# ==============================================================================

clear
echo "╔══════════════════════════════════════════════════════════════╗"
echo "║           RCLONE SYNC MANAGER                               ║"
echo "╚══════════════════════════════════════════════════════════════╝"
echo ""

echo "=== [1/6] Checking Rclone ==="
check_rclone

echo ""
echo "=== [2/6] Selecting Remote ==="
select_remote
SYNC_REMOTE="$REMOTE:$SYNC_REMOTE_PATH"
UPLOAD_REMOTE="$REMOTE:$UPLOAD_REMOTE_PATH"

echo ""
echo "=== [3/6] Testing Connection ==="
test_connection
save_config

echo ""
echo "=== [4/6] Checking Folders ==="
echo "Local:"
ensure_local "$SYNC_LOCAL"
ensure_local "$UPLOAD_LOCAL"
echo "Remote:"
ensure_remote_dir "$SYNC_REMOTE_PATH"
ensure_remote_dir "$UPLOAD_REMOTE_PATH"

echo ""
echo "=== [5/6] Executing Sync Jobs ==="
echo ""

# --- Job 1: Bisync ---
echo "▶ Job 1: Bidirectional Sync"
echo "   Local:  $SYNC_LOCAL"
echo "   Remote: $SYNC_REMOTE"
echo ""

# Build the bisync tracking file name using rclone's own naming rules
safe_local=$(session_component "$SYNC_LOCAL")
safe_remote=$(session_component "$SYNC_REMOTE")
BISYNC_DIR="$(rclone_cache_dir)/bisync"
bisync_prefix="${safe_local}..${safe_remote}"
bisync_track="$BISYNC_DIR/${bisync_prefix}.path1.lst"
bisync_track2="$BISYNC_DIR/${bisync_prefix}.path2.lst"

# Auto-resolve stale state from previous crashes
needs_resync=false
if [ -f "${bisync_track}-err" ]; then
    echo "   ! Stale bisync error state detected – cleaning and forcing --resync"
    rm -f "$BISYNC_DIR/${bisync_prefix}.path1.lst-err" \
          "$BISYNC_DIR/${bisync_prefix}.path2.lst-err"
    rm -f "$bisync_track" "$BISYNC_DIR/${bisync_prefix}.path2.lst"
    needs_resync=true
fi

job1_rc=0
remote_count=$(rclone lsf "$SYNC_REMOTE" 2>/dev/null | wc -l | tr -d ' ' || true)
if [ -z "$(ls -A "$SYNC_LOCAL" 2>/dev/null || true)" ] && [ "${remote_count:-0}" -eq 0 ]; then
    echo "   Both sides empty. Skipping bisync."
elif [ -f "$bisync_track" ] && [ -f "$bisync_track2" ] && [ "$needs_resync" = false ]; then
    echo "   Tracking state exists – running normal bisync"
    run_and_log rclone bisync "$SYNC_LOCAL" "$SYNC_REMOTE" $RCLONE_OPTS || job1_rc=$?
else
    echo "   No valid tracking state – using --resync for initial sync"
    run_and_log rclone bisync "$SYNC_LOCAL" "$SYNC_REMOTE" $RCLONE_OPTS --resync || job1_rc=$?
fi
echo ""

# --- Job 2: Upload & Delete ---
echo "▶ Job 2: Upload & Delete Local"
echo "   Local:  $UPLOAD_LOCAL"
echo "   Remote: $UPLOAD_REMOTE"
echo "   ⚠️  WARNING: Local files will be DELETED after upload!"
echo ""

job2_rc=0
if [ -z "$(ls -A "$UPLOAD_LOCAL" 2>/dev/null || true)" ]; then
    echo "   Local folder empty. Nothing to upload."
else
    run_and_log rclone move "$UPLOAD_LOCAL" "$UPLOAD_REMOTE" $RCLONE_OPTS --delete-empty-src-dirs -P || job2_rc=$?
fi

# --- Report failures ---
has_failures=false
if [ "$job1_rc" -ne 0 ]; then
    echo ""
    echo "   ✗ Bisync failed (exit code: $job1_rc)"
    echo "   Common fixes:"
    echo "     - Check remote credentials / token expiry"
    echo "     - Run: rclone config update $REMOTE"
    echo "     - For bisync reset: rm ~/.cache/rclone/bisync/${safe_local}..${safe_remote}.path1.lst"
    has_failures=true
    # Write error log (rclone already logged to journal, save to file too)
    log_msg "✗ Bisync failed (exit: $job1_rc)"
fi
if [ "$job2_rc" -ne 0 ]; then
    echo ""
    echo "   ✗ Upload job failed (exit code: $job2_rc)"
    has_failures=true
    log_msg "✗ Upload failed (exit: $job2_rc)"
fi

if [ "$has_failures" = false ]; then
    # Remove empty log file if no errors occurred
    if [ -f "$LOG_FILE" ] && [ ! -s "$LOG_FILE" ]; then
        rm -f "$LOG_FILE"
    fi
fi

echo ""
echo "╔══════════════════════════════════════════════════════════════╗"
echo "║           SYNC CONFIGURATION SUMMARY                        ║"
echo "╠══════════════════════════════════════════════════════════════╣"
printf "║ Remote: %-52s ║\n" "$REMOTE"
echo "╠══════════════════════════════════════════════════════════════╣"

echo "║                                                              ║"
echo "║ [BISYNC] Two-way synchronization                             ║"
printf "║   Local:  %-50s ║\n" "$SYNC_LOCAL"
printf "║   Remote: %-50s ║\n" "$SYNC_REMOTE"
printf "║   Status: %-50s ║\n" "$(count_remote_items "$SYNC_REMOTE_PATH")"
echo "║                                                              ║"

echo "║ [UPLOAD] One-way upload → delete local                       ║"
printf "║   Local:  %-50s ║\n" "$UPLOAD_LOCAL"
printf "║   Remote: %-50s ║\n" "$UPLOAD_REMOTE"
printf "║   Status: %-50s ║\n" "$(count_remote_items "$UPLOAD_REMOTE_PATH")"
echo "║                                                              ║"
echo "╚══════════════════════════════════════════════════════════════╝"

echo ""
echo "📂 Remote contents managed by this script:"
show_tree "$SYNC_REMOTE_PATH"
show_tree "$UPLOAD_REMOTE_PATH"

echo ""
echo "=== [6/6] Setting Up Automatic Sync ==="
echo ""
if [ "$(uname -s)" = "Linux" ]; then
    if ! setup_sync_timer "$SYNC_INTERVAL"; then
        echo "⚠️  Could not install the systemd timer (sync itself completed)."
    fi
else
    echo "   Automatic scheduling is not installed on this platform."
    echo "   On macOS, install the LaunchAgent once:"
    echo "     cp \"$SCRIPT_DIR/rclone-sync.plist\" ~/Library/LaunchAgents/"
    echo '     launchctl bootstrap gui/$(id -u) ~/Library/LaunchAgents/rclone-sync.plist'
fi

echo ""
if [ "$has_failures" = true ]; then
    echo "⚠️  Completed with errors. Check the messages above for details."
    exit 1
else
    echo "✅ All operations completed!"
fi

# vim: set ts=4 sw=4 et: