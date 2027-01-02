#!/usr/bin/env bash
# test_runtime_buildarg_binary.sh - per-runtime values come from the registry,
# not from a hand-typed constant (issue #356, rows 3 and 4).
#
# Run:  bash tests/test_runtime_buildarg_binary.sh
# Exits non-zero on any failure.
#
# Row 4 is the one with a consequence. The installer's version prompt is
# unconditional, so it runs for a codex or agy install too -- and both
# installers wrote the answer as CLAUDE_CODE_VERSION regardless. The chosen
# runtime's own pin (CODEX_CLI_VERSION, AGY_CLI_VERSION) was therefore never
# set, and the number was passed to `docker compose build` under the Claude
# arg, where Dockerfile feeds it to the Claude installer.
#
# Row 3 is asymptomatic today: claude-docker.ps1's update path exec'd the
# registry *key* inside the container where the bash wrapper exec's the
# `binary` field. Those are the same string for all three registered runtimes,
# so this asserts the accessor exists and answers from the registry rather than
# trying to observe a difference that does not exist yet.
#
# The same goes for what else the installer and the generator take from the
# registry: the config-directory variable, which a runtime may not have, the
# credential path, which may contain a directory, and the login check, whose
# subcommand differs per CLI.

set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"

# shellcheck source=../scripts/lib/runtime.sh
. "$PROJECT_ROOT/scripts/lib/runtime.sh"

PASS=0
FAIL=0
pass() { echo "  PASS  $1"; PASS=$((PASS + 1)); }
fail() { echo "  FAIL  $1"; echo "        $2"; FAIL=$((FAIL + 1)); }

RUNTIMES=(claude codex agy)

# ---------------------------------------------------------------------------
echo "=== the registry answers for every runtime ==="
# ---------------------------------------------------------------------------

declare -a EXPECT_BUILD_ARG=("CLAUDE_CODE_VERSION" "CODEX_CLI_VERSION" "AGY_CLI_VERSION")

i=0
for rt in "${RUNTIMES[@]}"; do
    got=$(runtime_field "$rt" buildArg)
    want="${EXPECT_BUILD_ARG[$i]}"
    if [ "$got" = "$want" ]; then
        pass "$rt buildArg -> $got"
    else
        fail "$rt buildArg" "got '$got', want '$want'"
    fi
    i=$((i + 1))
done

# ---------------------------------------------------------------------------
echo ""
echo "=== neither installer hardcodes a runtime's build arg ==="
# ---------------------------------------------------------------------------
#
# Comments may name CLAUDE_CODE_VERSION -- explaining the default runtime's
# variable is not the same as writing it into every install. Code may not.

for f in "$PROJECT_ROOT/scripts/install.sh" "$PROJECT_ROOT/scripts/install.ps1"; do
    name=$(basename "$f")
    hits=$(grep -nE '(CLAUDE_CODE_VERSION|CODEX_CLI_VERSION|AGY_CLI_VERSION)' "$f" \
        | grep -vE '^[0-9]+: *#' || true)
    if [ -z "$hits" ]; then
        pass "$name resolves the build arg from the registry"
    else
        fail "$name spells a runtime build arg in code" "$hits"
    fi
done

# ---------------------------------------------------------------------------
echo ""
echo "=== the generator emits the selected runtime's build arg ==="
# ---------------------------------------------------------------------------
#
# End to end through the real generator: the compose file a codex install
# builds from must carry CODEX_CLI_VERSION and must not carry the Claude one.

WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT

