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

# run_installer_step RUNTIME COMMAND [NUM_ACCOUNTS] [AUTH_PATH] -- source the
# installer and run one step.
run_installer_step() {
    (
        export CLAUDE_DOCKER_INSTALL_LIBRARY_ONLY=1 HOME="$WORK/home"
        # shellcheck source=../scripts/install.sh
        . "$PROJECT_ROOT/scripts/install.sh"
        # shellcheck disable=SC2034
        RUNTIME="$1" NUM_ACCOUNTS="${3:-1}" AUTH_PATH="${4:-A}"
        # shellcheck disable=SC2034 # reason: read by the sourced installer step
        build_compose_cmd() { COMPOSE_CMD=(record_compose); }
        # One <...> per argument, so that arguments joined into one are visible.
        record_compose() { { printf '<%s>' "$@"; echo; } >> "$WORK/compose.log"; printf 'x-a\n%s-a\n' "$RUNTIME"; }
        "$2"
    ) > "$WORK/installer.log" 2>&1
}

for entry in "claude|.claude-state|.credentials.json" "codex|.codex-state|auth.json" \
             "agy|.agy-state|antigravity-cli/antigravity-oauth-token"; do
    IFS='|' read -r rt state credential <<< "$entry"
    account="$WORK/home/$state/account-a"
    # A directory with the same suffix would be unusable with mode 600.
    mkdir -p "$(dirname "$account/$credential")" "$account/old/$credential"
    chmod 755 "$account/old/$credential"
    printf 'token\n' > "$account/$credential"
    printf 'other\n' > "$account/unrelated"
    chmod 644 "$account/$credential" "$account/unrelated"
    if ! run_installer_step "$rt" create_state_dirs; then
        fail "$rt create_state_dirs" "$(tail -3 "$WORK/installer.log")"
        continue
    fi
    modes="$(mode_of "$account/$credential") $(mode_of "$account/unrelated") $(mode_of "$account/old/$credential")"
    if [ "$modes" = "600 644 755" ]; then
        pass "$rt $credential is hardened to 600 and nothing else is"
    else
        fail "$rt credential hardening" "credential, unrelated file and directory modes: $modes, want 600 644 755"
    fi
done

# ---------------------------------------------------------------------------
echo ""
echo "=== the installer asks each CLI for its login state ==="
# ---------------------------------------------------------------------------

# codex names its credential store first, as the wrapper does: a config.toml
# linked from the host could otherwise point it away from the account.
for entry in "claude|<auth><status>" \
             'codex|<-c><cli_auth_credentials_store="file"><login><status>' \
             "agy|<login><--status>"; do
    IFS='|' read -r rt want <<< "$entry"
    : > "$WORK/compose.log"
    run_installer_step "$rt" run_verification || true
    if grep -qxF "<exec><-T><$rt-a><$rt>$want" "$WORK/compose.log"; then
        pass "$rt login check -> $rt $want"
    else
        fail "$rt login check" "no '$rt $want' in: $(tr '\n' ';' < "$WORK/compose.log")"
    fi
done

# The PowerShell half is checked as text: most development hosts have no pwsh.
if grep -q "'auth', 'status'" "$PROJECT_ROOT/scripts/install.ps1"; then
    fail "install.ps1 spells a login check by hand" "it must come from authStatusArgs"
elif sed -n '/^function Invoke-Verification/,/^}/p' "$PROJECT_ROOT/scripts/install.ps1" |
     grep -oE "^ *\\\$extraRunArgs = .*'extraRunArgs'|authStatusArgs \+= .*(extraRunArgs|'authStatusArgs')" |
     grep -oE "[a-zA-Z]+'?$" | tr '\n' ' ' | grep -qxF "extraRunArgs' extraRunArgs authStatusArgs' "; then
    pass "install.ps1 resolves the login check from the registry"
else
    fail "install.ps1 has no login check" "expected extraRunArgs, then authStatusArgs, to be appended"
fi

# ---------------------------------------------------------------------------
echo ""
echo "=== the installer shows each account's own login command ==="
# ---------------------------------------------------------------------------
#
# Spelled out for the same reason as the credential paths: a wrong registry
# value would otherwise agree with itself.

# login_commands RUNTIME NUM_ACCOUNTS AUTH_PATH -- exec commands in the summary.
login_commands() {
    run_installer_step "$1" print_summary "$2" "$3" || echo "print_summary failed"
    sed $'s/\033\\[[0-9;]*m//g' "$WORK/installer.log" | grep 'claude-docker exec' | sed 's/^ *//' || true
}

for entry in "claude|auth login" \
             'codex|-c cli_auth_credentials_store="file" login --device-auth' \
             "agy|login --no-browser"; do
    IFS='|' read -r rt want <<< "$entry"
    expected="$(printf 'scripts/claude-docker exec %s-%s %s\n' "$rt" a "$rt $want" "$rt" b "$rt $want")"
    got="$(login_commands "$rt" 2 A)"
    if [ "$got" = "$expected" ]; then
        pass "$rt summary logs in to both accounts with '$rt $want'"
    else
        fail "$rt login commands" "got: $(printf '%s' "$got" | tr '\n' ';')"
    fi

    # The same summary tells the user how to start the CLI. It used to name
    # claude for every runtime, which attaches to a service that an agy or
    # codex install does not have.
    plain="$(sed $'s/\033\\[[0-9;]*m//g' "$WORK/installer.log")"
    if printf '%s\n' "$plain" | grep -qxF "  scripts/claude-docker $rt" &&
       printf '%s\n' "$plain" | grep -qxF "  scripts/claude-docker $rt $rt-b" &&
       { [ "$rt" = claude ] || ! printf '%s\n' "$plain" | grep -qE 'claude-docker claude( |$)'; }; then
        pass "$rt summary starts $rt in $rt-a and $rt-b"
    else
        fail "$rt start commands" "$(printf '%s\n' "$plain" | grep -E 'claude-docker [a-z]+( [a-z]+-b)?$' | tr '\n' ';')"
    fi
