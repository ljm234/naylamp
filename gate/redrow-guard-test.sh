#!/bin/sh
# redrow-guard-test.sh: tests finished_cleanly of gate/p1.sh, the check that a
# run ended before anything is concluded from it.
#
# red_row says that a mutation survived when the red text it expects is
# not in the output. That is only true of a run that ended. If the
# machine that launched it went to sleep half way, the output is cut and
# has no red text either.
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
#   call    red_row calls the function before both of its conclusions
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

# ---- call: where red_row calls the function ----
# The rows above test the function. This one tests the call: without it, or with
# it after the branch of SURVIVED, a run that was cut would again be read as a
# mutation that survived.
sed -n '/^red_row() {/,/^}/p' "${GUION}" > "${CAJON}/red_row.sh"
n_llam=$(grep -c 'finished_cleanly "${out}"' "${CAJON}/red_row.sh" || true)
l_llam=$(grep -n 'if ! finished_cleanly "${out}"; then' "${CAJON}/red_row.sh" | head -n1 | cut -d: -f1)
l_surv=$(grep -n 'SURVIVED\.' "${CAJON}/red_row.sh" | head -n1 | cut -d: -f1)
l_pass=$(grep -n 'pass "${id}: red as written' "${CAJON}/red_row.sh" | head -n1 | cut -d: -f1)
if [ ! -s "${CAJON}/red_row.sh" ] || [ -z "${l_surv}" ] || [ -z "${l_pass}" ]; then
	anota_fila FAILING
	di "call:  FAILING, red_row or its two conclusions were not found in gate/p1.sh" >&2
	fallos=$((fallos + 1))
elif [ "${n_llam}" != 1 ] || [ -z "${l_llam}" ]; then
	anota_fila FAILING
	# Two things lead here: the call does not appear exactly once, or the line
	# of the `if` is not found. The message says which.
	di "call:  FAILING, red_row has to call finished_cleanly once and calls it ${n_llam} times" >&2
	if [ -z "${l_llam}" ]; then
		di "call:  the line 'if ! finished_cleanly \"\${out}\"; then' was not found" >&2
	fi
	fallos=$((fallos + 1))
elif [ "${l_llam}" -lt "${l_surv}" ] && [ "${l_llam}" -lt "${l_pass}" ]; then
	anota_fila OK; di "call:  OK, red_row calls it before both conclusions"
else
	anota_fila FAILING
	di "call:  FAILING, red_row calls it on line ${l_llam}, and its conclusions are on ${l_surv} and ${l_pass}" >&2
	fallos=$((fallos + 1))
fi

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
di "test: an output that was cut is told from a whole one before red_row concludes anything"
