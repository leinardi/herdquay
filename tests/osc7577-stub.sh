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
# A stand-in for a coding agent in a herdr-core terminal, for the image tests: it reports how to
# resume it over OSC 7577 (signed with the terminal's OSC7577_TOKEN), logs every start with its
# arguments to ~/osc7577-stub.log, and runs until it is killed. A resumed one runs with --resumed.
#
# Usage: osc7577-stub.sh [arguments...]

set -euo pipefail

b64() { printf '%s' "$1" | base64 -w0; }

printf '%s %s\n' "$(date +%s)" "$*" >>"${HOME}/osc7577-stub.log"
if [[ -n ${OSC7577_TOKEN:-} ]]; then
	body="pid=$$:time=$(date +%s):argv=$(b64 "$0"),$(b64 --resumed):cwd=$(b64 "${PWD}")"
	mac="$(printf '%s:%s' "${body}" "${OSC7577_TOKEN}" | sha256sum | cut -d' ' -f1)"
	printf '\e]7577;%s:mac=%s\a' "${body}" "${mac}"
fi
while :; do sleep 1; done
