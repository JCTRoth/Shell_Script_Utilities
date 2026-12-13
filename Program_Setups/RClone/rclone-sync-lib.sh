#!/usr/bin/env bash
# ==============================================================================
# Shared helpers for the RClone sync scripts.
#
# Source this file after setting CONFIG_FILE:
#   . "$SCRIPT_DIR/rclone-sync-lib.sh"
# ==============================================================================

# Read a key from the runtime config written by setup_ryclone.sh.
config_value() {
    local key="$1"
    if [ -f "$CONFIG_FILE" ]; then
        grep -m1 "^${key}=" "$CONFIG_FILE" 2>/dev/null | cut -d= -f2- || true
    fi
}

# Return rclone's cache directory (respects platform and --cache-dir).
rclone_cache_dir() {
    local dir
    dir=$(rclone config paths 2>/dev/null | sed -n 's/^Cache dir:[[:space:]]*//p' | head -1 || true)
    if [ -z "$dir" ]; then
        dir="${XDG_CACHE_HOME:-$HOME/.cache}/rclone"
    fi
    printf '%s' "$dir"
}

# Reproduce rclone's bisync session-name normalization
# (CanonicalPath + StripHexString).
session_component() {
    printf '%s' "$1" \
        | sed 's|^[/\\]*||; s|[/\\]*$||' \
        | sed 's/[[:space:]\\/:?*]/_/g' \
        | sed 's/{[^}]*}//'
}
