#!/usr/bin/env bash
# ==============================================================================
# RClone sync test suite
#
# Uses fake `rclone` and `systemctl` executables (tests/fake_bin) so the real
# scripts can be exercised end-to-end without network access, cloud credentials,
# or systemd. Run with:
#
#   bash Program_Setups/RClone/tests/run_tests.sh
# ==============================================================================

set -u

TESTS_DIR="$(cd "$(dirname "$0")" && pwd)"
RCLONE_DIR="$(cd "$TESTS_DIR/.." && pwd)"
FAKE_BIN="$TESTS_DIR/fake_bin"
export RCLONE_DIR FAKE_BIN

PASS=0
FAIL=0
CURRENT_LOG=""

# ── Assertions ────────────────────────────────────────────────────────────────

assert_eq() {
    local expected="$1" actual="$2" msg="${3:-values differ}"
    if [ "$expected" != "$actual" ]; then
        printf 'assertion failed: %s (expected %q, got %q)\n' \
            "$msg" "$expected" "$actual" >&2
        return 1
    fi
}

assert_file_contains() {
    local file="$1" needle="$2"
    if ! grep -Fq -- "$needle" "$file" 2>/dev/null; then
        printf 'assertion failed: %s does not contain %q\n' "$file" "$needle" >&2
        return 1
    fi
}

assert_file_not_contains() {
    local file="$1" needle="$2"
    if grep -Fq -- "$needle" "$file" 2>/dev/null; then
        printf 'assertion failed: %s unexpectedly contains %q\n' "$file" "$needle" >&2
        return 1
    fi
}

assert_file_exists() {
    local file="$1"
    if [ ! -e "$file" ]; then
        printf 'assertion failed: expected %s to exist\n' "$file" >&2
        return 1
    fi
}

assert_file_absent() {
    local file="$1"
    if [ -e "$file" ]; then
        printf 'assertion failed: expected %s to be absent\n' "$file" >&2
        return 1
    fi
}

assert_count() {
    local expected="$1" file="$2" needle="$3" actual
    actual=$(grep -c -F -- "$needle" "$file" 2>/dev/null || true)
    assert_eq "$expected" "$actual" "count of '$needle' in $file"
}

# ── Sandbox ───────────────────────────────────────────────────────────────────

new_sandbox() {
    SBX=$(mktemp -d "${TMPDIR:-/tmp}/rclone-tests.XXXXXX")
    export HOME="$SBX/home"
    export FAKE_RCLONE_STATE="$SBX/remote"
    export FAKE_RCLONE_LOG="$SBX/rclone.log"
    export FAKE_SYSTEMCTL_LOG="$SBX/systemctl.log"
    export PATH="$FAKE_BIN:$PATH"
    export TERM=xterm
    export RCLONE_SYNC_RETRY_DELAY=0

    mkdir -p "$HOME" "$FAKE_RCLONE_STATE/YandexDisk"
    : > "$FAKE_RCLONE_LOG"
    : > "$FAKE_SYSTEMCTL_LOG"
    printf 'YandexDisk\n' > "$FAKE_RCLONE_STATE/remotes"
}

add_remote() {
    local name="$1"
    printf '%s\n' "$name" >> "$FAKE_RCLONE_STATE/remotes"
    mkdir -p "$FAKE_RCLONE_STATE/$name"
}

write_config() {
    mkdir -p "$HOME/.config/rclone-sync"
    {
        printf 'remote=%s\n' "${1:-YandexDisk}"
        printf 'sync_local=%s\n' "${2:-$HOME/00_Sync}"
        printf 'upload_local=%s\n' "${3:-$HOME/00_Upload_Images}"
        printf 'sync_remote_path=%s\n' "${4:-00_Sync}"
        printf 'upload_remote_path=%s\n' "${5:-00_Upload_Images}"
        printf 'log_file=%s\n' "${6:-$HOME/.rclone_sync.log}"
    } > "$HOME/.config/rclone-sync/config"
}

# ── sync_now.sh ───────────────────────────────────────────────────────────────

test_sync_now_first_run_uses_bisync_resync() {
    mkdir -p "$HOME/00_Sync" "$HOME/00_Upload_Images"

    bash "$RCLONE_DIR/sync_now.sh" > "$SBX/out.log" 2>&1

    assert_file_contains "$FAKE_RCLONE_LOG" "rclone bisync $HOME/00_Sync YandexDisk:00_Sync"
    assert_file_contains "$FAKE_RCLONE_LOG" "--resync"
    assert_file_not_contains "$FAKE_RCLONE_LOG" "rclone sync "
    assert_file_contains "$SBX/out.log" "Job 1: Bidirectional Sync (bisync)"
}

