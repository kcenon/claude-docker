#!/usr/bin/env bash
# Interactive setup script for claude-docker
# Guides users through environment setup via Q&A, auto-detects platform,
# checks prerequisites, generates .env, builds images, and starts containers.
set -euo pipefail

# --- Prerequisite Check -------------------------------------------------------

# Platform guard: refuse to run on native Windows shells (Git Bash, MSYS,
# Cygwin). These environments produce Windows-flavored paths in .env that
# docker-compose.yml's volume expansion cannot resolve correctly.
case "$(uname -s)" in
    MINGW*|MSYS*|CYGWIN*)
        echo "Error: install.sh is not supported on native Windows shells." >&2
        echo "Use: pwsh -ExecutionPolicy Bypass -File scripts\\install.ps1" >&2
        exit 1 ;;
esac

# perl is used for cross-platform in-place file edits (replaces BSD/GNU sed).
# It is preinstalled on macOS and virtually all Linux distributions.
if ! command -v perl >/dev/null 2>&1; then
    echo "Error: perl is required but not installed." >&2
    echo "Install perl via your package manager (brew install perl / apt install perl)." >&2
    exit 1
fi

# Canonical .env key list (must be written by all platform installers):
#   HOME, PROJECT_DIR, CONTAINER_PROJECT_DIR, CLAUDE_CONFIG_SOURCE (optional),
#   <runtime buildArg> (optional; CLAUDE_CODE_VERSION, CODEX_CLI_VERSION or
#     AGY_CLI_VERSION, whichever the selected runtime names),
#   CLAUDE_API_KEY_A/B (Path B only),
#   PROJECT_DIR_A/B + CONTAINER_PROJECT_DIR_A/B (Tier B only),
#   GIT_USER_NAME, GIT_USER_EMAIL (optional),
#   GH_AUTH_MODE + GH_USER_<LETTER>/GH_TOKEN_<LETTER> (per-account only),
#   GH_TOKEN + GH_CONFIG_DIR (optional shared-mode host gh configuration)
#
# Linux-only keys (bash installer adds):
#   UID, GID (consumed by docker-compose.linux.yml)

# --- Constants & Colors -------------------------------------------------------

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"

RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
CYAN='\033[0;36m'
BOLD='\033[1m'
DIM='\033[2m'
NC='\033[0m' # No Color

TOTAL_STEPS=0
CURRENT_STEP=0

# Collected configuration
PLATFORM=""
AUTH_PATH=""
TIER=""
SOURCE_DIR=""
RUNTIME_VERSION=""
RUNTIME_BUILD_ARG=""
RUNTIME_DISPLAY_NAME=""
# Selected agent runtime (claude, codex, agy, ...). Defaults to claude so a
# non-interactive or default install behaves exactly as before (see #273).
RUNTIME="claude"
GH_AUTH_MODE="shared"
GH_USERS=()
GH_TOKENS=()

# --- Utility Functions --------------------------------------------------------

log_info()    { echo -e "${CYAN}[INFO]${NC} $1"; }
log_success() { echo -e "${GREEN}[OK]${NC} $1"; }
log_warn()    { echo -e "${YELLOW}[WARN]${NC} $1"; }
log_error()   { echo -e "${RED}[ERROR]${NC} $1"; }
log_step()    { CURRENT_STEP=$((CURRENT_STEP + 1)); echo -e "\n${BOLD}[$CURRENT_STEP/$TOTAL_STEPS] $1${NC}"; }

# shellcheck source=lib/parse_env.sh
. "$SCRIPT_DIR/lib/parse_env.sh"
# shellcheck source=lib/runtime.sh
. "$SCRIPT_DIR/lib/runtime.sh"
# shellcheck source=lib/index.sh
. "$SCRIPT_DIR/lib/index.sh"
# build-compose-cmd.sh calls into the isolation contract, so isolation.sh must
# be sourced first. Omitting it made every build_compose_cmd call here abort
# with "require_supported_isolation_mode: command not found".
# shellcheck source=lib/isolation.sh
. "$SCRIPT_DIR/lib/isolation.sh"
# shellcheck source=lib/build-compose-cmd.sh
. "$SCRIPT_DIR/lib/build-compose-cmd.sh"

