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
# The herdr-core test of a built image: the entrypoint is the only one that starts core, also while
# SSH clients keep connecting; core's terminals get the container's environment, after a crash and a
# restart too, and never the one a previous container left; a newer core installed into the home
# volume runs and an older or broken one is removed; HERDQUAY_CORE=0 keeps core off; the managed
# state root holds against the container's XDG and HC variables.
#
# Usage: tests/core.sh   (HERDQUAY_IMAGE selects the image, default herdquay:local)

set -euo pipefail
# shellcheck source=tests/lib.sh
source "$(dirname "$0")/lib.sh"

export HERDQUAY_STOP_TIMEOUT=5
# Every case starts on a fresh home volume: the smoke test covers the Claude Code install.
export HERDQUAY_CLAUDE_INSTALL=0
export HERDQUAY_RUST_INSTALL=0
WS_TMP=/home/herdquay/workspace/.tmp

# start_core <name> <home-volume> [docker run options...]: a container with the stand-in agent.
start_core() {
	local name="$1" volume="$2"
	shift 2
	start_container "${name}" "${volume}" -v "${CORE_STUB_MOUNT}" \
		-e HERDQUAY_AGENT_VERIFY_DELAY="${HERDQUAY_AGENT_VERIFY_DELAY:-15}" "$@"
}

# doctor <name> [assignments]: herdquay doctor over SSH, whatever its exit status.
doctor() {
	in_ssh "$1" "${2:-} herdquay doctor || true"
}

# core_status <name> [seconds]: "<result> <reason>" of core-status.json once its check has ended.
core_status() {
	local i out
	for ((i = 0; i < ${2:-60}; i++)); do
		out="$(docker exec "$1" jq -r '"\(.result) \(.reason)"' /home/herdquay/.local/state/herdquay/core-status.json 2>/dev/null)" || out=""
		[[ -n ${out} && ${out} != "unchecked check pending" ]] && break
		sleep 1
	done
	printf '%s\n' "${out}"
}

# keepers <name> <count> [stub options...]: <count> kept terminals, keeper1..N, as session s1..sN.
keepers() {
	local name="$1" count="$2" n
	shift 2
	for ((n = 1; n <= count; n++)); do
		in_ssh "${name}" "hc run --bg --keep --name keeper${n} ${CORE_STUB} --session s${n} $*" >/dev/null
	done
}

core_setup() {
	docker exec "$1" cat /home/herdquay/.local/state/herdquay/core-setup
}

# assert_env <name> <TMPDIR> <docker host name>: what a new terminal gets, started by an SSH client:
# the temp dir, DOCKER_HOST (tcp://<name>:2375) and the TESTCONTAINERS_HOST_OVERRIDE derived from
# HERDQUAY_DOCKER_HOSTNAME.
assert_env() {
	local got want="$2 tcp://$3:2375 $3 "
	got="$(in_ssh "$1" 'hc exec printenv TMPDIR DOCKER_HOST TESTCONTAINERS_HOST_OVERRIDE' | tr '\n' ' ')"
	[[ ${got} == "${want}" ]] || die "$1: a new core terminal has TMPDIR, DOCKER_HOST and TESTCONTAINERS_HOST_OVERRIDE '${got}', want '${want}'"
}

# core_id <name>: the identity of the core that answers an SSH client.
core_id() {
	in_ssh "$1" 'timeout 20 hc server status --json' | jq -r '.core.id // empty'
}

# core_pid <name>: the pid of the core that answers an SSH client.
core_pid() {
	in_ssh "$1" 'hc server status --json' | jq -r .pid
}

make_secrets

# --- The entrypoint starts core, with the container's environment, and starts it again. ---------
name="${TEST_ID}-core"
start_core "${name}" "${name}-home" -e HERDQUAY_WORKSPACE_TMP=1 -e DOCKER_HOST=tcp://docker-a:2375 \
	-e HERDQUAY_DOCKER_HOSTNAME=docker-a