test_sync_now_second_run_is_incremental() {
    mkdir -p "$HOME/00_Sync" "$HOME/00_Upload_Images"

    bash "$RCLONE_DIR/sync_now.sh" > /dev/null 2>&1
    bash "$RCLONE_DIR/sync_now.sh" > /dev/null 2>&1

    assert_count 2 "$FAKE_RCLONE_LOG" "rclone bisync"
    assert_count 1 "$FAKE_RCLONE_LOG" "--resync"
}

test_sync_now_cleans_stale_bisync_error_state() {
    mkdir -p "$HOME/00_Sync" "$HOME/00_Upload_Images"
    local safe_local safe_remote prefix track_dir
    safe_local=$(printf '%s' "$HOME/00_Sync" | sed 's|[/:]|_|g; s|^_||')
    safe_remote=$(printf '%s' "YandexDisk:00_Sync" | sed 's|[/:]|_|g')
    prefix="${safe_local}..${safe_remote}"
    track_dir="$HOME/.cache/rclone/bisync"
    mkdir -p "$track_dir"
    : > "$track_dir/${prefix}.path1.lst"
    : > "$track_dir/${prefix}.path1.lst-err"

    bash "$RCLONE_DIR/sync_now.sh" > "$SBX/out.log" 2>&1

    assert_file_contains "$SBX/out.log" "Stale bisync error state"
    assert_file_contains "$FAKE_RCLONE_LOG" "--resync"
    assert_file_absent "$track_dir/${prefix}.path1.lst-err"
}

test_sync_now_resyncs_when_path2_is_missing() {
    mkdir -p "$HOME/00_Sync" "$HOME/00_Upload_Images"
    local safe_local safe_remote prefix track_dir
    safe_local=$(printf '%s' "$HOME/00_Sync" | sed 's|[/:]|_|g; s|^_||')
    safe_remote=$(printf '%s' "YandexDisk:00_Sync" | sed 's|[/:]|_|g')
    prefix="${safe_local}..${safe_remote}"
    track_dir="$HOME/.cache/rclone/bisync"
    mkdir -p "$track_dir"
    : > "$track_dir/${prefix}.path1.lst"

    bash "$RCLONE_DIR/sync_now.sh" > "$SBX/out.log" 2>&1

    assert_file_contains "$SBX/out.log" "No valid tracking state"
    assert_file_contains "$FAKE_RCLONE_LOG" "--resync"
}

test_sync_now_uses_paths_from_config() {
    local custom_sync="$HOME/CustomSync"
    local custom_upload="$HOME/CustomUpload"
    mkdir -p "$custom_sync" "$custom_upload"
    printf 'doc\n' > "$custom_sync/doc.txt"
    write_config YandexDisk "$custom_sync" "$custom_upload" CustomSync CustomUpload

    bash "$RCLONE_DIR/sync_now.sh" > "$SBX/out.log" 2>&1

    assert_file_contains "$FAKE_RCLONE_LOG" "rclone bisync $custom_sync YandexDisk:CustomSync"
    assert_file_exists "$FAKE_RCLONE_STATE/YandexDisk/CustomSync/doc.txt"
}

test_sync_now_handles_spaces_in_paths_incrementally() {
    local custom_sync="$HOME/My Sync"
    local custom_upload="$HOME/My Upload"
    mkdir -p "$custom_sync" "$custom_upload"
    write_config YandexDisk "$custom_sync" "$custom_upload" "My Sync" "My Upload"

    bash "$RCLONE_DIR/sync_now.sh" > /dev/null 2>&1
    bash "$RCLONE_DIR/sync_now.sh" > "$SBX/out.log" 2>&1

    assert_count 2 "$FAKE_RCLONE_LOG" "rclone bisync"
    assert_count 1 "$FAKE_RCLONE_LOG" "--resync"
    assert_file_contains "$SBX/out.log" "Tracking state found"
}

