#!/usr/bin/env bash
# bootstrap-agy.sh — Antigravity-CLI-runtime bootstrap module.
#
# Library file meant to be `source`d by scripts/entrypoint.sh. The shebang
# doubles as a shellcheck shell directive (SC2148). Exposes a single entry
# point, runtime_bootstrap, which the dispatcher calls after sourcing this
# file via the registry's bootstrapModule field (issue #269).
#
# Depends on: scripts/lib/bootstrap-common.sh (sourced by entrypoint.sh).

if [[ -n "${_CLAUDE_DOCKER_BOOTSTRAP_AGY_SH_SOURCED:-}" ]]; then
    return 0 2>/dev/null || exit 0
fi
_CLAUDE_DOCKER_BOOTSTRAP_AGY_SH_SOURCED=1

# --- Antigravity config ----------------------------------------------------------
# agy keeps everything under ~/.gemini and documents no variable that moves it,
# so the directory follows HOME. The compose generator pins HOME=/home/node,
# which makes it exactly the per-account state mount (containerConfigMount).
#
# The login token, conversations, and logs live in the antigravity-cli/
# subdirectory of that mount. They stay per account and are never imported from
# the host.

# _agy_json_object FILE
# True when FILE holds exactly one JSON object. Slurping matters: without it an
# empty file and a file of several documents would both reach the transform.
_agy_json_object() {
    jq -es 'length == 1 and (.[0] | type == "object")' "$1" >/dev/null 2>&1
}

# _agy_write_settings HOST_FILE ACCOUNT_FILE
# Generate the account's settings.json. It is not linked like the other host
# files because one key depends on this account: agy uses GEMINI_API_KEY only
# when modelProvider is "gemini", and refuses to start when modelProvider is
# "gemini" without a key. Accounts sharing one host file can differ in whether
# they have a key, and the host mount is read-only anyway.
#
# A host file that is not a JSON object is skipped rather than ending the
# function: the account's own file may still select "gemini" from a start that
# had a key, and agy would refuse to start once the key is gone.
_agy_write_settings() {
    local host_file="$1" account_file="$2"
    local base=/dev/null temp

    if [ -f "$host_file" ]; then
        if _agy_json_object "$host_file"; then
            base="$host_file"
        else
            echo "[entrypoint] WARNING: $host_file is not a JSON object; ignoring it" >&2
        fi
    fi
    if [ "$base" = /dev/null ] && [ -f "$account_file" ]; then
        if ! _agy_json_object "$account_file"; then
            echo "[entrypoint] WARNING: $account_file is not a JSON object; leaving it unchanged" >&2
            return 0
        fi
        base="$account_file"
    fi

    # Written beside the target and renamed, so a failure cannot truncate the
    # settings that are already there, and a symlink left at the target is
    # replaced instead of written through.
    if ! temp="$(mktemp "${account_file}.XXXXXX")"; then
        echo "[entrypoint] WARNING: could not write $account_file" >&2
        return 0
    fi
    # The key itself is tested in the shell and never passed to jq.
    if ! jq -s --argjson has_key "$([ -n "${GEMINI_API_KEY:-}" ] && echo true || echo false)" '
            (.[0] // {})
            | if $has_key then .modelProvider = "gemini"
              elif .modelProvider == "gemini" then del(.modelProvider)
              else . end' "$base" > "$temp" ||
       ! mv -f "$temp" "$account_file"; then
        rm -f "$temp"
        echo "[entrypoint] WARNING: could not write $account_file" >&2
    fi
    return 0
}

# runtime_bootstrap
# Antigravity-runtime entry point. Prepares the account directory, links the
# non-secret host files, and generates settings.json.
runtime_bootstrap() {
    local AGY_ACCOUNT_DIR="${HOME:-/home/node}/.gemini"
    # "gemini" names the host directory (~/.gemini), not the runtime.
    local AGY_SOURCE="${AGY_CONFIG_SOURCE:-$(bootstrap_host_config_default gemini)}"
    local FORCE_AGY_LINK="${AGY_CONFIG_SOURCE:+true}"
    local item

    mkdir -p "$AGY_ACCOUNT_DIR/antigravity-cli" 2>/dev/null || true
    chmod 700 "$AGY_ACCOUNT_DIR" "$AGY_ACCOUNT_DIR/antigravity-cli" 2>/dev/null || true

    for item in GEMINI.md AGENTS.md antigravity-cli/keybindings.json; do
        if [ -f "$AGY_SOURCE/$item" ]; then
            bootstrap_link_item "$AGY_SOURCE/$item" "$AGY_ACCOUNT_DIR/$item" "$FORCE_AGY_LINK"
        fi
    done

    # Runs without a host config too: isolated accounts have no host mount and
    # still need modelProvider to match whether they have a key.
    _agy_write_settings "$AGY_SOURCE/antigravity-cli/settings.json" \
        "$AGY_ACCOUNT_DIR/antigravity-cli/settings.json"
}
