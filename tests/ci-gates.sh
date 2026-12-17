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
# Tests the two scripts that decide which CI jobs may be skipped, scripts/ci-changes.sh (against
# scratch repositories with real merge commits) and scripts/ci-result.sh, and how ci.yaml calls
# them. Needs git and jq, no image and no network. Run by the ci-gates pre-commit hook, so by
# make check and CI's pre-commit-all.
#
# Usage: tests/ci-gates.sh

set -euo pipefail

if ! command -v jq >/dev/null; then
	echo "jq is not installed, and $0 needs it: install it (CONTRIBUTING.md, Setup)." >&2
	exit 1
fi

REPO_ROOT="$(cd "$(dirname "$0")/.." && pwd)"
CHANGES="${REPO_ROOT}/scripts/ci-changes.sh"
RESULT="${REPO_ROOT}/scripts/ci-result.sh"
WORKFLOW="${REPO_ROOT}/.github/workflows/ci.yaml"

# A commit hook runs with GIT_DIR and GIT_INDEX_FILE set, which would point every git below at the
# real repository. The user's own configuration (signing, hooks) stays out too.
while IFS= read -r variable; do unset "${variable}"; done < <(git rev-parse --local-env-vars)
export GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_NOSYSTEM=1
export GIT_AUTHOR_NAME=test GIT_AUTHOR_EMAIL=test@example.invalid
export GIT_COMMITTER_NAME=test GIT_COMMITTER_EMAIL=test@example.invalid

SCRATCH="$(mktemp -d "${TMPDIR:-/tmp}/herdquay-ci-gates.XXXXXX")"
trap 'rm -rf "${SCRATCH}"' EXIT
OUTPUT="${SCRATCH}/output"

failures=0
pass() { printf '  ok    %s\n' "$*"; }
fail() {
	printf '  FAIL  %s\n' "$*" >&2
	failures=$((failures + 1))
}

# --- scripts/ci-changes.sh -----------------------------------------------------------------------

# Creates the file $1, with its directories, or changes it.
touch_file() {
	mkdir -p "$(dirname "$1")"
	echo changed >>"$1"
}

new_repo() {
	rm -rf "${SCRATCH}/repo"
	git init -q -b main "${SCRATCH}/repo"
	cd "${SCRATCH}/repo"
	touch_file docs/a.md
	# Long enough for git to detect its move as a rename.
	mkdir container
	seq 50 >container/a.sh
	git add -A
	git commit -q -m base
}

# Leaves the working directory in a repository whose HEAD merges a branch with the change "$@".
merge_commit() {
	new_repo
	git switch -q -c pull
	"$@"
	git add -A
	git commit -q --allow-empty -m pull
	git switch -q main
	git merge -q --no-ff -m merge pull
}

# Runs the script for event $2 here: it must succeed, keep the output file's earlier line, add
# exactly image=$3, and print a ::warning when $4 is "warning" and none otherwise.
expect_changes() {
	local name=$1 event=$2 want=$3 warning=${4:-} printed status=0 written
	echo earlier=1 >"${OUTPUT}"
	printed="$("${CHANGES}" "${event}" "${OUTPUT}" 2>&1)" || status=$?
	written="$(<"${OUTPUT}")"
	if ((status != 0)); then
		fail "changes: ${name}: exit ${status}: ${printed}"
	elif [[ ${written} != "earlier=1"$'\n'"image=${want}" ]]; then
		fail "changes: ${name}: wrote '${written}', want image=${want}: ${printed}"
	elif [[ ${warning} == warning && ${printed} != *::warning* ]]; then
		fail "changes: ${name}: no warning: ${printed}"
	elif [[ ${warning} != warning && ${printed} == *::warning* ]]; then
		fail "changes: ${name}: fell back: ${printed}"
	else
		pass "changes: ${name}: image=${want}"
	fi
}

# A pull request that changes the paths after $2 gets image=$2.
expect_paths() {
	local name=$1 want=$2
	shift 2
	merge_commit touch_files "$@"
	expect_changes "${name}" pull_request "${want}"
}

touch_files() {
	local path
	for path in "$@"; do touch_file "${path}"; done
}

expect_paths "documentation and agent files" false docs/a.md README.md .agents/skills/x/SKILL.md .serena/x.yml LICENSE
expect_paths "a documentation path with a space and a newline" false $'docs/a b\nDockerfile'
expect_paths "the scan's exceptions and the other workflows" false .trivyignore.yaml \
	.github/workflows/release.yaml .github/workflows/scheduled-scan.yaml .github/workflows/pre-commit-warmup.yaml
expect_paths "the lint configuration" false .pre-commit-config.yaml .yamllint.yaml checkmake.ini
expect_paths "documentation and the Dockerfile" true docs/a.md Dockerfile
expect_paths "a non-ASCII path of the image" true "container/é.sh"
expect_paths "Markdown inside the image's files" true container/x.md
expect_paths "droast.toml" true droast.toml
expect_paths "the CI workflow" true .github/workflows/ci.yaml
expect_paths "a test" true tests/smoke.sh
expect_paths "an unknown root file" true unknown
expect_paths "an unknown directory" true unknown/x.md
expect_paths "an unknown workflow" true .github/workflows/unknown.yaml

merge_commit git rm -q docs/a.md
expect_changes "a deleted document" pull_request false

merge_commit git mv container/a.sh docs/a.sh
expect_changes "a file of the image moved into docs/" pull_request true

merge_commit true
expect_changes "a merge commit that changes nothing" pull_request true warning