test_sync_now_dry_run_transfers_nothing() {
    mkdir -p "$HOME/00_Sync" "$HOME/00_Upload_Images"
    mkdir -p "$FAKE_RCLONE_STATE/YandexDisk/00_Sync" \
             "$FAKE_RCLONE_STATE/YandexDisk/00_Upload_Images"
    printf 'photo\n' > "$HOME/00_Upload_Images/photo.jpg"

    bash "$RCLONE_DIR/sync_now.sh" --dry-run > "$SBX/out.log" 2>&1

    assert_file_contains "$FAKE_RCLONE_LOG" "rclone bisync $HOME/00_Sync YandexDisk:00_Sync"
    assert_file_contains "$FAKE_RCLONE_LOG" "rclone move $HOME/00_Upload_Images YandexDisk:00_Upload_Images"
    assert_file_contains "$FAKE_RCLONE_LOG" "--dry-run"
    assert_file_exists "$HOME/00_Upload_Images/photo.jpg"
    assert_file_absent "$FAKE_RCLONE_STATE/YandexDisk/00_Upload_Images/photo.jpg"
    assert_file_contains "$SBX/out.log" "DRY-RUN — no files were actually transferred"
}

test_sync_now_dry_run_does_not_create_folders_or_clean_state() {
    local safe_local safe_remote prefix track_dir
    safe_local=$(printf '%s' "$HOME/00_Sync" | sed 's|[/:]|_|g; s|^_||')
    safe_remote=$(printf '%s' "YandexDisk:00_Sync" | sed 's|[/:]|_|g')
    prefix="${safe_local}..${safe_remote}"
    track_dir="$HOME/.cache/rclone/bisync"
    mkdir -p "$track_dir"
    : > "$track_dir/${prefix}.path1.lst-err"

    bash "$RCLONE_DIR/sync_now.sh" --dry-run > "$SBX/out.log" 2>&1

    assert_file_absent "$HOME/00_Sync"
    assert_file_absent "$HOME/00_Upload_Images"
    assert_file_absent "$FAKE_RCLONE_STATE/YandexDisk/00_Sync"
    assert_file_exists "$track_dir/${prefix}.path1.lst-err"
    assert_file_contains "$SBX/out.log" "would create local folder"
    assert_file_contains "$SBX/out.log" "would create remote directory"
    assert_file_contains "$SBX/out.log" "dry-run leaves it untouched"
    assert_file_not_contains "$FAKE_RCLONE_LOG" "rclone bisync"
    assert_file_not_contains "$FAKE_RCLONE_LOG" "rclone move"
}

test_sync_now_dry_run_reports_job_failure() {
    mkdir -p "$HOME/00_Sync" "$HOME/00_Upload_Images"
    mkdir -p "$FAKE_RCLONE_STATE/YandexDisk/00_Sync" \
             "$FAKE_RCLONE_STATE/YandexDisk/00_Upload_Images"
    export FAKE_RCLONE_BISYNC_FAIL_TIMES=99

    if bash "$RCLONE_DIR/sync_now.sh" --dry-run > "$SBX/out.log" 2>&1; then
        printf 'assertion failed: failing dry-run should exit non-zero\n' >&2
        return 1
    fi

    assert_file_contains "$SBX/out.log" "bisync failed (exit: 1)"
    assert_file_contains "$SBX/out.log" "failed (1)"
}


test_sync_now_tracking_filename_matches_rclone_convention() {
    local local_dir="/tmp/rclone canonical-local"
    local remote_path="/tmp/rclone canonical-remote {cfg}"
    local expected="tmp_rclone_canonical-local..YandexDisk__tmp_rclone_canonical-remote_.path1.lst"

    rm -rf "$local_dir" "$remote_path"
    mkdir -p "$local_dir" "$remote_path"
    write_config YandexDisk "$local_dir" "$HOME/00_Upload_Images" "$remote_path" "Uploads"

    bash "$RCLONE_DIR/sync_now.sh" > "$SBX/out.log" 2>&1

    assert_file_exists "$HOME/.cache/rclone/bisync/$expected"
    rm -rf "$local_dir" "$remote_path"
}

test_sync_now_rejects_unknown_option() {
    if bash "$RCLONE_DIR/sync_now.sh" --bogus > "$SBX/out.log" 2>&1; then
        printf 'assertion failed: --bogus should have failed\n' >&2
        return 1
    fi
    assert_file_contains "$SBX/out.log" "Unknown option: --bogus"
}

test_sync_now_rejects_multiple_remotes() {
    if bash "$RCLONE_DIR/sync_now.sh" YandexDisk Backup > "$SBX/out.log" 2>&1; then
        printf 'assertion failed: multiple remotes should have failed\n' >&2
        return 1
    fi
    assert_file_contains "$SBX/out.log" "Multiple remotes specified"
}