prompt_select() {
    local question="$1"
    shift
    local options=("$@")
    local choice=""

    # UI output goes to /dev/tty so it's visible even inside $(...) substitution
    echo -e "\n${YELLOW}${question}${NC}" > /dev/tty
    for i in "${!options[@]}"; do
        echo -e "  ${BOLD}$((i + 1)))${NC} ${options[$i]}" > /dev/tty
    done

    while true; do
        read -rp "$(echo -e "${YELLOW}> Select [1-${#options[@]}]: ${NC}")" choice < /dev/tty > /dev/tty
        if [[ "$choice" =~ ^[0-9]+$ ]] && (( choice >= 1 && choice <= ${#options[@]} )); then
            # Only the selected value goes to stdout (captured by caller)
            echo "${options[$((choice - 1))]}"
            return 0
        fi
        echo -e "${RED}  Invalid choice. Please enter 1-${#options[@]}.${NC}" > /dev/tty
    done
}

prompt_input() {
    local question="$1"
    local default="${2:-}"
    local value=""

    if [[ -n "$default" ]]; then
        read -rp "$(echo -e "${YELLOW}${question} [${default}]: ${NC}")" value < /dev/tty > /dev/tty
        echo "${value:-$default}"
    else
        while [[ -z "$value" ]]; do
            read -rp "$(echo -e "${YELLOW}${question}: ${NC}")" value < /dev/tty > /dev/tty
            [[ -z "$value" ]] && echo -e "${RED}  This field is required.${NC}" > /dev/tty
        done
        echo "$value"
    fi
}

prompt_secret() {
    local question="$1"
    local value=""
    read -rsp "$(echo -e "${YELLOW}${question}: ${NC}")" value < /dev/tty > /dev/tty
    echo "" > /dev/tty
    echo "$value"
}

prompt_confirm() {
    local question="$1"
    local default="${2:-n}"
    local yn_hint="y/N"
    [[ "$default" == "y" ]] && yn_hint="Y/n"

    read -rp "$(echo -e "${YELLOW}${question} [${yn_hint}]: ${NC}")" answer
    answer="${answer:-$default}"
    [[ "$answer" =~ ^[Yy] ]]
}

check_command() {
    command -v "$1" &>/dev/null
}

# env_backup_timestamp
# The suffix both installers put on a .env backup: "utc" + UTC yyyymmddHHMMSS.
#
# One format on both sides (#356, row 8). This wrote `date +%s` -- a 10-digit
# epoch -- while install.ps1 wrote a 14-digit yyyyMMddHHmmss, and both rotate
# by name sort. A 14-digit "2026..." always sorts above any 10-digit epoch, so
# alternating the two installers on one project root kept the three newest
# *PowerShell* backups rather than the three newest backups.
#
# UTC, not local: local time is not monotonic across a DST fall-back, and the
# rotation depends on name order matching chronological order.
#
# The "utc" prefix is what makes the migration safe, and it took a second pass
# to get right. Unifying on yyyymmddHHMMSS fixed the epoch legacy -- 10 digits
# always sort below 14 -- but left the other legacy untouched: install.ps1 used
# to stamp LOCAL time in the same 14-digit shape, so its old backups are
# indistinguishable from new ones under a name sort. East of UTC they are worse
# than indistinguishable, because a local stamp runs ahead of a UTC stamp taken
# at the same instant; on a UTC+9 host every legacy PowerShell backup from the
# last nine hours outranked a brand-new one, and rotation deleted the file the
# installer had just written.
#
# A leading letter sorts above every digit, so any stamp in this format
# outranks any stamp in either legacy format, whatever the timezone. The
# migration is then self-correcting in the intended direction: legacy backups
# fall to the bottom and rotate out first. Nothing reads the suffix back --
# cleanup and remove match on the `.env.backup.*` glob and select by file age
# -- so the prefix costs nothing downstream.
env_backup_timestamp() {
    printf 'utc%s\n' "$(date -u +%Y%m%d%H%M%S)"
}

# Keep at most $keep newest ".env.backup.*" siblings of $env_file.
# Sort is lexicographic by the timestamp suffix, which env_backup_timestamp
# keeps monotonic.
rotate_env_backups() {
    local env_file="$1"
    local keep="${2:-3}"
    local dir base
    dir=$(dirname -- "$env_file")
    base=$(basename -- "$env_file")
    find "$dir" -maxdepth 1 -type f -name "${base}.backup.*" 2>/dev/null \
        | sort -r \
        | tail -n +$((keep + 1)) \
        | while IFS= read -r stale; do
            rm -f -- "$stale"
        done
}

# prompt_account_count
# Ask how many accounts to configure, validate the answer through the shared
# rule, and set NUM_ACCOUNTS. Returns non-zero and reports the range when the
# answer is not usable.
#
# The upper bound is "zz" from Excel-style letter enumeration; the validator
# catches typos like 2600 without capping legitimate multi-tenant setups at the
# historic 26-account ceiling. Both the bound and the check come from
# lib/index.sh, which this file already sources -- re-spelling either one here
# is what let the prompt and the generator disagree in the first place (#356).
#
# It is a function rather than four inline lines because the only way to reach
# the validation used to be running the whole interactive installer. No test
# could get to it, so nothing in CI would notice an edit that went back to
# typing the bound at this call site, which is precisely the regression #356
# asks to be guarded against. tests/test_num_accounts_precedence.sh drives it
# with prompt_input stubbed.
#
# NUM_ACCOUNTS is set rather than printed: log_error writes to stdout, so a
# caller using command substitution would capture the error text as the value.
prompt_account_count() {
    local raw
    raw=$(prompt_input "Number of accounts to configure (1-$(max_account_count))" "2")
    if ! NUM_ACCOUNTS=$(normalize_account_count "$raw"); then
        log_error "Number of accounts must be an integer between 1 and $(max_account_count) (got: $raw)."
        return 1
    fi
    return 0
}

# Measure filesystem I/O latency with a single write+read+delete cycle.
# Returns latency in milliseconds.
measure_io_latency() {
    local dir="$1"
    local tmp_file="${dir}/.io_benchmark_$$"

    if date +%s%N 2>/dev/null | grep -qE '^[0-9]{10,}$'; then
        # Linux: nanosecond precision
        local start_ns end_ns
        start_ns=$(date +%s%N)
        printf '%0.s0' {1..4096} > "$tmp_file" 2>/dev/null
        sync 2>/dev/null || true
        cat "$tmp_file" > /dev/null 2>&1
        rm -f "$tmp_file"
        end_ns=$(date +%s%N)
        echo $(( (end_ns - start_ns) / 1000000 ))
    else
        # macOS: use perl for sub-second timing
        perl -MTime::HiRes=time -e '
            my $f = "'"$tmp_file"'";
            my $s = time();
            open(my $fh, ">", $f) and print $fh "0"x4096 and close($fh);
            open($fh, "<", $f) and my @d = <$fh> and close($fh);
            unlink $f;
            printf "%d\n", (time() - $s) * 1000;
        ' 2>/dev/null || echo "0"
    fi
}

# --- Platform Detection -------------------------------------------------------

detect_platform() {
    case "$(uname -s)" in
        Linux*)
            if grep -qi microsoft /proc/version 2>/dev/null; then
                echo "wsl2"
            else
                echo "linux"
            fi
            ;;
        Darwin*)
            echo "macos"
            ;;
        *)
            echo "unknown"
            ;;
    esac
}

platform_label() {
    case "$1" in
        linux) echo "Linux" ;;
        macos) echo "macOS" ;;
        wsl2)  echo "Windows (WSL2)" ;;
        *)     echo "Unknown" ;;
    esac
}

# --- Prerequisite Checks -----------------------------------------------------

check_docker() {
    if ! check_command docker; then
        # State 1: Not installed
        return 1
    fi

    local version
    version=$(docker --version 2>/dev/null | grep -oE '[0-9]+\.[0-9]+' | head -1)

    # State 2 or 3: Installed — check if daemon is running
    if docker info &>/dev/null; then
        # State 3: Installed + running
        log_success "Docker $version detected and running"
        return 0
    fi

    # State 2: Installed but daemon not running
    log_warn "Docker $version installed but daemon is not running"
    start_docker_daemon
}

start_docker_daemon() {
    case "$PLATFORM" in
        macos)
            if [[ -d "/Applications/Docker.app" ]]; then
                log_info "Starting Docker Desktop..."
                open -a Docker
                log_info "Waiting for Docker daemon to start (up to 60s)..."
                local elapsed=0
                while ! docker info &>/dev/null && (( elapsed < 60 )); do
                    sleep 2
                    elapsed=$((elapsed + 2))
                    printf "." > /dev/tty
                done
                echo "" > /dev/tty
                if docker info &>/dev/null; then
                    log_success "Docker Desktop is now running"
                    return 0
                else
                    log_error "Docker Desktop failed to start within 60 seconds"
                    log_info "Please start Docker Desktop manually and re-run this script."
                    return 1
                fi
            else
                log_error "Docker Desktop app not found at /Applications/Docker.app"
                log_info "Please install Docker Desktop: https://www.docker.com/products/docker-desktop/"
                return 1
            fi
            ;;
        linux)
            log_info "Starting Docker daemon via systemctl..."
            if check_command systemctl; then
                sudo systemctl start docker 2>/dev/null && {
                    sleep 2
                    if docker info &>/dev/null; then
                        log_success "Docker daemon started"
                        return 0
                    fi
                }
            fi
            # Fallback: try service command
            if check_command service; then
                sudo service docker start 2>/dev/null && {
                    sleep 2
                    if docker info &>/dev/null; then
                        log_success "Docker daemon started"
                        return 0
                    fi
                }
            fi
            log_error "Failed to start Docker daemon"
            log_info "Try manually: sudo systemctl start docker"
            return 1
            ;;
        wsl2)
            log_info "Checking Docker Desktop WSL2 integration..."
            # WSL2 relies on Docker Desktop running on the Windows host
            log_warn "Docker Desktop must be running on the Windows host."
            log_info "Please start Docker Desktop from the Windows Start menu,"
            log_info "ensure WSL2 integration is enabled (Settings > Resources > WSL integration),"
            log_info "then re-run this script."
            return 1
            ;;
    esac
}

