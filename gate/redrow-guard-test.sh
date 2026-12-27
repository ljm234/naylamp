#!/usr/bin/env bash
# redrow-guard-test.sh: tests that gate/p1.sh tells an output that was cut short
# from a whole one.
#
# A red row of p1.sh says that its mutation survived when the text it expects is
# not in the output. That is only true of a run that ended. If the machine that
# launched it went to sleep half way, the output is cut and does not have the
# text either.
#
# finished_cleanly and red_checks are taken from gate/p1.sh each time. The rows
# give them outputs in the form of `go test -v` that are written here:
#
#   whole     one that ends says ENDED, whatever way it ends
#   prefix    the same one, cut after each of its lines, says CUT
#   ssh       so does one that was cut and has at its end what ssh says then
#   middle    and one that has the closing line of a package before the cut
#   call-*    what red_checks concludes. Of a cut output, NOT RUN, with the
#             expected text in it or without it. Of a whole one, that the row is
#             red, or that the mutation survived
#
# Usage: ./gate/redrow-guard-test.sh    (from any folder)
# Exit:  0 when every row holds
#
# shellcheck disable=SC2034  # the functions under test read what the rows set
set -euo pipefail
export LC_ALL=C

# The first line names the bench, which tells a saved run from a text that
# quotes its rows.
echo "BENCH: redrow-guard-test"

P1="$(cd "$(dirname "$0")" && pwd)/p1.sh"
WORK="$(mktemp -d "${TMPDIR:-/tmp}/redrow-guard-test.XXXXXX")"
ROWS=0
FAILING=0
WHOLE=0

# In bash 3.2 a script that stops under set -e exits through an EXIT trap with
# status 0. Only a run that reached its total may end well.
leave() {
	rm -rf -- "${WORK}"
	if [ "${WHOLE}" -ne 1 ]; then
		echo "redrow-guard-test: stopped before its total, so the rows above are not a result" >&2
		exit 1
	fi
}
trap leave EXIT
trap 'exit 1' HUP INT TERM

# row <name> <what it shows> <expected> <found>
row() {
	ROWS=$((ROWS + 1))
	if [ "$3" = "$4" ]; then
		echo "$1: OK, $2"
		return
	fi
	FAILING=$((FAILING + 1))
	echo "$1: FAILING, not shown: $2. Expected [$3], found [$4]" >&2
}

# A function that was renamed or removed is not found, and then nothing here is
# tested.
for name in finished_cleanly red_checks; do
	sed -n "/^${name}() {/,/^}/p" "${P1}" > "${WORK}/${name}.sh"
	grep -q "^${name}() {" "${WORK}/${name}.sh" || {
		echo "redrow-guard-test: ${name} is not in gate/p1.sh, so there is nothing to test" >&2; exit 1; }
	# shellcheck source=/dev/null
	. "${WORK}/${name}.sh"
done
says() { if finished_cleanly "$1"; then echo ENDED; else echo CUT; fi; }

# ---- finished_cleanly ----

lines() { printf '%s\n' "$@"; }
lines '=== RUN   TestPoint' '    point_test.go:10: upserted 10000 / 60009' \
	'    point_test.go:12: P1.point: broken' '--- FAIL: TestPoint (1.00s)' > "${WORK}/start"

found=""
for end in PASS FAIL "$(printf 'ok  \tnaylamp/engine/hnsw\t1.204s')"; do
	{ cat "${WORK}/start"; printf '%s\n' "${end}"; } > "${WORK}/ended"
	found="${found}$(says "${WORK}/ended") "
done
{ cat "${WORK}/start"; printf 'FAIL\n\n \n'; } > "${WORK}/ended"
row whole 'an output that ends with PASS, with FAIL or with the line of its package says ENDED, also with blank lines after it' \
	"ENDED ENDED ENDED ENDED" "${found}$(says "${WORK}/ended")"

lines "$(cat "${WORK}/start")" FAIL > "${WORK}/ended"
total="$(grep -c . "${WORK}/ended")"
found=""
n=0
while [ "${n}" -le "${total}" ]; do
	awk -v n="${n}" 'NR <= n' "${WORK}/ended" > "${WORK}/cut"
	found="${found}$(says "${WORK}/cut") "
	n=$((n + 1))
done
row prefix 'cut after each of its lines, and before the first one, it says CUT, and only whole it says ENDED' \
	"CUT CUT CUT CUT CUT ENDED " "${found}"

lines "$(cat "${WORK}/start")" 'client_loop: send disconnect: Broken pipe' > "${WORK}/cut"
row ssh 'one that was cut says CUT when ssh wrote its own line after it' CUT "$(says "${WORK}/cut")"

{ printf 'ok  \tnaylamp/engine/vector\t0.004s\n'; cat "${WORK}/start"; } > "${WORK}/cut"
row middle 'one that was cut says CUT when an earlier package had ended' CUT "$(says "${WORK}/cut")"

# ---- red_checks ----
# It has to ask finished_cleanly before it concludes anything. What builds the
# mutant and what reaches a host are left out, and the output of the run is the
# file that is given.

# conclusion <output>: what red_checks says of it, in two words at most.
conclusion() {
	(
		OUT_LOCAL="${WORK}"
		MUT_ROOT="${WORK}"
		RED_NODE=1
		REMOTE_DIR=none
		output="$1"
		build_mutant() { :; }
		copy_to() { :; }
		run_on() { :; }
		run_test() { cat "${output}"; }
		refused_on_host() { return 1; }
		note() { :; }
		pass() { printf 'pass %s\n' "$*"; }
		fail() { printf 'fail %s\n' "$*"; }
		red_checks P1.red.test test none none 1s 'P1\.test: broken' none
	) > "${WORK}/said" 2>&1 || true
	# More than one line would be more than one conclusion.
	if [ "$(grep -c . "${WORK}/said" || true)" != 1 ]; then echo "no single conclusion"
	elif grep -q '^fail P1.red.test: NOT RUN\.' "${WORK}/said"; then echo "NOT RUN"
	elif grep -q '^fail P1.red.test: SURVIVED\.' "${WORK}/said"; then echo SURVIVED
	elif grep -q '^pass P1.red.test: red as written\.' "${WORK}/said"; then echo RED
	else echo "another answer"
	fi
}

lines '=== RUN   TestX' '    x_test.go:1: P1.test: broken' '--- FAIL: TestX (1.00s)' FAIL > "${WORK}/whole-with"
lines '=== RUN   TestX' '    x_test.go:1: another check failed' '--- FAIL: TestX (1.00s)' FAIL > "${WORK}/whole-without"
head -n 2 "${WORK}/whole-with" > "${WORK}/cut-with"
head -n 2 "${WORK}/whole-without" > "${WORK}/cut-without"
row call-1 'red_checks concludes nothing from a cut output without the expected text' "NOT RUN" "$(conclusion "${WORK}/cut-without")"
row call-2 'and nothing from a cut output that has it' "NOT RUN" "$(conclusion "${WORK}/cut-with")"
row call-3 'of a whole output with the expected text it says that the row is red' RED "$(conclusion "${WORK}/whole-with")"
row call-4 'and of a whole one without it, that the mutation survived' SURVIVED "$(conclusion "${WORK}/whole-without")"

WHOLE=1
echo "RESULT: ${ROWS} rows, ${FAILING} failing"
[ "${FAILING}" -eq 0 ]
