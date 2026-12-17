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
# Decides whether a change can affect the image, for ci.yaml's changes job:
#
#   scripts/ci-changes.sh <event> <output-file>
#
# appends exactly one line to <output-file> ($GITHUB_OUTPUT in the workflow), image=true|false, and
# nothing else; what it prints on stdout (the decision, and a ::warning when it falls back) never
# reaches the file.
#
# image=false: a pull request of which every changed path is on the list below, which neither the
# image nor its tests read. Any other path, one this script does not know included, builds.
#
# The paths are those of the commit the run checked out: on a pull_request run, the merge commit
# GitHub made (GITHUB_SHA, fixed for the run and its re-runs) against its first parent, the base,
# never the pull request's current state. NUL-delimited, so no path is split or quoted, and
# --no-renames lists both sides of a move, so moving a file of the image into docs/ builds. Fails
# closed: a HEAD that is not a merge commit (a shallow clone without its parents included), a diff
# that fails or lists nothing, all decide image=true.
#
# tests/ci-gates.sh tests it.

set -euo pipefail

if (($# != 2)); then
	echo "usage: $0 <event> <output-file>" >&2
	exit 2
fi
event=$1
output=$2

# The one writer of image. GitHub's expressions compare strings case-insensitively, so only the
# exact lowercase pair may ever reach the output.
decide() {
	local image=$1
	if [[ ! ${image} =~ ^(true|false)$ ]]; then
		echo "::error title=ci-changes::refusing to write the decision image=${image}"
		exit 1
	fi
	printf 'image=%s\n' "${image}" >>"${output}"
	echo "Decided image=${image}."
}

# Builds the image, saying why.
fall_back() {
	echo "::warning title=ci-changes::$1; building the image."
	decide true
	exit 0
}

# A push to main and a dispatch always build: release.yaml gates on ci-result of the exact commit
# it releases, and only a full image job on that commit proves its image passed the suite.
if [[ ${event} != pull_request ]]; then
	echo "A ${event} run always builds the image: the release gates on it."
	decide true
	exit 0
fi

if ! git rev-parse --quiet --verify 'HEAD^1^{commit}' >/dev/null ||
	! git rev-parse --quiet --verify 'HEAD^2^{commit}' >/dev/null; then
	fall_back "HEAD is not a merge commit with both parents fetched (checkout fetch-depth: 2)"
fi

list="$(mktemp)"
trap 'rm -f "${list}"' EXIT
if ! git diff -z --no-renames --name-only 'HEAD^1' HEAD >"${list}"; then
	fall_back "git diff of the merge commit against its base failed"
fi

count=0
image=false
while IFS= read -r -d '' path; do
	count=$((count + 1))
	# The order matters: a * in a case pattern matches a slash too, so the arm for every other path
	# in a directory comes before the root files, and *.md there means the root's Markdown only.
	case "${path}" in
	docs/* | .agents/* | .claude/* | .serena/* | .idea/*) ;;
	.github/ISSUE_TEMPLATE/* | .github/PULL_REQUEST_TEMPLATE.md | .github/CODEOWNERS | .github/dependabot.yml) ;;
	.github/workflows/release.yaml | .github/workflows/scheduled-scan.yaml | .github/workflows/pre-commit-warmup.yaml) ;;
	*/*) image=true ;;
	*.md | LICENSE | .coderabbit.yaml | .trivyignore.yaml | .pre-commit-config.yaml | .editorconfig | .gitignore) ;;
	.markdownlint-cli2.yaml | .prettierignore | .prettierrc.json | .yamllint.yaml | .dclintrc | checkmake.ini) ;;
	*) image=true ;;
	esac
done <"${list}"

if ((count == 0)); then
	fall_back "the merge commit changes no path"
fi
echo "${count} changed path(s)."
decide "${image}"