check_docker_compose() {
    if docker compose version &>/dev/null; then
        local version
        version=$(docker compose version --short 2>/dev/null)
        log_success "Docker Compose $version detected"
        return 0
    fi
    return 1
}

check_node() {
    if check_command node; then
        local version
        version=$(node --version 2>/dev/null)
        log_success "Node.js $version detected"
        return 0
    fi
    return 1
}

check_git() {
    if check_command git; then
        local version
        version=$(git --version 2>/dev/null | grep -oE '[0-9]+\.[0-9]+\.[0-9]+')
        log_success "Git $version detected"
        return 0
    fi
    return 1
}

# check_go returns 0 if Go toolchain is available at version >= 1.21.
# Go is OPTIONAL — used only to build the TUI dashboard binary.
check_go() {
    if ! check_command go; then
        return 1
    fi
    local raw major minor
    raw=$(go version 2>/dev/null | grep -oE 'go[0-9]+\.[0-9]+' | head -1 | sed 's/^go//')
    [[ -z "$raw" ]] && return 1
    major="${raw%%.*}"
    minor="${raw##*.}"
    if (( major > 1 )) || { (( major == 1 )) && (( minor >= 21 )); }; then
        log_success "Go $raw detected (TUI build available)"
        return 0
    fi
    log_warn "Go $raw detected but version < 1.21 — TUI build will be skipped"
    return 1
}

install_prerequisite() {
    local tool="$1"

    case "$PLATFORM" in
        linux|wsl2)
            if check_command apt-get; then
                log_info "Installing $tool via apt-get..."
                sudo apt-get update -qq
                case "$tool" in
                    docker)
                        sudo apt-get install -y -qq docker.io docker-compose-plugin
                        sudo usermod -aG docker "$USER"
                        log_warn "Added $USER to docker group. You may need to log out and back in."
                        ;;
                    node)
                        # NodeSource keyring + signed apt source (replaces 'curl | sudo bash').
                        # NodeSource GPG fingerprint: 9FD3B784BC1C6FC31A8A0A1C1655A0AB68576280
                        # Verify periodically against https://github.com/nodesource/distributions
                        local keyring="/etc/apt/keyrings/nodesource.gpg"
                        sudo install -m 0755 -d /etc/apt/keyrings
                        curl -fsSL https://deb.nodesource.com/gpgkey/nodesource-repo.gpg.key \
                            | sudo gpg --dearmor -o "$keyring"
                        sudo chmod a+r "$keyring"
                        echo "deb [signed-by=$keyring] https://deb.nodesource.com/node_20.x nodistro main" \
                            | sudo tee /etc/apt/sources.list.d/nodesource.list >/dev/null
                        sudo apt-get update -qq
                        sudo apt-get install -y -qq nodejs
                        ;;
                    git) sudo apt-get install -y -qq git ;;
                    go)  sudo apt-get install -y -qq golang-go ;;
                esac
            else
                log_error "apt-get not found. Please install $tool manually."
                return 1
            fi
            ;;
        macos)
            if check_command brew; then
                log_info "Installing $tool via Homebrew..."
                case "$tool" in
                    docker)
                        log_info "Installing Docker Desktop via Homebrew Cask..."
                        if brew install --cask docker; then
                            log_success "Docker Desktop installed"
                            log_info "Starting Docker Desktop for the first time..."
                            open -a Docker
                            log_info "Waiting for Docker daemon to initialize (up to 90s)..."
                            local elapsed=0
                            while ! docker info &>/dev/null && (( elapsed < 90 )); do
                                sleep 3
                                elapsed=$((elapsed + 3))
                                printf "." > /dev/tty
                            done
                            echo "" > /dev/tty
                            if docker info &>/dev/null; then
                                log_success "Docker Desktop is running"
                            else
                                log_warn "Docker Desktop installed but not yet ready."
                                log_info "Please finish Docker Desktop setup and re-run this script."
                                return 1
                            fi
                        else
                            log_error "Homebrew cask install failed."
                            log_info "Install manually: https://www.docker.com/products/docker-desktop/"
                            return 1
                        fi
                        ;;
                    node) brew install node@20 ;;
                    git)  brew install git ;;
                    go)   brew install go ;;
                esac
            else
                log_error "Homebrew not found. Please install $tool manually."
                log_info "Install Homebrew: /bin/bash -c \"\$(curl -fsSL https://raw.githubusercontent.com/Homebrew/install/HEAD/install.sh)\""
                return 1
            fi
            ;;
    esac
}