test_sync_now_rejects_unknown_remote() {
    if bash "$RCLONE_DIR/sync_now.sh" MissingRemote > "$SBX/out.log" 2>&1; then
        printf 'assertion failed: unknown remote should have failed\n' >&2
        return 1
    fi
    assert_file_contains "$SBX/out.log" "Remote 'MissingRemote' is not configured"
}

test_sync_now_uses_saved_remote() {
    add_remote Backup
    write_config Backup

    bash "$RCLONE_DIR/sync_now.sh" > "$SBX/out.log" 2>&1

    assert_file_contains "$FAKE_RCLONE_LOG" "rclone bisync $HOME/00_Sync Backup:00_Sync"
    assert_file_not_contains "$FAKE_RCLONE_LOG" "YandexDisk:00_Sync"
}

test_sync_now_moves_upload_files() {
    mkdir -p "$HOME/00_Sync" "$HOME/00_Upload_Images"
    printf 'photo\n' > "$HOME/00_Upload_Images/photo.jpg"

    bash "$RCLONE_DIR/sync_now.sh" > "$SBX/out.log" 2>&1

    assert_file_exists "$FAKE_RCLONE_STATE/YandexDisk/00_Upload_Images/photo.jpg"
    assert_file_absent "$HOME/00_Upload_Images/photo.jpg"
    assert_file_contains "$FAKE_RCLONE_LOG" "rclone move $HOME/00_Upload_Images YandexDisk:00_Upload_Images"
    assert_file_contains "$FAKE_RCLONE_LOG" "--delete-empty-src-dirs"
}

test_sync_now_reports_bisync_failure() {
    mkdir -p "$HOME/00_Sync" "$HOME/00_Upload_Images"
    export FAKE_RCLONE_BISYNC_FAIL_TIMES=99

    if bash "$RCLONE_DIR/sync_now.sh" > "$SBX/out.log" 2>&1; then
        printf 'assertion failed: bisync failure should have produced a non-zero exit\n' >&2
        return 1
    fi

    assert_file_contains "$SBX/out.log" "bisync failed (exit: 1)"
    assert_file_contains "$SBX/out.log" "failed (1)"
}

test_sync_now_reports_upload_failure() {
    mkdir -p "$HOME/00_Sync" "$HOME/00_Upload_Images"
    printf 'photo\n' > "$HOME/00_Upload_Images/photo.jpg"
    export FAKE_RCLONE_MOVE_FAIL_TIMES=99

    if bash "$RCLONE_DIR/sync_now.sh" > "$SBX/out.log" 2>&1; then
        printf 'assertion failed: move failure should produce a non-zero exit\n' >&2
        return 1
    fi

    assert_file_contains "$SBX/out.log" "Upload failed (exit: 1)"
    assert_file_contains "$SBX/out.log" "failed (1)"
    assert_file_exists "$HOME/00_Upload_Images/photo.jpg"
}

# ── setup_ryclone_headless.sh ─────────────────────────────────────────────────

test_headless_first_run_uses_resync() {
    bash "$RCLONE_DIR/setup_ryclone_headless.sh" > "$SBX/out.log" 2>&1

    assert_file_exists "$HOME/00_Sync"
    assert_file_exists "$HOME/00_Upload_Images"
    assert_file_exists "$FAKE_RCLONE_STATE/YandexDisk/00_Sync"
    assert_file_exists "$FAKE_RCLONE_STATE/YandexDisk/00_Upload_Images"
    assert_file_contains "$FAKE_RCLONE_LOG" "rclone bisync $HOME/00_Sync YandexDisk:00_Sync"
    assert_file_contains "$FAKE_RCLONE_LOG" "--resync"
    assert_file_absent "$HOME/.rclone_sync.log"
}

test_headless_retries_failed_bisync_then_succeeds() {
    export FAKE_RCLONE_BISYNC_FAIL_TIMES=1

    bash "$RCLONE_DIR/setup_ryclone_headless.sh" > "$SBX/out.log" 2>&1

    assert_count 2 "$FAKE_RCLONE_LOG" "rclone bisync"
    assert_file_absent "$HOME/.rclone_sync.log"
}

