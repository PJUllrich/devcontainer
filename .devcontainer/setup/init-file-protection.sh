#!/bin/bash
# Protects sensitive files and sets up Claude project settings.
#
# 1. Bind-mounts empty files over paths listed in protected-paths.txt
#    so the container sees empty files while the host is unaffected.
# 2. Creates Claude project-level settings with deny rules as a
#    secondary safeguard.
#
# Must run as root (for mount --bind). Everything under /workspace and
# /home/dev is writable by the dev user, so this script reads its
# configuration only from the image and touches dev-owned paths only as dev.

set -euo pipefail

DEV_USER="dev"
DEV_HOME="/home/dev"

# The copy baked into the image. Never read the workspace copy: dev can edit
# it, and an emptied list would expose the files on the next start. Apply
# edits with `make dc.rebuild`.
PROTECTED_PATHS="/etc/devcontainer/protected-paths.txt"

# Root-owned home for the empty shadow files. /tmp is world-writable, so dev
# could create the shadow files there first.
SHADOW_DIR="/run/devcontainer-protected"

# --- Fix ownership of Docker volume mounts (created as root by default) ---
# These paths are separate named-volume mount points, so ownership inherited
# from the workspace bind mount does not apply to them.
for volume_path in \
    /home/dev/.codex \
    /workspace/assets/node_modules \
    /workspace/_build \
    /workspace/deps \
    /workspace/priv/native; do
    [ -d "$volume_path" ] && chown "$DEV_USER:$DEV_USER" "$volume_path"
done

# --- Protect sensitive files ---
mkdir -p "$SHADOW_DIR"
chown root:root "$SHADOW_DIR"
chmod 0755 "$SHADOW_DIR"

shadow_path() {
    local resolved
    # A match can be a symlink that dev created. Resolve it so the mount
    # cannot land on a file outside the workspace (for example in /etc).
    resolved=$(realpath -e -- "$1" 2>/dev/null) || return 0
    case "$resolved" in
        /workspace/*) ;;
        *)
            echo "  Skipped: $1 resolves outside /workspace ($resolved)" >&2
            return 0
            ;;
    esac

    local shadow_name
    shadow_name=$(echo "$resolved" | tr '/' '-')
    local target="$SHADOW_DIR/protected$shadow_name"
    if [ -f "$resolved" ]; then
        touch "$target"
    elif [ -d "$resolved" ]; then
        mkdir -p "$target"
    else
        return 0
    fi
    mount --bind "$target" "$resolved"
    echo "  Protected: $resolved"
}

if [ -f "$PROTECTED_PATHS" ]; then
    while IFS= read -r pattern; do
        [[ "$pattern" =~ ^[[:space:]]*# ]] && continue
        [[ -z "${pattern// }" ]] && continue

        if [[ "$pattern" == *"**"* ]]; then
            find /workspace -name "${pattern##*\*\*/}" 2>/dev/null | while IFS= read -r match; do
                shadow_path "$match"
            done
        else
            for match in /workspace/$pattern; do
                shadow_path "$match"
            done
        fi
    done < "$PROTECTED_PATHS"
else
    echo "No protected-paths.txt found, skipping"
fi

# --- Set up Claude project settings ---
# ~/.claude is a bind mount that dev controls, so a path in it can be a
# symlink to a system file. Read and write it only as dev; root only builds
# the JSON.
PROJECT_DIR="${DEV_HOME}/.claude/projects/-workspace"
SETTINGS_FILE="${PROJECT_DIR}/settings.json"

as_dev() {
    runuser -u "$DEV_USER" -- "$@"
}

DENY_RULES="[]"
if [ -f "$PROTECTED_PATHS" ]; then
    while IFS= read -r pattern || [ -n "$pattern" ]; do
        [[ "$pattern" =~ ^[[:space:]]*# ]] && continue
        [[ -z "${pattern// }" ]] && continue
        # Ensure patterns match at any depth
        if [[ "$pattern" != *'**'* ]]; then
            pattern="**/$pattern"
        fi
        DENY_RULES=$(echo "$DENY_RULES" | jq --arg rule "Read(path:${pattern})" '. + [$rule]')
    done < "$PROTECTED_PATHS"
fi

as_dev mkdir -p "$PROJECT_DIR"

# Merge deny rules into existing settings (preserves user-added config)
CURRENT_SETTINGS="{}"
if as_dev test -f "$SETTINGS_FILE"; then
    CURRENT_SETTINGS=$(as_dev cat "$SETTINGS_FILE")
    SETTINGS_ACTION="Updated"
else
    SETTINGS_ACTION="Created"
fi
UPDATED=$(echo "$CURRENT_SETTINGS" | jq --argjson rules "$DENY_RULES" '.permissions.deny = $rules')
echo "$UPDATED" | as_dev tee "$SETTINGS_FILE" >/dev/null
echo "$SETTINGS_ACTION Claude settings: $SETTINGS_FILE"
