# Base: node:26.15.1-slim (Debian/glibc)
# Pinned to a specific patch version AND content digest so upstream tag
# movement cannot silently change the base layers. The full image is not
# byte-for-byte reproducible because later apt/npm/CLI installs may track
# current repository contents. To bump:
#   1. Check <https://hub.docker.com/_/node/tags?name=slim> for the latest
#      release in the pinned 26.x line
#   2. Capture the digest on a trusted host (REQUIRED, not optional):
#        docker pull node:<new-version>-slim \
#          && docker inspect --format='{{index .RepoDigests 0}}' node:<new-version>-slim
#   3. Update BOTH the tag and the @sha256: suffix in the FROM line below
#      and synchronize version references in these comments, the README.md
#      status line and docs/MAINTENANCE.md
#   4. Bump VERSION and regenerate Compose files from repository defaults
#      (see docs/MAINTENANCE.md#bumping-the-base-image for the clean-worktree
#      procedure)
#   5. Rebuild: docker compose build --no-cache
FROM node:26.15.1-slim@sha256:a74d637856659a6f5bb7e8e815a0c9c0be1901711ae0d0279c1e8a53e8d0c27e

# Use bash with pipefail for all RUN pipes so an upstream curl/gpg failure
# aborts the build instead of masking the error behind a downstream success.
# hadolint rule DL4006 requires this for any RUN that uses `|`.
SHELL ["/bin/bash", "-o", "pipefail", "-c"]

# Version pinning via build arg (omit for latest). AGY_CLI_VERSION is declared
# with its install layer below because it checks a version instead of picking one.
ARG CLAUDE_CODE_VERSION
ARG CODEX_CLI_VERSION

WORKDIR /workspace

