#!/usr/bin/env bash
#
# MIT License
#
# Copyright (c) 2026 Roberto Leinardi
#
# Permission is hereby granted, free of charge, to any person obtaining a copy
# of this software and associated documentation files (the "Software"), to deal
# in the Software without restriction, including without limitation the rights
# to use, copy, modify, merge, publish, distribute, sublicense, and/or sell
# copies of the Software, and to permit persons to whom the Software is
# furnished to do so, subject to the following conditions:
#
# The above copyright notice and this permission notice shall be included in all
# copies or substantial portions of the Software.
#
# THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR
# IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY,
# FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE
# AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER
# LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM,
# OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN THE
# SOFTWARE.
#
# Shared helpers for the image tests: a scratch secrets directory, a throwaway SSH client key,
# GitHub App key and GPG signing key, and a container started the way the harness and the
# harness runs it (all capabilities dropped, no-new-privileges, /tmp as an exec tmpfs, secrets
# bind-mounted as files). Sourced, not run.

# shellcheck disable=SC2034 # the variables are for the scripts that source this file
REPO_ROOT="$(git rev-parse --show-toplevel)"
IMAGE="${HERDQUAY_IMAGE:-herdquay:local}"
TEST_ID="hq-test-$$"
SCRATCH="$(mktemp -d "${TMPDIR:-/tmp}/herdquay-test.XXXXXX")"
CLIENT_KEY="${SCRATCH}/client_ed25519"
KNOWN_HOSTS="${SCRATCH}/known_hosts"
# The throwaway App key's public half, for the stub GitHub API (tests/github-stub.py).
APP_PUBLIC_KEY="${SCRATCH}/github_app_key.pub.pem"
APP_ID=12345
# Where the smoke test's stub API listens inside the container; elsewhere nothing does, so the
# entrypoint's App bot lookup fails fast instead of reaching the real GitHub.
STUB_API_URL="http://127.0.0.1:18080"
# The throwaway signing key's keyring on this side, kept for the renewal check, and its identity.
SIGNING_GNUPG="${SCRATCH}/gnupg"
SIGNING_UID="HerdQuay Test <test@example.invalid>"
export HERDQUAY_SECRETS_DIR="${SCRATCH}/secrets"

containers=()
volumes=()

cleanup() {
	local name
	[[ -z ${CLIENT_LOOP:-} ]] || stop_client_loop
	for name in "${containers[@]}"; do docker rm -f "${name}" >/dev/null 2>&1 || true; done
	for name in "${volumes[@]}"; do docker volume rm -f "${name}" >/dev/null 2>&1 || true; done
	[[ -n ${SSH_AGENT_PID:-} ]] && kill "${SSH_AGENT_PID}" 2>/dev/null
	[[ -d ${SIGNING_GNUPG} ]] && GNUPGHOME="${SIGNING_GNUPG}" gpgconf --kill all 2>/dev/null
	rm -rf "${SCRATCH}"
}
trap cleanup EXIT

pass() { printf '  ok    %s\n' "$*"; }
die() {
	printf '  FAIL  %s\n' "$*" >&2
	exit 1
}

# Real key files, provisioned with the same ACL script the harness uses. The App key is a throwaway
# RSA key: only the stub API trusts it. The signing key is a throwaway passphrase-less GPG key,
# SIGNING_FINGERPRINT.
make_secrets() {
	ssh-keygen -q -t ed25519 -N '' -C herdquay-test-client -f "${CLIENT_KEY}"
	openssl genpkey -quiet -algorithm RSA -pkeyopt rsa_keygen_bits:2048 -out "${SCRATCH}/github_app_key"
	openssl pkey -in "${SCRATCH}/github_app_key" -pubout -out "${APP_PUBLIC_KEY}"
	chmod 0644 "${APP_PUBLIC_KEY}"
	install -d -m 0700 "${SIGNING_GNUPG}"
	GNUPGHOME="${SIGNING_GNUPG}" gpg --batch --quiet --passphrase '' \
		--quick-gen-key "${SIGNING_UID}" ed25519 sign 1y 2>/dev/null
	SIGNING_FINGERPRINT="$(GNUPGHOME="${SIGNING_GNUPG}" gpg --batch --with-colons --list-secret-keys 2>/dev/null |
		awk -F: '$1 == "fpr" { print $10; exit }')"
	GNUPGHOME="${SIGNING_GNUPG}" gpg --batch --armor --export-secret-keys >"${SCRATCH}/git_signing_key"
	"${REPO_ROOT}/scripts/local-secrets.sh" --authorized-keys "${CLIENT_KEY}.pub" \
		--github-app-key "${SCRATCH}/github_app_key" --git-signing-key "${SCRATCH}/git_signing_key" >/dev/null
	rm -f "${SCRATCH}/github_app_key" "${SCRATCH}/git_signing_key"
}