test_headless_logs_failure_after_all_retries() {
    export FAKE_RCLONE_BISYNC_FAIL_TIMES=99

    if bash "$RCLONE_DIR/setup_ryclone_headless.sh" > "$SBX/out.log" 2>&1; then
        printf 'assertion failed: persistent bisync failure should exit non-zero\n' >&2
        return 1
    fi

    assert_file_exists "$HOME/.rclone_sync.log"
    assert_file_contains "$HOME/.rclone_sync.log" "Errors: bisync=1"
    assert_file_contains "$HOME/.rclone_sync.log" "attempt 3/3"
    assert_count 3 "$FAKE_RCLONE_LOG" "rclone bisync"
}

test_headless_quiet_on_success_even_with_rclone_output() {
    mkdir -p "$HOME/00_Upload_Images"
    printf 'photo\n' > "$HOME/00_Upload_Images/photo.jpg"
    export FAKE_RCLONE_NOISY=1

    bash "$RCLONE_DIR/setup_ryclone_headless.sh" > "$SBX/out.log" 2>&1

    assert_eq "0" "$(wc -c < "$SBX/out.log" | tr -d ' ')" "headless should not print on success"
    assert_file_absent "$HOME/.rclone_sync.log"
}

test_headless_retries_connectivity_failure() {
    export FAKE_RCLONE_LSD_FAIL_TIMES=1

    bash "$RCLONE_DIR/setup_ryclone_headless.sh" > "$SBX/out.log" 2>&1

    assert_count 2 "$FAKE_RCLONE_LOG" "rclone lsd"
    assert_file_absent "$HOME/.rclone_sync.log"
}

test_headless_retries_upload_failure() {
    mkdir -p "$HOME/00_Upload_Images"
    printf 'photo\n' > "$HOME/00_Upload_Images/photo.jpg"
    export FAKE_RCLONE_MOVE_FAIL_TIMES=1

    bash "$RCLONE_DIR/setup_ryclone_headless.sh" > "$SBX/out.log" 2>&1

    assert_count 2 "$FAKE_RCLONE_LOG" "rclone move"
    assert_file_exists "$FAKE_RCLONE_STATE/YandexDisk/00_Upload_Images/photo.jpg"
    assert_file_absent "$HOME/.rclone_sync.log"
}

test_headless_retries_remote_directory_creation() {
    export FAKE_RCLONE_MKDIR_FAIL_TIMES=1

    bash "$RCLONE_DIR/setup_ryclone_headless.sh" > "$SBX/out.log" 2>&1

    assert_file_exists "$FAKE_RCLONE_STATE/YandexDisk/00_Sync"
    assert_file_exists "$FAKE_RCLONE_STATE/YandexDisk/00_Upload_Images"
    assert_file_absent "$HOME/.rclone_sync.log"
}

test_headless_logs_unreachable_remote() {
    export FAKE_RCLONE_FAIL_LSD=1

    if bash "$RCLONE_DIR/setup_ryclone_headless.sh" > "$SBX/out.log" 2>&1; then
        printf 'assertion failed: unreachable remote should exit non-zero\n' >&2
        return 1
    fi

    assert_count 3 "$FAKE_RCLONE_LOG" "rclone lsd"
    assert_file_contains "$HOME/.rclone_sync.log" "Connectivity check failed (attempt 3/3"
    assert_file_contains "$HOME/.rclone_sync.log" "Read access FAILED"
}

test_headless_keeps_valid_state_on_transient_failure() {
    bash "$RCLONE_DIR/setup_ryclone_headless.sh" > /dev/null 2>&1
    assert_count 1 "$FAKE_RCLONE_LOG" "--resync"

    export FAKE_RCLONE_BISYNC_FAIL_TIMES=1
    bash "$RCLONE_DIR/setup_ryclone_headless.sh" > "$SBX/out.log" 2>&1

    assert_count 3 "$FAKE_RCLONE_LOG" "rclone bisync"
    assert_count 1 "$FAKE_RCLONE_LOG" "--resync"
    assert_eq 1 "$(find "$HOME/.cache/rclone/bisync" -name '*.path1.lst' | wc -l | tr -d ' ')" \
        "tracking state should be kept after a transient failure"
}

test_headless_cleans_err_state_and_resyncs() {
    bash "$RCLONE_DIR/setup_ryclone_headless.sh" > /dev/null 2>&1
    assert_count 1 "$FAKE_RCLONE_LOG" "--resync"

    export FAKE_RCLONE_BISYNC_FAIL_TIMES=1
    export FAKE_RCLONE_BISYNC_ERR_ON_FAIL=1
    bash "$RCLONE_DIR/setup_ryclone_headless.sh" > "$SBX/out.log" 2>&1

    assert_count 3 "$FAKE_RCLONE_LOG" "rclone bisync"
    assert_count 2 "$FAKE_RCLONE_LOG" "--resync"
    assert_eq 0 "$(find "$HOME/.cache/rclone/bisync" -name '*-err' | wc -l | tr -d ' ')" \
        "error-state files should be cleaned before the retry"
}

