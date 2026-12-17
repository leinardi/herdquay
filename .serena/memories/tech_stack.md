# Tech stack

- Bash scripts everywhere (container/bin, scripts, tests); one Python stdlib-only test stub (`tests/github-stub.py`, uses `openssl` subprocess for RS256 verify).
- Docker/Buildx, Docker Compose (local harness only), tini as PID 1.
- Make with shared snippets from `leinardi/make-common@v1` fetched into `.mk/` (`help.mk`, `pre-commit.mk`, `password.mk`, `.mk-common-version`, `scripts/bootstrap-mk-common.sh`: vendored, never hand-edit). Project targets only in local `.mk/*.mk` listed in `MK_LOCAL_FILES`.
- pre-commit hooks: checkmake, actionlint, markdownlint-cli2, shellcheck, prettier (YAML), yamllint, dclint, droast (Dockerfile Roast, built from source: needs `cargo`), license-header check (make-common's hook, `.license-headers.conf`). ShellCheck must be on PATH at the shellcheck-py rev's release (CI: gh-composite-actions `setup-shellcheck`).
- Base `ubuntu:26.04` pinned by digest in one literal `FROM … AS base` (Dependabot docker moves it). Pins and bump procedure: `docs/updating.md`; `make check-updates` reports newer releases.
- In-image tools used by scripts: curl, jq, openssl, gnupg, flock (util-linux), python3.
