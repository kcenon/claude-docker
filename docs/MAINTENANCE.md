# Maintenance

What the image installs and pins, and how to move its base image.

## Bumping the Base Image

The `Dockerfile` pins **`node:26.15.1-slim` and its content digest**, so the
base layers stay fixed when the upstream tag moves. A digest-qualified reference
selects that content; it does not require the tag to keep pointing to it.

Inside the image, **Claude Code is installed via Anthropic's official native
installer** (`https://claude.ai/install.sh`). The downloaded script is checked
against `CLAUDE_INSTALLER_SHA256` before execution. It places `claude` at
`/home/node/.local/bin/claude`. Optional build arguments `CLAUDE_CODE_VERSION`,
`CODEX_CLI_VERSION`, and `GEMINI_CLI_VERSION` select individual CLI versions;
empty values follow current releases. The installer checksum is a separate
build argument from the Claude Code version.

The complete image is **not byte-for-byte reproducible**: APT packages
(including GitHub CLI), unversioned npm tools (`ccstatusline` and
`claude-limitline`), and CLI versions left unset can change between builds.
Selecting a CLI version does not pin those other dependencies.

To bump the Node base:

1. Check the current `FROM` tag, then check
   <https://hub.docker.com/_/node/tags?name=slim> for a newer release in that
   major version (currently 26.x)
2. Capture the digest on a trusted host (**required**, not optional):
   ```bash
   docker pull node:<new-version>-slim
   docker inspect --format='{{index .RepoDigests 0}}' node:<new-version>-slim
   ```
3. Update the `FROM` line in `Dockerfile` — **both** the tag and the
   `@sha256:` suffix must be updated together. Synchronize the version
   references in its comments, this page and the README status line at the
   same time
4. Update `VERSION` at the repo root to today's date
   (e.g. `2026.04.17`). For another image on the same day append an increasing
   revision (`2026.04.17.1`, then `.2`); never reuse a published image tag.
   Both `scripts/generate-compose.sh`/`.ps1` and
   `scripts/install.sh`/`.ps1` read this file, so regenerating compose
   or running `install` picks up the new default automatically. Do not
   hand-edit the generated `docker-compose.yml` — its header forbids it.
   The committed compose files embed the tag as their default, so the bump
   must carry a regeneration from a clean checkout or worktree with no `.env`
   (`scripts/generate-compose.sh`) in the same change or the
   `Compose files are current` job fails. Do not delete a working installation's
   `.env` just to produce the repository defaults. Update the README status
   line in the same change: `scripts/readme_lint.py` fails until README links
   the new `VERSION` value and names the new base image tag.
5. Rebuild everything from scratch: `docker compose build --no-cache`
6. Check the build log for the `[build] GitHub CLI keyring fingerprint:` line
   and confirm it matches prior builds (unexpected changes may indicate an
   upstream keyring swap)

### Completing a Dependabot Base Image PR

Dependabot version updates target `develop`. A Docker update normally changes
only the `FROM` tag and digest. `Synchronize Node image PRs` runs hourly and can
also be dispatched manually. It verifies the proposed slim/trixie digests,
adds the version, documentation and Compose synchronization commit, and dispatches
CI, documentation and isolation checks on the resulting PR head. The image-version
and documentation checks still apply to dependency updates.
The workflow takes scripts and generators from trusted repository branches;
it never checks out or executes PR code with its write token. It accepts only
same-major, non-downgrade FROM-only changes by Dependabot in this repository.
PRs with additional manual changes are left for maintainers to complete.
The schedule becomes active when the workflow reaches the default branch.
Security updates target `main`; follow the same checks there, then the
`main` to `develop` synchronization rule in [CONTRIBUTING.md](../CONTRIBUTING.md).

1. **Verify the proposed digest independently.** Read the tag and digest from
   the PR's `FROM` line, then query Docker Hub from a trusted host:

   ```sh
   candidate_node='<version-from-PR>'
   curl -fsS "https://hub.docker.com/v2/repositories/library/node/tags/${candidate_node}-slim" | jq -r .digest
   curl -fsS "https://hub.docker.com/v2/repositories/library/node/tags/${candidate_node}-trixie-slim" | jq -r .digest
   ```

   Both results must equal the PR's digest to retain README's Debian trixie
   description. An authenticated registry manifest HEAD request and its
   `docker-content-digest` header are an alternative; request the multi-platform
   index rather than comparing a single-platform child manifest. If a tag has
   moved, investigate the exact proposed digest instead of silently substituting
   another image. Resolve any distribution change before updating the prose.