test_headless_logs_move_failure_output() {
    mkdir -p "$HOME/00_Upload_Images"
    printf 'photo\n' > "$HOME/00_Upload_Images/photo.jpg"
    export FAKE_RCLONE_MOVE_FAIL_TIMES=99

    if bash "$RCLONE_DIR/setup_ryclone_headless.sh" > "$SBX/out.log" 2>&1; then
        printf 'assertion failed: persistent move failure should exit non-zero\n' >&2
        return 1
    fi

    assert_file_contains "$HOME/.rclone_sync.log" "Upload failed (attempt 3/3"
    assert_file_contains "$HOME/.rclone_sync.log" "simulated move failure"
    assert_file_contains "$HOME/.rclone_sync.log" "--- move output ---"
}

test_headless_uses_saved_remote() {
    add_remote Backup
    write_config Backup

    bash "$RCLONE_DIR/setup_ryclone_headless.sh" > "$SBX/out.log" 2>&1

    assert_file_contains "$FAKE_RCLONE_LOG" "rclone bisync $HOME/00_Sync Backup:00_Sync"
    assert_file_not_contains "$FAKE_RCLONE_LOG" "YandexDisk:00_Sync"
}

test_headless_fails_when_saved_remote_is_gone() {
    write_config Gone

    if bash "$RCLONE_DIR/setup_ryclone_headless.sh" > "$SBX/out.log" 2>&1; then
        printf 'assertion failed: missing saved remote should exit non-zero\n' >&2
        return 1
    fi

    assert_file_contains "$HOME/.rclone_sync.log" "Configured remote 'Gone' no longer exists"
}

test_headless_uses_paths_from_config() {
    local custom_sync="$HOME/CustomSync"
    local custom_upload="$HOME/CustomUpload"
    mkdir -p "$custom_sync" "$custom_upload"
    printf 'doc\n' > "$custom_sync/doc.txt"
    printf 'photo\n' > "$custom_upload/photo.jpg"
    write_config YandexDisk "$custom_sync" "$custom_upload" CustomSync CustomUpload

    bash "$RCLONE_DIR/setup_ryclone_headless.sh" > "$SBX/out.log" 2>&1

    assert_file_contains "$FAKE_RCLONE_LOG" "rclone bisync $custom_sync YandexDisk:CustomSync"
    assert_file_exists "$FAKE_RCLONE_STATE/YandexDisk/CustomSync/doc.txt"
    assert_file_exists "$FAKE_RCLONE_STATE/YandexDisk/CustomUpload/photo.jpg"
    assert_file_absent "$custom_upload/photo.jpg"
}

# ── setup_ryclone.sh ──────────────────────────────────────────────────────────

test_setup_empty_folders_writes_2h_timer_and_config() {
    bash "$RCLONE_DIR/setup_ryclone.sh" < /dev/null > "$SBX/out.log" 2>&1

    assert_file_contains "$HOME/.config/systemd/user/rclone-sync.timer" "OnUnitActiveSec=2h"
    assert_file_not_contains "$HOME/.config/systemd/user/rclone-sync.service" "Restart="
    assert_file_contains "$HOME/.config/systemd/user/rclone-sync.service" "Environment=HOME=%h"
    assert_file_contains "$HOME/.config/rclone-sync/config" "remote=YandexDisk"
    assert_file_contains "$HOME/.config/rclone-sync/config" "sync_local=$HOME/00_Sync"
    assert_file_contains "$FAKE_SYSTEMCTL_LOG" "systemctl --user daemon-reload"
    assert_file_contains "$FAKE_SYSTEMCTL_LOG" "systemctl --user start rclone-sync.timer"
    assert_file_contains "$SBX/out.log" "Both sides empty"
    assert_file_not_contains "$FAKE_RCLONE_LOG" "rclone bisync"
}

test_setup_selects_second_remote_and_persists_it() {
    add_remote Backup

    printf '2\n' | bash "$RCLONE_DIR/setup_ryclone.sh" > "$SBX/out.log" 2>&1

    assert_file_contains "$HOME/.config/rclone-sync/config" "remote=Backup"
    assert_file_contains "$FAKE_RCLONE_LOG" "rclone lsd Backup:"
}

