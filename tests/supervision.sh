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
# Supervision test of a built image: a child dying on its own stops the container with a non-zero
# status, a requested stop is bounded and clean, a child that ignores SIGTERM is killed after
# HERDQUAY_STOP_TIMEOUT, and Herdr's session survives the stop. herdr-core is supervised apart: its
# death never stops the container, the entrypoint starts it again, and a stop, also during
# `hc server restart`, ends it within the timeout and resumes its kept terminals at the next start.
#
# Usage: tests/supervision.sh   (HERDQUAY_IMAGE selects the image, default herdquay:local)

set -euo pipefail
# shellcheck source=tests/lib.sh
source "$(dirname "$0")/lib.sh"

export HERDQUAY_STOP_TIMEOUT=5
# Every case starts on a fresh home volume: the smoke test covers the Claude Code install.
export HERDQUAY_CLAUDE_INSTALL=0
export HERDQUAY_RUST_INSTALL=0

# wait_exit <name> <seconds>: prints the exit code once the container has stopped.
wait_exit() {
	local name="$1" seconds="$2" i
	for ((i = 0; i < seconds * 5; i++)); do
		if [[ $(docker inspect -f '{{.State.Running}}' "${name}") == false ]]; then
			docker inspect -f '{{.State.ExitCode}}' "${name}"
			return 0
		fi
		sleep 0.2
	done
	die "${name} still running after ${seconds}s"
}

make_secrets

for child in sshd herdr; do
	name="${TEST_ID}-${child}"
	start_container "${name}" "${name}-home"
	wait_healthy "${name}"
	docker exec "${name}" pkill -x "${child}"
	code="$(wait_exit "${name}" 10)"
	[[ ${code} != 0 ]] || die "killing ${child} left exit code 0"
	grep -q "stopping sshd and the Herdr server" <<<"$(docker logs "${name}" 2>&1)" ||
		die "no orderly shutdown after ${child} died"
	pass "${child} killed: container exited ${code}, the other child stopped"
done

name="${TEST_ID}-stop"
start_container "${name}" "${name}-home"
wait_healthy "${name}"
docker exec "${name}" herdr workspace create --cwd /home/herdquay/workspace --label probe --no-focus >/dev/null
before="$(date +%s)"
start=$SECONDS
docker stop -t 30 "${name}" >/dev/null
elapsed=$((SECONDS - start))
code="$(docker inspect -f '{{.State.ExitCode}}' "${name}")"
[[ ${code} == 0 ]] || die "docker stop: exit code ${code}"
((elapsed <= HERDQUAY_STOP_TIMEOUT + 3)) || die "docker stop took ${elapsed}s"
saved="$(docker run --rm -v "${name}-home:/home/herdquay" --entrypoint stat "${IMAGE}" -c %Y /home/herdquay/.config/herdr/session.json)"
((saved >= before)) || die "session.json was not written on the way out"
docker start "${name}" >/dev/null
wait_healthy "${name}"
docker exec "${name}" herdr workspace list | jq -e '.result.workspaces[] | select(.label == "probe")' >/dev/null ||
	die "the layout was not restored after the stop"
pass "docker stop: exit 0 in ${elapsed}s, session saved and restored"

# A frozen process cannot act on SIGTERM: the entrypoint must SIGKILL it after the timeout.
docker exec "${name}" pkill -STOP -x herdr
start=$SECONDS
docker stop -t 30 "${name}" >/dev/null
elapsed=$((SECONDS - start))
((elapsed >= HERDQUAY_STOP_TIMEOUT && elapsed <= HERDQUAY_STOP_TIMEOUT + 5)) ||
	die "stop with a frozen child took ${elapsed}s (expected about ${HERDQUAY_STOP_TIMEOUT}s)"
# Captured first: under pipefail, grep -q exiting at its first match would SIGPIPE docker logs.
grep -q "ignored SIGTERM" <<<"$(docker logs "${name}" 2>&1)" || die "the frozen child was not reported"
pass "a child ignoring SIGTERM is killed after ${HERDQUAY_STOP_TIMEOUT}s (stop took ${elapsed}s)"

# herdr-core: killing it, or `hc server restart`, leaves the container and the terminal running,
# and the entrypoint, never a client or a holder, starts it again.
name="${TEST_ID}-core"
start_container "${name}" "${name}-home" -v "${CORE_STUB_MOUNT}"
wait_healthy "${name}"
wait_core "${name}"
in_ssh "${name}" "hc run --bg --keep --name keeper ${CORE_STUB}" >/dev/null
keeper="$(keeper_pid "${name}")"
for how in kill restart; do
	old="$(serves "${name}" | cut -d' ' -f1)"
	if [[ ${how} == kill ]]; then
		docker exec "${name}" kill -KILL "${old}"
	else
		in_ssh "${name}" 'hc server restart' >/dev/null
	fi
	wait_core "${name}" "${old}"
	[[ $(docker inspect -f '{{.State.Running}}' "${name}") == true ]] || die "core's ${how} stopped the container"
	assert_managed "${name}"
	[[ $(keeper_pid "${name}") == "${keeper}" ]] || die "the kept terminal's program did not survive core's ${how}"