client_loop "${name}"
wait_healthy "${name}"
wait_core "${name}"
assert_managed "${name}"
[[ $(core_setup "${name}") == $'on\nfirst-boot' ]] || die "core-setup on a fresh home: $(core_setup "${name}")"
in_ssh "${name}" 'herdr-core connect </dev/null' || die "herdr-core connect over SSH failed"
[[ $(serves "${name}" | cut -d' ' -f3) == /usr/local/bin/herdr-core ]] || die "core does not run the image's binary"
assert_env "${name}" "${WS_TMP}" docker-a
pass "the entrypoint starts core, SSH clients connecting all along reach it, new terminals get the temp dir and Docker variables"

[[ $(core_status "${name}") == "ok first boot, nothing to check" ]] || die "resume check on a fresh home: $(core_status "${name}" 1)"
out="$(doctor "${name}")"
for line in "  ok    herdr-core running: hc ${CORE_VERSION}, pid " "  ok    no machine ID" \
	"  ok    herdr-core resume check: first boot, nothing to check" \
	"  warn  no Claude SessionStart hook reports sessions" "  warn  no opencode plugin reports sessions"; do
	grep -qF -- "${line}" <<<"${out}" || die "doctor has no '${line}': ${out}"
done
grep -q 'warn  herdr-core resume check' <<<"${out}" && die "doctor warns about the first boot's resume check"
in_ssh "${name}" 'mkdir -p ~/.claude/hooks ~/.config/opencode/resume &&
	printf "printf \"\\033]7577;...\"\n" >~/.claude/hooks/resume.sh &&
	echo "{\"hooks\": {\"SessionStart\": [{\"hooks\": [{\"type\": \"command\", \"command\": \"sh ~/.claude/hooks/resume.sh\"}]}]}}" >~/.claude/settings.json &&
	echo "// OSC 7577" >~/.config/opencode/resume/tui.js && echo "{\"plugins\": [\"./resume\"]}" >~/.config/opencode/cli.json'
out="$(doctor "${name}")"
grep -q '^  ok    a Claude SessionStart hook reports sessions' <<<"${out}" || die "doctor does not find the Claude hook's script"
grep -q '^  ok    an opencode plugin reports sessions' <<<"${out}" || die "doctor does not find the opencode plugin"
docker exec -d "${name}" env HC_SESSION=other herdr-core serve
sleep 1
grep -q '^  warn  a herdr-core not managed by HerdQuay runs' <<<"$(doctor "${name}")" || die "doctor does not warn about an unmanaged core"
docker exec "${name}" pkill -f '^herdr-core serve$' -n
grep -q '^  warn  HC_SESSION is set in this shell' <<<"$(doctor "${name}" HC_SESSION=x)" || die "doctor does not warn about HC_SESSION in the shell"
pass "doctor: core and its version, no machine ID, first boot ok, reporters found or missing, other cores and shell variables flagged"

in_ssh "${name}" "hc run --bg --keep --name keeper ${CORE_STUB}" >/dev/null
keeper="$(keeper_pid "${name}")"
old="$(core_pid "${name}")"
docker exec "${name}" kill -KILL "${old}"
wait_core "${name}" "${old}"
assert_managed "${name}"
assert_env "${name}" "${WS_TMP}" docker-a
old="$(core_pid "${name}")"
in_ssh "${name}" 'hc server restart' >/dev/null
wait_core "${name}" "${old}"
assert_managed "${name}"
assert_env "${name}" "${WS_TMP}" docker-a
stop_client_loop
[[ $(keeper_pid "${name}") == "${keeper}" ]] || die "the kept terminal's program did not survive"
pass "killed and restarted with clients connecting: the entrypoint starts core again, same environment, terminal kept"

out="$(in_ssh "${name}" 'hc update --from /usr/local/bin/herdr-core' 2>&1)" && die "hc update did not refuse: ${out}"
grep -q "isn't writable by you" <<<"${out}" || die "hc update failed for another reason: ${out}"
in_ssh "${name}" 'test ! -e ~/.local/bin/herdr-core' || die "hc update left a herdr-core in ~/.local/bin"
pass "hc update refuses on the image's binary and changes nothing"

