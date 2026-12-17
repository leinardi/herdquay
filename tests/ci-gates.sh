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
# Checks how CI decides which jobs may be skipped: ci.yaml's wiring to gh-composite-actions'
# ci-changes and ci-result (which have their own tests there), the rules that decide
# (.github/ci-changes.rules), and the one Python release CI shares with the pre-commit warm-up. Each
# check is then shown to fail on an altered copy of the real files. Needs git, no image and no
# network. Run by the ci-gates pre-commit hook, so by make check and CI's pre-commit-all.
#
# It reads the workflows as text, in the block style prettier keeps them in.
#
# Usage: tests/ci-gates.sh

set -euo pipefail

# Paths are bytes, as ci-changes reads them.
export LC_ALL=C

REPO_ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "${REPO_ROOT}"

# The reviewdog jobs: annotation only, so ci-result does not need them. Every other job is a gate.
ANNOTATE_ONLY=" actionlint pre-commit-hooks markdownlint shellcheck yamllint "

failures=0
pass() { printf '  ok    %s\n' "$*"; }
fail() {
	printf '  FAIL  %s\n' "$*" >&2
	failures=$((failures + 1))
}

problems=()
problem() { problems+=("$*"); }

# --- Reading a workflow --------------------------------------------------------------------------

# The jobs of the workflow $1, one per line.
job_names() {
	awk '/^jobs:/ { inside = 1; next } inside && /^[^ #]/ { exit }
		inside && /^  [^ #]/ { sub(/:.*/, ""); print $1 }' <<<"$1"
}

# The lines of job $2 of the workflow $1, without the comments and the blank ones.
job_block() {
	awk -v key="  $2:" '/^ *(#|$)/ { next } $0 == key { inside = 1; next }
		inside && /^ ? ?[^ ]/ { exit } inside' <<<"$1"
}

# The value of the job's own key $2, written on one line, in the job block $1.
job_value() {
	sed -n "s/^    $2: *//p" <<<"$1"
}

# The jobs listed under needs in the job block $1, one per line.
needs_list() {
	awk '/^    needs:$/ { inside = 1; next } inside && /^      - / { print $2; next } inside { exit }' <<<"$1"
}

# The lines of block $1 that set one of the keys $2 (a | list), for the job or for a step.
lines_setting() {
	grep -E "^ +(- )?($2):" <<<"$1" || true
}

# The words of $1, sorted, on one line.
sorted() {
	tr ' ' '\n' <<<"$1" | sed '/^$/d' | sort | paste -sd ' ' -
}

# Whether the text $1 holds the whole consecutive lines $2.
has_lines() {
	[[ $'\n'"$1"$'\n' == *$'\n'"$2"$'\n'* ]]
}

# --- The checks, each adding what is wrong to problems -------------------------------------------

# ci-result: runs always, judges without a condition, and expects exactly the gates it needs. A gate
# it neither needs nor lists would fail without failing it, so every job that is not annotation only
# must be there. $1 is ci.yaml.
check_result() {
	local ci=$1 block name gates="" needs jobs conditions
	block="$(job_block "${ci}" ci-result)"
	if [[ -z ${block} ]]; then
		problem "ci.yaml has no ci-result job"
		return
	fi
	while IFS= read -r name; do
		[[ ${name} == ci-result || ${ANNOTATE_ONLY} == *" ${name} "* ]] || gates+=" ${name}"
	done < <(job_names "${ci}")
	gates="$(sorted "${gates}")"
	needs="$(sorted "$(needs_list "${block}")")"
	jobs="$(sorted "$(sed -n 's/^          jobs: *//p' <<<"${block}")")"
	[[ ${needs} == "${gates}" ]] || problem "ci-result needs '${needs}', but the gates are '${gates}'"
	[[ ${jobs} == "${needs}" ]] || problem "ci-result expects '${jobs}', but needs '${needs}'"

	[[ $(job_value "${block}" if) == "always()" ]] ||
		problem "ci-result does not run if: always(), so a failed job skips it and it counts as passing"
	conditions="$(lines_setting "${block}" 'if|continue-on-error' | sed '/^    if:/d')"
	[[ -z ${conditions} ]] || problem "ci-result's verdict has a condition, or may fail:${conditions}"

	[[ $(grep -cE '^ +(- )?uses: leinardi/gh-composite-actions/ci-result@' <<<"${block}") == 1 ]] ||
		problem "ci-result does not use the ci-result action once"
	# The workflow's own text, not an expansion.
	# shellcheck disable=SC2016
	has_lines "${block}" '          needs: ${{ toJSON(needs) }}' || problem "ci-result does not pass its needs"
	has_lines "${block}" "          skips: conventional-commits:non-pr image:code" ||
		problem "ci-result accepts other skips than conventional-commits off a pull request and image on code"
}

# The other gates: changes decides on every run from both parents of the merge commit, image is
# skipped only on its explicit false, conventional-commits off a pull request, and no other gate has
# a condition or may fail. $1 is ci.yaml.
check_gates() {
	local ci=$1 block name want
	block="$(job_block "${ci}" changes)"
	[[ ${block} == *"uses: actions/checkout@"*"uses: leinardi/gh-composite-actions/ci-changes@"* ]] ||
		problem "changes does not check out and then use the ci-changes action"
	has_lines "${block}" "          fetch-depth: 2" || problem "changes does not fetch both parents (fetch-depth: 2)"
	has_lines "${block}" "        id: changes" || problem "changes has no step with the id changes"
	[[ -z $(lines_setting "${block}" 'if|needs|ref|rules-file') ]] ||
		problem "changes has an if, needs, ref or rules-file: it must decide on every run, from the run's commit"
	# The workflow's own text, not an expansion.
	# shellcheck disable=SC2016
	has_lines "${block}" '    outputs:
      code: ${{ steps.changes.outputs.code }}' || problem "changes does not declare its code output"

	block="$(job_block "${ci}" image)"
	[[ $(job_value "${block}" needs) == changes ]] || problem "image does not need changes, so it reads no decision"

	while IFS= read -r name; do
		[[ ${name} != ci-result && ${ANNOTATE_ONLY} != *" ${name} "* ]] || continue
		block="$(job_block "${ci}" "${name}")"
		# The workflow's own text, not an expansion.
		# shellcheck disable=SC2016
		case "${name}" in
		image) want='${{ !cancelled() && needs.changes.outputs.code != '"'false'"' }}' ;;
		conventional-commits) want="github.event_name == 'pull_request'" ;;
		*) want="" ;;
		esac
		[[ $(job_value "${block}" if) == "${want}" ]] || problem "${name}'s if is not '${want}'"
		[[ -z $(lines_setting "${block}" continue-on-error) ]] ||
			problem "${name} has continue-on-error: its failure would count as success"
	done < <(job_names "${ci}")
}

