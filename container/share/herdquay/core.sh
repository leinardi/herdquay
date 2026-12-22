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
# The one herdr-core HerdQuay manages: where its state is, how to run it and where it listens.
# Sourced by herdquay-entrypoint, herdquay-agents and herdquay, never run.
#
# herdr-core picks its state directory and socket from XDG_STATE_HOME, XDG_CONFIG_HOME,
# XDG_RUNTIME_DIR, HC_SESSION and HC_SOCKET. SSH sessions, and so the desktop app, do not get the
# container's variables: managed_core drops them, so that the entrypoint and a client always mean the
# same core.

# shellcheck disable=SC2034 # the variables are for the scripts that source this file

# Holds start.lock, core.lock and terminals.json.
CORE_ROOT="${HOME}/.local/state/herdr-core/default"
# What the entrypoint recorded about this start, one "<key> <text>" line each:
#   on | disabled | off <reason>   whether HerdQuay runs core; off means that it could not
#   first-boot                     core had no state before this start
#   stale-status                   core-status.json could not be reset: ignore it
#   failed <reason>                an optional setup step that failed
CORE_SETUP_FILE="${HOME}/.local/state/herdquay/core-setup"
# Core's terminals.json as it was before this start, and the result of checking it.
CORE_SNAPSHOT="${HOME}/.local/state/herdquay/previous-core.json"
CORE_STATUS_FILE="${HOME}/.local/state/herdquay/core-status.json"
# env looks herdr-core up on PATH at every call. Bash would cache the path, and keep running the
# image's binary after `hc machine update` installed another one in ~/.local/bin.
CORE_ENV=(env -u XDG_STATE_HOME -u XDG_CONFIG_HOME -u XDG_RUNTIME_DIR -u HC_SESSION -u HC_SOCKET)

managed_core() {
	"${CORE_ENV[@]}" herdr-core "$@"
}

# The socket the managed core listens on, or last listened on: core writes it into core.lock, also
# when its config.toml sets another one. Empty before core's first start.
core_endpoint() {
	[[ -r ${CORE_ROOT}/core.lock ]] || return 0
	tr -d '\0\n' <"${CORE_ROOT}/core.lock"
}