i=0
for rt in "${RUNTIMES[@]}"; do
    dir="$WORK/$rt"
    mkdir -p "$dir/tui/internal/config"
    cp -r "$PROJECT_ROOT/scripts" "$dir/scripts"
    cp "$PROJECT_ROOT/tui/internal/config/runtimes.json" "$dir/tui/internal/config/"
    [ -f "$PROJECT_ROOT/VERSION" ] && cp "$PROJECT_ROOT/VERSION" "$dir/"
    printf 'AGENT_RUNTIME=%s\nNUM_ACCOUNTS=1\n' "$rt" > "$dir/.env"

    if ! (cd "$dir" && bash scripts/generate-compose.sh >/dev/null 2>&1); then
        fail "$rt generator run" "generate-compose.sh exited non-zero"
        i=$((i + 1))
        continue
    fi

    want="${EXPECT_BUILD_ARG[$i]}"
    if grep -q "$want" "$dir/docker-compose.yml"; then
        pass "$rt compose carries $want"
    else
        fail "$rt compose is missing $want" "$(grep -n 'args:' -A3 "$dir/docker-compose.yml" | head -6)"
    fi

    # A non-claude runtime must not also carry the Claude arg.
    if [ "$rt" != "claude" ] && grep -q 'CLAUDE_CODE_VERSION' "$dir/docker-compose.yml"; then
        fail "$rt compose also carries CLAUDE_CODE_VERSION" "the wrong runtime would be pinned"
    elif [ "$rt" != "claude" ]; then
        pass "$rt compose does not carry CLAUDE_CODE_VERSION"
    fi

    # A runtime without a config-directory variable gets no line at all; "- ="
    # is what an unconditional emitter produces, and Compose rejects it. The
    # isolated file replaces the whole list, so it is checked separately.
    config_env=$(runtime_field "$rt" configDirEnv)
    config_line="      - ${config_env}=$(runtime_field "$rt" configDirEnvValue)"
    for out in docker-compose.yml docker-compose.isolated.yml; do
        if grep -qE '^ +- *=' "$dir/$out"; then
            fail "$rt $out has an environment entry without a name" "$(grep -nE '^ +- *=' "$dir/$out" | head -1)"
        elif [ -n "$config_env" ] && ! grep -qxF -- "$config_line" "$dir/$out"; then
            fail "$rt $out is missing its config-directory variable" "$config_line"
        else
            pass "$rt $out carries ${config_env:-no config-directory variable}"
        fi
    done
    i=$((i + 1))
done

# ---------------------------------------------------------------------------
echo ""
echo "=== the container binary comes from the registry, in both languages ==="
# ---------------------------------------------------------------------------

for rt in "${RUNTIMES[@]}"; do
    bash_binary=$(runtime_field "$rt" binary)
    if [ -n "$bash_binary" ]; then
        pass "$rt binary -> $bash_binary (bash)"
    else
        fail "$rt binary (bash)" "empty"
    fi
done