# --- Updates: a newer core in ~/.local/bin runs and stays; an older or broken one goes. ----------
docker exec "${name}" bash -c "mkdir -p ~/.local/bin && LC_ALL=C sed 's/${CORE_VERSION//./\\.}/${NEWER_CORE_VERSION}/g' \
	/usr/local/bin/herdr-core >~/.local/bin/.new && chmod 0755 ~/.local/bin/.new && mv ~/.local/bin/.new ~/.local/bin/herdr-core"
[[ $(in_ssh "${name}" 'hc --version') == "hc ${NEWER_CORE_VERSION}" ]] || die "hc does not follow ~/.local/bin/herdr-core"
old="$(core_pid "${name}")"
in_ssh "${name}" 'hc server restart' >/dev/null
wait_core "${name}" "${old}"
assert_managed "${name}"
[[ $(serves "${name}" | cut -d' ' -f3) == /home/herdquay/.local/bin/herdr-core ]] || die "the running core is not the update"
[[ $(docker exec "${name}" "/proc/$(core_pid "${name}")/exe" --version) == "hc ${NEWER_CORE_VERSION}" ]] ||
	die "the running core is not ${NEWER_CORE_VERSION}"
[[ $(keeper_pid "${name}") == "${keeper}" ]] || die "the kept terminal's program did not survive the update"
docker restart "${name}" >/dev/null
wait_healthy "${name}"
wait_core "${name}"
[[ $(serves "${name}" | cut -d' ' -f3) == /home/herdquay/.local/bin/herdr-core ]] || die "a restart reverted a newer core"
wait_log "${name}" "herdr-core ${NEWER_CORE_VERSION} in ~/.local/bin is newer than the image's" 5
grep -q "^  ok    herdr-core runs the copy in ~/.local/bin" <<<"$(doctor "${name}")" || die "doctor does not report the newer copy"
pass "a newer core installed like hc machine update runs at once and after a restart, terminal kept"

for copy in "echo 'hc ${OLDER_CORE_VERSION}'" 'exit 1'; do
	docker exec "${name}" bash -c "printf '#!/bin/sh\n%s\n' \"${copy}\" >~/.local/bin/.new && chmod 0755 ~/.local/bin/.new &&
		mv ~/.local/bin/.new ~/.local/bin/herdr-core"
	docker restart "${name}" >/dev/null
	wait_healthy "${name}"
	wait_core "${name}"
	assert_managed "${name}"
	[[ $(serves "${name}" | cut -d' ' -f3) == /usr/local/bin/herdr-core ]] || die "core does not run the image's binary"
	in_ssh "${name}" 'test ! -e ~/.local/bin/herdr-core' || die "the herdr-core in ~/.local/bin (${copy}) was not removed"
	[[ $(core_setup "${name}") == on ]] || die "core-setup after a restart: $(core_setup "${name}")"
done
pass "an older or broken core in ~/.local/bin is removed at start"
docker rm -f "${name}" >/dev/null

# --- A previous container's restart environment never reaches the next one. --------------------
name="${TEST_ID}-handoff"
start_core "${name}" "${name}-home" -e DOCKER_HOST=tcp://docker-a:2375
wait_healthy "${name}"
wait_core "${name}"
# The entrypoint frozen, `hc server restart` leaves its environment for a core nobody starts.
docker exec "${name}" kill -STOP "$(entrypoint_pid "${name}")"
in_ssh "${name}" 'timeout 3 hc server restart' >/dev/null 2>&1 || true
docker exec "${name}" test -s "${CORE_ROOT}/restart-env.json" || die "hc server restart left no restart-env.json"
docker rm -f "${name}" >/dev/null
start_core "${name}-2" "${name}-home" -e HERDQUAY_WORKSPACE_TMP=1 -e DOCKER_HOST=tcp://docker-b:2375 \
	-e HERDQUAY_DOCKER_HOSTNAME=docker-b