# Dev tools — single layer, cache cleaned.
# python3 is included so hook test harnesses (e.g. claude-config
# tests/hooks/test-*.sh) that validate JSON via `python3 -m json.tool`
# fall back correctly when jq is unavailable. python3-pip and python3-venv
# come with it so projects can install their own Python tooling.
#
# The second block is the C/C++ toolchain: compilers, build and analysis
# tools, and the test and support libraries that several of the projects built
# in these containers take from apt. autoconf-archive, pkg-config, zip and
# unzip are also prerequisites for vcpkg ports. Second versions of a compiler,
# documentation generators, and toolchains installed outside apt are left to
# the projects that need them.
#
# DL3008 waived: rolling Debian base tracks security updates via the
# digest-pinned node:26.15.1-slim; per-package apt pins would be churn
# without a meaningful security benefit. Pinning policy tracked in #171.
# hadolint ignore=DL3008
RUN apt-get update \
    && apt-get install -y --no-install-recommends \
       git \
       curl \
       ca-certificates \
       jq \
       fzf \
       zsh \
       sudo \
       procps \
       python3 \
       python3-pip \
       python3-venv \
       bubblewrap \
       socat \
       tzdata \
       autoconf \
       autoconf-archive \
       automake \
       build-essential \
       clang \
       clang-format \
       clang-tidy \
       cmake \
       cppcheck \
       gdb \
       lcov \
       libbenchmark-dev \
       libc++-dev \
       libc++abi-dev \
       libfmt-dev \
       libgmock-dev \
       libgtest-dev \
       libsqlite3-dev \
       libssl-dev \
       libtool \
       lld \
       ninja-build \
       pkg-config \
       shellcheck \
       unzip \
       zip \
    && rm -rf /var/lib/apt/lists/*

# Install GitHub CLI (gh) — separate layer for cache efficiency
# Why: gh releases change independently from apt packages
# The keyring is dearmored via gpg (the canonical method) instead of raw dd,
# and `gpg --show-keys` logs the fingerprint for post-build audit. Reviewers
# can cross-check the fingerprint against the value published by GitHub at
# build time to detect an upstream keyring swap.
#
# DL3008 waived: same rolling-base rationale as the dev-tools layer above; see #171.
# hadolint ignore=DL3008
RUN set -eux; \
    apt-get update && apt-get install -y --no-install-recommends gnupg; \
    curl -fsSL https://cli.github.com/packages/githubcli-archive-keyring.gpg -o /tmp/gh.gpg; \
    gpg --dearmor < /tmp/gh.gpg > /usr/share/keyrings/githubcli-archive-keyring.gpg; \
    echo "[build] GitHub CLI keyring fingerprint:"; \
    gpg --show-keys /usr/share/keyrings/githubcli-archive-keyring.gpg; \
    rm /tmp/gh.gpg; \
    echo "deb [arch=$(dpkg --print-architecture) signed-by=/usr/share/keyrings/githubcli-archive-keyring.gpg] https://cli.github.com/packages stable main" \
      | tee /etc/apt/sources.list.d/github-cli.list > /dev/null; \
    apt-get update; \
    apt-get install -y --no-install-recommends gh; \
    rm -rf /var/lib/apt/lists/*

# Install Claude Code via native installer (npm package is deprecated).
# The install script places:
#   $HOME/.local/bin/claude                              (symlink to versioned binary)
#   $HOME/.local/share/claude/versions/<VERSION>         (actual binary)
# We force $HOME to /home/node during install so the layout lands directly
# under the runtime user's home. This matters because:
#   1. `claude` self-detects as a proper native install at ~/.local/bin/,
#      avoiding /doctor's false-positive "leftover npm global install"
#      warning when the binary lives in /usr/local/bin.
#   2. The internal symlink chain (bin -> share/versions/<VERSION>) stays
#      intact without manual rewiring.
#   3. On Linux overrides with a custom UID/GID, world-readable permissions
#      on the versioned tree let any user exec it.
# Check the installer content against a known SHA256 before executing it.
# When updating the installer, review its content and update this checksum
# separately from CLAUDE_CODE_VERSION, which selects the installed CLI version.
ARG CLAUDE_INSTALLER_SHA256=2c5506d110560bf618bbe88f678f2c2a0047c86a9c6585fc84976120b1de0b44

RUN curl -fsSL https://claude.ai/install.sh -o /tmp/claude-install.sh \
    && echo "${CLAUDE_INSTALLER_SHA256}  /tmp/claude-install.sh" | sha256sum -c - \
    && HOME=/home/node bash /tmp/claude-install.sh ${CLAUDE_CODE_VERSION:+"$CLAUDE_CODE_VERSION"} \
    && rm -f /tmp/claude-install.sh \
    && chown -R node:node /home/node/.local /home/node/.claude 2>/dev/null || true \
    && chmod -R a+rX /home/node/.local \
    && rm -rf /root/.claude

# Add the native install location to PATH for all users
ENV PATH="/home/node/.local/bin:${PATH}"

# Keep the agy binary the image installed. By default the CLI replaces its own
# executable in the background, which would leave each container on a different
# version than its image and cannot work on the isolated profile's read-only
# root. Updates come from rebuilding the image. Set before the install layer so
# that running the CLI there does not start an update either.
ENV AGY_CLI_DISABLE_AUTO_UPDATE=true

# Install Antigravity CLI (agy) via its native installer, which places a single
# executable at $HOME/.local/bin/agy. HOME is forced for the same reason as in
# the Claude Code layer.
#
# The installer always fetches the newest release and has no version option, so
# AGY_CLI_VERSION cannot select one. When set, it fails the build if a different
# version was installed.
#
# When the published installer changes, review its content and update this
# checksum, as for CLAUDE_INSTALLER_SHA256 above.
ARG AGY_CLI_VERSION
ARG AGY_INSTALLER_SHA256=588bcc376fb7c3ba60f3720bccb3c431644e1e19aebffb32db2be857dcbd15d5

# `set -e` instead of the && chain used for Claude Code: `|| true` inside such a
# chain also swallows a failure before it, and the .local tree that layer
# created would let the remaining commands succeed after a checksum mismatch.
#
# Only agy's own files change owner. A recursive chown or chmod over .local
# would copy the Claude Code binary into this layer a second time. The installer
# ends by running `agy install`, which may create shell startup files as root,
# hence the sweep over the top level of the home directory. .cache is removed
# when empty so that the runtime user can create its own.
RUN set -eux; \
    curl -fsSL https://antigravity.google/cli/install.sh -o /tmp/agy-install.sh; \
    echo "${AGY_INSTALLER_SHA256}  /tmp/agy-install.sh" | sha256sum -c -; \
    HOME=/home/node bash /tmp/agy-install.sh; \
    rm -f /tmp/agy-install.sh; \
    test -x /home/node/.local/bin/agy; \
    installed="$(HOME=/home/node /home/node/.local/bin/agy --version)"; \
    if [ -z "$installed" ]; then \
        echo "[build] ERROR: agy --version printed nothing" >&2; \
        exit 1; \
    fi; \
    if [ -n "${AGY_CLI_VERSION:-}" ] && [ "$installed" != "$AGY_CLI_VERSION" ]; then \
        echo "[build] ERROR: AGY_CLI_VERSION=$AGY_CLI_VERSION but the installer provided $installed. It always installs the latest release, so this argument can only check the version. Update or unset it." >&2; \
        exit 1; \
    fi; \
    chown node:node /home/node/.local/bin/agy; \
    chmod a+rx /home/node/.local/bin/agy; \
    rm -rf /home/node/.cache/antigravity /home/node/.gemini /root/.gemini; \
    if [ -d /home/node/.cache ]; then \
        rmdir --ignore-fail-on-non-empty /home/node/.cache; \
    fi; \
    find /home/node -maxdepth 1 -user root -exec chown node:node {} +

# Install Codex CLI and statusline tools globally (npm packages)
#
# DL3016 waived: @openai/codex, ccstatusline, and claude-limitline are
# latest-tracking helper packages; pinning them would block bug fixes without a
# security benefit. CODEX_CLI_VERSION is available when reproducibility is
# preferred.
# hadolint ignore=DL3016
RUN if [ -n "${CODEX_CLI_VERSION:-}" ]; then \
        npm install -g "@openai/codex@${CODEX_CLI_VERSION}" ccstatusline claude-limitline; \
    else \
        npm install -g @openai/codex ccstatusline claude-limitline; \
    fi \
    && npm cache clean --force

# Memory heap limit — image default only.
#
# Every compose service overrides this with a value the generator derived from
# that service's own memory cap and validated to leave headroom for native
# allocations, subprocesses and page cache (scripts/lib/resources.sh). This
# line is what a plain `docker run` of the image gets, where there is no
# declared cap to derive from. Running it that way, set --max-old-space-size
# to roughly three quarters of whatever --memory is passed; see
# docs/RESOURCES.md#node-heap-headroom.
ENV NODE_OPTIONS=--max-old-space-size=4096

# Pre-create ccstatusline XDG config dir world-writable.
#
# ccstatusline reads (and on first run writes defaults to) ~/.config/
# ccstatusline/settings.json — path derived from os.homedir(), not XDG_
# CONFIG_HOME. When docker-compose runs the container as the host UID/GID
# (see user: "${UID:-1000}:${GID:-1000}" in docker-compose.yml, added by
# commit a09f997), chown'ing this dir to node:node leaves the running
# process unable to write, and ccstatusline silently falls back to its
# hardcoded single-line default instead of the user's multi-line layout.
#
# Using chmod -R a+rwX (capital X grants execute on dirs/already-executables
# only, never on plain files) keeps the tree writable regardless of which
# UID the compose file chooses. gh mounts its own subdir read-only at
# runtime, so loosening the parent does not affect gh's token security.
#
# /home/node itself is set to 0755 for the same reason. Debian trixie (the
# base of node:26) creates home directories 0700, which stops any UID other
# than node from traversing into the account bind mounts beneath it; the
# entrypoint then reports /home/node/.claude as not writable.
RUN mkdir -p /home/node/.config/ccstatusline \
    && chmod 0755 /home/node \
    && chmod -R a+rwX /home/node/.config

# Copy entrypoint script (symlinks host config into account state dir).
# Explicit chmod ensures the executable bit is set regardless of the host
# filesystem's core.filemode behavior (e.g., NTFS clones lose the +x bit).
COPY scripts/entrypoint.sh /usr/local/bin/entrypoint.sh
RUN chmod +x /usr/local/bin/entrypoint.sh

# Copy the shared bash libraries, the per-runtime bootstrap modules, and the
# runtime registry into the image (issue #269). The entrypoint is now a thin
# dispatcher that sources scripts/lib/bootstrap-<runtime>.sh; runtime.sh
# resolves runtimes.json relative to PROJECT_ROOT, so the repo's
# scripts/lib + tui/internal/config layout is preserved here verbatim and
# the entrypoint sets PROJECT_ROOT=/usr/local/share/claude-docker.
COPY scripts/lib/ /usr/local/share/claude-docker/scripts/lib/
COPY tui/internal/config/runtimes.json /usr/local/share/claude-docker/tui/internal/config/runtimes.json
RUN chmod -R a+rX /usr/local/share/claude-docker

# Run as non-root (node user UID 1000 is pre-created in the base image)
USER node

# Entrypoint creates config symlinks, then runs the command
ENTRYPOINT ["entrypoint.sh"]
CMD ["sleep", "infinity"]
