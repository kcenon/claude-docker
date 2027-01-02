# Agent Runtimes

Claude Code is the default runtime. This page covers the opt-in OpenAI Codex
CLI and Google Antigravity CLI runtimes, and what adding another runtime takes. The
runtime is selected with `AGENT_RUNTIME` in `.env`.

## Running OpenAI Codex CLI

Codex support is opt-in. Set `AGENT_RUNTIME=codex` in `.env`, then regenerate
compose files and recreate containers:

```bash
scripts/generate-compose.sh
scripts/claude-docker up --remove-orphans
scripts/claude-docker codex
```

PowerShell users can run `.\scripts\generate-compose.ps1` and
`.\scripts\claude-docker.ps1 codex` instead.

When `AGENT_RUNTIME=codex` is active, generated services are named
`codex-a`, `codex-b`, and so on. Each account stores mutable Codex state in
`~/.codex-state/account-*/`, while host-managed Codex config is mounted
read-only from `~/.codex/` and copied or linked into `CODEX_HOME` without
importing `auth.json`, sessions, caches, or logs. Codex skills are mounted
from `${AGENTS_SKILLS_DIR}` or `~/.agents/skills`.

Log in once inside each account container. Every container keeps its own
login in `auth.json` in its state directory, so each can use a different
ChatGPT account:

```bash
scripts/claude-docker exec codex-a codex -c cli_auth_credentials_store="file" login --device-auth
scripts/claude-docker exec codex-a codex -c cli_auth_credentials_store="file" login status
```

