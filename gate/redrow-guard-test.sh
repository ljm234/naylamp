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
#   verde   every whole output gives TERMINO
#   rojo    the one that was cut, red-relleno.txt, gives NO CORRIDA, and so does
#           a whole one that is cut here
#   vacuity if a whole output and its cut copy gave the same answer, the test
#           would tell nothing apart, so it fails
#   sitio   red_row calls the function before both of its conclusions
#
# Usage: ./gate/redrow-guard-test.sh    (from any folder)
# Exit:  0 if every row holds
#
# It reads the saved outputs and works in a temporary folder that it removes. It
# starts no machine and changes nothing under gate/out.

set -eu

# The first line names the bench, which tells a saved run from a
# text that quotes its rows.
echo "BANCO: redrow-guard-test"

RAIZ=$(cd "$(dirname "$0")/.." && pwd)
GUION="${RAIZ}/gate/p1.sh"
A26="${RAIZ}/gate/out/p1-20260826T214025Z-63564"
A29="${RAIZ}/gate/out/p1-20260829T051448Z-46398"
CORTADO="${A29}/red-relleno.txt"

[ -r "${GUION}" ] || { echo "test: no encuentro ${GUION}" >&2; exit 2; }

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
		echo "test: ABORTADO antes del resumen; lo impreso arriba NO es un resultado" >&2
		find "$CAJON" -mindepth 1 -delete 2>/dev/null || true; rmdir "$CAJON" 2>/dev/null || true
		exit 1
	fi
	find "$CAJON" -mindepth 1 -delete 2>/dev/null || true; rmdir "$CAJON" 2>/dev/null || true
}
trap limpia_y_cierra EXIT

# If the function is renamed or removed, nothing is found and the test says so.
sed -n '/^finished_cleanly() {/,/^}/p' "${GUION}" > "${CAJON}/fn.sh"
if ! grep -q '^finished_cleanly() {' "${CAJON}/fn.sh"; then
	echo "test: no pude extraer finished_cleanly de gate/p1.sh" >&2
	echo "test: VACIO. Alguien la renombro o la retiro, y esta prueba dejo de probar" >&2
	exit 1
fi
. "${CAJON}/fn.sh"

fallos=0
di() { printf '%s\n' "$1"; }
verdicto() { finished_cleanly "$1" && echo TERMINO || echo "NO CORRIDA"; }

# ---- verde: every whole output of the two runs says TERMINO ----
enteros=0
malos=0
for f in "${A26}"/red-*.txt "${A29}"/red-*.txt; do
	[ -r "${f}" ] || continue
	[ "${f}" = "${CORTADO}" ] && continue
	enteros=$((enteros + 1))
	if [ "$(verdicto "${f}")" != "TERMINO" ]; then
		di "verde: FALLA, $(basename "$(dirname "${f}")")/$(basename "${f}") deberia decir TERMINO" >&2
		# The outputs are counted here and the row fails once, however
		# many of them are wrong.
		malos=$((malos + 1))
	fi
done
# Without a minimum, an empty or renamed folder would give no output at all and
# the row would pass with nothing looked at.
if [ "${enteros}" -lt 17 ]; then
	anota_fila FAILING
	di "verde: VACIO. Solo encontre ${enteros} crudos enteros y hacen falta al menos 17" >&2
	di "verde: los artefactos sellados de las dos corridas de fierro no estan donde se esperan" >&2
	fallos=$((fallos + 1))
elif [ "${malos}" -eq 0 ]; then
	anota_fila OK; di "verde: OK, los ${enteros} crudos enteros de las dos corridas dicen TERMINO"
else
	anota_fila FAILING
	di "verde: FALLA, ${malos} de los ${enteros} crudos enteros no dijeron TERMINO" >&2
	fallos=$((fallos + 1))
fi

# ---- rojo 1: the output that was really cut ----
if [ ! -r "${CORTADO}" ]; then
	anota_fila FAILING
	di "rojo:  VACIO. Falta el crudo cortado real ${CORTADO}" >&2
	fallos=$((fallos + 1))
elif ! grep -q 'upserted 30000 / 60009' "${CORTADO}" \
	|| ! grep -q 'client_loop: send disconnect: Broken pipe' "${CORTADO}"; then
	# The two lines of the cut have to be there. An empty file would also not
	# say TERMINO, and the row would pass without looking at the cut.
	anota_fila FAILING
	di "rojo:  VACIO. ${CORTADO} ya no trae las dos lineas del corte real" >&2
	di "       hacen falta 'upserted 30000 / 60009' y 'client_loop: send disconnect: Broken pipe'" >&2
	fallos=$((fallos + 1))
