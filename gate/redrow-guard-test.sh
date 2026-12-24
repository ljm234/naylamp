#!/bin/sh
# redrow-guard-test.sh: tests finished_cleanly of gate/p1.sh, the check that a
# run ended before anything is concluded from it.
#
# A red row says that its mutation survived when the text it expects is not in
# the output. That is only true of a run that ended. If the machine that
# launched it went to sleep half way, the output is cut and does not have the
# text either.
#
# The function is taken from gate/p1.sh each time, and it is tested on the saved
# outputs of two runs on real machines:
#   gate/out/p1-20260826T214025Z-63564  nine outputs, all whole
#   gate/out/p1-20260829T051448Z-46398  nine outputs, eight whole and one cut
#
# The rows:
#   green   every whole output says ENDED
#   red     the one that was cut, red-relleno.txt, says CUT. A whole one that is
#           cut here says CUT too, and the two answers have to differ
#   call    red_checks of gate/p1.sh gives its conclusion on four short outputs
#           written here. For the two that are cut it has to say NOT RUN, with
#           the expected text in them and without it. For the two that are whole
#           it has to say that the row is red, or that the mutation survived
#
# Usage: ./gate/redrow-guard-test.sh    (from any folder)
# Exit:  0 if every row holds
#
# It reads the saved outputs and works in a temporary folder that it removes. It
# starts no machine and changes nothing under gate/out.

set -eu

# The first line names the bench, which tells a saved run from a
# text that quotes its rows.
echo "BENCH: redrow-guard-test"

RAIZ=$(cd "$(dirname "$0")/.." && pwd)
GUION="${RAIZ}/gate/p1.sh"
A26="${RAIZ}/gate/out/p1-20260826T214025Z-63564"
A29="${RAIZ}/gate/out/p1-20260829T051448Z-46398"
CORTADO="${A29}/red-relleno.txt"

[ -r "${GUION}" ] || { echo "test: cannot find ${GUION}" >&2; exit 2; }

CAJON=$(mktemp -d "${TMPDIR:-/tmp}/redrow-guard-test.XXXXXX")
# Each row leaves a line in ROW_LOG, and the total at the end is counted from
# it. In bash 3.2 a script that stops under set -e or set -u exits through an
# EXIT trap with status 0, so COMPLETO says whether the run reached its total.
ROW_LOG="${CAJON}/bench-rows"
: > "${ROW_LOG}"
anota_fila() { printf '%s\n' "$1" >> "${ROW_LOG}"; }
COMPLETO=0
limpia_y_cierra() {
	if [ "${COMPLETO}" -ne 1 ]; then
		echo "test: stopped before its total, so the rows above are not a result" >&2
		find "$CAJON" -mindepth 1 -delete 2>/dev/null || true; rmdir "$CAJON" 2>/dev/null || true
		exit 1
	fi
	find "$CAJON" -mindepth 1 -delete 2>/dev/null || true; rmdir "$CAJON" 2>/dev/null || true
}
trap limpia_y_cierra EXIT

# If the function is renamed or removed, nothing is found and the test says so.
sed -n '/^finished_cleanly() {/,/^}/p' "${GUION}" > "${CAJON}/fn.sh"
if ! grep -q '^finished_cleanly() {' "${CAJON}/fn.sh"; then
	echo "test: finished_cleanly is not in gate/p1.sh, so there is nothing to test" >&2
	exit 1
fi
. "${CAJON}/fn.sh"

fallos=0
di() { printf '%s\n' "$1"; }
verdicto() { finished_cleanly "$1" && echo ENDED || echo CUT; }

# ---- green: every whole output of the two runs says ENDED ----
enteros=0
malos=0
for f in "${A26}"/red-*.txt "${A29}"/red-*.txt; do
	[ -r "${f}" ] || continue
	[ "${f}" = "${CORTADO}" ] && continue
	enteros=$((enteros + 1))
	if [ "$(verdicto "${f}")" != ENDED ]; then
		di "green: FAILING, $(basename "$(dirname "${f}")")/$(basename "${f}") does not say ENDED" >&2
		# The outputs are counted here and the row fails once, however
		# many of them are wrong.
		malos=$((malos + 1))
	fi
done
# Without a minimum, an empty or renamed folder would give no output at all and
# the row would pass with nothing looked at.
if [ "${enteros}" -lt 17 ]; then
	anota_fila FAILING
	di "green: FAILING, only ${enteros} whole outputs of the two runs were found, and there are 17" >&2
	fallos=$((fallos + 1))
elif [ "${malos}" -eq 0 ]; then
	anota_fila OK; di "green: OK, the ${enteros} whole outputs of the two runs say ENDED"
else
	anota_fila FAILING
	di "green: FAILING, ${malos} of the ${enteros} whole outputs do not say ENDED" >&2
	fallos=$((fallos + 1))
fi

# ---- red 1: the output that was really cut ----
if [ ! -r "${CORTADO}" ]; then
	anota_fila FAILING
	di "red:   FAILING, ${CORTADO} is not there" >&2
	fallos=$((fallos + 1))
elif ! grep -q 'upserted 30000 / 60009' "${CORTADO}" \
	|| ! grep -q 'client_loop: send disconnect: Broken pipe' "${CORTADO}"; then
	# The two lines of the cut have to be there. An empty file would also not
	# say ENDED, and the row would pass without looking at the cut.
	anota_fila FAILING
	di "red:   FAILING, ${CORTADO} does not have the two lines of the cut:" >&2
	di "       'upserted 30000 / 60009' and 'client_loop: send disconnect: Broken pipe'" >&2
	fallos=$((fallos + 1))