wait_healthy "${name}-2"
wait_core "${name}-2"
assert_env "${name}-2" "${WS_TMP}" docker-b
old="$(core_pid "${name}-2")"
in_ssh "${name}-2" 'hc server restart' >/dev/null
wait_core "${name}-2" "${old}"
assert_env "${name}-2" "${WS_TMP}" docker-b
docker rm -f "${name}-2" >/dev/null
pass "a restart-env.json the previous container left is dropped; hc server restart keeps core's own"

# --- Another holder of the gate: its handoff is left alone, core stays off, SSH and Herdr work. --
name="${TEST_ID}-held"
on_volume "${name}-home" "mkdir -p -m 0700 ~/.local ~/.local/state ~/.local/state/herdr-core ${CORE_ROOT} &&
	echo '{\"other\": true}' >${CORE_ROOT}/restart-env.json"
handoff="$(on_volume "${name}-home" "sha256sum ${CORE_ROOT}/restart-env.json")"
docker run -d --name "${name}-holder" --entrypoint bash -v "${name}-home:/home/herdquay" "${IMAGE}" -c \
	"exec 8>>${CORE_ROOT}/start.lock 9>>${CORE_ROOT}/core.lock && flock 8 && flock 9 && touch /tmp/locked && exec sleep 600" >/dev/null
containers+=("${name}-holder")
for ((i = 0; i < 50; i++)); do docker exec "${name}-holder" test -e /tmp/locked 2>/dev/null && break; sleep 0.1; done
start_core "${name}" "${name}-home"
wait_healthy "${name}"
wait_log "${name}" "herdr-core stays off: could not lock" 10
[[ -z $(serves "${name}") ]] || die "a core runs although another container holds the gate"
[[ $(docker exec "${name}" sha256sum "${CORE_ROOT}/restart-env.json") == "${handoff}" ]] ||
	die "another core's restart-env.json was changed"
[[ $(core_setup "${name}") == "off could not lock"* ]] || die "core-setup: $(core_setup "${name}")"
grep -q '^  warn  herdr-core is off for this run: could not lock' <<<"$(doctor "${name}")" || die "doctor does not say why core is off"
grep -q '^status: running' < <(in_ssh "${name}" 'herdr status server') || die "Herdr does not answer over SSH"
docker rm -f "${name}" >/dev/null
start_core "${name}-off" "${name}-home" -e HERDQUAY_CORE=0
wait_healthy "${name}-off"
[[ $(core_setup "${name}-off") == $'disabled\nfailed could not lock'* ]] ||
	die "HERDQUAY_CORE=0 with the gate held elsewhere: core-setup: $(core_setup "${name}-off")"
out="$(doctor "${name}-off")"
grep -q '^  ok    herdr-core disabled' <<<"${out}" || die "doctor does not report core disabled: ${out}"
grep -q 'resume check' <<<"${out}" && die "doctor shows a resume check with core disabled"
docker rm -f "${name}-off" "${name}-holder" >/dev/null
pass "gate held by another container: its restart-env.json untouched, core off (or recorded disabled), SSH and Herdr up"

# --- Clients connecting through the whole start: only the entrypoint's core ever serves. --------
name="${TEST_ID}-start"
start_core "${name}" "${name}-home"
wait_healthy "${name}"
wait_core "${name}"
in_ssh "${name}" "hc run --bg --keep --name keeper ${CORE_STUB} --session s-keep" >/dev/null
sleep 11 # core drops the resume record of a program that dies within 10 s of starting
identity="$(core_id "${name}")"
[[ -n ${identity} ]] || die "no core identity"
docker stop "${name}" >/dev/null
docker rm "${name}" >/dev/null
terminals="$(on_volume "${name}-home" "sha256sum <${CORE_ROOT}/terminals.json")"
install_core "${name}-home" "${OLDER_CORE_VERSION}"
client_loop "${name}"
sleep 1
start_core "${name}" "${name}-home"
wait_healthy "${name}"
wait_core "${name}"
stop_client_loop
assert_managed "${name}"
[[ $(serves "${name}" | cut -d' ' -f3) == /usr/local/bin/herdr-core ]] || die "the older core in ~/.local/bin served"
[[ $(docker exec "${name}" bash -c 'sha256sum <~/.local/state/herdquay/previous-core.json') == "${terminals}" ]] ||
	die "previous-core.json is not terminals.json as it was before the start"