if command -v pwsh >/dev/null 2>&1; then
    for rt in "${RUNTIMES[@]}"; do
        dir="$WORK/$rt"
        pwsh_binary=$(pwsh -NoProfile -Command "
            Import-Module '$dir/scripts/ClaudeDocker.psm1' -Force
            Get-AgentBinary -ProjectRoot '$dir'
        " 2>/dev/null | tr -d '\r')
        bash_binary=$(runtime_field "$rt" binary)
        if [ "$pwsh_binary" = "$bash_binary" ]; then
            pass "$rt binary agrees across languages -> $bash_binary"
        else
            fail "$rt binary disagrees" "bash '$bash_binary' vs pwsh '$pwsh_binary'"
        fi
    done
else
    echo "  NOTE: pwsh unavailable; the cross-language half is skipped" >&2
    if [ -n "${GITHUB_ACTIONS:-}" ]; then
        echo "  ERROR: pwsh is preinstalled on the CI runner; a skip here hides a failure" >&2
        exit 1
    fi
fi

# ---------------------------------------------------------------------------
echo ""
echo "=== the installer hardens the registry's credential path ==="
# ---------------------------------------------------------------------------
#
# The paths are spelled out rather than read from the registry: they are what
# each CLI writes. agy's token is in a subdirectory, which `find -name` never
# matches, so the file would stay readable without any error.

mode_of() { stat -c '%a' "$1" 2>/dev/null || stat -f '%Lp' "$1"; }

# run_installer_step RUNTIME COMMAND -- source the installer and run one step.
run_installer_step() {
    (
        export CLAUDE_DOCKER_INSTALL_LIBRARY_ONLY=1 HOME="$WORK/home"
        # shellcheck source=../scripts/install.sh
        . "$PROJECT_ROOT/scripts/install.sh"
        # shellcheck disable=SC2034
        RUNTIME="$1" NUM_ACCOUNTS=1
        # shellcheck disable=SC2034 # reason: read by the sourced installer step
        build_compose_cmd() { COMPOSE_CMD=(record_compose); }
        record_compose() { printf '%s\n' "$*" >> "$WORK/compose.log"; printf 'x-a\n%s-a\n' "$RUNTIME"; }
        "$2"
    ) > "$WORK/installer.log" 2>&1
}

for entry in "claude|.claude-state|.credentials.json" "codex|.codex-state|auth.json" \
             "agy|.agy-state|antigravity-cli/antigravity-oauth-token"; do
    IFS='|' read -r rt state credential <<< "$entry"
    account="$WORK/home/$state/account-a"
    mkdir -p "$(dirname "$account/$credential")"
    printf 'token\n' > "$account/$credential"
    printf 'other\n' > "$account/unrelated"
    chmod 644 "$account/$credential" "$account/unrelated"
    if ! run_installer_step "$rt" create_state_dirs; then
        fail "$rt create_state_dirs" "$(tail -3 "$WORK/installer.log")"
        continue
    fi
    modes="$(mode_of "$account/$credential") $(mode_of "$account/unrelated")"
    if [ "$modes" = "600 644" ]; then
        pass "$rt $credential is hardened to 600 and nothing else is"
    else
        fail "$rt credential hardening" "credential and unrelated file modes: $modes, want 600 644"
    fi
done

# ---------------------------------------------------------------------------
echo ""
echo "=== the installer asks each CLI for its login state ==="
# ---------------------------------------------------------------------------

for entry in "claude|auth status" "codex|auth status" "agy|login --status"; do
    IFS='|' read -r rt want <<< "$entry"
    : > "$WORK/compose.log"
    run_installer_step "$rt" run_verification || true
    if grep -qxF "exec -T $rt-a $rt $want" "$WORK/compose.log"; then
        pass "$rt login check -> $rt $want"
    else
        fail "$rt login check" "no '$rt $want' in: $(tr '\n' ';' < "$WORK/compose.log")"
    fi
done

# install.ps1 cannot be sourced, so its half is checked as text.
if grep -q "'auth', 'status'" "$PROJECT_ROOT/scripts/install.ps1"; then
    fail "install.ps1 spells a login check by hand" "it must come from authStatusArgs"
elif grep -q "Field 'authStatusArgs'" "$PROJECT_ROOT/scripts/install.ps1"; then
    pass "install.ps1 resolves the login check from the registry"
else
    fail "install.ps1 has no login check" "expected a lookup of authStatusArgs"
fi

# ---------------------------------------------------------------------------
echo ""
echo "=== the Go fallback prefix comes from the registry ==="
# ---------------------------------------------------------------------------

if grep -qn 'prefix := config.RuntimeClaude' "$PROJECT_ROOT/tui/internal/docker/client.go"; then
    fail "client.go still uses the RuntimeClaude constant as a service prefix" \
        "it is a registry value spelled by hand"
else
    pass "client.go does not use RuntimeClaude as a prefix"
fi

if grep -q 'config.DefaultServicePrefix()' "$PROJECT_ROOT/tui/internal/docker/client.go"; then
    pass "client.go resolves its fallback prefix through the registry"
else
    fail "client.go has no registry lookup for the fallback prefix" "expected DefaultServicePrefix()"
fi

# ---------------------------------------------------------------------------
echo ""
echo "=== Results ==="
echo "  Passed: $PASS"
echo "  Failed: $FAIL"

if [ "$PASS" -eq 0 ]; then
    echo "  ERROR: no assertions ran" >&2
    exit 1
fi

[ "$FAIL" -eq 0 ] && exit 0 || exit 1