test_setup_syncs_files_and_moves_upload() {
    mkdir -p "$HOME/00_Sync" "$HOME/00_Upload_Images"
    printf 'hello\n' > "$HOME/00_Sync/doc.txt"
    printf 'photo\n' > "$HOME/00_Upload_Images/photo.jpg"

    bash "$RCLONE_DIR/setup_ryclone.sh" < /dev/null > "$SBX/out.log" 2>&1

    assert_file_contains "$FAKE_RCLONE_LOG" "rclone bisync $HOME/00_Sync YandexDisk:00_Sync"
    assert_file_contains "$FAKE_RCLONE_LOG" "--resync"
    assert_file_exists "$FAKE_RCLONE_STATE/YandexDisk/00_Sync/doc.txt"
    assert_file_exists "$FAKE_RCLONE_STATE/YandexDisk/00_Upload_Images/photo.jpg"
    assert_file_absent "$HOME/00_Upload_Images/photo.jpg"
    assert_file_contains "$SBX/out.log" "All operations completed!"
}

test_setup_second_run_is_incremental() {
    mkdir -p "$HOME/00_Sync" "$HOME/00_Upload_Images"
    printf 'hello\n' > "$HOME/00_Sync/doc.txt"

    bash "$RCLONE_DIR/setup_ryclone.sh" < /dev/null > /dev/null 2>&1
    bash "$RCLONE_DIR/setup_ryclone.sh" < /dev/null > "$SBX/out.log" 2>&1

    assert_count 1 "$FAKE_RCLONE_LOG" "--resync"
    assert_file_contains "$SBX/out.log" "Tracking state exists"
}

test_setup_reports_bisync_failure_without_aborting() {
    mkdir -p "$HOME/00_Sync" "$HOME/00_Upload_Images"
    printf 'hello\n' > "$HOME/00_Sync/doc.txt"
    export FAKE_RCLONE_BISYNC_FAIL_TIMES=99

    if bash "$RCLONE_DIR/setup_ryclone.sh" < /dev/null > "$SBX/out.log" 2>&1; then
        printf 'assertion failed: bisync failure should exit non-zero\n' >&2
        return 1
    fi

    assert_file_contains "$SBX/out.log" "Bisync failed (exit code: 1)"
    assert_file_contains "$SBX/out.log" "Completed with errors"
}

test_setup_accepts_custom_interval() {
    SYNC_INTERVAL=30min bash "$RCLONE_DIR/setup_ryclone.sh" < /dev/null > "$SBX/out.log" 2>&1

    assert_file_contains "$HOME/.config/systemd/user/rclone-sync.timer" "OnUnitActiveSec=30min"
}

# ── monitor_ryclone.sh ────────────────────────────────────────────────────────

test_monitor_once_prints_snapshot() {
    mkdir -p "$HOME/00_Sync" "$HOME/00_Upload_Images"
    mkdir -p "$FAKE_RCLONE_STATE/YandexDisk/00_Sync" \
             "$FAKE_RCLONE_STATE/YandexDisk/00_Upload_Images"
    printf '[2026-01-01 00:00:00] test activity\n' > "$HOME/.rclone_sync.log"

    bash "$RCLONE_DIR/monitor_ryclone.sh" --once > "$SBX/out.log" 2>&1

    assert_file_contains "$SBX/out.log" "RCLONE SYNC MONITOR"
    assert_file_contains "$SBX/out.log" "YandexDisk"
    assert_file_contains "$SBX/out.log" "Sync folder"
    assert_file_contains "$SBX/out.log" "Recent Activity"
    assert_file_contains "$SBX/out.log" "test activity"
}

test_monitor_once_survives_rclone_failures() {
    mkdir -p "$HOME/00_Sync" "$HOME/00_Upload_Images"
    export FAKE_RCLONE_FAIL_ABOUT=1
    export FAKE_RCLONE_FAIL_LSF=1

    bash "$RCLONE_DIR/monitor_ryclone.sh" --once > "$SBX/out.log" 2>&1

    assert_file_contains "$SBX/out.log" "RCLONE SYNC MONITOR"
    assert_file_contains "$SBX/out.log" "quota unavailable"
    assert_file_contains "$SBX/out.log" "0 items"
}