Device code login has to be enabled in the ChatGPT security settings first;
see the Codex [authentication guide](https://developers.openai.com/codex/auth).
Without it, sign in on a machine that has a browser and copy its `auth.json`
into `~/.codex-state/account-<letter>/`.

The `-c cli_auth_credentials_store="file"` option is the registry's
`extraRunArgs`, which the `codex` wrapper and the installer's login commands
also pass. The host's `config.toml` is linked into every account, so without
the option a host that selects another credential store would move the login
out of the account's `auth.json`.

For API-key based Codex sessions, set per-account keys such as
`CODEX_API_KEY_A`; the generator injects `OPENAI_API_KEY` only for accounts
that have a non-empty key.

The TUI can list and attach to Codex services. Claude-specific usage
aggregation and `scripts/claude-docker usage` remain Claude-only.

## Running Google Antigravity CLI

Antigravity CLI (`agy`) support is opt-in. Set `AGENT_RUNTIME=agy` in `.env`,
then regenerate compose files and recreate containers:

```bash
scripts/generate-compose.sh
scripts/claude-docker build
scripts/claude-docker up --remove-orphans
scripts/claude-docker agy
```

PowerShell users run the same four steps with `.\scripts\generate-compose.ps1`
and `.\scripts\claude-docker.ps1` (`build`, `up --remove-orphans`, `agy`).

The `build` step matters on an existing installation. The installer writes
`IMAGE_TAG` into `.env`, and `up` reuses a local image that already has that
tag, so without a rebuild the containers keep an image made before `agy` was
added to it.

When `AGENT_RUNTIME=agy` is active, generated services are named `agy-a`,
`agy-b`, and so on. Each account stores mutable state in
`~/.agy-state/account-*/`, mounted at `/home/node/.gemini`. Antigravity CLI
keeps its settings and state under `~/.gemini/`, and its documentation names no
variable that moves that directory.

### Host configuration

Except in `isolated` mode, which has no host configuration mount, the host's
`~/.gemini/` is mounted read-only at `/home/node/.gemini-host`.
`GEMINI.md`, `AGENTS.md`, and `antigravity-cli/keybindings.json` are linked from
it into the account's directory. Credentials, conversations, logs, and caches
are not linked; they stay in the writable account state directory.

`antigravity-cli/settings.json` is not linked. The entrypoint builds it from the
host file at every container start, so changes made to it inside the container
are lost on restart; make them on the host. Without a host file, including in
`isolated` mode, the entrypoint starts from the account's existing
`settings.json`, or from an empty object. It then sets or removes
`modelProvider` according to the account's API key, as described below. A host
file that is not a JSON object is reported and skipped, so the account's
existing settings are used in its place; if those are not a JSON object either,
the account's file is left unchanged.

An installation that used the earlier Gemini CLI runtime keeps its
`~/.gemini-state/` directory. No script manages that directory any more; it
holds those accounts' logins, so remove it by hand once it is no longer needed.

### Authentication

**Account login.** This is what an OAuth install sets up. Log in once inside
each account container; every container keeps its own login, so each can use a
different Google account. `--no-browser` prints a URL and waits for the code to
be pasted back:

```bash
scripts/claude-docker exec agy-a agy login --no-browser
scripts/claude-docker exec agy-a agy login --status
```

`agy login --status` exits 0 when logged in and 1 otherwise. The CLI keeps the
login in `antigravity-cli/antigravity-oauth-token` under `~/.gemini`, which in a
container is the account's state directory. The login therefore survives the
container being recreated and is not visible to the other accounts. The
official documentation names the operating system's keyring as the store, which
a container does not have, so CI checks in real containers that the CLI reads
this file and that a second account does not see it (see the coverage table
below).

**API key.** Set per-account keys such as `AGY_API_KEY_A` in `.env` and
regenerate the compose files. The generator injects `GEMINI_API_KEY` only for
accounts that have a non-empty key. The CLI ignores that variable unless
`modelProvider` is `gemini`, and does not start when `modelProvider` is `gemini`
without a key, so the entrypoint keeps the two in step:

| Account key | `modelProvider` in the container's `settings.json` |
|-------------|----------------------------------------------------|
| `AGY_API_KEY_<LETTER>` set | Set to `gemini` |
| No key | `gemini` is removed, so the account login applies |

See the official [installation and authentication
guide](https://antigravity.google/docs/cli/install) and the [CLI
reference](https://antigravity.google/docs/cli/reference).

### Version and updates

The official installer always installs the current release and has no option to
select another. `AGY_CLI_VERSION` therefore does not choose a version, it only
checks one: when it is set, the image build fails unless the installed
`agy --version` is equal to it.

The image sets `AGY_CLI_DISABLE_AUTO_UPDATE=true`. By default the CLI updates
itself in the background, which would let containers drift from the image they
started from. Run `scripts/claude-docker update` to rebuild with the current
release.

The TUI can list and attach to Antigravity services; usage columns show `--`.
Claude-specific usage aggregation and `scripts/claude-docker usage` remain
Claude-only.

### Antigravity verification coverage

The Antigravity runtime is exercised by CI rather than resting on a one-time
manual check. What each layer proves:

| Step | Covered by | Needs a key or a terminal |
|------|------------|---------------------------|
| `generate-compose` emits a valid agy compose file | `compose-validate (agy)` job | no |
| `claude-docker up` brings `agy-a` and `agy-b` to a stable running state | `Antigravity up/down smoke` job | no |
| each of two containers reads its login from its own state directory on the host, and neither sees the other's | login step of the smoke job | no |
| `claude-docker agy` resolves to `exec agy-a agy` | `tests/test_agent_attach_argv.sh` | no |
| the resolved binary runs inside the container | `agy --version` step of the smoke job | no |
| the TUI discovers accounts under `~/.agy-state/account-*` | Go tests in `tui/internal/account` | no |
| the TUI dashboard renders those accounts on screen | Go tests in `tui/internal/ui/dashboard` | no |
| an authenticated `agy -p` round-trip inside the container | key-gated CI check | yes, a `GEMINI_API_KEY` repository secret |

The key-gated check is inert until the repository owner configures a
`GEMINI_API_KEY` secret; without it the job emits a notice and passes, so a
green run is not by itself evidence that authenticated access works. No CI step
performs an account login either: the login step shows where the CLI reads a
login from, using a file that is not a token, and not that Google accepts one.

## Adding a runtime

The runtime registry centralizes service names, paths, environment variables,
and TUI behavior, but it is **not** a package manager. A registry entry and a
bootstrap module alone do not install a new executable in the image. Add a
runtime with this checklist:

1. **Add a complete registry entry.** Append an object under `runtimes` in
   `tui/internal/config/runtimes.json`, keyed by the runtime name, and populate
   every field used by the existing entries. Go, bash, PowerShell, and the
   container entrypoint all read this file.

   | Field group | Used for |
   |-------------|----------|
   | `binary`, `displayName`, `servicePrefix` | CLI dispatch, labels, and Compose service names |
   | `stateDir`, `containerHome`, `hostConfigMount`, `containerConfigMount` | Per-account state and host-config mounts |
   | `configDirEnv`, `configDirEnvValue`, `configSourceEnv` | Runtime-specific configuration discovery. Leave `configDirEnv` and `configDirEnvValue` empty for a CLI that has no such variable; the generators then emit no line for it |
   | `apiKeyVarPrefix`, `sdkApiKeyVar` | Per-account API-key mapping |
   | `buildArg` | Build argument emitted by the Compose generators; the Dockerfile must also declare and use it, either to select the version or, when the installer cannot select one, only to verify it |
   | `bootstrapModule` | Module sourced by `entrypoint.sh` |
   | `skipPermissionsFlag`, `extraRunArgs`, `supportsUsage`, `mountsAgentsSkills` | CLI and TUI capabilities |
   | `authStatusArgs`, `loginArgs` | Arguments the installers pass to the binary to check the login (`auth status`, `login --status`), and the login command they print for each account (`auth login`, `login --no-browser`) |
   | `credentialFiles`, `oauthCredentialFile` | Permission hardening and authentication detection |

   `installMethod` is descriptive metadata today; no code dynamically installs
   a package from this value.

2. **Install the runtime in `Dockerfile`.** Add the package or native installer
   that provides the registry's `binary`. If the runtime supports a version
   pin, declare and consume the same argument named by `buildArg`. If its
   installer always installs the current release, compare the argument with the
   installed version and fail the build on a mismatch, as `AGY_CLI_VERSION` does.

3. **Add a bootstrap module.** Create `scripts/lib/bootstrap-<runtime>.sh`
   matching `bootstrapModule`. It must expose `runtime_bootstrap`; shared
   copy/link helpers live in `scripts/lib/bootstrap-common.sh`.

4. **Audit installer and authentication assumptions.** Registry-driven service
   naming, Compose generation, state creation, removal, and cleanup work
   automatically. The installers still include Claude-specific version/config
   prompts; add explicit handling when the new CLI uses a different contract.
   They verify authentication with `<binary>`, the registry's `extraRunArgs`,
   then `authStatusArgs`, so set that field to the command that reports the
   login. After an OAuth install they print the login command for the accounts
   in the same form, with `loginArgs` last. Choose the form of the login that
   needs no browser inside the container.

5. **Add verification and documentation.** At minimum, add a Compose fixture,
   bash/PowerShell generator-equivalence coverage, attach-argv coverage, and Go
   tests for runtime parsing, account discovery, and dashboard rendering. Add
   a keyless smoke test and a separate key-gated check when authenticated
   behavior cannot be exercised without a secret.