for ((i = 0; i < 50; i++)); do
	grep -q -- '--resumed$' <<<"$(docker exec "${name}" tail -n 1 /home/herdquay/osc7577-stub.log)" && break
	sleep 0.2
done
((i < 50)) || die "the kept program was not resumed after the restart"
[[ $(core_id "${name}") == "${identity}" ]] || die "the recreated container's core has another identity"
[[ $(core_status "${name}") == "ok all 1 recorded session(s) are live again" ]] || die "resume check: $(core_status "${name}" 1)"
docker rm -f "${name}" >/dev/null
pass "clients connecting during the recreation: the older home copy never serves, the snapshot is the pre-start state, same core identity, the program resumes"

# --- Many agents resuming together, and one that does not come back. ---------------------------
name="${TEST_ID}-many"
start_core "${name}" "${name}-home"
wait_healthy "${name}"
wait_core "${name}"
keepers "${name}" 20
sleep 11
docker rm -f "${name}" >/dev/null
start_core "${name}-2" "${name}-home"
wait_healthy "${name}-2"
wait_core "${name}-2"
grep -q '^  warn  herdr-core resume check pending' <<<"$(doctor "${name}-2")" || die "doctor does not say the check is pending"
[[ $(core_status "${name}-2") == "ok all 20 recorded session(s) are live again" ]] || die "20 agents: $(core_status "${name}-2" 1)"
[[ $(docker exec "${name}-2" grep -c -- '--resumed$' /home/herdquay/osc7577-stub.log) == 20 ]] || die "not all 20 agents were resumed"
grep -q '^  ok    herdr-core resume check: all 20' <<<"$(doctor "${name}-2")" || die "doctor does not report the 20 resumed"
in_ssh "${name}-2" "hc run --bg --keep --name lost ${CORE_STUB} --session s-lost --gone" >/dev/null
sleep 11
docker rm -f "${name}-2" >/dev/null
start_core "${name}-3" "${name}-home"
wait_healthy "${name}-3"
wait_core "${name}-3"
[[ $(core_status "${name}-3") == "missing not resumed after 15s: lost (s-lost)" ]] || die "a lost agent: $(core_status "${name}-3" 1)"
grep -q '^  warn  herdr-core resume check missing: not resumed after 15s: lost (s-lost)' <<<"$(doctor "${name}-3")" ||
	die "doctor does not warn about the lost agent"
pass "20 agents resumed together after a recreation, verify-core ok; one that does not come back is reported missing"

# --- Claude sessions (--resume <id>): counted when they have a transcript. ------------------------
name="${TEST_ID}-claude"
start_core "${name}" "${name}-home"
wait_healthy "${name}"
wait_core "${name}"
in_ssh "${name}" 'mkdir -p ~/.claude/projects/-home-herdquay && touch ~/.claude/projects/-home-herdquay/c1.jsonl \
	~/.claude/projects/-home-herdquay/c2.jsonl ~/.claude/projects/-home-herdquay/c4.jsonl'
# The stand-in under the name claude, so that its records are Claude's.
in_ssh "${name}" "ln -sf ${CORE_STUB} ~/claude"
for n in 1 2 3; do
	in_ssh "${name}" "hc run --bg --keep --name claude${n} ~/claude --resume c${n}" >/dev/null