new_repo
touch_file docs/a.md
git commit -q -am second
expect_changes "a HEAD that is no merge commit" pull_request true warning

merge_commit touch_file docs/a.md
git clone -q --depth=1 "file://${SCRATCH}/repo" "${SCRATCH}/shallow"
cd "${SCRATCH}/shallow"
expect_changes "a shallow clone without the parents" pull_request true warning

cd "${SCRATCH}/repo"
expect_changes "a push of documentation" push true
expect_changes "a dispatch on documentation" workflow_dispatch true

cd "${REPO_ROOT}"

# --- scripts/ci-result.sh ------------------------------------------------------------------------

# The needs context of a run: every expected job successful, then the jq filter $1 applied.
needs() {
	jq -n '[("pre-commit-all", "conventional-commits", "changes", "image")
		| {key: ., value: {result: "success", outputs: {}}}] | from_entries' | jq -c "$1"
}

# Whether the script passes or fails ($2) a run of event $3 with image output $4 and needs $5.
expect_result() {
	local name=$1 want=$2 event=$3 image=$4 needs=$5 printed got=pass
	printed="$(NEEDS="${needs}" EVENT="${event}" IMAGE="${image}" "${RESULT}" 2>&1)" || got=fail
	# A failure must be the script's own verdict, not a crash.
	if [[ ${got} != "${want}" ]] || [[ ${got} == fail && ${printed} != ::error::* ]]; then
		fail "result: ${name}: ${got}, want ${want}: ${printed}"
	else
		pass "result: ${name}: ${got}"
	fi
}

all="$(needs .)"
no_image="$(needs '.image.result = "skipped"')"
no_commits="$(needs '."conventional-commits".result = "skipped"')"

expect_result "all succeeded" pass pull_request true "${all}"
expect_result "image skipped with image=false" pass pull_request false "${no_image}"
expect_result "image skipped with image=true" fail pull_request true "${no_image}"
expect_result "image skipped with no decision" fail pull_request "" "${no_image}"
expect_result "image skipped with image=FALSE" fail pull_request FALSE "${no_image}"
expect_result "image skipped on a push" fail push false "${no_image}"
expect_result "image failed" fail pull_request true "$(needs '.image.result = "failure"')"
expect_result "image failed with image=false" fail pull_request false "$(needs '.image.result = "failure"')"
expect_result "image cancelled" fail pull_request true "$(needs '.image.result = "cancelled"')"
expect_result "changes failed, image skipped" fail pull_request false \
	"$(needs '.changes.result = "failure" | .image.result = "skipped"')"
expect_result "pre-commit-all skipped" fail pull_request false "$(needs '."pre-commit-all".result = "skipped"')"
expect_result "conventional-commits skipped on a push" pass push true "${no_commits}"
expect_result "conventional-commits skipped on a pull request" fail pull_request true "${no_commits}"
expect_result "no needs at all" fail push true '{}'
expect_result "an empty NEEDS" fail push true ""
expect_result "no event" fail "" true "${all}"
expect_result "needs that is no object" fail push true '[]'
for job in pre-commit-all conventional-commits changes image; do
	expect_result "${job} missing from needs" fail push true "$(needs "del(.\"${job}\")")"
done
expect_result "an additional job succeeded" pass push true "$(needs '.extra.result = "success"')"
expect_result "an additional job failed" fail push true "$(needs '.extra.result = "failure"')"

# --- The wiring in ci.yaml -----------------------------------------------------------------------

# The block of job $1: the lines after its key, up to the next line at the same indentation.
job_block() {
	awk -v key="  $1:" '$0 == key { inside = 1; next } inside && /^  [^ ]/ { exit } inside' "${WORKFLOW}"
}

# Job $1 holds the whole consecutive lines $3.
expect_wired() {
	local job=$1 name=$2 lines=$3 block
	block="$(job_block "${job}")"
	if [[ $'\n'"${block}"$'\n' == *$'\n'"${lines}"$'\n'* ]]; then
		pass "ci.yaml: ${job}: ${name}"
	else
		fail "ci.yaml: ${job}: ${name}: these lines are not in the job:"$'\n'"${lines}"
	fi
}

# The ${{ }} and ${ } below are the workflow's own text.
# shellcheck disable=SC2016
{
	expect_wired changes "the image output" '    outputs:
      image: ${{ steps.diff.outputs.image }}'
	expect_wired changes "both parents of the merge commit" '          fetch-depth: 2'
	expect_wired changes "the decision" '        id: diff
        run: scripts/ci-changes.sh "${GITHUB_EVENT_NAME}" "${GITHUB_OUTPUT}"'
	expect_wired image "the skip" '    needs: changes
    if: github.event_name != '"'pull_request'"' || needs.changes.outputs.image != '"'false'"
	expect_wired ci-result "always runs, after every gating job" '    if: always()
    needs:
      - pre-commit-all
      - conventional-commits
      - changes
      - image'
	expect_wired ci-result "the verdict" '        env:
          NEEDS: ${{ toJSON(needs) }}
          EVENT: ${{ github.event_name }}
          IMAGE: ${{ needs.changes.outputs.image }}
        run: scripts/ci-result.sh'
}
if [[ "$(job_block ci-result)" == *"uses: actions/checkout@"*"run: scripts/ci-result.sh"* ]]; then
	pass "ci.yaml: ci-result: checks out before the verdict"
else
	fail "ci.yaml: ci-result: no checkout before scripts/ci-result.sh"
fi

if ((failures > 0)); then
	echo "${failures} CI gate check(s) failed." >&2
	exit 1
fi
echo "The CI gates decide as they should."