done

got="$(login_commands agy 1 A)"
if [ "$got" = "scripts/claude-docker exec agy-a agy login --no-browser" ] &&
   ! grep -qE 'second account|agy-b' "$WORK/installer.log"; then
    pass "one account shows one login command and no second account"
else
    fail "one account" "$(grep -E 'second account|agy-b' "$WORK/installer.log" | tr '\n' ';') login: $got"
fi
got="$(login_commands agy 5 A | wc -l | tr -d ' ')"
if [ "$got" = 3 ] && grep -q 'remaining accounts, up to agy-e' "$WORK/installer.log"; then
    pass "five accounts show three commands and name the last account"
else
    fail "five accounts" "$got command(s): $(grep -c 'remaining accounts' "$WORK/installer.log") remainder line(s)"
fi
got="$(login_commands agy 3 A | wc -l | tr -d ' ')"
if [ "$got" = 3 ] && ! grep -q 'remaining accounts' "$WORK/installer.log"; then
    pass "three accounts show three commands and no remainder"
else
    fail "three accounts" "$got command(s), or a remainder line for no account"
fi
got="$(login_commands agy 2 B)"
if [ -z "$got" ] && grep -q 'Setup Complete' "$WORK/installer.log"; then
    pass "the API key path shows no login command"
else
    fail "the API key path" "got: $got"
fi

# The name must be resolved before the question is asked, and the answer must
# still map to the right path.
configure() {
    prompt_select() {
        case "$1" in
            *runtime*) printf '%s\n' "$RUNTIME" ;;
            *authentication*) printf '%s\n' "$2" "$3" > "$WORK/auth-options"; printf '%s\n' "$3" ;;
            *) printf '%s\n' "$2" ;;
        esac
    }
    prompt_input() { printf '%s\n' "${2:-}"; }
    prompt_secret() { printf 'placeholder\n'; }
    prompt_account_count() { :; }
    measure_io_latency() { printf '0\n'; }
    collect_configuration
    printf '%s\n' "$AUTH_PATH" >> "$WORK/auth-options"
}
for entry in "claude|Claude Code" "codex|Codex CLI" "agy|Antigravity CLI"; do
    IFS='|' read -r rt name <<< "$entry"
    rm -f "$WORK/auth-options"
    run_installer_step "$rt" configure || true
    if [ "$(grep -c " $name " "$WORK/auth-options" 2>/dev/null)" = 2 ] &&
       ! grep -qE 'Claude\.ai|Anthropic' "$WORK/auth-options" &&
       [ "$(tail -1 "$WORK/auth-options")" = B ]; then
        pass "$rt authentication choices name $name"
    else
        fail "$rt authentication choices" "$(tr '\n' ';' < "$WORK/auth-options" 2>/dev/null || tail -3 "$WORK/installer.log")"
    fi
done

login_ps1="$(sed -n '/^function Write-LoginCommand/,/^}/p' "$PROJECT_ROOT/scripts/install.ps1")"
summary_ps1="$(sed -n '/^function Show-Summary/,/^}/p' "$PROJECT_ROOT/scripts/install.ps1")"
for field in servicePrefix binary extraRunArgs loginArgs; do
    if printf '%s' "$login_ps1" | grep -q "Field '$field'"; then
        pass "install.ps1 login commands read $field from the registry"
    else
        fail "install.ps1 login commands" "no lookup of $field"
    fi
done
if printf '%s' "$login_ps1" | grep -qF '$loginArgs = "$extraRunArgs $loginArgs"'; then
    pass "install.ps1 login commands put extraRunArgs before loginArgs"
else
    fail "install.ps1 login commands" "extraRunArgs is not placed before loginArgs"
fi
# The wrapper's own name is the only "claude" these lines may contain.
hits="$(printf '%s\n' "$login_ps1" | sed 's/claude-docker//g' | grep -i claude || true)"
if [ -z "$hits" ] && printf '%s' "$summary_ps1" | grep -q '^ *Write-LoginCommand' &&
   ! grep -q 'running claude for the first time' "$PROJECT_ROOT/scripts/install.ps1"; then
    pass "install.ps1 login guidance names no runtime by hand"
else
    fail "install.ps1 login guidance" "${hits:-the summary does not call Write-LoginCommand, or the old text remains}"
fi
if printf '%s' "$summary_ps1" | grep -q 'claude-docker\.ps1 claude'; then
    fail "install.ps1 start commands" "the summary names the claude subcommand by hand"
elif printf '%s' "$summary_ps1" | grep -qF 'claude-docker.ps1 $($Script:Runtime) ${startPrefix}-b'; then
    pass "install.ps1 start commands use the selected runtime and its prefix"
else
    fail "install.ps1 start commands" "expected the runtime and its service prefix in the second-account line"
fi

if printf '%s\n' "$summary_ps1" | tr -d '\r' | grep -F -A 4 'if ([int]$Script:NumAccounts -gt 1) {' |
   sed '/^    }$/q' | grep -c -e 'second account' -e '{startPrefix}-b' | grep -qx 2; then
    pass "install.ps1 shows the second account only when there is one"
else
    fail "install.ps1 second account" "its two lines are not inside the NumAccounts check"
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