done
# Claude behind a wrapper (exec "$2" --resume "$1" ... ~/claude), with no transcript: left out.
in_ssh "${name}" "hc run --bg --keep --name wclaude ~/claude --resume c8 --wrapped" >/dev/null
# Another program's --resume: counted, with no Claude transcript.
in_ssh "${name}" "hc run --bg --keep --name other ${CORE_STUB} --resume o1" >/dev/null
# Reported through a sh -c wrapper, as an opencode plugin does: counted too.
in_ssh "${name}" "hc run --bg --keep --name wrapped ${CORE_STUB} --session w1 --wrapped" >/dev/null
sleep 11
docker rm -f "${name}" >/dev/null
start_core "${name}-2" "${name}-home"
wait_healthy "${name}-2"
wait_core "${name}-2"
# c3 has no transcript: Claude could not resume it, so it is not expected.
[[ $(core_status "${name}-2") == "ok all 4 recorded session(s) are live again" ]] || die "Claude sessions: $(core_status "${name}-2" 1)"
grep -q -- '--session w1 --resumed$' <<<"$(docker exec "${name}-2" cat /home/herdquay/osc7577-stub.log)" || die "the wrapped session was not resumed"
in_ssh "${name}-2" "hc run --bg --keep --name claude4 ~/claude --resume c4 --gone" >/dev/null
sleep 11
docker rm -f "${name}-2" >/dev/null
start_core "${name}-3" "${name}-home"
wait_healthy "${name}-3"
wait_core "${name}-3"
[[ $(core_status "${name}-3") == "missing not resumed after 15s: claude4 (c4)" ]] || die "a lost Claude session: $(core_status "${name}-3" 1)"
docker rm -f "${name}-3" >/dev/null
pass "Claude sessions (--resume <id>): counted only with a transcript, ok when back, missing when not"

# --- A result from an earlier start is never shown for this one. --------------------------------
for broken in missing unreadable; do
	docker rm -f "${name}-3" >/dev/null
	if [[ ${broken} == missing ]]; then
		on_volume "${name}-home" "rm ${CORE_ROOT}/terminals.json"
	else
		on_volume "${name}-home" "chmod 0000 ${CORE_ROOT}/terminals.json"
	fi
	start_core "${name}-3" "${name}-home"
	wait_healthy "${name}-3"
	grep -q '^status: running' < <(in_ssh "${name}-3" 'herdr status server') || die "${broken} terminals.json: Herdr does not answer"
	grep -q '^  ok    herdr-core resume check' <<<"$(doctor "${name}-3")" && die "${broken} terminals.json: doctor shows an ok resume check"
	[[ $(core_status "${name}-3") == "unchecked no snapshot of core's terminals from before this start" ]] ||
		die "${broken} terminals.json: resume check $(core_status "${name}-3" 1)"
	grep -q "^  warn  herdr-core resume check unchecked: no snapshot" <<<"$(doctor "${name}-3")" ||
		die "${broken} terminals.json: doctor does not report the unchecked resume"
done
docker rm -f "${name}-3" >/dev/null
pass "a missing or unreadable terminals.json after an ok start: SSH and Herdr up, never ok, unchecked with the reason"

# --- The control for the empty machine ID: on its own volumes, a change from one non-empty machine
# ID to another resets core's identity and drops its terminals. Core keeps both when either ID is
# missing, so starting from the image's empty file would prove nothing.
name="${TEST_ID}-machine"
printf '%032d\n' 1 >"${SCRATCH}/machine-id-a"
printf '%032d\n' 2 >"${SCRATCH}/machine-id-b"
chmod 0644 "${SCRATCH}"/machine-id-*
start_core "${name}" "${name}-home" -v "${SCRATCH}/machine-id-a:/etc/machine-id:ro"
wait_healthy "${name}"
wait_core "${name}"
in_ssh "${name}" "hc run --bg --keep --name keeper ${CORE_STUB}" >/dev/null
identity="$(core_id "${name}")"
docker rm -f "${name}" >/dev/null
start_core "${name}-2" "${name}-home" -v "${SCRATCH}/machine-id-b:/etc/machine-id:ro"
wait_healthy "${name}-2"
wait_core "${name}-2"
[[ $(core_id "${name}-2") != "${identity}" ]] || die "a changed machine ID kept core's identity: the control proves nothing"
[[ -z $(in_ssh "${name}-2" 'timeout 20 hc ls --json' | jq -r '.terminals[] | select(.name == "keeper") | .name') ]] ||
	die "a changed machine ID kept core's terminals"