test_monitor_once_survives_listremotes_failure() {
    mkdir -p "$HOME/00_Sync" "$HOME/00_Upload_Images"
    export FAKE_RCLONE_FAIL_LISTREMOTES=1

    bash "$RCLONE_DIR/monitor_ryclone.sh" --once > "$SBX/out.log" 2>&1

    assert_file_contains "$SBX/out.log" "RCLONE SYNC MONITOR"
    assert_file_contains "$SBX/out.log" "Local Storage"
    assert_file_not_contains "$SBX/out.log" "Cloud Storage"
}

test_monitor_reads_paths_and_log_from_config() {
    local custom_sync="$HOME/CustomSync"
    local custom_upload="$HOME/CustomUpload"
    local custom_log="$HOME/custom-sync.log"
    mkdir -p "$custom_sync" "$custom_upload"
    mkdir -p "$FAKE_RCLONE_STATE/YandexDisk/CustomSync" \
             "$FAKE_RCLONE_STATE/YandexDisk/CustomUpload"
    printf 'custom log line\n' > "$custom_log"
    write_config YandexDisk "$custom_sync" "$custom_upload" CustomSync CustomUpload "$custom_log"

    bash "$RCLONE_DIR/monitor_ryclone.sh" --once > "$SBX/out.log" 2>&1

    assert_file_contains "$SBX/out.log" "$custom_sync"
    assert_file_contains "$SBX/out.log" "$custom_upload"
    assert_file_contains "$SBX/out.log" "YandexDisk:CustomSync"
    assert_file_contains "$SBX/out.log" "custom log line"
}

# ── Runner ────────────────────────────────────────────────────────────────────

run_test() {
    local name="$1"
    local rc=0
    CURRENT_LOG=$(mktemp "${TMPDIR:-/tmp}/rclone-test-log.XXXXXX")
    printf '  %-62s' "$name"
    (
        set -e
        new_sandbox
        trap 'rm -rf "$SBX"' EXIT
        "$name"
    ) >"$CURRENT_LOG" 2>&1
    rc=$?
    if [ "$rc" -eq 0 ]; then
        printf 'ok\n'
        PASS=$((PASS + 1))
    else
        printf 'FAIL\n'
        FAIL=$((FAIL + 1))
        sed 's/^/      /' "$CURRENT_LOG"
    fi
    rm -f "$CURRENT_LOG"
}

for test_name in \
    test_sync_now_first_run_uses_bisync_resync \
    test_sync_now_second_run_is_incremental \
    test_sync_now_cleans_stale_bisync_error_state \
    test_sync_now_resyncs_when_path2_is_missing \
    test_sync_now_uses_paths_from_config \
    test_sync_now_handles_spaces_in_paths_incrementally \
    test_sync_now_dry_run_transfers_nothing \
    test_sync_now_dry_run_does_not_create_folders_or_clean_state \
    test_sync_now_dry_run_reports_job_failure \
    test_sync_now_tracking_filename_matches_rclone_convention \
    test_sync_now_rejects_unknown_option \
    test_sync_now_rejects_multiple_remotes \
    test_sync_now_rejects_unknown_remote \
    test_sync_now_uses_saved_remote \
    test_sync_now_moves_upload_files \
    test_sync_now_reports_bisync_failure \
    test_sync_now_reports_upload_failure \
    test_headless_first_run_uses_resync \
    test_headless_retries_failed_bisync_then_succeeds \
    test_headless_logs_failure_after_all_retries \
    test_headless_quiet_on_success_even_with_rclone_output \
    test_headless_retries_connectivity_failure \
    test_headless_retries_remote_directory_creation \
    test_headless_logs_unreachable_remote \
    test_headless_retries_upload_failure \
    test_headless_keeps_valid_state_on_transient_failure \
    test_headless_cleans_err_state_and_resyncs \
    test_headless_logs_move_failure_output \
    test_headless_uses_saved_remote \
    test_headless_fails_when_saved_remote_is_gone \
    test_headless_uses_paths_from_config \
    test_setup_empty_folders_writes_2h_timer_and_config \
    test_setup_selects_second_remote_and_persists_it \
    test_setup_syncs_files_and_moves_upload \
    test_setup_second_run_is_incremental \
    test_setup_reports_bisync_failure_without_aborting \
    test_setup_accepts_custom_interval \
    test_monitor_once_prints_snapshot \
    test_monitor_once_survives_rclone_failures \
    test_monitor_once_survives_listremotes_failure \
    test_monitor_reads_paths_and_log_from_config
do
    run_test "$test_name"
done

echo ""
echo "Passed: $PASS  Failed: $FAIL"
[ "$FAIL" -eq 0 ]