done
pass "core killed or restarted: container and terminal alive, the entrypoint starts core again"

# docker stop at several points of `hc server restart`, with a client reconnecting all along and a
# core of another session running: a clean stop in time, no managed core started once it began, and
# the kept program resumed at the next start.
docker exec -d "${name}" env HC_SESSION=other herdr-core serve
client_loop "${name}"
for offset in 0 0.005 0.01 0.02 0.05 0.1; do
	sleep 11 # core drops the resume record of a program that dies within 10 s of starting
	starts="$(docker exec "${name}" cat /home/herdquay/osc7577-stub.log | wc -l)"
	since="$(date +%s)"
	docker exec -d "${name}" bash -c 'exec hc server restart'
	sleep "${offset}"
	start=$SECONDS
	docker stop -t 30 "${name}" >/dev/null
	elapsed=$((SECONDS - start))
	[[ $(docker inspect -f '{{.State.ExitCode}}' "${name}") == 0 ]] || die "stop at +${offset}s: not exit 0"
	((elapsed <= HERDQUAY_STOP_TIMEOUT + 3)) || die "stop at +${offset}s took ${elapsed}s"
	logs="$(docker logs --since "${since}" "${name}" 2>&1)"
	grep -q 'herdr-core exited\|started herdr-core' < <(grep -A 100 'stopping sshd and the Herdr server' <<<"${logs}") &&
		die "stop at +${offset}s: a managed core was started after the stop began"
	grep -q 'still holds' <<<"${logs}" && die "stop at +${offset}s: a core still held core.lock"
	on_volume "${name}-home" "test ! -e ${CORE_ROOT}/core.log" || die "stop at +${offset}s: a client or holder started a core"
	docker start "${name}" >/dev/null
	wait_healthy "${name}"
	wait_core "${name}"
	for ((i = 0; i < 50; i++)); do
		(($(docker exec "${name}" cat /home/herdquay/osc7577-stub.log | wc -l) > starts)) && break
		sleep 0.2
	done
	((i < 50)) || die "stop at +${offset}s: the kept program was not resumed"
	docker exec -d "${name}" env HC_SESSION=other herdr-core serve
done
stop_client_loop
pass "docker stop during hc server restart: exit 0 in time, no core started after it, the program resumed"

# docker stop while a restart waits out its delay (core died three times within 10 s): the pending
# start is cancelled, and the stop is clean and in time.
for ((n = 1; n <= 3; n++)); do
	old="$(serves "${name}" | awk -v ep="$(entrypoint_pid "${name}")" '$2 == ep { print $1 }')"
	docker exec "${name}" kill -KILL "${old}"
	((n == 3)) || wait_core "${name}" "${old}"
done
wait_log "${name}" 'starting it again in 2s' 5
since="$(date +%s)"
start=$SECONDS
docker stop -t 30 "${name}" >/dev/null
elapsed=$((SECONDS - start))
[[ $(docker inspect -f '{{.State.ExitCode}}' "${name}") == 0 ]] || die "stop during a delayed restart: not exit 0"
((elapsed <= HERDQUAY_STOP_TIMEOUT + 3)) || die "stop during a delayed restart took ${elapsed}s"
sleep 3
grep -q 'started herdr-core' < <(grep -A 100 'stopping sshd and the Herdr server' \
	<<<"$(docker logs --since "${since}" "${name}" 2>&1)") && die "the delayed restart started a core after the stop began"
on_volume "${name}-home" "test ! -e ${CORE_ROOT}/core.log" || die "a client or holder started a core during the stop"
docker start "${name}" >/dev/null
wait_healthy "${name}"
wait_core "${name}"
pass "docker stop during a delayed restart: the pending start cancelled, exit 0 in ${elapsed}s"

# A frozen core cannot act on server stop or SIGTERM: killed at the deadline, the stop stays clean.
docker exec "${name}" kill -STOP "$(serves "${name}" | awk -v ep="$(entrypoint_pid "${name}")" '$2 == ep { print $1 }')"
start=$SECONDS
docker stop -t 30 "${name}" >/dev/null
elapsed=$((SECONDS - start))
((elapsed >= HERDQUAY_STOP_TIMEOUT && elapsed <= HERDQUAY_STOP_TIMEOUT + 5)) ||
	die "stop with a frozen core took ${elapsed}s (expected about ${HERDQUAY_STOP_TIMEOUT}s)"
[[ $(docker inspect -f '{{.State.ExitCode}}' "${name}") == 0 ]] || die "stop with a frozen core: not exit 0"
grep -q "ignored SIGTERM" <<<"$(docker logs "${name}" 2>&1)" || die "the frozen core was not reported"
pass "a frozen core is killed after ${HERDQUAY_STOP_TIMEOUT}s (stop took ${elapsed}s)"

echo "supervision: all checks passed"