docker rm -f "${name}-2" >/dev/null
pass "control: machine ID A then B gives core a new identity and drops its terminals"

# assert_never_runs <name> <volume>: HERDQUAY_CORE=0, with clients connecting for longer than they
# wait for a core (15 s).
assert_never_runs() {
	client_loop "$1"
	start_core "$1" "$2" -e HERDQUAY_CORE=0
	wait_healthy "$1"
	sleep 20
	stop_client_loop
	[[ -z $(serves "$1") ]] || die "$1: a core runs with HERDQUAY_CORE=0"
	docker exec "$1" test ! -e "${CORE_ROOT}/core.log" || die "$1: a client started a core with HERDQUAY_CORE=0"
	[[ $(core_setup "$1") == disabled ]] || die "$1: core-setup: $(core_setup "$1")"
	docker rm -f "$1" >/dev/null
}
name="${TEST_ID}-off"
assert_never_runs "${name}" "${name}-home"
install_core "${name}-home" "${NEWER_CORE_VERSION}"
assert_never_runs "${name}-2" "${name}-home"
pass "HERDQUAY_CORE=0: no core ever runs, with the image's binary or a newer one, while clients connect"

# --- The managed root: the container's XDG and HC variables do not move core. -------------------
name="${TEST_ID}-root"
on_volume "${name}-home" 'mkdir -p -m 0700 ~/.config ~/.config/herdr-core ~/.local ~/.local/state ~/.local/state/sock &&
	echo "socket = \"/home/herdquay/.local/state/sock/core.sock\"" >~/.config/herdr-core/config.toml'
start_core "${name}" "${name}-home" -e XDG_STATE_HOME=/tmp/state -e XDG_CONFIG_HOME=/tmp/config \
	-e XDG_RUNTIME_DIR=/tmp/run -e HC_SESSION=other -e HC_SOCKET=/tmp/other.sock
wait_healthy "${name}"
wait_core "${name}"
assert_managed "${name}"
docker exec "${name}" test -s "${CORE_ROOT}/core.json" || die "core does not keep its state in ${CORE_ROOT}"
# Herdr and opencode follow XDG_* on the container; core must not.
docker exec "${name}" bash -c 'test ! -e /tmp/state/herdr-core && test ! -e /tmp/other.sock && ! ls /tmp/run 2>/dev/null | grep -q .' ||
	die "core followed the container's variables"
[[ $(docker exec "${name}" cat "${CORE_ROOT}/core.lock") == /home/herdquay/.local/state/sock/core.sock ]] ||
	die "core does not listen on the socket of its config.toml"
in_ssh "${name}" 'hc ls' >/dev/null || die "an SSH client does not reach core on its configured socket"
docker stop "${name}" >/dev/null
[[ $(docker inspect -f '{{.State.ExitCode}}' "${name}") == 0 ]] || die "docker stop: not exit 0"
grep -q "still holds" <<<"$(docker logs "${name}" 2>&1)" && die "the stop did not end the managed core"
docker rm -f "${name}" >/dev/null
pass "the managed root holds against XDG_* and HC_* on the container, config.toml's socket is followed, stop ends that core"

# --- Optional setup: a step that fails is recorded, and core, SSH and Herdr still start. --------
name="${TEST_ID}-optional"
install_core "${name}-home" "${OLDER_CORE_VERSION}"
on_volume "${name}-home" 'chmod 0555 ~/.local/bin'
start_core "${name}" "${name}-home"
wait_healthy "${name}"
wait_core "${name}"
assert_managed "${name}"
grep -qx "failed could not replace the herdr-core in ~/.local/bin: running the image's" <<<"$(core_setup "${name}")" ||
	die "the failed step is not recorded: $(core_setup "${name}")"
[[ $(serves "${name}" | cut -d' ' -f3) == /usr/local/bin/herdr-core ]] || die "the copy that could not be removed serves"
[[ $(in_ssh "${name}" 'hc --version') == *" ${CORE_VERSION}" ]] || die "hc does not follow the image's core: $(in_ssh "${name}" 'hc --version')"
# Found from the file itself, also when core-setup could not be written.
grep -q "^  warn  the herdr-core in ~/.local/bin (hc ${OLDER_CORE_VERSION//./\\.}) is first on PATH" <<<"$(doctor "${name}")" ||
	die "doctor does not warn about the copy that could not be removed"
