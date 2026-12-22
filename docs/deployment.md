# Deployment

What any deployment of the image (Docker Swarm, Compose, another orchestrator) must provide. The
local harness, `compose.yaml`, is a working reference for all of it except the orchestrator's
own secret handling.

## Service

- The image `ghcr.io/leinardi/herdquay:<version>`, public, so no registry login is needed. Pin a
  version (or its digest), not `:latest`, and verify it as [release.md](release.md) shows.
- One replica: the home volume holds a single Herdr server's state. An update stops the old
  container before it starts the new one (Swarm's `update_config.order: stop-first`, its default):
  two containers on one home volume would overwrite each other's herdr-core setup records.
- A restart policy that restarts the container when it exits non-zero: the entrypoint exits 1
  when sshd or the Herdr server dies, and 0 on a requested stop. herdr-core dying never stops it:
  the entrypoint starts core again.
- A stop grace period above `HERDQUAY_STOP_TIMEOUT` (15 s by default), for example 30 s, so the
  entrypoint stops both children and Herdr saves its session before the runtime's SIGKILL.
- `cap_drop: ALL`, no `privileged`, no added capabilities, no host network or PID namespace, no
  Docker socket. Keep the image's user, 568:568 (`HERDQUAY_UID`/`HERDQUAY_GID` at build time).
  Add `no-new-privileges` where the orchestrator supports it; Docker Swarm ignores `security_opt`,
  which the image allows for by carrying no setuid, setgid or file-capability binary.
- `/tmp` must allow **`exec`**: Go tests, Playwright and pre-commit run binaries from it. With plain
  Docker or Compose, mount it as a tmpfs with `exec` (`nosuid,nodev` kept; Docker mounts a tmpfs
  `noexec` by default). Docker Swarm ignores a service's `tmpfs` and mounts a `tmpfs` volume
  `noexec`, so there leave `/tmp` unmounted, on the container's writable layer. With
  `HERDQUAY_WORKSPACE_TMP=1` the temp dir is `~/workspace/.tmp` instead, so the workspace volume
  must allow `exec` too; it is emptied at every start, and can stay out of snapshots and backups
  where the storage allows it. Keep the default `/dev/shm`: the token cache and the signing keyring
  live there.
- The image has a `HEALTHCHECK` (sshd listening on 2222, the Herdr server answering), with a
  6-minute start period that covers the first start's Claude Code download, and logs to
  stdout/stderr.

## Persistence

| Mount | Content |
| --- | --- |
| `/home/herdquay` | Claude Code itself (`~/.local/share/claude/`, installed at first start), its login and history (`~/.claude/`, `~/.claude.json`), opencode logins (`~/.local/share/opencode/`), Herdr state (`~/.config/herdr/`), the SSH host key (`~/.ssh/host/`), Git config, toolchain caches (`~/go`, `~/.cache`, `~/.npm`, Playwright browsers) |
| `/home/herdquay/workspace` | the repositories: a volume of its own, so it can have its own snapshot or backup policy |

herdr-core's state is in the home volume too (`~/.local/state/herdr-core/`). Mount no
`/etc/machine-id` into the container: core forgets its terminals, and paired desktop apps refuse
it, when the machine ID changes ([operations.md](operations.md#the-managed-core)).

Both owned by 568:568. The home volume holds credentials (Claude, opencode, the host key): keep it
private and back it up only to trusted targets.

## Secrets

| Secret file | Required | Content |
| --- | --- | --- |
| `/run/secrets/authorized_keys` | yes | the public keys allowed to log in; the container refuses to start without it |
| `/run/secrets/github_app_key` | no | the GitHub App's private key, for Git and `gh` over HTTPS ([operations.md](operations.md#github-app) sets the App up, [security.md](security.md) explains the trade-offs) |
| `/run/secrets/git_signing_key` | no | an armored GPG secret key without a passphrase, to sign commits as `HERDQUAY_GIT_NAME` / `HERDQUAY_GIT_EMAIL` ([operations.md](operations.md#commit-signing)) |

Each readable by UID 568 only (in Swarm: `uid: "568"`, `gid: "568"`, `mode: 0400`). Prefer
creating the GitHub ones by hand on the host (`docker secret create … -` from stdin) over keeping
them in a deployment repository. Rotation: a new secret name, update the reference, redeploy,
delete the old one.

Environment: `HERDQUAY_GITHUB_APP_ID`, required with the App key; `HERDQUAY_GIT_NAME` and
`HERDQUAY_GIT_EMAIL`, both or neither, for the commit identity (default: the App's bot). Never pass
a credential as an environment variable: `docker inspect` shows them.

## Network

- Publish **only port 2222** (SSH), and only to the networks the desktop and phone-side admin
  clients connect from. HerdQuay needs no inbound HTTP and should have no reverse-proxy route or
  internet exposure.
- Outbound HTTPS is required: Anthropic (Claude Code's download at first start, Claude, Remote
  Control), GitHub (HTTPS only: `github.com`, `api.github.com`; no SSH), the Go module proxy, npm,
  PyPI, nodejs.org, Playwright's CDN, and the providers opencode is logged in to.
- No Docker API by default. Optionally a dedicated rootless daemon, HerdQuay's alone, with the
  socket, same-path workspace and UID 568 that [docker-diagnostics.md](docker-diagnostics.md#3-a-dedicated-rootless-daemon)
  lists; `herdquay doctor` must report it as rootless. Set in the container's environment
  `DOCKER_HOST` (and for TCP, `DOCKER_TLS_VERIFY` and `DOCKER_CERT_PATH`), `HERDQUAY_DOCKER_HOSTNAME`
  (the daemon's name, where published ports answer), `TESTCONTAINERS_DOCKER_SOCKET_OVERRIDE` (the
  socket's path inside the daemon's container) and, to bind-mount temp directories,
  `HERDQUAY_WORKSPACE_TMP=1`: Herdr panes inherit them, and the entrypoint passes them on to SSH
  sessions.

## Acceptance after deployment

1. `ssh` works from the allowed networks, with the host key fingerprint logged at first start,
   and is refused from anywhere else.
2. `herdquay doctor --network` passes (an App installation token, a repository listed with `gh`,
   `git ls-remote` over HTTPS).
3. Herdr on the desktop attaches; a Claude conversation shows on the phone; detach, still there.
4. Restart the container: the conversation resumes on the phone with no desktop attached, and
   `herdquay doctor` reports every session resumed.
5. From the Herdr desktop app, `hc machine add <ssh alias> --name herdquay` works, and a kept
   terminal survives closing the app and a container restart; with an OSC 7577 reporter in the
   dotfiles, its program comes back. `herdquay doctor` reports herdr-core running and its resume
   check ([operations.md](operations.md#the-herdr-desktop-app-herdr-core)).
