# HerdQuay

A persistent, remotely accessible AI coding environment for a homelab: one container that runs a
[Herdr](https://herdr.dev) server and the core the Herdr desktop app connects to, [Claude Code](https://code.claude.com),
[opencode](https://opencode.ai), an unprivileged SSH server, Git, the GitHub CLI and the
toolchains of typical Go, Node, Python, Rust, OpenTofu and GNOME extension projects.

- **Desktop (Linux, macOS):** the local Herdr client attaches to the container's Herdr server over
  SSH, with the full interactive Claude Code terminal UI; the Herdr desktop app connects to its
  `herdr-core` the same way.
- **Mobile:** Claude Code [Remote Control](https://code.claude.com/docs/en/remote-control)
  continues the same live conversations from the Claude app or a browser.
- **Persistence:** closing the desktop client leaves every session running. The home directory,
  Claude's login and history, Herdr's state, the SSH host key and the workspace live on volumes,
  so they survive the container being recreated.

## Status

The image works and is tested locally: desktop attach over SSH, Remote Control from the phone,
sessions that survive a client disconnect and resume after a container restart with no client
attached, and the toolchains of typical Go, Node, Python, Rust, OpenTofu and GNOME extension
projects. Images are published to `ghcr.io/leinardi/herdquay` by the
[release workflow](docs/release.md)
([deployment](docs/deployment.md) lists what a deployment must provide).

## Quick start (local)

```bash
make local-secrets       # authorizes your ~/.ssh public key
make compose-up          # builds and starts it; SSH on 127.0.0.1:2222
make image-test          # smoke, herdr-core and supervision tests
```

Then connect with Herdr and log in to Claude: [docs/operations.md](docs/operations.md). For
GitHub, set up a GitHub App ([GitHub App](docs/operations.md#github-app)).

## Documentation

- [Operations](docs/operations.md): interface, the GitHub App, commit signing, first connection,
  the Herdr desktop app (herdr-core), restarts, `herdquay doctor`, upgrades, recovery.
- [Security model](docs/security.md): boundaries, secrets, accepted risks, supply chain.
- [Development environment](docs/dev-environment.md): the toolchains, what does not run
  inside.
- [Updating](docs/updating.md): every pin, how to bump it.
- [Release](docs/release.md): versioning, the published image, verifying it, recovering a failed
  release.
- [Docker access](docs/docker-diagnostics.md): no Docker API by default, and the optional
  dedicated rootless daemon.
- [Deployment](docs/deployment.md): what any deployment must provide.
- [Comparison with rozsival/devbox](docs/devbox-comparison.md).

## Design principles

- An Ubuntu 26.04 LTS base (`ubuntu:26.04`), pinned by digest so CI and the release build on the
  same base, with Dependabot moving the digest to each security rebuild of the official image: the
  owner's desktop release, close to GitHub's Ubuntu runners.
- No root at runtime: SSH, Herdr and Claude run as one unprivileged user, UID:GID 568:568.
- Nothing secret in the image or in Git: the GitHub App's private key arrives as a secret file at
  run time, and Git and `gh` use short-lived installation tokens minted from it, over HTTPS only.
- No Docker socket and no access to the host's Docker daemon; a daemon only as an opt-in dedicated
  rootless one, which `herdquay doctor` checks. No published web port.
- Every downloaded tool pinned and verified against its upstream checksum or signature.

## Development

```bash
make pre-commit-install  # installs the pre-commit and commit-msg hooks
make check               # every hook over every file, the same run as CI's pre-commit-all
make help                # lists every target
```

The hooks cover the Dockerfile ([droast](https://github.com/immanuwell/dockerfile-roast), built by
pre-commit with `cargo`, and running a local `shellcheck`), the Compose harness (dclint), shell
(shellcheck), the workflows (actionlint), YAML, Markdown, the Makefile and the MIT license headers.
See [CONTRIBUTING.md](CONTRIBUTING.md) to get started, and [AGENTS.md](AGENTS.md) for the
conventions and the validation matrix.

## Credits

The SSH and Herdr setup and the GitHub App credential helper follow ideas from
[rozsival/devbox](https://github.com/rozsival/devbox) (MIT). Any file adapted from it says so in
its header.

## License

[MIT](LICENSE)