docker rm -f "${name}" >/dev/null
pass "an optional setup step that fails is recorded; the image's core, SSH and Herdr start, and hc follows it"

# --- The same with core-setup unwritable as well: doctor still finds the copy. ------------------
name="${TEST_ID}-unrecorded"
install_core "${name}-home" "${OLDER_CORE_VERSION}"
on_volume "${name}-home" 'chmod 0555 ~/.local/bin && mkdir -p ~/.local/state/herdquay/core-setup'
start_core "${name}" "${name}-home"
wait_healthy "${name}"
wait_core "${name}"
[[ $(serves "${name}" | cut -d' ' -f3) == /usr/local/bin/herdr-core ]] || die "unrecorded: the copy that could not be removed serves"
grep -q "^  warn  the herdr-core in ~/.local/bin (hc ${OLDER_CORE_VERSION//./\\.}) is first on PATH" <<<"$(doctor "${name}")" ||
	die "doctor does not warn about the copy when core-setup is unwritable"
docker rm -f "${name}" >/dev/null
pass "with core-setup unwritable too: the image's core starts, doctor warns about the copy left in ~/.local/bin"

# --- An earlier start's core-setup that cannot be removed is emptied, never read as this one. ----
name="${TEST_ID}-stale-setup"
on_volume "${name}-home" 'mkdir -p ~/.local/state/herdquay && echo disabled >~/.local/state/herdquay/core-setup && chmod 0555 ~/.local/state/herdquay'
start_core "${name}" "${name}-home"
wait_healthy "${name}"
wait_core "${name}"
setup="$(core_setup "${name}")"
grep -qx on <<<"${setup}" || die "stale core-setup, no on: ${setup}"
grep -qx disabled <<<"${setup}" && die "stale core-setup, the earlier disabled kept: ${setup}"
report="$(doctor "${name}")"
grep -q '^  ok    herdr-core running: ' <<<"${report}" || die "doctor does not report the running core: ${report}"
grep -q 'disabled but' <<<"${report}" && die "doctor reads the earlier start's core-setup"
docker rm -f "${name}" >/dev/null
# Neither removable nor writable: doctor recognises it as an earlier start's.
on_volume "${name}-ro-home" 'mkdir -p ~/.local/state/herdquay && echo disabled >~/.local/state/herdquay/core-setup &&
	chmod 0444 ~/.local/state/herdquay/core-setup && chmod 0555 ~/.local/state/herdquay'
start_core "${name}-ro" "${name}-ro-home"
wait_healthy "${name}-ro"
wait_core "${name}-ro"
report="$(doctor "${name}-ro")"
grep -q '^  ok    herdr-core running: ' <<<"${report}" || die "read-only core-setup: doctor does not report the running core: ${report}"
grep -q 'disabled but' <<<"${report}" && die "doctor reads a read-only core-setup of an earlier start"
grep -q 'core-setup is from an earlier start' <<<"${report}" || die "doctor does not say core-setup is an earlier start's"
docker rm -f "${name}-ro" >/dev/null
pass "an earlier core-setup that cannot be removed is emptied, or ignored when read-only: doctor reports this start"

# --- The resume check runs whatever HERDQUAY_AGENT_RESTORE says. ---------------------------------
name="${TEST_ID}-restore"
start_core "${name}" "${name}-home" -e HERDQUAY_AGENT_RESTORE=1
wait_healthy "${name}"
wait_core "${name}"
[[ $(core_status "${name}") == "ok first boot, nothing to check" ]] || die "HERDQUAY_AGENT_RESTORE=1: resume check $(core_status "${name}" 1)"
docker rm -f "${name}" >/dev/null
pass "HERDQUAY_AGENT_RESTORE=1: core-status.json is still written"

echo "core: all checks passed"