run_prerequisite_checks() {
    log_step "Checking prerequisites"

    if ! command -v python3 >/dev/null 2>&1 || ! python3 -c 'import sys; sys.exit(sys.version_info < (3, 9))'; then
        log_error "Python 3.9+ is required. Install it with your package manager (brew install python / apt install python3)."
        return 1
    fi
    local missing=()

    check_docker || missing+=("docker")
    check_docker_compose || missing+=("docker-compose")
    check_git || missing+=("git")

    # Node.js no longer required on host — auth happens inside containers

    if [[ ${#missing[@]} -eq 0 ]]; then
        log_success "All prerequisites satisfied"
        # Soft check: Node.js for host-side usage tracking (not required for core functionality)
        if ! check_command npx; then
            log_warn "Node.js/npx not found on host. The 'usage' subcommand requires it."
            log_info "Install Node.js for token usage reports: https://nodejs.org/"
        fi
        return 0
    fi

    log_warn "Missing prerequisites: ${missing[*]}"

    for tool in "${missing[@]}"; do
        if [[ "$tool" == "docker-compose" ]]; then
            log_error "docker compose plugin is required. Install Docker with compose plugin."
            continue
        fi

        if prompt_confirm "Install $tool automatically?"; then
            install_prerequisite "$tool" || {
                log_error "Failed to install $tool. Please install manually and re-run."
                exit 1
            }
        else
            log_error "$tool is required. Please install it and re-run."
            exit 1
        fi
    done

    log_success "Prerequisites resolved"
}

# --- Q&A Collection -----------------------------------------------------------

collect_configuration() {
    echo -e "\n${BOLD}${CYAN}=== Configuration ===${NC}\n"

    # Agent runtime. Options are read from the runtime registry; claude is
    # listed first so pressing 1 (or accepting the default) keeps today's
    # behavior. A single registered runtime skips the prompt entirely.
    local runtimes=()
    local r
    while IFS= read -r r; do
        [[ -z "$r" ]] && continue
        if [[ "$r" == "claude" ]]; then
            # bash 3.2 treats an empty array as unset under nounset.
            runtimes=("$r" ${runtimes[@]+"${runtimes[@]}"})
        else
            runtimes+=("$r")
        fi
    done < <(runtime_list)

    if [[ ${#runtimes[@]} -gt 1 ]]; then
        RUNTIME=$(prompt_select "Which agent runtime will you use?" "${runtimes[@]}")
    elif [[ ${#runtimes[@]} -eq 1 ]]; then
        RUNTIME="${runtimes[0]}"
    fi
    log_info "Agent runtime: $RUNTIME"
    RUNTIME_DISPLAY_NAME=$(runtime_field "$RUNTIME" displayName)

    # Auth Path
    local auth_choice
    auth_choice=$(prompt_select \
        "Which authentication method will you use?" \
        "OAuth — $RUNTIME_DISPLAY_NAME subscription or account login (browser login inside container)" \
        "API key — $RUNTIME_DISPLAY_NAME API key (paste key)")
    [[ "$auth_choice" == OAuth* ]] && AUTH_PATH="A" || AUTH_PATH="B"
    log_info "Authentication method: $([[ "$AUTH_PATH" == "A" ]] && echo OAuth || echo 'API key')"

    # Sharing Tier
    local tier_choice
    tier_choice=$(prompt_select \
        "How should containers share source code?" \
        "Tier A: Shared bind mount (simple, one writes at a time)" \
        "Tier B: Git worktrees (safe concurrent editing)")
    [[ "$tier_choice" == *"Tier A"* ]] && TIER="A" || TIER="B"
    log_info "Source sharing: Tier $TIER"

    # Project directory
    SOURCE_DIR=$(prompt_input "Absolute path to your project source code" "$(pwd)")
    SOURCE_DIR=$(cd "$SOURCE_DIR" 2>/dev/null && pwd || echo "$SOURCE_DIR")

    if [[ ! -d "$SOURCE_DIR" ]]; then
        log_error "Directory does not exist: $SOURCE_DIR"
        exit 1
    fi

    # Windows WSL2 path check
    if [[ "$PLATFORM" == "wsl2" ]] && [[ "$SOURCE_DIR" == /mnt/* ]]; then
        log_error "Source must be on WSL2 filesystem (e.g., /home/$USER/...), not NTFS (/mnt/c/...)"
        log_error "NTFS is ~27x slower. Move your project to the WSL2 filesystem first."
        exit 1
    fi

    # I/O latency benchmark
    local io_latency_ms
    io_latency_ms=$(measure_io_latency "$SOURCE_DIR")
    if (( io_latency_ms > 50 )); then
        log_warn "Slow I/O detected (${io_latency_ms}ms). NTFS mounts can be up to 27x slower than native."
        log_warn "Consider using WSL2 ext4 filesystem or a local SSD."
    else
        log_success "I/O latency: ${io_latency_ms}ms (OK)"
    fi

    log_info "Project directory: $SOURCE_DIR"

    # Runtime CLI version. The prompt is unconditional, so it also runs for a
    # codex or agy install -- and the value used to be written as
    # CLAUDE_CODE_VERSION regardless (#356, row 4). That dropped the chosen
    # runtime's own pin and fed the number to the Claude installer inside the
    # image instead. The variable name comes from the registry now, the same
    # way generate-compose.sh resolves it.
    RUNTIME_BUILD_ARG=$(runtime_field "$RUNTIME" buildArg)
    if [[ "$RUNTIME" == "agy" ]]; then
        # Its installer has no version selector, so the Dockerfile can only
        # compare the answer with what was installed.
        log_info "$RUNTIME_DISPLAY_NAME always installs the latest release; a specific version is only checked, and the build fails if it differs."
    fi
    RUNTIME_VERSION=$(prompt_input "$RUNTIME_DISPLAY_NAME version (enter specific version or 'latest')" "latest")
    if [[ "$RUNTIME_VERSION" == "latest" ]]; then
        RUNTIME_VERSION=""
        log_info "$RUNTIME_DISPLAY_NAME version: latest"
    else
        log_info "$RUNTIME_DISPLAY_NAME version: $RUNTIME_VERSION"
    fi

    # Number of accounts. The prompt and its validation live in a function so a
    # test can drive this path; see prompt_account_count.
    prompt_account_count || exit 1
    log_info "Accounts: $NUM_ACCOUNTS"

    # GitHub authentication mode. Shared preserves the existing active-account
    # import and read-only host config mount. Per-account mode requires every
    # selected host login up front so compose generation can remain fail-closed.
    local gh_choice
    gh_choice=$(prompt_select \
        "How should containers authenticate to GitHub?" \
        "Shared account — use the host's active gh account in every container" \
        "Per-account — map a different stored gh login to each container")
    if [[ "$gh_choice" == Per-account* ]]; then
        GH_AUTH_MODE="per-account"
        if ! command -v gh >/dev/null 2>&1; then
            log_error "Per-account GitHub setup requires the host gh CLI."
            exit 1
        fi
        echo -e "\n${CYAN}Enter host GitHub logins already stored by gh:${NC}"
        for i in $(seq 1 "$NUM_ACCOUNTS"); do
            local upper login token
            upper=$(index_to_upper "$i")
            login=$(prompt_input "GitHub login for Account $upper")
            if ! token=$(gh auth token --hostname github.com --user "$login" 2>/dev/null) || [[ -z "$token" ]]; then
                log_error "Could not read a stored github.com token for '$login'."
                log_info "Authenticate it first with: gh auth login --hostname github.com"
                exit 1
            fi
            GH_USERS+=("$login")
            GH_TOKENS+=("$token")
        done
        log_success "Per-account GitHub mappings collected ($NUM_ACCOUNTS accounts)"
    else
        GH_AUTH_MODE="shared"
        log_info "GitHub authentication: shared account"
    fi

    # API keys (Path B). The .env variable prefix is resolved from the runtime
    # registry (CLAUDE_API_KEY_ / CODEX_API_KEY_ / AGY_API_KEY_ / ...).
    API_KEYS=()
    if [[ "$AUTH_PATH" == "B" ]]; then
        local api_key_prefix
        api_key_prefix=$(runtime_field "$RUNTIME" "apiKeyVarPrefix")
        echo -e "\n${CYAN}Enter Console API keys (written as ${api_key_prefix}<LETTER>):${NC}"
        for i in $(seq 1 "$NUM_ACCOUNTS"); do
            local letter
            letter=$(index_to_letter "$i")
            local upper
            upper=$(index_to_upper "$i")
            API_KEYS+=("$(prompt_secret "API key for Account $upper")")
        done

        # Validate at least the first key is non-empty
        if [[ -z "${API_KEYS[0]}" ]]; then
            log_error "At least the first API key is required for Path B."
            exit 1
        fi
        log_success "API keys collected ($NUM_ACCOUNTS accounts)"
    fi

}

# --- .env Generation ----------------------------------------------------------

generate_env() {
    log_step "Generating .env configuration"

    local env_file="$PROJECT_ROOT/.env"

    if [[ -f "$env_file" ]]; then
        if ! prompt_confirm "Existing .env found. Overwrite?"; then
            log_warn "Keeping existing .env. Some settings may not match your choices."
            return 0
        fi
        local backup
        backup="${env_file}.backup.$(env_backup_timestamp)"
        cp "$env_file" "$backup"
        chmod 600 "$backup"
        rotate_env_backups "$env_file" 3
        log_info "Backed up existing .env to ${backup##*/}"
    fi

    {
        echo "# Generated by install.sh — $(date '+%Y-%m-%d %H:%M:%S')"
        echo ""
        echo "# ==== Required ===="
        echo "NUM_ACCOUNTS=$NUM_ACCOUNTS"
        echo "HOME=$HOME"
        echo "PROJECT_DIR=$SOURCE_DIR"
        echo "CONTAINER_PROJECT_DIR=/project"
        # Seed IMAGE_TAG from VERSION so a freshly installed .env matches
        # the repo's declared default; falls back to today's date if the
        # VERSION file is missing for some reason.
        local default_tag=""
        if [[ -f "$PROJECT_ROOT/VERSION" ]]; then
            default_tag="$(head -n1 "$PROJECT_ROOT/VERSION" | tr -d '[:space:]')"
        fi
        echo "IMAGE_TAG=${default_tag:-$(date '+%Y.%m.%d')}"
        echo ""

        # AGENT_RUNTIME is written only for non-default runtimes; omitting it
        # for claude keeps a default install byte-compatible with prior runs.
        if [[ "$RUNTIME" != "claude" ]]; then
            echo "# ==== Agent Runtime ===="
            echo "AGENT_RUNTIME=$RUNTIME"
            echo ""
        fi

        echo "# ==== Claude Config Source (optional) ===="
        echo "# Set to a path inside the container to source config directly from a repo."
        echo "# Example: /project/claude-config/global"
        echo "#CLAUDE_CONFIG_SOURCE="
        echo ""

        if [[ -n "$RUNTIME_VERSION" ]]; then
            echo "# ==== ${RUNTIME_DISPLAY_NAME} Version ===="
            echo "${RUNTIME_BUILD_ARG}=$RUNTIME_VERSION"
            echo ""
        fi

        if [[ "$AUTH_PATH" == "B" ]]; then
            # API-key variable prefix is resolved from the runtime registry.
            local api_key_prefix
            api_key_prefix=$(runtime_field "$RUNTIME" "apiKeyVarPrefix")
            echo "# ==== Path B: Console API Keys ===="
            for i in $(seq 1 "$NUM_ACCOUNTS"); do
                local letter
                letter=$(index_to_letter "$i")
                local upper
                upper=$(index_to_upper "$i")
                echo "${api_key_prefix}${upper}=${API_KEYS[$((i-1))]}"
            done
            echo ""
        fi

        # Record the chosen tier as an explicit isolation mode. Resolution
        # would infer worktree from PROJECT_DIR_A anyway, but writing the key
        # means a user reading .env later sees the trust boundary stated
        # instead of having to derive it from which other variables are set.
        echo "# ==== Workspace isolation ===="
        echo "# shared | worktree | isolated -- see docs/ISOLATION.md"
        if [[ "$TIER" == "B" ]]; then
            echo "ISOLATION_MODE=worktree"
        else
            echo "ISOLATION_MODE=shared"
        fi
        echo ""

        if [[ "$TIER" == "B" ]]; then
            echo "# ==== Tier B: Git Worktree Paths ===="
            echo "# (populated after worktree setup)"
            for i in $(seq 1 "$NUM_ACCOUNTS"); do
                local letter
                letter=$(index_to_letter "$i")
                local upper
                upper=$(index_to_upper "$i")
                echo "PROJECT_DIR_${upper}="
                echo "CONTAINER_PROJECT_DIR_${upper}=/project-${letter}"
            done
            echo ""
        fi

        # Git identity (auto-detect from host)
        local git_name git_email
        git_name=$(git config --global user.name 2>/dev/null || true)
        git_email=$(git config --global user.email 2>/dev/null || true)
        if [[ -n "$git_name" ]] || [[ -n "$git_email" ]]; then
            echo "# ==== Git Identity ===="
            [[ -n "$git_name" ]]  && echo "GIT_USER_NAME=$git_name"
            [[ -n "$git_email" ]] && echo "GIT_USER_EMAIL=$git_email"
            echo ""
        fi

        # Host timezone (auto-detect IANA name so container date/time matches host)
        # Resolution order: explicit $TZ > /etc/localtime symlink > /etc/timezone file.
        # Silent fallback to unset — compose generator defaults TZ to UTC.
        local host_tz="${TZ:-}"
        if [[ -z "$host_tz" ]] && [[ -L /etc/localtime ]]; then
            host_tz=$(readlink /etc/localtime 2>/dev/null | sed -E 's|.*/zoneinfo/||')
        fi
        if [[ -z "$host_tz" ]] && [[ -f /etc/timezone ]]; then
            host_tz=$(tr -d '[:space:]' < /etc/timezone 2>/dev/null || true)
        fi
        if [[ -n "$host_tz" ]]; then
            echo "# ==== Timezone ===="
            echo "TZ=$host_tz"
            echo ""
        fi

        if [[ "$GH_AUTH_MODE" == "per-account" ]]; then
            echo "# ==== GitHub CLI (per account) ===="
            echo "GH_AUTH_MODE=per-account"
            for i in $(seq 1 "$NUM_ACCOUNTS"); do
                local upper
                upper=$(index_to_upper "$i")
                echo "GH_USER_${upper}=${GH_USERS[$((i-1))]}"
                echo "GH_TOKEN_${upper}=${GH_TOKENS[$((i-1))]}"
            done
            echo ""
        else
            # Shared GitHub CLI token (auto-detect from the active host account)
            if command -v gh >/dev/null 2>&1 && gh auth status >/dev/null 2>&1; then
                local gh_token
                gh_token=$(gh auth token 2>/dev/null || true)
                if [[ -n "$gh_token" ]]; then
                    echo "# ==== GitHub CLI ===="
                    echo "GH_TOKEN=$gh_token"
                    echo ""
                fi
            fi

            # Shared GitHub CLI config directory (for read-only volume mount)
            if [[ -d "$HOME/.config/gh" ]]; then
                echo "GH_CONFIG_DIR=$HOME/.config/gh"
                echo ""
            fi
        fi

        if [[ "$PLATFORM" == "linux" ]]; then
            echo "# ==== Linux: UID/GID ===="
            echo "UID=$(id -u)"
            echo "GID=$(id -g)"
            echo ""
        fi

    } > "$env_file"

    chmod 600 "$env_file"
    log_success ".env generated at $env_file (permissions: 600)"
}

# --- Compose Generation --------------------------------------------------------

# generate_compose_files runs the compose generator against the finished .env.
#
# This used to be the last thing generate_env did, which put it before
# setup_worktrees in main(). For Tier B that meant handing the generator a .env
# declaring ISOLATION_MODE=worktree with empty PROJECT_DIR_* placeholders, and
# require_supported_isolation_mode refuses that by design (it does not
# distinguish empty from unset). Under `set -euo pipefail` the refusal ended
# the install. The ordering was structural, not a race: main() runs the two
# steps five apart, so there was no value that could have been present.
#
# The generator is not wrong -- tests/test_isolation_modes.sh pins that exact
# refusal as a contract. The installer was violating it, so the installer
# moved.
#
# build_image still runs before this, on the committed docker-compose.yml. That
# is deliberate and safe: the image does not depend on the account count, the
# runtime or the isolation mode -- every service builds the one
# claude-code-base image, and the only build argument is the runtime's
# version pin, whose name the registry supplies (buildArg).
generate_compose_files() {
    log_info "Generating compose files for $NUM_ACCOUNTS account(s)..."
    "$SCRIPT_DIR/generate-compose.sh"
}

# --- Directory Creation -------------------------------------------------------

create_state_dirs() {
    log_step "Creating state directories"

    # Host config directory and per-account state directory are both resolved
    # from the runtime registry (see #273). The host config dir is the
    # basename of containerHome (e.g. /home/node/.claude -> .claude); the
    # state-dir name is the registry's stateDir field verbatim.
    local container_home state_dir config_dir
    container_home=$(runtime_field "$RUNTIME" "containerHome")
    config_dir="${container_home##*/}"
    state_dir=$(runtime_field "$RUNTIME" "stateDir")

    local dirs=("$HOME/$config_dir")
    for i in $(seq 1 "$NUM_ACCOUNTS"); do
        local letter
        letter=$(index_to_letter "$i")
        dirs+=("$HOME/$state_dir/account-${letter}")
    done

    for dir in "${dirs[@]}"; do
        if [[ -d "$dir" ]]; then
            # Enforce permissions on existing dirs (may have been created with defaults)
            chmod 700 "$dir"
            log_info "Already exists (permissions enforced): $dir"
        else
            mkdir -p "$dir"
            chmod 700 "$dir"
            log_success "Created: $dir"
        fi
    done

    # Harden any existing credential files (Path A OAuth stores them under the
    # account state dir; the registry's credentialFiles field is relative to
    # it). -path rather than -name: the field may contain a directory
    # (antigravity-cli/...), which -name can never match. For a bare filename
    # the two select the same files. -type f because 600 on a directory that
    # happens to match would make it unusable.
    local cred_file
    cred_file=$(runtime_field "$RUNTIME" "credentialFiles")
    local cred_files
    cred_files=$(find "$HOME/$state_dir" -type f -path "*${cred_file}" 2>/dev/null || true)
    if [[ -n "$cred_files" ]]; then
        while IFS= read -r cfile; do
            chmod 600 "$cfile"
        done <<< "$cred_files"
        log_success "Credential file permissions set to 600"
    fi
}

# --- Docker Build -------------------------------------------------------------

build_image() {
    log_step "Building Docker image"

    cd "$PROJECT_ROOT"

    local build_args=""
    if [[ -n "$RUNTIME_VERSION" ]]; then
        build_args="--build-arg ${RUNTIME_BUILD_ARG}=$RUNTIME_VERSION"
    fi

    log_info "Building claude-code-base:latest (this may take a few minutes)..."
    # shellcheck disable=SC2086
    docker compose build $build_args 2>&1 | tail -5

    log_success "Docker image built successfully"
}

# --- TUI Dashboard Build ------------------------------------------------------

# build_tui compiles the Go-based TUI dashboard at tui/claude-docker-tui.
# Silently skips when the Go toolchain is unavailable or tui/ directory is missing.
# The TUI is optional — users can still use the bash CLI wrapper without it.
build_tui() {
    local tui_dir="$PROJECT_ROOT/tui"

    if [[ ! -d "$tui_dir" ]] || [[ ! -f "$tui_dir/go.mod" ]]; then
        log_info "TUI source not found at $tui_dir — skipping TUI build."
        return 0
    fi

    log_step "Building TUI dashboard"

    if ! check_go; then
        log_warn "Go toolchain not available."
        # The prebuilt-binary offer that used to be here fetched
        # releases/latest, and this repository publishes no releases -- so it
        # could only fail, after asking the user to wait for it.
        log_info "The TUI is built from source; install Go 1.25+ and re-run 'scripts/claude-docker build-tui' later."
        if prompt_confirm "Install Go automatically now?" "y"; then
            install_prerequisite go || {
                log_warn "Failed to install Go. Skipping TUI build."
                return 0
            }
            # Re-check after install
            if ! check_go; then
                log_warn "Go install did not complete. Skipping TUI build."
                return 0
            fi
        else
            return 0
        fi
    fi

    log_info "Compiling claude-docker-tui (this may take up to a minute)..."
    (
        cd "$tui_dir"
        # Resolve module dependencies first (safe to re-run)
        go mod download 2>&1 | tail -3
        # Build with version stamp matching the current git state if available
        local version="dev"
        if command -v git >/dev/null 2>&1 && git -C "$PROJECT_ROOT" rev-parse --short HEAD >/dev/null 2>&1; then
            version=$(git -C "$PROJECT_ROOT" rev-parse --short HEAD 2>/dev/null)
        fi
        go build -ldflags "-X main.version=$version" -o claude-docker-tui . 2>&1 | tail -5
    )

    if [[ -x "$tui_dir/claude-docker-tui" ]]; then
        local size
        size=$(du -h "$tui_dir/claude-docker-tui" | cut -f1)
        log_success "TUI dashboard built: tui/claude-docker-tui ($size)"
        log_info "Launch with: scripts/claude-docker tui"
    else
        log_warn "TUI binary not found after build. Check output above for errors."
    fi
}

# --- Authentication -----------------------------------------------------------

run_authentication() {
    log_step "Setting up authentication"

    if [[ "$AUTH_PATH" == "B" ]]; then
        log_success "Path B: API keys configured in .env (no browser login needed)"
        return 0
    fi

    # Path A: OAuth — authenticate inside containers, not on the host.
    # On macOS, host 'claude auth login' stores tokens in Keychain which
    # cannot be bind-mounted into Linux containers. Container-internal auth
    # stores tokens in .credentials.json inside the bind-mounted state dir,
    # ensuring persistence across restarts.
    log_info "Path A: OAuth will be configured inside containers after startup"
    log_info "Each container stores credentials in its bind-mounted state directory"
    log_info "Logins are separate per container, so each one can use a different account"
    log_info "The login command for each account is shown in the final summary"
    log_success "Authentication will be handled after container startup"
}

# --- Worktree Setup (Tier B) -------------------------------------------------

setup_worktrees() {
    if [[ "$TIER" != "B" ]]; then
        return 0
    fi

    log_step "Setting up git worktrees (Tier B)"

    while [[ ! -d "$SOURCE_DIR/.git" ]]; do
        log_warn "$SOURCE_DIR is not a git repository. Tier B requires git."

        local recovery
        recovery=$(prompt_select "How would you like to proceed?" \
            "Enter a different project directory (must be a git repo)" \
            "Fall back to Tier A (shared bind mount, no worktrees)")

        if [[ "$recovery" == *"Tier A"* ]]; then
            log_info "Switching to Tier A (shared bind mount)"
            TIER="A"

            # Remove worktree placeholders from .env and move the declared
            # mode back to shared. Leaving ISOLATION_MODE=worktree behind
            # would make the next run refuse to start, since the paths that
            # mode requires have just been deleted.
            local env_file="$PROJECT_ROOT/.env"
            if [[ -f "$env_file" ]]; then
                # Built over the same range generate_env wrote, not the
                # literals A and B: a 4-account install used to leave
                # PROJECT_DIR_C= and PROJECT_DIR_D= behind. Every fragment
                # comes from index_to_letter, so nothing user-supplied reaches
                # the pattern.
                local drop='^# ==== Tier B:|^# \(populated after'
                local j upper_j
                for j in $(seq 1 "$NUM_ACCOUNTS"); do
                    upper_j=$(index_to_upper "$j")
                    drop="${drop}|^PROJECT_DIR_${upper_j}=|^CONTAINER_PROJECT_DIR_${upper_j}="
                done
                perl -i -ne "print unless /$drop/" "$env_file"
                set_env_value "$env_file" "ISOLATION_MODE" "shared"
            fi

            log_success "Switched to Tier A"
            return 0
        fi

        # User chose to enter a different directory
        local new_dir
        new_dir=$(prompt_input "Absolute path to git repository" "")
        if [[ ! -d "$new_dir" ]]; then
            log_error "Directory does not exist: $new_dir"
            continue
        fi
        new_dir=$(cd "$new_dir" && pwd)
        SOURCE_DIR="$new_dir"

        # Update PROJECT_DIR in .env
        local env_file="$PROJECT_ROOT/.env"
        if [[ -f "$env_file" ]]; then
            set_env_value "$env_file" "PROJECT_DIR" "$new_dir"
        fi
        log_info "Project directory updated: $new_dir"
    done

    # Driven by NUM_ACCOUNTS, matching the placeholders generate_env writes.
    # This used to prompt for exactly two branches and write back exactly
    # PROJECT_DIR_A and PROJECT_DIR_B, so a Tier B install with more than two
    # accounts left the rest empty. Both callees already accept N --
    # setup-worktrees.sh takes "$@" -- only the caller was fixed at two.
    local branches=() letters=()
    local i letter upper
    for i in $(seq 1 "$NUM_ACCOUNTS"); do
        letter=$(index_to_letter "$i")
        upper=$(index_to_upper "$i")
        letters+=("$letter")
        branches+=("$(prompt_input "Branch name for Container ${upper}" "worktree-${letter}")")
    done

    log_info "Creating worktrees..."
    # One invocation with the whole array: setup-worktrees.sh derives each
    # worktree's letter from the branch's position, so splitting the call
    # would restart the numbering at "a".
    "$SCRIPT_DIR/setup-worktrees.sh" "$SOURCE_DIR" "${branches[@]}"

    local env_file="$PROJECT_ROOT/.env"
    log_success "Worktrees created:"
    for i in "${!letters[@]}"; do
        letter="${letters[$i]}"
        upper=$(index_to_upper "$((i + 1))")
        local worktree="${SOURCE_DIR%/}-${letter}"
        set_env_value "$env_file" "PROJECT_DIR_${upper}" "$worktree"
        log_info "  ${upper}: $worktree (branch: ${branches[$i]})"
    done
}

# --- Compose Command Builder --------------------------------------------------

# Populate the global COMPOSE_CMD array with `docker compose -f ...` so
# callers invoke it as `"${COMPOSE_CMD[@]}" up -d` instead of building and
# eval'ing a string. Array form preserves quoting of paths containing spaces,
# which was the source of issue #155.
#
# build_compose_cmd() itself lives in lib/build-compose-cmd.sh (sourced near
# the top of this script). It drives overlay selection from `uname -s` plus
# the file-existence of the overlay files plus .env state for PROJECT_DIR_A,
# matching the canonical logic in scripts/claude-docker.
COMPOSE_CMD=()

# --- Container Startup --------------------------------------------------------

start_containers() {
    log_step "Starting containers"

    cd "$PROJECT_ROOT"

    # build_compose_cmd exports UID/GID itself when it selects the Linux
    # overlay, using the readonly-safe `: "${UID:=$(id -u)}"` form. The block
    # that used to be here duplicated that job with a plain `UID=$(id -u)`,
    # which bash refuses because UID is a readonly special variable -- and
    # under `set -euo pipefail` that ended the install one line before
    # `docker compose up -d`, on native Linux only. install_dependencies has
    # always relied on build_compose_cmd alone; this call site now matches it.
    build_compose_cmd

    log_info "Compose command: ${COMPOSE_CMD[*]} up -d"
    bash "$SCRIPT_DIR/claude-docker" up 2>&1 || return $?

    log_success "Containers started"
}

# --- Dependency Installation --------------------------------------------------

install_dependencies() {
    log_step "Installing project dependencies in containers"

    # Skip entirely for non-Node projects so Python/Go/Rust/etc. users do
    # not see a misleading "npm install skipped or failed" warning on every
    # container and do not pay the npm registry round-trip for nothing.
    if [[ ! -f "$SOURCE_DIR/package.json" ]]; then
        log_info "No package.json at $SOURCE_DIR — skipping npm install."
        return 0
    fi

    cd "$PROJECT_ROOT"

    build_compose_cmd

    # Service names use the runtime's registry servicePrefix (claude-a,
    # codex-a, agy-a, ...) so npm install targets the right containers.
    local service_prefix
    service_prefix=$(runtime_field "$RUNTIME" "servicePrefix")
    local services=()
    local n="${NUM_ACCOUNTS:-2}"
    for i in $(seq 1 "$n"); do
        local letter
        letter=$(index_to_letter "$i")
        services+=("${service_prefix}-${letter}")
    done

    for svc in "${services[@]}"; do
        log_info "Installing npm dependencies in $svc..."
        if "${COMPOSE_CMD[@]}" exec -T "$svc" npm install 2>&1 | tail -3; then
            log_success "$svc: dependencies installed"
        else
            log_warn "$svc: npm install skipped or failed (project may not have package.json)"
        fi
    done
}

# --- Verification -------------------------------------------------------------

run_verification() {
    log_step "Verifying setup"

    cd "$PROJECT_ROOT"

    build_compose_cmd

    # The primary service name and the runtime binary are resolved from the
    # registry (claude-a/claude, codex-a/codex, agy-a/agy — see #273).
    local service_prefix runtime_binary primary_svc
    service_prefix=$(runtime_field "$RUNTIME" "servicePrefix")
    runtime_binary=$(runtime_field "$RUNTIME" "binary")
    primary_svc="${service_prefix}-a"

    # Check container is running
    if "${COMPOSE_CMD[@]}" ps --format '{{.Name}}' 2>/dev/null | grep -q "$primary_svc"; then
        log_success "Container $primary_svc is running"
    else
        log_error "Container $primary_svc is not running"
        log_info "Check logs: ${COMPOSE_CMD[*]} logs $primary_svc"
        return 1
    fi

    # Check the runtime CLI is available
    if "${COMPOSE_CMD[@]}" exec -T "$primary_svc" "$runtime_binary" --version 2>/dev/null; then
        log_success "$runtime_binary is available"
    else
        log_warn "Could not verify $runtime_binary (container may still be starting)"
    fi

    # Check auth status. The subcommand differs per CLI, so it is a registry
    # field (authStatusArgs). extraRunArgs comes first, as in the wrapper's
    # cmd_agent: it decides where the CLI looks for the login.
    local auth_status_args=()
    read -ra auth_status_args <<< "$(runtime_field "$RUNTIME" "extraRunArgs") $(runtime_field "$RUNTIME" "authStatusArgs")"
    # bash 3.2 treats an empty array as unset under nounset.
    if "${COMPOSE_CMD[@]}" exec -T "$primary_svc" "$runtime_binary" ${auth_status_args[@]+"${auth_status_args[@]}"} 2>/dev/null; then
        log_success "Authentication verified"
    else
        log_warn "Authentication not verified (may need browser login or API key check)"
    fi

    # Verify the GitHub login independently in every running service. Login
    # mismatches are warnings so normal startup remains non-blocking.
    local i letter upper svc actual expected
    for i in $(seq 1 "$NUM_ACCOUNTS"); do
        letter=$(index_to_letter "$i")
        upper=$(index_to_upper "$i")
        svc="${service_prefix}-${letter}"
        if [[ -z "$("${COMPOSE_CMD[@]}" ps -q "$svc" 2>/dev/null)" ]]; then
            continue
        fi
        if ! actual=$("${COMPOSE_CMD[@]}" exec -T "$svc" gh api user --jq .login 2>/dev/null) || [[ -z "$actual" ]]; then
            log_warn "$svc: GitHub authentication is not configured"
            continue
        fi
        if [[ "$GH_AUTH_MODE" == "per-account" ]]; then
            expected="${GH_USERS[$((i-1))]}"
            if [[ "$(printf '%s' "$actual" | tr '[:upper:]' '[:lower:]')" != \
                  "$(printf '%s' "$expected" | tr '[:upper:]' '[:lower:]')" ]]; then
                log_warn "$svc: GitHub login mismatch (actual: $actual, expected: $expected)"
                continue
            fi
        fi
        log_success "$svc: GitHub login verified ($actual)"
    done
}

# --- Summary ------------------------------------------------------------------

# print_login_commands
# One login command per account. They go through `exec` because the runtime
# subcommands (`claude-docker claude`) accept a service but no CLI arguments.
# That also means extraRunArgs must be spelled out here: cmd_agent adds it only
# for the runtime subcommands, and without it a host config linked into the
# account could send the login to a store outside the account directory.
# Past three accounts the pattern is clear and the list would bury the rest.
print_login_commands() {
    local service_prefix binary extra_run_args login_args i letter shown="$NUM_ACCOUNTS"
    service_prefix=$(runtime_field "$RUNTIME" "servicePrefix")
    binary=$(runtime_field "$RUNTIME" "binary")
    extra_run_args=$(runtime_field "$RUNTIME" "extraRunArgs")
    login_args=$(runtime_field "$RUNTIME" "loginArgs")
    (( shown > 3 )) && shown=3

    for i in $(seq 1 "$shown"); do
        letter=$(index_to_letter "$i")
        echo -e "${DIM}  scripts/claude-docker exec ${service_prefix}-${letter} ${binary} ${extra_run_args:+${extra_run_args} }${login_args}${NC}"
    done
    if (( NUM_ACCOUNTS > shown )); then
        echo -e "${DIM}  (Same command for the remaining accounts, up to ${service_prefix}-$(index_to_letter "$NUM_ACCOUNTS"))${NC}"
    fi
}

print_summary() {
    # build_compose_cmd is called for parity with other entry points even
    # though the summary prints only scripts/claude-docker wrapper commands.
    # Keeping the array populated avoids confusing downstream hooks that may
    # inspect it.
    build_compose_cmd

    echo ""
    echo -e "${BOLD}${GREEN}============================================${NC}"
    echo -e "${BOLD}${GREEN}  Setup Complete!${NC}"
    echo -e "${BOLD}${GREEN}============================================${NC}"
    echo ""
    echo -e "${BOLD}Configuration:${NC}"
    echo -e "  Platform:        $(platform_label "$PLATFORM")"
    echo -e "  Authentication:  Path $AUTH_PATH"
    echo -e "  Source sharing:  Tier $TIER"
    echo -e "  Project:         $SOURCE_DIR"
    echo ""
    echo -e "${BOLD}Quick Commands (via CLI wrapper):${NC}"
    echo ""

    # Advertise TUI dashboard when the binary was built
    if [[ -x "$PROJECT_ROOT/tui/claude-docker-tui" ]]; then
        echo -e "  ${CYAN}# Interactive multi-account dashboard (recommended)${NC}"
        echo -e "  scripts/claude-docker tui"
        echo ""
    fi

    # The wrapper's subcommand is the runtime's registry key, and the service
    # it attaches to carries that runtime's prefix.
    echo -e "  ${CYAN}# Start $(runtime_field "$RUNTIME" "displayName")${NC}"
    echo -e "  scripts/claude-docker ${RUNTIME}"
    echo ""

    if (( NUM_ACCOUNTS > 1 )); then
        echo -e "  ${CYAN}# Start second account (separate terminal)${NC}"
        echo -e "  scripts/claude-docker ${RUNTIME} $(runtime_field "$RUNTIME" "servicePrefix")-b"
        echo ""
    fi

    echo -e "  ${CYAN}# Container management${NC}"
    echo -e "  scripts/claude-docker ps       ${DIM}# status${NC}"
    echo -e "  scripts/claude-docker logs     ${DIM}# follow logs${NC}"
    echo -e "  scripts/claude-docker down     ${DIM}# stop all${NC}"
    echo -e "  scripts/claude-docker restart  ${DIM}# restart all${NC}"
    echo ""
    echo -e "  ${CYAN}# See all commands${NC}"
    echo -e "  scripts/claude-docker help"
    echo ""

    if [[ "$AUTH_PATH" == "A" ]]; then
        echo -e "${DIM}  First run? Log in once per container; each can use a different account:${NC}"
        print_login_commands
        echo -e "${DIM}  (Follow the login prompt — credentials persist in that account's state dir)${NC}"
    fi

    echo ""
    echo -e "${BOLD}Compose command for this setup:${NC}"
    echo -e "  ${GREEN}${COMPOSE_CMD[*]} up -d${NC}"
    echo ""
}

# --- Main ---------------------------------------------------------------------

main() {
    echo ""
    echo -e "${BOLD}${CYAN}============================================${NC}"
    echo -e "${BOLD}${CYAN}  Claude Docker — Interactive Setup${NC}"
    echo -e "${BOLD}${CYAN}============================================${NC}"

    # Platform detection
    PLATFORM=$(detect_platform)
    if [[ "$PLATFORM" == "unknown" ]]; then
        log_error "Unsupported platform: $(uname -s)"
        exit 1
    fi
    log_info "Detected platform: $(platform_label "$PLATFORM")"

    # WSL2 specific warnings
    if [[ "$PLATFORM" == "wsl2" ]]; then
        log_warn "Windows/WSL2 detected. Ensure:"
        log_warn "  - Docker Desktop is running with WSL2 backend"
        log_warn "  - Source code is on WSL2 filesystem (not /mnt/c/)"
        echo ""
    fi

    # Collect user configuration
    collect_configuration

    # Calculate total steps based on choices
    TOTAL_STEPS=9  # prereqs, env, dirs, build, tui-build, auth, start, deps, verify
    [[ "$TIER" == "B" ]] && TOTAL_STEPS=$((TOTAL_STEPS + 1))

    # Show configuration summary
    echo ""
    echo -e "${BOLD}Configuration Summary:${NC}"
    echo -e "  Platform:        $(platform_label "$PLATFORM")"
    echo -e "  Authentication:  Path $AUTH_PATH"
    echo -e "  Source sharing:  Tier $TIER"
    echo -e "  Project:         $SOURCE_DIR"
    echo -e "  ${RUNTIME_DISPLAY_NAME} version:  ${RUNTIME_VERSION:-latest}"
    echo ""

    if ! prompt_confirm "Proceed with this configuration?" "y"; then
        log_info "Setup cancelled."
        exit 0
    fi

    # Execute setup steps
    run_prerequisite_checks
    generate_env
    create_state_dirs
    build_image
    build_tui
    run_authentication
    setup_worktrees
    # After setup_worktrees, so a Tier B .env has its PROJECT_DIR_* populated
    # before the generator validates the mode it declares.
    generate_compose_files
    start_containers
    install_dependencies
    run_verification
    print_summary
}

if [[ "${CLAUDE_DOCKER_INSTALL_LIBRARY_ONLY:-0}" != "1" ]]; then
    main "$@"
fi