elif [ "$(verdicto "${CORTADO}")" = CUT ]; then
	anota_fila OK; di "red:   OK, the output that was cut says CUT"
	di "       its last line is: $(tail -n1 "${CORTADO}")"
else
	anota_fila FAILING
	di "red:   FAILING, the output that was cut says ENDED" >&2
	fallos=$((fallos + 1))
fi

# ---- red 2: a whole output cut here, and the two answers must differ ----
PATRON="${A29}/red-fuga.txt"
if [ ! -r "${PATRON}" ]; then
	anota_fila FAILING
	di "red:   FAILING, ${PATRON} is not there" >&2
	fallos=$((fallos + 1))
else
	head -n 3 "${PATRON}" > "${CAJON}/truncado.txt"
	cp "${PATRON}" "${CAJON}/entero.txt"
	v_ent=$(verdicto "${CAJON}/entero.txt")
	v_tru=$(verdicto "${CAJON}/truncado.txt")
	if [ "${v_ent}" = "${v_tru}" ]; then
		anota_fila FAILING
		di "red:   FAILING, a whole output and the same one cut short both say ${v_ent}" >&2
		fallos=$((fallos + 1))
	elif [ "${v_ent}" = ENDED ] && [ "${v_tru}" = CUT ]; then
		anota_fila OK; di "red:   OK, a whole output that is cut here says CUT, and the whole one says ENDED"
	else
		anota_fila FAILING
		di "red:   FAILING, the whole one says ${v_ent} and the one that was cut ${v_tru}" >&2
		fallos=$((fallos + 1))
	fi
fi

# ---- call: what a red row concludes ----
# The rows above test the function. These run red_checks, which has to ask it
# before it concludes anything. What builds the mutant and what reaches a host
# are left out, and the output of the run is the file that is given.
sed -n '/^red_checks() {/,/^}/p' "${GUION}" > "${CAJON}/checks.sh"
if ! grep -q '^red_checks() {' "${CAJON}/checks.sh"; then
	echo "test: red_checks is not in gate/p1.sh, so its conclusions cannot be tested" >&2
	exit 1
fi

# concluye <output>: what red_checks says of it, in two words at most.
concluye() {
	(
		. "${CAJON}/checks.sh"
		OUT_LOCAL="${CAJON}"
		RED_NODE=1
		REMOTE_DIR=none
		salida="$1"
		build_mutant() { :; }
		copy_to() { :; }
		run_on() { :; }
		run_test() { cat "${salida}"; }
		refused_on_host() { return 1; }
		note() { :; }
		pass() { printf 'pass %s\n' "$*"; }
		fail() { printf 'fail %s\n' "$*"; }
		red_checks P1.red.test test none none 1s 'P1\.test: broken' none
	) > "${CAJON}/dicho.txt" 2>&1 || true
	# More than one line would be more than one conclusion.
	if [ "$(grep -c . "${CAJON}/dicho.txt" || true)" != 1 ]; then echo "no single conclusion"
	elif grep -q '^fail P1.red.test: NOT RUN\.' "${CAJON}/dicho.txt"; then echo "NOT RUN"
	elif grep -q '^fail P1.red.test: SURVIVED\.' "${CAJON}/dicho.txt"; then echo SURVIVED
	elif grep -q '^pass P1.red.test: red as written\.' "${CAJON}/dicho.txt"; then echo RED
	else echo "another answer"
	fi
}

printf '%s\n' '=== RUN   TestX' '    x_test.go:1: P1.test: broken' '--- FAIL: TestX (1.00s)' FAIL > "${CAJON}/whole-with"
printf '%s\n' '=== RUN   TestX' '    x_test.go:1: another check failed' '--- FAIL: TestX (1.00s)' FAIL > "${CAJON}/whole-without"
head -n 2 "${CAJON}/whole-with" > "${CAJON}/cut-with"
head -n 2 "${CAJON}/whole-without" > "${CAJON}/cut-without"
for caso in 'cut-without|NOT RUN|a cut output without the expected text' \
	'cut-with|NOT RUN|a cut output with the expected text' \
	'whole-with|RED|a whole output with the expected text' \
	'whole-without|SURVIVED|a whole output without it'; do
	archivo="${caso%%|*}"
	resto="${caso#*|}"
	pide="${resto%%|*}"
	dice="$(concluye "${CAJON}/${archivo}")"
	if [ "${dice}" = "${pide}" ]; then
		anota_fila OK; di "call:  OK, red_checks says ${dice} for ${resto#*|}"
	else
		anota_fila FAILING
		di "call:  FAILING, red_checks says ${dice} for ${resto#*|}, and it has to say ${pide}" >&2
		fallos=$((fallos + 1))
	fi
done

n_filas=$(grep -c . "${ROW_LOG}" || true)
n_falla=$(grep -c '^FAILING$' "${ROW_LOG}" || true)
echo "RESULT: ${n_filas} rows, ${n_falla} failing"
# The run is complete once its total is printed. What fails after this line is a
# failure and not an interrupted run.
COMPLETO=1
if [ "${n_filas}" -eq 0 ]; then
	echo "test: no row ran, so nothing was tested" >&2
	exit 1
fi
if [ "${n_falla}" -ne "${fallos}" ]; then
	echo "test: the log has ${n_falla} failures and the counter ${fallos}" >&2
	exit 1
fi
[ "${fallos}" -eq 0 ] || { di "test: ${fallos} failed" >&2; exit 1; }
di "test: an output that was cut is told from a whole one before a red row concludes anything"
