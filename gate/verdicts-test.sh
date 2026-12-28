#!/usr/bin/env bash
# verdicts-test.sh: tests verdicts.sh, which decides if a gate ends well. Each
# row is a small gate of its own: a process that loads the file, does what the
# row says and ends through the same kind of exit trap as the real ones. The
# last rows put a mistake in a copy of the file, and the gate that has to end
# badly ends well there.
#
# Usage: ./gate/verdicts-test.sh    (from any folder)
set -euo pipefail
export LC_ALL=C

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
WORK="$(mktemp -d "${TMPDIR:-/tmp}/verdicts-test.XXXXXX")"
trap 'rm -rf "${WORK}"' EXIT
cp "${HERE}/verdicts.sh" "${WORK}/verdicts.sh"

ROWS=0; FAILING=0
row() { # row <number> <expected> <got> <what it says>
	ROWS=$((ROWS + 1))
	if [ "$2" = "$3" ]; then
		echo "ROW $1: PASS $4"
	else
		FAILING=$((FAILING + 1))
		echo "ROW $1: FAILING $4; expected <$2>, got <$3>"
	fi
}

# gate_of <file> <what it does>: runs a gate that loads that file of the work
# folder, and prints its status and the last line that it says.
gate_of() {
	local rc=0
	WORK="${WORK}" bash -c '
		set -euo pipefail
		source "${WORK}/$1"
		cleanup() {
			local rc=$?
			emit_final_verdict || { [ "${rc}" -ne 0 ] || rc=1; }
			exit "${rc}"
		}
		trap cleanup EXIT
		eval "$2"
	' gate "$1" "$2" > "${WORK}/said" 2>&1 || rc=$?
	printf '%s|%s' "${rc}" "$(tail -1 "${WORK}/said")"
}
gate() { gate_of verdicts.sh "$1"; }

TWO='EXPECTED="A.one A.two"; RUN_STARTED=1'
GOOD="${TWO}; begin_check; pass one; end_check A.one; begin_check; end_check A.two; COMPLETED=1"

row 1 "0|gate: all checks passed (A.one A.two)" "$(gate "${GOOD}")" "every expected check passes and the run gets to its end: 0"
row 2 "0|gate: all checks passed on the hosts (A.one A.two)" "$(gate "ALL_PASSED='all checks passed on the hosts'; ${GOOD}")" "a gate can say it with words of its own"
row 3 "1|gate: NOT A SUCCESS; checks without a passing verdict: A.one(fail)" "$(gate "${TWO}; begin_check; fail one; pass one; end_check A.one; record_verdict A.two pass; COMPLETED=1")" "one fail inside a check is enough"
row 4 "1|gate: NOT A SUCCESS; checks without a passing verdict: A.two(none)" "$(gate "${TWO}; record_verdict A.one pass; COMPLETED=1")" "a check without a verdict is not a pass"
row 5 "1|gate: NOT A SUCCESS; the run did not reach a clean completion" "$(gate "${TWO}; record_verdict A.one pass; record_verdict A.two pass; exit 0")" "a run that stops before its end fails, even with every verdict in pass"
row 6 "1|gate: NOT A SUCCESS; checks without a passing verdict: A.one(fail)" "$(gate "${TWO}; record_verdict A.one fail; record_verdict A.one pass; record_verdict A.two pass; COMPLETED=1")" "a later pass does not hide a fail"
row 7 "1|gate: NOT A SUCCESS; checks without a passing verdict: A.one(none)" "$(gate "${TWO}; not_run A.one 'for this row'; record_verdict A.one pass; record_verdict A.two pass; COMPLETED=1")" "nor a check that did not run"
row 8 " A.one=none " "$(source "${WORK}/verdicts.sh"; not_run A.one "for this row" 2>/dev/null; begin_check; end_check A.one; printf '%s' "${VERDICTS}")" "ending a check that did not run adds no second word for it"
row 9 "1|gate: NOT A SUCCESS; checks without a passing verdict: A.one(none) A.two(none)" "$(gate "${TWO}; stop 'for this row'")" "stop ends the gate with 1"
row 10 "143|gate: NOT A SUCCESS; checks without a passing verdict: A.two(none)" "$(gate "trap 'exit 143' TERM; ${TWO}; record_verdict A.one pass; kill -TERM \$\$; sleep 5; COMPLETED=1")" "a signal keeps its status"
row 11 "1|gate: NOT A SUCCESS; the run ended before its first check" "$(gate 'RUN_STARTED=1')" "a run that had begun and expected nothing fails"
row 12 "2|usage" "$(gate 'echo usage; exit 2')" "before the run begins nothing is said, and the status stays"

# ---- with a mistake in the file ----

# with <old> <new> <what it does>: the same, over a copy with that change.
with() {
	rm -f "${WORK}/changed.sh"
	/usr/bin/python3 - "${WORK}/verdicts.sh" "${WORK}/changed.sh" "$1" "$2" <<'PYTHON'
import sys
source, copy, old, new = sys.argv[1:]
text = open(source, encoding='utf-8').read()
if text.count(old) != 1:
    sys.exit('the text of the mistake is there %d times and not once: %r' % (text.count(old), old))
open(copy, 'w', encoding='utf-8').write(text.replace(old, new))
PYTHON
	gate_of changed.sh "$3" | cut -d'|' -f1
}

row 13 "0" "$(with '[ "${COMPLETED}" -eq 1 ] && ' '' "${TWO}; record_verdict A.one pass; record_verdict A.two pass; exit 0")" "without its look at COMPLETED, the gate of row 5 ends well"
row 14 "0" "$(with '		*" $1=none "*) printf none ;;
' '' "${TWO}; not_run A.one 'for this row'; record_verdict A.one pass; record_verdict A.two pass; COMPLETED=1")" "without the none before the pass, so does the one of row 7"
row 15 "0" "$(with 'fail() { CHECK_FAILED=1; ' 'fail() { ' "${TWO}; begin_check; fail one; end_check A.one; record_verdict A.two pass; COMPLETED=1")" "and with a fail that is only printed, the one of row 3"

echo "RESULT: ${ROWS} rows, ${FAILING} failing"
[ "${FAILING}" -eq 0 ]