# One exact Python in ci.yaml ($1) and the pre-commit warm-up ($2): it is part of the cache's key.
# The inline-comment actions set up a floating one when they are given none.
check_python() {
	local ci warm_up users pins
	users="$(grep -cE '^ +(- )?uses: (actions/setup-python@|leinardi/gha-pre-commit-reviewdog-actions/)' <<<"$1" || true)"
	pins="$(grep -cE '^ +python-version:' <<<"$1" || true)"
	((users == pins)) || problem "ci.yaml: ${users} steps set up Python, ${pins} name its release"
	ci="$(sed -nE 's/^ +python-version: *"?([^"]*)"?$/\1/p' <<<"$1" | sort -u)"
	warm_up="$(sed -nE 's/^ +python_version: *"?([^"]*)"?$/\1/p' <<<"$2")"
	[[ ${ci} =~ ^[0-9]+\.[0-9]+\.[0-9]+$ && ${ci} == "${warm_up}" ]] ||
		problem "ci.yaml's Python '${ci}' and the warm-up's '${warm_up}' are not one exact release"
}

# Reads the rules file's text $1 into RULE_GLOBS and RULE_OUTPUTS, refusing what ci-changes refuses.
load_rules() {
	local line
	RULE_GLOBS=()
	RULE_OUTPUTS=()
	while IFS= read -r line; do
		[[ ! ${line} =~ ^[[:blank:]]*(#.*)?$ ]] || continue
		if [[ ! ${line} =~ ^(none|(code|deps|heavy)(,(code|deps|heavy))*)[[:blank:]]+([A-Za-z0-9._/@+*-]|[A-Za-z0-9._/@+*-][A-Za-z0-9._/@+*\ -]*[A-Za-z0-9._/@+*-])$ ]]; then
			problem "ci-changes.rules: not '<outputs> <glob>': ${line}"
		elif [[ -z ${BASH_REMATCH[5]//\*/} ]]; then
			problem "ci-changes.rules: matches every path: ${line}"
		else
			RULE_OUTPUTS+=("${BASH_REMATCH[1]}")
			RULE_GLOBS+=("${BASH_REMATCH[5]}")
		fi
	done <<<"$1"
}

# Sets OUTPUTS to what the first rule that matches path $1 names, or to "no rule".
match_rule() {
	local index
	OUTPUTS="no rule"
	for index in "${!RULE_GLOBS[@]}"; do
		# The glob is meant to be one: load_rules checked its characters.
		# shellcheck disable=SC2053
		if [[ $1 == ${RULE_GLOBS[index]} ]]; then
			OUTPUTS="${RULE_OUTPUTS[index]}"
			return
		fi
	done
}

# The rules $1 know every tracked file (the arguments after them), and judge the paths below right.
check_rules() {
	local path want
	load_rules "$1"
	shift
	(($# > 0)) || problem "no tracked file to judge: the check would pass on nothing"
	for path in "$@"; do
		match_rule "${path}"
		[[ ${OUTPUTS} != "no rule" ]] || problem "ci-changes.rules: no rule matches ${path}"
	done
	while read -r want path; do
		match_rule "${path}"
		[[ ${OUTPUTS} == "${want//_/ }" ]] ||
			problem "ci-changes.rules: ${path} gets ${OUTPUTS}, not ${want//_/ }"
	done <<'PATHS'
none README.md
none docs/release.md
none .agents/skills/adversarial-review/SKILL.md
none .trivyignore.yaml
none .pre-commit-config.yaml
none .github/workflows/release.yaml
code Dockerfile
code .dockerignore
code droast.toml
code container/bin/herdquay
code container/x.md
code tests/smoke.sh
code scripts/local-secrets.sh
code compose.yaml
code .github/workflows/ci.yaml
no_rule unknown
no_rule unknown/x.md
no_rule .github/workflows/unknown.yaml
PATHS
}

# Every check on the texts $1 (ci.yaml), $2 (the warm-up) and $3 (the rules), and the tracked files
# after them.
check_all() {
	problems=()
	check_result "$1"
	check_gates "$1"
	check_python "$1" "$2"
	check_rules "${@:3}"
}

# --- The repository's own files ------------------------------------------------------------------

ci="$(<.github/workflows/ci.yaml)"
warm_up="$(<.github/workflows/pre-commit-warmup.yaml)"
rules="$(<.github/ci-changes.rules)"
tracked=()
while IFS= read -r -d '' path; do tracked+=("${path}"); done < <(git ls-files -z)

check_all "${ci}" "${warm_up}" "${rules}" "${tracked[@]}"
for found in "${problems[@]}"; do fail "${found}"; done
((${#problems[@]} > 0)) || pass "ci.yaml, the warm-up and the rules, over ${#tracked[@]} tracked files"

# --- The negative controls -----------------------------------------------------------------------

# With the first $3 replaced by $4 in the file $2 (ci, warm_up or rules), some problem holds $1.
expect_problem() {
	local want=$1 file=$2 from=$3 to=$4 altered
	altered="${!file/"${from}"/"${to}"}"
	if [[ ${altered} == "${!file}" ]]; then
		fail "control '${want}': '${from}' is not in ${file}"
		return
	fi
	case "${file}" in
	ci) check_all "${altered}" "${warm_up}" "${rules}" "${tracked[@]}" ;;
	warm_up) check_all "${ci}" "${altered}" "${rules}" "${tracked[@]}" ;;
	rules) check_all "${ci}" "${warm_up}" "${altered}" "${tracked[@]}" ;;
	esac
	expect_found "${want}"
}

# Some problem of the last check_all holds $1.
expect_found() {
	if [[ $(printf '%s\n' "${problems[@]}") == *"$1"* ]]; then
		pass "refused: $1"
	else
		fail "not refused: $1; found: ${problems[*]:-nothing}"
	fi
}

verdict="        uses: leinardi/gh-composite-actions/ci-result@"
decision="        uses: leinardi/gh-composite-actions/ci-changes@"

expect_problem "but the gates are" ci $'      - changes\n      - image\n' $'      - changes\n'
expect_problem "but the gates are" ci $'\njobs:\n' $'\njobs:\n  new-gate:\n    runs-on: ubuntu-latest\n'
expect_problem "ci-result expects" ci "conventional-commits changes image" "conventional-commits changes"
expect_problem "ci-result does not run if: always()" ci $'    if: always()\n' ""
expect_problem "ci-result's verdict has a condition" ci "${verdict}" $'        if: github.ref != \'\'\n'"${verdict}"
expect_problem "ci-result's verdict has a condition" ci "${verdict}" $'        continue-on-error: true\n'"${verdict}"
expect_problem "does not use the ci-result action once" ci "${verdict}" "        uses: example/ci-result@"
expect_problem "does not pass its needs" ci "toJSON(needs)" "toJSON(needs.changes)"
expect_problem "accepts other skips" ci "image:code" "image,pre-commit-all:code"
expect_problem "then use the ci-changes action" ci "${decision}" "        uses: example/ci-changes@"
expect_problem "does not fetch both parents" ci "          fetch-depth: 2" "          fetch-depth: 1"
expect_problem "no step with the id changes" ci "        id: changes" "        id: diff"
expect_problem "must decide on every run" ci "${decision}" $'        if: github.actor != \'\'\n'"${decision}"
expect_problem "does not declare its code output" ci "steps.changes.outputs.code" "steps.changes.outputs.image"
expect_problem "image does not need changes" ci $'    needs: changes\n' ""
expect_problem "image's if is not" ci "needs.changes.outputs.code != 'false'" "needs.changes.outputs.code == 'true'"
expect_problem "pre-commit-all's if is not" ci $'  pre-commit-all:\n' $'  pre-commit-all:\n    if: github.actor != \'\'\n'
expect_problem "image has continue-on-error" ci $'  image:\n' $'  image:\n    continue-on-error: true\n'
expect_problem "are not one exact release" ci 'python-version: "' 'python-version: "9'
expect_problem "name its release" ci $'          python-version: "' $'          other: "'
expect_problem "are not one exact release" warm_up "python_version:" "other:"
expect_problem "no rule matches Dockerfile" rules $'code  Dockerfile\n' ""
expect_problem "container/x.md gets none, not code" rules "none  README.md" "none  *.md"
expect_problem "not '<outputs> <glob>'" rules "code  Dockerfile" "image  Dockerfile"
expect_problem "matches every path" rules "code  Dockerfile" "code  *"

check_all "${ci}" "${warm_up}" "${rules}" "${tracked[@]}" new-file
expect_found "no rule matches new-file"
check_all "${ci}" "${warm_up}" "${rules}"
expect_found "the check would pass on nothing"

if ((failures > 0)); then
	echo "${failures} CI gate check(s) failed." >&2
	exit 1
fi
echo "The CI gates are wired as they should be."