2. **Check the automatic synchronization, or complete it manually.** In a clean
   worktree with the base branch's Dockerfile still present, run:

   ```sh
   python3 scripts/sync-image-inputs.py --image 'node:<version>-slim@sha256:<verified-digest>'
   ```

   The command verifies both registry tags again, allocates a new image version,
   synchronizes the following files and regenerates Compose without reading the
   local `.env` or exported generator inputs:

   | File | Synchronization |
   |---|---|
   | `VERSION` | Today's date, with a daily revision when needed. |
   | `Dockerfile` | The `Base:` and `digest-pinned` comments name the new tag. |
   | `docs/MAINTENANCE.md` | The current base declaration at the top names the new tag. |
   | `README.md` | The status line names both the new VERSION and base image. |
   | `docker-compose*.yml` | Regenerate using `bash scripts/generate-compose.sh` without a `.env` present. |

   A `VERSION` dated one day ahead of the clock that runs the command (UTC for
   the scheduled workflow) keeps its day and gets the next revision, so a bump
   made east of UTC does not block the workflow. A later date is refused.

   Keep any installation's `.env` intact. With unchanged generator defaults,
   only image-tag defaults in `docker-compose.yml` should change; inspect any
   other generated difference. Updating an existing PR's planned
   image must still leave VERSION changed relative to its base.

   A maintainer commit stops Dependabot from automatically rebasing that PR.
   Maintain its branch explicitly and retain the bot's original update.
   Run README/docs lint, docs contracts, Compose freshness and the applicable
   image checks; wait for the PR's CI to pass.

3. **Compare the build's keyring fingerprints.** Open the CI job named
   `Isolated mode: real containers` and find the
   `[build] GitHub CLI keyring fingerprint:` output. Compare the full key list
   and validity dates with a previous trusted build. Investigate unexpected
   additions, removals or expiry changes against the upstream key publication;
   a historical fingerprint alone is not a permanent allowlist. Record the
   compared run IDs and result in the PR.

4. **Squash with the dependency update subject.** After the checks and review,
   use `build(deps): bump node from <old>-slim to <new>-slim (#N)`. Include the
   synchronization and digest/keyring verification in the squash body.

Decision for #421: current Node base references are enforced by
`tests/test_docs_contracts.sh`. It compares concrete tags in Dockerfile comments
and this page's visible prose with `FROM`, asserts that the expected references
exist, and ignores fenced historical examples. Its behavior tests deliberately
introduce stale tags. The first actual Dependabot Docker update on `develop`
provides the live check of the automatic synchronization and dispatch path.

## Claude Installer Checksum

The image build stops when `https://claude.ai/install.sh` no longer matches
`CLAUDE_INSTALLER_SHA256`. That refusal is intended, but nobody sees it until
someone builds. The `Claude installer checksum` workflow therefore compares the
published script with the `Dockerfile` of `main` and of `develop` once a day,
without running it, and can also be dispatched manually. The schedule becomes
active when the workflow reaches the default branch. A failed run is the
notification; it changes nothing in the repository.

`scripts/check-installer-checksum.py` runs the same check locally (it needs
`curl`). Its exit status tells the two kinds of failure apart:

| Status | Meaning | Action |
|---|---|---|
| 0 | The checksum matches. | None. |
| 1 | The published script changed; image builds fail. | Update the checksum as described below. |
| 2 | The check could not be made: the download failed or the `Dockerfile` could not be parsed. | Read the message and rerun. This says nothing about the checksum. |

To update the checksum:

1. Download the script without running it, and record its checksum:
   ```bash
   curl -fsSL https://claude.ai/install.sh -o claude-install.sh
   sha256sum claude-install.sh   # macOS: shasum -a 256 claude-install.sh
   ```
2. Review the content of that file. The checksum only proves that a build runs
   the script that was reviewed, so copying the new value without reading the
   script removes the protection. Check where it downloads from, how it
   verifies the binary, and what it writes outside the home directory.
3. Set `ARG CLAUDE_INSTALLER_SHA256` in `Dockerfile` to the checksum of the
   reviewed file.
4. Bump `VERSION`, regenerate the compose files and update the README status
   line, as in step 4 of [Bumping the Base Image](#bumping-the-base-image). The
   `Dockerfile` is an image input, so without a new tag existing installations
   keep their old image.
5. Run `python3 scripts/check-installer-checksum.py` and build the image.
   `main` stays broken until the change is released there; the workflow keeps
   failing for that branch until then.