elif [ "$(verdicto "${CORTADO}")" = "NO CORRIDA" ]; then
	anota_fila OK; di "rojo:  OK, MUERDE sobre el corte real, con sus dos lineas ancladas dentro"
	di "       su ultima linea es: $(tail -n1 "${CORTADO}")"
else
	anota_fila FAILING
	di "rojo:  FALLA, el corte real dice TERMINO y el defecto sigue abierto" >&2
	fallos=$((fallos + 1))
fi

# ---- rojo 2: a whole output cut here, and the two answers must differ ----
PATRON="${A29}/red-fuga.txt"
if [ ! -r "${PATRON}" ]; then
	anota_fila FAILING
	di "rojo:  VACIO. Falta el crudo entero que sirve de patron" >&2
	fallos=$((fallos + 1))
else
	head -n 3 "${PATRON}" > "${CAJON}/truncado.txt"
	cp "${PATRON}" "${CAJON}/entero.txt"
	v_ent=$(verdicto "${CAJON}/entero.txt")
	v_tru=$(verdicto "${CAJON}/truncado.txt")
	if [ "${v_ent}" = "${v_tru}" ]; then
		anota_fila FAILING
		di "test:  VACIO. El entero y su truncado dan lo mismo (${v_ent}), asi que esta prueba no separa nada" >&2
		fallos=$((fallos + 1))
	elif [ "${v_ent}" = "TERMINO" ] && [ "${v_tru}" = "NO CORRIDA" ]; then
		anota_fila OK; di "rojo:  OK, MUERDE sobre un entero truncado a mano, y el entero sigue diciendo TERMINO"
	else
		anota_fila FAILING
		di "rojo:  FALLA, entero=${v_ent} truncado=${v_tru}, que no es lo que se pide" >&2
		fallos=$((fallos + 1))
	fi
fi

# ---- sitio: where red_row calls the function ----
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
	di "sitio: VACIO. No pude leer red_row ni sus dos conclusiones en gate/p1.sh" >&2
	di "sitio: alguien la renombro o cambio el texto de una conclusion, y esta mitad dejo de probar" >&2
	fallos=$((fallos + 1))
elif [ "${n_llam}" != 1 ] || [ -z "${l_llam}" ]; then
	anota_fila FAILING
	# Two things lead here: the call does not appear exactly once, or the line
	# of the `if` is not found. The message says which.
	di "sitio: FALLA. red_row llama a finished_cleanly ${n_llam} vez(veces), y hace falta exactamente una" >&2
	if [ -z "${l_llam}" ]; then
		di "sitio: y la que falla aqui es la otra mitad: no se localiza la linea 'if ! finished_cleanly \"\${out}\"; then'" >&2
		di "sitio: la llamada existe pero ya no tiene esa forma, asi que no se puede decir si va antes de las conclusiones" >&2
	fi
	fallos=$((fallos + 1))
elif [ "${l_llam}" -lt "${l_surv}" ] && [ "${l_llam}" -lt "${l_pass}" ]; then
	anota_fila OK; di "sitio: OK, la llamada vive dentro de red_row y va antes de las DOS conclusiones"
else
	anota_fila FAILING
	di "sitio: FALLA. La llamada va DESPUES de una conclusion (llamada=${l_llam} SURVIVED=${l_surv} pass=${l_pass})" >&2
	di "sitio: que es el defecto del 29 de agosto otra vez" >&2
	fallos=$((fallos + 1))
fi

n_filas=$(grep -c . "${ROW_LOG}" || true)
n_falla=$(grep -c '^FAILING$' "${ROW_LOG}" || true)
echo "RESULTADO: ${n_filas} rows, ${n_falla} failing"
# The run is complete once its total is printed. What fails after this line is a
# failure and not an interrupted run.
COMPLETO=1
if [ "${n_filas}" -eq 0 ]; then
	echo "test: VACIO. El registro de filas salio a cero, asi que este banco no ha probado nada" >&2
	exit 1
fi
if [ "${n_falla}" -ne "${fallos}" ]; then
	echo "test: el registro cuenta ${n_falla} fallas y el acumulador ${fallos}; las dos cuentas tienen que casar" >&2
	exit 1
fi
[ "${fallos}" -eq 0 ] || { di "test: ${fallos} fallo(s)" >&2; exit 1; }
di "test: la guarda separa lo cortado de lo entero, las mitades muerden, y la llamada sigue en su sitio"
