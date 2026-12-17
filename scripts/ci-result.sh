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
# ci.yaml's ci-result: decides from the needed jobs' results whether the run passed. Reads
#
#   NEEDS  the needs context as JSON (toJSON(needs)): each job's result
#   EVENT  the event that started the run
#   IMAGE  the changes job's image output: true, false, or empty when it gave none
#
# The four jobs in EXPECTED must be in NEEDS, so one dropped from ci-result's needs fails the run
# instead of letting it pass before that job ends. Every job in NEEDS must succeed, except two
# skips: conventional-commits off a pull request (it runs on pull requests only), and image on a
# pull request whose changes job succeeded and decided exactly image=false. An empty or any other
# value (FALSE included: jq compares case-sensitively) allows no skip.
#
# tests/ci-gates.sh tests it.

set -euo pipefail

EXPECTED='["pre-commit-all", "conventional-commits", "changes", "image"]'

if ! command -v jq >/dev/null; then
	echo "::error::jq is not installed, and $0 needs it (CONTRIBUTING.md, Setup)."
	exit 1
fi

if [[ -z ${NEEDS-} || -z ${EVENT-} ]]; then
	echo "::error::NEEDS and EVENT must both be set."
	exit 1
fi
IMAGE="${IMAGE-}"

if ! jq -e 'type == "object"' >/dev/null <<<"${NEEDS}"; then
	echo "::error::NEEDS is not an object of job results."
	exit 1
fi

missing="$(jq -r --argjson expected "${EXPECTED}" '$expected - keys | join(", ")' <<<"${NEEDS}")"
if [[ -n ${missing} ]]; then
	echo "::error::Jobs missing from ci-result's needs: ${missing}"
	exit 1
fi

failed="$(jq -r --arg event "${EVENT}" --arg image "${IMAGE}" '
	.changes.result as $changes
	| to_entries[]
	| select(.value.result != "success")
	| select(
		(
			.value.result == "skipped"
			and (
				(.key == "conventional-commits" and $event != "pull_request")
				or (
					.key == "image"
					and $event == "pull_request"
					and $changes == "success"
					and $image == "false"
				)
			)
		) | not
	)
	| "\(.key): \(.value.result)"
' <<<"${NEEDS}")"
if [[ -n ${failed} ]]; then
	echo "::error::Needed jobs did not succeed:"
	echo "${failed}"
	exit 1
fi
echo "Every needed job succeeded, or was skipped for an allowed reason."
