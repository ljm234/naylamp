#!/usr/bin/env bash
# verdicts.sh: how a gate keeps the verdicts of its checks, and what it says at
# the end. Every gate loads it.
#
#   EXPECTED="A.one A.two"  the checks that this run has to pass
#   RUN_STARTED=1           from here on, a run that ends without them has failed
#   begin_check             a check begins, and nothing has failed in it yet
#   pass, fail              what it finds. One fail is enough
#   end_check A.one         keeps its verdict
#   COMPLETED=1             after the last check
#
# The exit trap of the gate calls emit_final_verdict, which returns 0 only when
# the run got to its end and every expected check passed. So a run that stopped
# half way, or that left a check without a verdict, cannot end well.

VERDICTS=" "
EXPECTED=""
RUN_STARTED=0
COMPLETED=0
CHECK_FAILED=0
# How the last line of a run that passed begins.
ALL_PASSED="all checks passed"

note() { echo "gate: $*"; }
pass() { echo "gate: PASS $*"; }
fail() { CHECK_FAILED=1; echo "gate: FAIL $*" >&2; }
stop() { echo "gate: STOP $*" >&2; exit 1; }

# verdict_of <check>: fail, none or pass. A fail wins over a none, and a none
# over a pass. So a check that did not run stays that way, even if a later line
# marks it pass.
record_verdict() { VERDICTS="${VERDICTS}$1=$2 "; }
verdict_of() {
	case "${VERDICTS}" in
		*" $1=fail "*) printf fail ;;
		*" $1=none "*) printf none ;;
		*" $1=pass "*) printf pass ;;
		*) printf none ;;
	esac
}

# end_check <check>: one that was already given as not run keeps that word, so
# that the seal of a run has one word for it and not two.
begin_check() { CHECK_FAILED=0; }
end_check() {
	if [ "${CHECK_FAILED}" -ne 0 ]; then
		record_verdict "$1" fail
	elif [ "$(verdict_of "$1")" != none ] || [[ "${VERDICTS}" != *" $1="* ]]; then
		record_verdict "$1" pass
	fi
}

# not_run <check> <why>: the check was not made, which is neither a pass nor a
# fail.
not_run() {
	local id="$1"
	shift
	record_verdict "${id}" none
	echo "gate: NOT RUN ${id}: $*" >&2
}

# emit_final_verdict prints a line for each expected check, and the last one of
# the run. With no expected checks it returns 0 only if the run had not started,
# as with a wrong subcommand. After that it is a failure: a signal that came
# before the first check would otherwise end the gate with status 0.
emit_final_verdict() {
	local id v bad=""
	if [ -z "${EXPECTED}" ]; then
		[ "${RUN_STARTED}" -eq 0 ] && return 0
		echo "gate: NOT A SUCCESS; the run ended before its first check" >&2
		return 1
	fi
	for id in ${EXPECTED}; do
		v="$(verdict_of "${id}")"
		echo "gate: verdict ${id} = ${v}" >&2
		[ "${v}" = pass ] || bad="${bad} ${id}(${v})"
	done
	if [ "${COMPLETED}" -eq 1 ] && [ -z "${bad}" ]; then
		echo "gate: ${ALL_PASSED} (${EXPECTED})"
		return 0
	fi
	if [ -n "${bad}" ]; then
		echo "gate: NOT A SUCCESS; checks without a passing verdict:${bad}" >&2
	else
		echo "gate: NOT A SUCCESS; the run did not reach a clean completion" >&2
	fi
	return 1
}