# start_container <name> <home-volume> [docker run options...] [-- command...]: prints nothing,
# records the name. A command after -- replaces the image's default arguments.
start_container() {
	local name="$1" volume="$2"
	local -a options=() arguments=()
	shift 2
	while [[ $# -gt 0 ]]; do
		if [[ $1 == -- ]]; then
			shift
			arguments=("$@")
			break
		fi
		options+=("$1")
		shift
	done
	containers+=("${name}")
	volumes+=("${volume}")
	docker run -d --name "${name}" \
		--cap-drop ALL --security-opt no-new-privileges:true \
		--tmpfs /tmp:rw,exec,nosuid,nodev,mode=1777 \
		-p 127.0.0.1::2222 \
		-v "${volume}:/home/herdquay" \
		-v "${HERDQUAY_SECRETS_DIR}/authorized_keys:/run/secrets/authorized_keys:ro" \
		-v "${HERDQUAY_SECRETS_DIR}/github_app_key:/run/secrets/github_app_key:ro" \
		-e HERDQUAY_GITHUB_APP_ID="${APP_ID}" \
		-e HERDQUAY_GITHUB_API_URL="${STUB_API_URL}" \
		-e HERDQUAY_GITHUB_GIT_URL="${STUB_API_URL}" \
		-e HERDQUAY_STOP_TIMEOUT="${HERDQUAY_STOP_TIMEOUT:-5}" \
		-e HERDQUAY_CLAUDE_INSTALL="${HERDQUAY_CLAUDE_INSTALL:-1}" \
		-e HERDQUAY_RUST_INSTALL="${HERDQUAY_RUST_INSTALL:-1}" \
		"${options[@]}" "${IMAGE}" "${arguments[@]}" >/dev/null
}

wait_healthy() {
	local name="$1" i status
	# Long enough for the first start's Claude Code download.
	for ((i = 0; i < 180; i++)); do
		status="$(docker inspect -f '{{.State.Health.Status}}' "${name}" 2>/dev/null || echo gone)"
		[[ ${status} == healthy ]] && return 0
		[[ ${status} == gone ]] && break
		sleep 1
	done
	docker logs "${name}" 2>&1 | tail -n 20 >&2
	die "${name} did not become healthy (${status})"
}

# wait_log <name> <regex> <seconds>: waits for a line matching <regex> in the container's log.
wait_log() {
	local name="$1" pattern="$2" seconds="$3" i
	for ((i = 0; i < seconds; i++)); do
		grep -q -- "${pattern}" <<<"$(docker logs "${name}" 2>&1)" && return 0
		sleep 1
	done
	docker logs "${name}" 2>&1 | tail -n 20 >&2
	die "${name}: no '${pattern}' in the log after ${seconds}s"
}

ssh_port() {
	docker port "$1" 2222/tcp | head -n 1 | sed 's/.*://'
}

# in_ssh <name> <command> [ssh options...]: runs a command over SSH as the container's user.
in_ssh() {
	local name="$1" command="$2"
	shift 2
	ssh -T -i "${CLIENT_KEY}" -o IdentitiesOnly=yes -o BatchMode=yes -o LogLevel=ERROR \
		-o UserKnownHostsFile="${KNOWN_HOSTS}" -o StrictHostKeyChecking=accept-new \
		-p "$(ssh_port "${name}")" "$@" herdquay@127.0.0.1 "${command}"
}

# herdr-core, the stand-in agent that reports how to resume it (tests/osc7577-stub.sh), and the
# versions of a newer and an older core: the image's binary with its version string patched, which
# keeps its length.
CORE_ROOT=/home/herdquay/.local/state/herdr-core/default
CORE_VERSION="$(sed -n 's/^ARG HERDR_CORE_VERSION=//p' "${REPO_ROOT}/Dockerfile")"
CORE_STUB=/opt/herdquay-test/osc7577-stub.sh
CORE_STUB_MOUNT="${REPO_ROOT}/tests/osc7577-stub.sh:${CORE_STUB}:ro"
NEWER_CORE_VERSION="9${CORE_VERSION:1}"
OLDER_CORE_VERSION="$(awk -F '' '{ for (i = 1; i <= NF; i++) if ($i ~ /[1-9]/) { $i = $i - 1; break } } 1' OFS='' <<<"${CORE_VERSION}")"

# on_volume <volume> <script>: the script on a home volume, with no entrypoint.
on_volume() {
	docker run --rm --entrypoint bash -v "$1:/home/herdquay" "${IMAGE}" -c "$2"
}

# install_core <volume> <version>: puts the image's core, reporting <version>, into ~/.local/bin the
# way `hc machine update` does.
install_core() {
	on_volume "$1" "mkdir -p ~/.local/bin && LC_ALL=C sed 's/${CORE_VERSION//./\\.}/$2/g' /usr/local/bin/herdr-core >~/.local/bin/.herdr-core.new &&
		chmod 0755 ~/.local/bin/.herdr-core.new && mv -f ~/.local/bin/.herdr-core.new ~/.local/bin/herdr-core"
}

# serves <name>: one "<pid> <parent pid> <executable>" line per running herdr-core serve.
serves() {
	docker exec "$1" bash -c 'for pid in $(pgrep -f "herdr-core serve$"); do
		printf "%s %s %s\n" "${pid}" "$(ps -o ppid= -p "${pid}" | tr -d " ")" "$(readlink "/proc/${pid}/exe")"
	done'
}

entrypoint_pid() {
	docker exec "$1" pgrep -f '^bash /usr/local/bin/herdquay-entrypoint'
}

# wait_core <name> [old pid]: waits until a core other than [old pid] answers an SSH client.
wait_core() {
	local name="$1" old="${2:-}" i pid
	for ((i = 0; i < 100; i++)); do
		pid="$(in_ssh "${name}" 'timeout 20 hc server status --json 2>/dev/null' 2>/dev/null | jq -r '.pid // empty' 2>/dev/null)" || pid=""
		[[ -n ${pid} && ${pid} != "${old}" ]] && return 0
		sleep 0.2
	done
	docker logs "${name}" 2>&1 | tail -n 20 >&2
	die "${name}: no herdr-core answers"
}

# assert_managed <name>: one core, the entrypoint's child, and none ever started by a client or a
# holder: those write core.log.
assert_managed() {
	local out
	out="$(serves "$1")"
	[[ -n ${out} && $(wc -l <<<"${out}") == 1 && $(cut -d' ' -f2 <<<"${out}") == "$(entrypoint_pid "$1")" ]] ||
		die "$1: the herdr-core is not one child of the entrypoint: ${out:-none}"
	docker exec "$1" test ! -e "${CORE_ROOT}/core.log" ||
		die "$1: a client or holder started a herdr-core: $(docker exec "$1" cat "${CORE_ROOT}/core.log")"
}

# keeper_pid <name>: the pid of the program in the kept terminal named keeper.
keeper_pid() {
	in_ssh "$1" 'timeout 20 hc get keeper --json' | jq -r '.pid // empty'
}

# client_loop <name>: an SSH client connecting to core again and again in the background, as a
# reconnecting desktop app does, also before the container exists. Sets CLIENT_LOOP to its pid.
client_loop() {
	(while :; do in_ssh "$1" 'timeout 20 herdr-core connect </dev/null' >/dev/null 2>&1 || sleep 0.1; done) &
	CLIENT_LOOP=$!
}

stop_client_loop() {
	kill "${CLIENT_LOOP}" 2>/dev/null || true
	wait "${CLIENT_LOOP}" 2>/dev/null || true
	CLIENT_LOOP=
}

# in_login <name> <script>: the script on the stdin of an SSH session with no command, so sshd
# starts the user's login shell, non-interactive.
in_login() {
	in_ssh "$1" "" <<<"$2"
}

# in_tty <name> <script>: the script typed into an interactive login shell on a PTY, as a plain
# `ssh host` gets one. The output has the PTY's echo of the input and the prompts too: match lines
# only the script's commands print. Carriage returns and the terminal's escape sequences (OSC, such
# as Ubuntu's shell integration marks, and CSI) are dropped.
in_tty() {
	printf '%s\nexit\n' "$2" | in_ssh "$1" "" -tt |
		LC_ALL=C sed -E $'s/\e\\][^\a\e]*(\a|\e\\\\)//g; s/\e\\[[0-9;?]*[@-~]//g; s/\r//g'
}
