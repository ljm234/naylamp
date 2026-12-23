#!/bin/sh
# clean-guard-test.sh: tests the guard of `make clean`, and the lock that keeps
# two runs of gate/p2-guard-test.sh apart.
#
# `make clean` deletes what is under gate/out, where the runs on real machines
# leave their artifacts. The guard in the Makefile refuses to start while one of
# them has no SEALED file, keeps the ones that have it, and refuses while a run
# is alive. gate/p1.sh and gate/p2.sh check that whoever writes an artifact
# seals it. This script checks that the recipe that deletes respects the seal.
#
# It builds a gate/out of its own in a temporary folder, with a copy of the
# Makefile of the tree, and runs `make clean` there, never in the tree.
#
# Rows that must pass, which are what the guard promises:
#   1    with an artifact that has no seal, it refuses and deletes nothing
#   2    with UNSEALED_OK=1, the sealed artifact survives whole
#   3    what has to go, goes: a clean that deleted nothing would pass 1 and 2
#   3b   the certificates and the *.log files of the first level need no seal: a
#        fleet whose certificates change cannot elect a leader, and the logs are
#        consoles that other records name
#   4    an empty artifact folder with no seal does not stop it
#   5    neither does a rehearsal, p1-local-* or p2-local-*, and it is deleted
#   5b   a p2-<run id> with no seal stops it by itself, with no p1 folder around
#   5c   so does a p3-<run id>, of a phase this tree does not have: the guard
#        asks for the shape of the name, not for a list of phases
#   9    a folder whose RUNNING file names a live process stops it
#   9b   the same with a p1-local-*, which row 5 lets go when it has no RUNNING
#   9c   gate/p1.sh does write that file and does remove it
#   9d   a folder that holds only the RUNNING of a dead process is deleted
#   10   a folder whose process is dead does not stop it; it is named and goes
#   12   UNSEALED_OK=1 does not let it delete a live run
#
# Red rows, one for each part of the guard, on a Makefile without that part:
#   6    without the refusal, the artifact with no seal goes and clean exits 0
#   7    without the condition that keeps them, the sealed artifact goes
#   8    with a guard that looks at p1-* alone, a p2-<run id> goes
#   11   without the refusal for RUNNING, the folder of a live run goes
#
# Rows 13 to 13i are about the lock of gate/p2-guard-test.sh.
#
# Usage: ./gate/clean-guard-test.sh    (from any folder)
# Exit:  0 if every row holds

set -eu

# The first line names the bench, which tells a saved run from a
# text that quotes its rows.
echo "BANCO: clean-guard-test"

. "$(dirname "$0")/entorno.sh"

AQUI=$(cd "$(dirname "$0")" && pwd)
RAIZ_REPO=$(cd "${AQUI}/.." && pwd)
MAKEFILE_REAL="${RAIZ_REPO}/Makefile"
[ -f "${MAKEFILE_REAL}" ] || { echo "test: no encuentro ${MAKEFILE_REAL}" >&2; exit 2; }

CAJON=$(mktemp -d "${TMPDIR:-/tmp}/clean-guard-test.XXXXXX")
# Each row leaves a line in ROW_LOG, and the total at the end is counted from
# it.
#
# The trap also removes the copy of the bench that a red row of the lock may
# leave in gate/, because gate/p2.sh and gate/p2-preflight.sh count the
# files git does not track. In bash 3.2 a script that stops under set -e or
# set -u exits through an EXIT trap with status 0, so COMPLETO says whether
# the run reached its total.
ROW_LOG="${CAJON}/bench-rows"
: > "${ROW_LOG}"
anota_fila() { printf '%s\n' "$1" >> "${ROW_LOG}"; }
COMPLETO=0
limpia_y_cierra() {
	if [ "${COMPLETO}" -ne 1 ]; then
		echo "test: ABORTADO antes del resumen; lo impreso arriba NO es un resultado" >&2
		rm -rf -- "$CAJON" 2>/dev/null || true; rm -f -- "${AQUI}/banco-sin-guarda-de-prueba.sh" 2>/dev/null || true
		exit 1
	fi
	rm -rf -- "$CAJON" 2>/dev/null || true; rm -f -- "${AQUI}/banco-sin-guarda-de-prueba.sh" 2>/dev/null || true
}
trap limpia_y_cierra EXIT

cp "${MAKEFILE_REAL}" "${CAJON}/Makefile"

# This script runs a recipe that deletes, so it first checks that it
# stands in its own folder. A cd that fails would leave `make clean`
# pointing at the repository.
cd "${CAJON}"
if [ "$(pwd -P)" != "$(cd "${CAJON}" && pwd -P)" ] || [ "$(pwd -P)" = "${RAIZ_REPO}" ]; then
	echo "test: ABORTA, el directorio de trabajo no es el cajon" >&2
	exit 1
fi
[ ! -d "${CAJON}/engine" ] || { echo "test: ABORTA, el cajon parece el arbol real" >&2; exit 1; }

monta() {
	rm -rf gate scale_result.txt
	mkdir -p gate/out/certs
	printf 'no rotar esto\n' > gate/out/certs/ca.pem
	printf 'consola de la corrida\n' > gate/out/consola.log
	mkdir -p gate/out/p1-sellada
	printf 'crudo de la corrida sellada\n' > gate/out/p1-sellada/dato.txt
	printf 'lo cita la tabla de recall\n' > gate/out/p1-sellada/SEALED
	mkdir -p gate/out/p1-sin-sello
	printf 'crudo sin sello\n' > gate/out/p1-sin-sello/dato.txt
	mkdir -p gate/out/p1-local-ensayo
	printf 'ensayo en local\n' > gate/out/p1-local-ensayo/dato.txt
	mkdir -p gate/out/p2-sin-sello
	printf 'crudo de fierro de Phase 2 sin sello\n' > gate/out/p2-sin-sello/dato.txt
	mkdir -p gate/out/p2-local-ensayo
	printf 'ensayo en local de Phase 2\n' > gate/out/p2-local-ensayo/dato.txt
	mkdir -p gate/out/p1-vacia
	printf 'basura suelta\n' > gate/out/suelto.log.txt
	printf 'x\n' > scale_result.txt
}
hay()   { [ -e "$1" ] && echo si || echo no; }
n_en()  { ls "$1" 2>/dev/null | wc -l | tr -d ' '; }

fallos=0
mal() { echo "$1" >&2; fallos=$((fallos + 1)); }

# ---- 1. it refuses, and deletes nothing ----
monta
rc=0
make clean >/dev/null 2>&1 || rc=$?
if [ "${rc}" -eq 0 ]; then
	anota_fila FAILING; mal "1 negativa: FALLA, make clean salio con 0 habiendo un artefacto de fierro sin sello"
elif [ "$(n_en gate/out/p1-sellada)" -eq 2 ] && [ "$(n_en gate/out/p1-sin-sello)" -eq 1 ] \
	&& [ "$(n_en gate/out/p2-sin-sello)" -eq 1 ] \
	&& [ "$(hay gate/out/suelto.log.txt)" = si ] && [ "$(hay scale_result.txt)" = si ]; then
	anota_fila OK; echo "1 negativa: OK, se niega con rc=${rc} y no se lleva nada, ni lo que si limpiaria"
else
	anota_fila FAILING; mal "1 negativa: FALLA, se nego pero borro algo por el camino"
fi

# ---- 2. with UNSEALED_OK=1, the sealed artifact survives ----
monta
make clean UNSEALED_OK=1 >/dev/null 2>&1 || mal "2 preserva: FALLA, con la valvula make clean no completa"
if [ "$(n_en gate/out/p1-sellada)" -eq 2 ]; then
	anota_fila OK; echo "2 preserva: OK, el artefacto sellado sobrevive con sus dos ficheros"
else
	anota_fila FAILING; mal "2 preserva: FALLA, el sellado quedo con $(n_en gate/out/p1-sellada) ficheros y esperaba 2"
fi

# ---- 3. what has to go, goes ----
if [ "$(hay gate/out/p1-sin-sello)" = no ] && [ "$(hay gate/out/p2-sin-sello)" = no ] \
	&& [ "$(hay scale_result.txt)" = no ]; then
	anota_fila OK; echo "3 barre:   OK, lo que no lleva sello si se va, asi que la fila 2 no pasa por no borrar nada"
else
	anota_fila FAILING; mal "3 barre:   FALLA, con la valvula puesta no se llevo lo que tenia que llevarse"
fi

# ---- 3b. the two exceptions that need no seal ----
if [ "$(hay gate/out/certs/ca.pem)" = si ] && [ "$(hay gate/out/consola.log)" = si ]; then
	anota_fila OK; echo "3b excep:  OK, certs y los *.log de primer nivel sobreviven sin llevar sello"
else
	anota_fila FAILING; mal "3b excep:  FALLA, la limpieza se llevo certs o un *.log, que la receta promete conservar"
fi

# ---- 4. an empty artifact folder does not stop it ----
monta
rm -rf gate/out/p1-sin-sello gate/out/p1-local-ensayo
rm -rf gate/out/p2-sin-sello gate/out/p2-local-ensayo
rc=0
make clean >/dev/null 2>&1 || rc=$?
if [ "${rc}" -eq 0 ]; then
	anota_fila OK; echo "4 vacio:   OK, un artefacto de fierro vacio y sin sello no para la limpieza"
else
	anota_fila FAILING; mal "4 vacio:   FALLA, la negativa salto con rc=${rc} por un directorio vacio"
fi

# ---- 5. a rehearsal does not stop it, and is deleted ----
monta
rm -rf gate/out/p1-sin-sello gate/out/p2-sin-sello
rc=0
make clean >/dev/null 2>&1 || rc=$?
if [ "${rc}" -ne 0 ]; then
	anota_fila FAILING; mal "5 local:   FALLA, un local-* sin sello disparo la negativa, y la exclusion es deliberada"
elif [ "$(hay gate/out/p1-local-ensayo)" = no ] && [ "$(hay gate/out/p2-local-ensayo)" = no ] \
	&& [ "$(n_en gate/out/p1-sellada)" -eq 2 ]; then
	anota_fila OK; echo "5 local:   OK, ni p1-local-* ni p2-local-* paran la limpieza y los dos se van"
else
	anota_fila FAILING; mal "5 local:   FALLA, un local-* sobrevivio o se llevo por delante al sellado"
fi

# ---- 5b. a p2-<run id> stops it by itself ----
# The p1 folder is taken out first. With it there, this row would pass
# for the reason of row 1.
monta
rm -rf gate/out/p1-sin-sello
rc=0
make clean >/dev/null 2>&1 || rc=$?
if [ "${rc}" -ne 0 ] && [ "$(n_en gate/out/p2-sin-sello)" -eq 1 ]; then
	anota_fila OK; echo "5b p2:     OK, un p2-<run id> sin sello para la limpieza el solo y sigue entero"
else
	anota_fila FAILING; mal "5b p2:     FALLA, con rc=${rc} el artefacto de fierro de Phase 2 sin sello no paro la limpieza"
fi

# ---- 5c. a phase that does not exist, to tell a shape from a list ----
# Nothing in this tree writes gate/out/p3-*. A guard that kept a list of
# phases would fail this row.
monta
rm -rf gate/out/p1-sin-sello gate/out/p2-sin-sello
mkdir -p gate/out/p3-20260906T0000Z-1
printf 'crudo de una phase que aun no existe\n' > gate/out/p3-20260906T0000Z-1/dato.txt
rc=0
make clean >/dev/null 2>&1 || rc=$?
if [ "${rc}" -ne 0 ] && [ "$(n_en gate/out/p3-20260906T0000Z-1)" -eq 1 ]; then
	anota_fila OK; echo "5c forma:  OK, un p3-<run id> de una phase inexistente para la limpieza y sigue entero"
else
	anota_fila FAILING; mal "5c forma:  FALLA, con rc=${rc} la guarda no miro a p3-; el predicado es una lista y no una forma"
fi

# ---- 9. a live run stops the cleaning ----
# The recipe asks the system with `kill -0` and not the file, so the pid has to
# be of a real process: a sleep, which is stopped when the row ends.
monta
rm -rf gate/out/p1-sin-sello gate/out/p2-sin-sello
mkdir -p gate/out/p2-local-encurso
printf 'crudo a medio escribir\n' > gate/out/p2-local-encurso/dato.txt
sleep 120 &
pid_vivo=$!
printf 'pid: %s\nrun: p2-local-encurso\nstarted: prueba\n' "${pid_vivo}" > gate/out/p2-local-encurso/RUNNING
rc=0
salida=$(make clean 2>&1) || rc=$?
if [ "${rc}" -ne 0 ] && [ "$(hay gate/out/p2-local-encurso/dato.txt)" = si ] \
	&& printf '%s' "${salida}" | grep -q 'still writing'; then
	anota_fila OK; echo "9 vivo:    OK, una corrida viva para la limpieza entera y su directorio sigue ahi"
else
	anota_fila FAILING; mal "9 vivo:    FALLA, con rc=${rc} la limpieza no respeto un RUNNING con el pid vivo"
fi
kill "${pid_vivo}" 2>/dev/null || true
wait "${pid_vivo}" 2>/dev/null || true

# ---- 9b. the same with a p1-local-* ----
# Row 5 shows that a p1-local-* with no RUNNING is deleted. This one shows that
# it is not while RUNNING names a live process.
#
# The row writes RUNNING itself, so row 9c looks at gate/p1.sh, which has to
# write it after it makes the folder and remove it when it cleans up.
monta
rm -rf gate/out/p1-sin-sello gate/out/p2-sin-sello
sleep 120 &
pid_p1=$!
printf 'pid: %s\nrun: p1-local-ensayo\nstarted: prueba\n' "${pid_p1}" > gate/out/p1-local-ensayo/RUNNING
rc=0
make clean >/dev/null 2>&1 || rc=$?
if [ "${rc}" -ne 0 ] && [ "$(hay gate/out/p1-local-ensayo/dato.txt)" = si ]; then
	anota_fila OK; echo "9b p1:     OK, un p1-local-* con marcador vivo para la limpieza, que es el incidente del 28 de agosto"
else
	anota_fila FAILING; mal "9b p1:     FALLA, con rc=${rc} un ensayo de p1 en vuelo se perdio igual que entonces"
fi
kill "${pid_p1}" 2>/dev/null || true
wait "${pid_p1}" 2>/dev/null || true

P1SH="${RAIZ_REPO}/gate/p1.sh"
if [ ! -f "${P1SH}" ]; then
	anota_fila FAILING; mal "9c escribe: FALLA, no encuentro ${P1SH}"
else
	# ---- 9c. gate/p1.sh writes RUNNING and removes it ----
	# The definition and the calls of each function are counted apart, because a
	# function that is never called is still there for a grep. The counts end in
	# `|| true`: grep exits 1 when it finds nothing, and under set -e that would
	# end the script inside the row that has to report it.
	def_esc=$(grep -cE '^escribe_running\(\) \{' "${P1SH}" || true)
	def_ret=$(grep -cE '^retira_running\(\) \{' "${P1SH}" || true)
	lla_esc=$(grep -cE '^[[:space:]]*escribe_running[[:space:]]*$' "${P1SH}" || true)
	lla_ret=$(grep -cE '^[[:space:]]+retira_running[[:space:]]*$' "${P1SH}" || true)
	tras_mkdir=$(grep -A2 'mkdir -p "${OUT_LOCAL}"' "${P1SH}" | grep -cE '^[[:space:]]*escribe_running[[:space:]]*$' || true)
	# A body that begins with `return 0` turns the function off and leaves
	# both counts as they were.
	cuerpo_esc=$(awk '/^escribe_running\(\) \{/{f=1;next} f&&NF{print;exit}' "${P1SH}" || true)
	cuerpo_ret=$(awk '/^retira_running\(\) \{/{f=1;next} f&&NF{print;exit}' "${P1SH}" || true)
	if [ "${def_esc}" -eq 1 ] && [ "${def_ret}" -eq 1 ] \
		&& [ "${lla_esc}" -ge 1 ] && [ "${lla_ret}" -ge 1 ] && [ "${tras_mkdir}" -ge 1 ] \
		&& ! printf '%s' "${cuerpo_esc}" | grep -qE '^[[:space:]]*return 0[[:space:]]*$' \
		&& ! printf '%s' "${cuerpo_ret}" | grep -qE '^[[:space:]]*return 0[[:space:]]*$'; then
		anota_fila OK; echo "9c escribe: OK, gate/p1.sh define y LLAMA a las dos, la escritura va tras el mkdir, y ninguna esta vaciada"
	else
		anota_fila FAILING; mal "9c escribe: FALLA, def=${def_esc}/${def_ret} llamadas=${lla_esc}/${lla_ret} tras_mkdir=${tras_mkdir}; la fila 9b se quedaria fabricando el marcador sola"
	fi
fi

# ---- 9d. a folder that holds only the RUNNING of a dead process ----
# The recipe must not count RUNNING when it asks whether a folder is
# empty. If it did, this folder could be neither sealed nor deleted. The
# row tests the condition of the Makefile; gate/p1.sh has three more like
# it, which nothing here runs.
monta
rm -rf gate/out/p1-sin-sello gate/out/p2-sin-sello
sleep 0 &
pid_ido=$!
wait "${pid_ido}" 2>/dev/null || true
mkdir -p gate/out/p1-20260907T0000Z-1
printf 'pid: %s\n' "${pid_ido}" > gate/out/p1-20260907T0000Z-1/RUNNING
rc=0
make clean >/dev/null 2>&1 || rc=$?
if [ "${rc}" -eq 0 ] && [ "$(hay gate/out/p1-20260907T0000Z-1)" = no ]; then
	anota_fila OK; echo "9d vacio:  OK, un artefacto cuyo unico fichero es un RUNNING muerto se barre y no queda atrapado"
else
	anota_fila FAILING; mal "9d vacio:  FALLA, con rc=${rc} ese directorio quedo ni sellable ni barrible"
fi

# ---- 10. a dead run does not stop the cleaning, and is named ----
# The pid belongs to a process that was started and has ended.
monta
rm -rf gate/out/p1-sin-sello gate/out/p2-sin-sello
sleep 0 &
pid_muerto=$!
wait "${pid_muerto}" 2>/dev/null || true
mkdir -p gate/out/p2-local-resto
printf 'crudo de una corrida que murio\n' > gate/out/p2-local-resto/dato.txt
printf 'pid: %s\nrun: p2-local-resto\nstarted: prueba\n' "${pid_muerto}" > gate/out/p2-local-resto/RUNNING
rc=0
salida=$(make clean 2>&1) || rc=$?
if [ "${rc}" -eq 0 ] && [ "$(hay gate/out/p2-local-resto)" = no ] \
	&& printf '%s' "${salida}" | grep -q 'did not finish'; then
	anota_fila OK; echo "10 resto:  OK, un RUNNING de proceso muerto no para la limpieza, se anuncia y se barre"
else
	anota_fila FAILING; mal "10 resto:  FALLA, con rc=${rc} el resto de una corrida muerta no se barrio o no se anuncio"
fi

# ---- 12. UNSEALED_OK=1 does not reach a live run ----
# UNSEALED_OK=1 allows a finished artifact with no seal to be deleted. A run
# under way needs a permission of its own.
monta
rm -rf gate/out/p1-sin-sello gate/out/p2-sin-sello
mkdir -p gate/out/p2-local-encurso
printf 'crudo a medio escribir\n' > gate/out/p2-local-encurso/dato.txt
sleep 120 &
pid_valvula=$!
printf 'pid: %s\nrun: p2-local-encurso\nstarted: prueba\n' "${pid_valvula}" > gate/out/p2-local-encurso/RUNNING
rc=0
make clean UNSEALED_OK=1 >/dev/null 2>&1 || rc=$?
if [ "${rc}" -ne 0 ] && [ "$(hay gate/out/p2-local-encurso/dato.txt)" = si ]; then
	anota_fila OK; echo "12 valvula: OK, UNSEALED_OK=1 no se lleva una corrida viva, que es otra decision y otro precio"
else
	anota_fila FAILING; mal "12 valvula: FALLA, con rc=${rc} la valvula de los sellos se llevo la corrida viva"
fi
rc=0
make clean KILL_RUNNING_OK=1 >/dev/null 2>&1 || rc=$?
if [ "${rc}" -eq 0 ] && [ "$(hay gate/out/p2-local-encurso)" = no ]; then
	anota_fila OK; echo "12b propia: OK, KILL_RUNNING_OK=1 si se la lleva, que es lo que esa valvula dice"
else
	anota_fila FAILING; mal "12b propia: FALLA, con rc=${rc} la valvula propia no se llevo la corrida viva"
fi
kill "${pid_valvula}" 2>/dev/null || true
wait "${pid_valvula}" 2>/dev/null || true

# ---- the altered Makefiles of the red rows ----
# If an edit stopped matching, its copy would be the Makefile itself and
# the red row would test the good guard. Each copy is compared with the
# original before it runs.
#
# The first copy loses only the refusal. The second loses both lines that ask
# for SEALED, the one that keeps the folder and the one inside the refusal; its
# row runs with UNSEALED_OK=1, so what it tests is the first. The one of row 8
# asks for p1-* and nothing else.
awk '
	/^clean:$/           { print; dentro = 1; next }
	dentro && /^\ttest ! -d gate\/out \|\| find gate\/out/ { dentro = 0 }
	dentro               { next }
	                     { print }
' Makefile > Makefile-sin-negativa
grep -v '! -exec test -e {}/SEALED' Makefile > Makefile-sin-preservar

cat > sin-running.awk <<'AWK'
/if \[ -n "\$\$alive" \]/ { sub(/\$\$alive/, "") }
{ print }
AWK
awk -f sin-running.awk Makefile > Makefile-sin-running

cat > rebobina-a-p1.awk <<'AWK'
/-name .p\[0-9\]-local-/ { print "\t\t\t-name \"p1-*\" ! -name \"p1-local-*\" \\"; next }
{ print }
AWK
awk -f rebobina-a-p1.awk Makefile > Makefile-solo-p1

for m in Makefile-sin-negativa Makefile-sin-preservar Makefile-solo-p1 Makefile-sin-running; do
	if cmp -s Makefile "${m}"; then
		echo "test: VACIO. ${m} salio identico al Makefile, asi que su fila roja no muta nada" >&2
		echo "test: alguien cambio la forma de la receta clean y este brazo dejo de probar" >&2
		exit 1
	fi
done

# ---- 6. red: without the refusal ----
monta
rc=0
make -f Makefile-sin-negativa clean >/dev/null 2>&1 || rc=$?
if [ "${rc}" -eq 0 ] && [ "$(hay gate/out/p1-sin-sello)" = no ]; then
	anota_fila OK; echo "6 rojo(a): OK, MUERDE: sin la negativa, el artefacto sin sello se va y make clean sale con 0"
else
	anota_fila FAILING; mal "6 rojo(a): FALLA, sin la negativa la limpieza no se llevo el artefacto sin sello; la fila 1 no prueba nada"
fi

# ---- 7. red: without the condition that keeps the sealed ones ----
monta
make -f Makefile-sin-preservar clean UNSEALED_OK=1 >/dev/null 2>&1 || true
if [ "$(hay gate/out/p1-sellada)" = no ]; then
	anota_fila OK; echo "7 rojo(b): OK, MUERDE: sin la condicion de preservacion, el artefacto SELLADO se destruye"
else
	anota_fila FAILING; mal "7 rojo(b): FALLA, el sellado sobrevivio sin su condicion, asi que la fila 2 no prueba nada"
fi

# ---- 8. red: with the guard that looks at p1-* alone ----
# The p1 folder is taken out, so that the refusal does not come from it.
monta
rm -rf gate/out/p1-sin-sello
rc=0
make -f Makefile-solo-p1 clean >/dev/null 2>&1 || rc=$?
if [ "${rc}" -eq 0 ] && [ "$(hay gate/out/p2-sin-sello)" = no ]; then
	anota_fila OK; echo "8 rojo(c): OK, MUERDE: con el predicado viejo el artefacto de Phase 2 sin sello se va y make clean sale con 0"
else
	anota_fila FAILING; mal "8 rojo(c): FALLA, con rc=${rc} el predicado viejo no perdio el artefacto de Phase 2; la fila 5b no prueba nada"
fi

# ---- 11. red: without the refusal for RUNNING ----
monta
rm -rf gate/out/p1-sin-sello gate/out/p2-sin-sello
mkdir -p gate/out/p2-local-encurso
printf 'crudo a medio escribir\n' > gate/out/p2-local-encurso/dato.txt
sleep 120 &
pid_vivo2=$!
printf 'pid: %s\nrun: p2-local-encurso\nstarted: prueba\n' "${pid_vivo2}" > gate/out/p2-local-encurso/RUNNING
rc=0
make -f Makefile-sin-running clean >/dev/null 2>&1 || rc=$?
if [ "${rc}" -eq 0 ] && [ "$(hay gate/out/p2-local-encurso)" = no ]; then
	anota_fila OK; echo "11 rojo(d): OK, MUERDE: sin la negativa, el directorio de una corrida VIVA se va y make clean sale con 0"
else
	anota_fila FAILING; mal "11 rojo(d): FALLA, con rc=${rc} el mutante no perdio la corrida viva; la fila 9 no prueba nada"
fi
kill "${pid_vivo2}" 2>/dev/null || true
wait "${pid_vivo2}" 2>/dev/null || true

# ---- 13 to 13i. two benches of gate/p2-guard-test.sh never run at once ----
#
# Two copies at once would fight for the same ports, and each row lost
# that way costs a whole rehearsal and reads as a defect of the gate. The
# guard asks for the process and not for a file. The rows look at both
# sides: it has to refuse while another bench is alive, and a marker left
# by a dead one must not stop it.
BANCO="${AQUI}/p2-guard-test.sh"
# Without the bench, every row of this block fails here under its own
# name. A list that left one out would lose it with no failure and no
# change in the count, and going on with an empty path would end this
# script half way under set -e.
BANCO_OK=1
if [ ! -x "${BANCO}" ]; then
	BANCO_OK=0
	anota_fila FAILING; mal "13 banco:    FALLA, no encuentro ${BANCO}"
	anota_fila FAILING; mal "13a respeta: FALLA, sin banco no se puede medir"
	anota_fila FAILING; mal "13b rancio:  FALLA, sin banco no se puede medir"
	anota_fila FAILING; mal "13c rojo:    FALLA, sin banco no se puede medir"
	anota_fila FAILING; mal "13d retira:  FALLA, sin banco no se puede medir"
	anota_fila FAILING; mal "13e rojo(f): FALLA, sin banco no se puede medir"
	anota_fila FAILING; mal "13f ajeno:   FALLA, sin banco no se puede medir"
	anota_fila FAILING; mal "13g a-la-vez: FALLA, sin banco no se puede medir"
	anota_fila FAILING; mal "13h window:  FAILING, there is no bench to measure"
	anota_fila FAILING; mal "13i red:     FAILING, there is no bench to measure"
fi

if [ "${BANCO_OK}" -eq 1 ]; then
	# These rows never let a whole bench run. They read the line they need, stop
	# the bench by its pid, and remove what it made by the run id it printed.
	espera_linea() {
		# espera_linea <file> <pattern> <seconds>: waits for the pattern to
		# appear in the file. Returns 0 if it appeared in time and 1 if not.
		espera_i=0
		while [ "${espera_i}" -lt "$3" ]; do
			if [ -f "$1" ] && grep -q "$2" "$1" 2>/dev/null; then return 0; fi
			sleep 1
			espera_i=$((espera_i + 1))
		done
		return 1
	}
	para_banco_y_barre() {
		# para_banco_y_barre <pid> <output file>: stops the bench, then what is
		# left of its rehearsal, and removes its folder by the run id in its
		# output, never by a pattern. The wait keeps the notice of a killed job
		# out of the output of this script.
		kill -9 "$1" 2>/dev/null || true
		wait "$1" 2>/dev/null || true
		sleep 1
		# The executable is read from the command column. The comm column of ps
		# is cut at sixteen characters on macOS when it is asked for along with
		# others, and the path of the binary is longer than that.
		huerfanos=$(ps -Ao pid,ppid,etime,command | awk '$4 ~ /naylampd$|naylampd-mutante$|p2-naylampd$/ && $5 == "node" { print $1 }')
		for h in ${huerfanos}; do kill -9 "${h}" 2>/dev/null || true; done
		corrida_b=$(sed -n 's/.*corrida \([0-9]\{8\}T[0-9]\{6\}Z-[0-9]*\).*/\1/p' "$2" 2>/dev/null | head -1)
		if [ -n "${corrida_b}" ]; then
			rm -rf -- "${TMPDIR:-/tmp}/naylamp-p2-guard-${corrida_b}"
		fi
	}

	MARCA_B="${TMPDIR:-/tmp}/naylamp-p2-bench-EN-CURSO"
	CERROJO_B="${MARCA_B}.lock"
	rm -f "${MARCA_B}"; rmdir "${CERROJO_B}" 2>/dev/null || true

	# ---- the start of the bench, without a rehearsal ----
	#
	# The rows below run the real start of gate/p2-guard-test.sh, cut where
	# retira_marca_banco ends, with its marker in a file of this folder. That
	# runs the real lock and starts no node.
	#
	# The copies keep p2-guard-test.sh in their names because the guard reads
	# the command line of the pid: a process with another name is not a bench
	# to it. For the same reason the live process of row 13 is one of these
	# copies and not a sleep.
	ARNES="${CAJON}/corto-p2-guard-test.sh"
	ARNES_LARGO="${CAJON}/cebo-p2-guard-test.sh"
	MARCA_A="${CAJON}/marca-arnes"
	fin_prologo=$(grep -n '^}' "${BANCO}" | awk -F: '$1 > '"$(grep -n '^retira_marca_banco() {' "${BANCO}" | cut -d: -f1)"' {print $1; exit}')
	# GATE_DIR is set by hand, since the copy is not next to gate/p2.sh.
	sed -n "1,${fin_prologo}p" "${BANCO}" \
		| sed "s|\${TMPDIR:-/tmp}/naylamp-p2-bench-EN-CURSO|${MARCA_A}|" \
		| sed "s|^GATE_DIR=.*|GATE_DIR=\"${AQUI}\"|" > "${ARNES}"
	printf '\necho "ARNES: pase el prologo con pid $$"\nretira_marca_banco\necho "ARNES: retire"\n' >> "${ARNES}"
	chmod +x "${ARNES}"
	# The same, which stays alive: it is the live bench of row 13.
	sed "s|^retira_marca_banco\$|echo \"ARNES: pase el prologo con pid \$\$\"; sleep 90|" "${ARNES}" > "${ARNES_LARGO}"
	chmod +x "${ARNES_LARGO}"
	# A third one, which waits a moment before it removes its marker.
	# Without the wait, the two of row 13g could run one after the other
	# and both pass, rightly.
	ARNES_SOLAPA="${CAJON}/solapa-p2-guard-test.sh"
	sed "s|^retira_marca_banco\$|sleep 2; retira_marca_banco|" "${ARNES}" > "${ARNES_SOLAPA}"
	chmod +x "${ARNES_SOLAPA}"

	limpia_arnes() { rm -f "${MARCA_A}" "${MARCA_A}".tmp.* 2>/dev/null || true; rmdir "${MARCA_A}.lock" 2>/dev/null || true; }

	# 13: with another bench alive, it refuses and makes no folder
	limpia_arnes
	bash "${ARNES_LARGO}" > "${CAJON}/a13-cebo.txt" 2>&1 &
	pid_cebo=$!
	espera_linea "${CAJON}/a13-cebo.txt" "pase el prologo" 15 || true
	antes_dirs=$(ls -d "${TMPDIR:-/tmp}"/naylamp-p2-guard-2* 2>/dev/null | wc -l | tr -d ' ')
	rc=0
	salida_b="$(bash "${ARNES}" 2>&1)" || rc=$?
	despues_dirs=$(ls -d "${TMPDIR:-/tmp}"/naylamp-p2-guard-2* 2>/dev/null | wc -l | tr -d ' ')
	if [ "${rc}" -eq 2 ] && [ "${antes_dirs}" = "${despues_dirs}" ] \
	   && echo "${salida_b}" | grep -q "another bench is already running" \
	   && ! echo "${salida_b}" | grep -q "pase el prologo"; then
		anota_fila OK; echo "13 banco:   OK, se niega con rc=2 ante otro banco vivo, PARA antes del prologo y no crea directorio"
	else
		anota_fila FAILING; mal "13 banco:   FALLA, rc=${rc}, directorios ${antes_dirs}->${despues_dirs}"
	fi
	# 13a: and the marker of the live bench is still there
	if grep -q "^pid: ${pid_cebo}\$" "${MARCA_A}" 2>/dev/null; then
		anota_fila OK; echo "13a respeta: OK, la negativa no toco el marcador del banco vivo"
	else
		anota_fila FAILING; mal "13a respeta: FALLA, el marcador del cebo (pid ${pid_cebo}) ya no esta"
	fi
	kill -9 "${pid_cebo}" 2>/dev/null || true
	wait "${pid_cebo}" 2>/dev/null || true
	limpia_arnes

	# 13b: with a dead pid in the marker, it takes the marker out, goes
	# on, and writes its own
	printf 'pid: 999999\nrun: prueba\nstarted: prueba\n' > "${MARCA_A}"
	mkdir -p "${MARCA_A}.lock"
	salida_b="$(bash "${ARNES}" 2>&1)" || true
	if ! echo "${salida_b}" | grep -q "ya no existe; se retira"; then
		anota_fila FAILING; mal "13b rancio: FALLA, el marcador con pid muerto no se retiro"
	elif ! echo "${salida_b}" | grep -q "pase el prologo"; then
		anota_fila FAILING; mal "13b rancio: FALLA, retiro el marcador y NO siguio; la pregunta del flujo dice que tiene que seguir"
	elif echo "${salida_b}" | grep -q "another bench is already running"; then
		anota_fila FAILING; mal "13b rancio: FALLA, se nego pese a que el marcador estaba rancio"
	elif ! echo "${salida_b}" | grep -q "ARNES: retire"; then
		anota_fila FAILING; mal "13b rancio: FALLA, no llego a su retirada"
	else
		anota_fila OK; echo "13b rancio: OK, retira el rancio, SIGUE hasta el final y retira el suyo"
	fi
	limpia_arnes

	# 13c, red: without the refusal, the second bench goes on
	# with the first one alive
	ARNES_SIN_GUARDA="${CAJON}/singuarda-p2-guard-test.sh"
	sed 's|^if \[ -n "${OTRO}" \]; then|if false; then|' "${ARNES}" > "${ARNES_SIN_GUARDA}"
	chmod +x "${ARNES_SIN_GUARDA}"
	if cmp -s "${ARNES}" "${ARNES_SIN_GUARDA}"; then
		anota_fila FAILING; mal "13c rojo:   FALLA, la mutacion no cambio nada, asi que no muta la negativa"
	else
		limpia_arnes
		bash "${ARNES_LARGO}" > "${CAJON}/a13c-cebo.txt" 2>&1 &
		pid_cebo3=$!
		espera_linea "${CAJON}/a13c-cebo.txt" "pase el prologo" 15 || true
		salida_c="$(bash "${ARNES_SIN_GUARDA}" 2>&1)" || true
		if echo "${salida_c}" | grep -q "pase el prologo"; then
			anota_fila OK; echo "13c rojo:   OK, MUERDE: sin la negativa el segundo banco pasa el prologo con el primero vivo"
		else
			anota_fila FAILING; mal "13c rojo:   FALLA, el mutante no paso; la fila 13 no prueba la negativa"
		fi
		kill -9 "${pid_cebo3}" 2>/dev/null || true
		wait "${pid_cebo3}" 2>/dev/null || true
		limpia_arnes
	fi

	# 13d: a bench that ends well takes its marker away
	limpia_arnes
	salida_d="$(bash "${ARNES}" 2>&1)" || true
	if echo "${salida_d}" | grep -q "ARNES: retire" && [ ! -e "${MARCA_A}" ] && [ ! -d "${MARCA_A}.lock" ]; then
		anota_fila OK; echo "13d retira: OK, al terminar bien no deja marcador ni cerrojo"
	else
		anota_fila FAILING; mal "13d retira: FALLA, quedan marcador=$([ -e "${MARCA_A}" ] && echo si || echo no) cerrojo=$([ -d "${MARCA_A}.lock" ] && echo si || echo no)"
	fi

	# 13e, red: without that step, the marker outlives the bench
	ARNES_SIN_RET="${CAJON}/sinretirada-p2-guard-test.sh"
	sed 's|^retira_marca_banco$|: # retirada quitada a proposito|' "${ARNES}" > "${ARNES_SIN_RET}"
	chmod +x "${ARNES_SIN_RET}"
	limpia_arnes
	bash "${ARNES_SIN_RET}" > "${CAJON}/a13e.txt" 2>&1 || true
	if [ -e "${MARCA_A}" ]; then
		anota_fila OK; echo "13e rojo(f): OK, MUERDE: sin la retirada el marcador sobrevive al banco"
	else
		anota_fila FAILING; mal "13e rojo(f): FALLA, el marcador se fue igual, asi que 13d no prueba la retirada"
	fi
	limpia_arnes

	# 13f: a bench does not take away the marker of another
	printf 'pid: 999998\nrun: de-otro\nstarted: prueba\n' > "${MARCA_A}"
	mkdir -p "${MARCA_A}.lock"
	bash -c 'MARCA_BANCO="'"${MARCA_A}"'"; CERROJO="'"${MARCA_A}"'.lock"
retira_marca_banco() {
	if [ -f "${MARCA_BANCO}" ] && grep -q "^pid: $$\$" "${MARCA_BANCO}" 2>/dev/null; then
		rm -f -- "${MARCA_BANCO}"; rmdir "${CERROJO}" 2>/dev/null || true
	fi
}
retira_marca_banco' 2>/dev/null || true
	if [ -e "${MARCA_A}" ] && grep -q "^pid: 999998\$" "${MARCA_A}"; then
		anota_fila OK; echo "13f ajeno:  OK, la retirada respeta el marcador de otro banco"
	else
		anota_fila FAILING; mal "13f ajeno:  FALLA, borro un marcador que no era suyo"
	fi
	limpia_arnes

	# 13g: two benches that start at the same moment. One of them has to refuse.
	limpia_arnes
	bash "${ARNES_SOLAPA}" > "${CAJON}/a13g-1.txt" 2>&1 &
	pa=$!
	bash "${ARNES_SOLAPA}" > "${CAJON}/a13g-2.txt" 2>&1 &
	pb=$!
	wait "${pa}" 2>/dev/null || true
	wait "${pb}" 2>/dev/null || true
	llegaron=$(cat "${CAJON}/a13g-1.txt" "${CAJON}/a13g-2.txt" 2>/dev/null | grep -c "pase el prologo")
	if [ "${llegaron}" -le 1 ]; then
		anota_fila OK; echo "13g a-la-vez: OK, con los dos entrando juntos solo ${llegaron} paso el prologo"
	else
		anota_fila FAILING; mal "13g a-la-vez: FALLA, pasaron ${llegaron}; el cerrojo no excluye"
	fi
	limpia_arnes

	# 13h: two at once again, with the window between them held open. The one
	# that has the lock waits before it writes its marker, and the other waits
	# after it asks for a live bench, so the marker shows up in between. Only
	# one may get past. 13i, red: the same with the wait as it was, which also
	# ended when it saw a marker. Both get past.
	ARNES_VENTANA="${CAJON}/ventana-p2-guard-test.sh"
	ARNES_VIEJO="${CAJON}/viejo-p2-guard-test.sh"
	awk '/^printf .pid: / { print "sleep 0.5" } { print } $0 == "\t\tOTRO=\"\"" { print "\t\tsleep 1" }' "${ARNES_SOLAPA}" > "${ARNES_VENTANA}"
	awk '{ print } $0 == "\t\tsleep 1" { print "\t\t[ -f \"${MARCA_BANCO}\" ] && break" }' "${ARNES_VENTANA}" > "${ARNES_VIEJO}"
	a_la_vez() {
		# a_la_vez <script> <files>: starts it twice at once and prints how many
		# of the two got past the start.
		limpia_arnes
		bash "$1" > "$2-1.txt" 2>&1 &
		pa=$!
		bash "$1" > "$2-2.txt" 2>&1 &
		pb=$!
		wait "${pa}" 2>/dev/null || true
		wait "${pb}" 2>/dev/null || true
		limpia_arnes
		cat "$2-1.txt" "$2-2.txt" | grep -c "pase el prologo" || true
	}
	largo() { wc -l < "$1"; }
	if [ $(($(largo "${ARNES_VENTANA}") - $(largo "${ARNES_SOLAPA}"))) -ne 2 ] || [ $(($(largo "${ARNES_VIEJO}") - $(largo "${ARNES_VENTANA}"))) -ne 1 ]; then
		anota_fila FAILING; mal "13h window:  FAILING, the copies do not hold the window open"
		anota_fila FAILING; mal "13i red:     FAILING, the copies do not hold the window open"
	else
		llegaron=$(a_la_vez "${ARNES_VENTANA}" "${CAJON}/a13h")
		if [ "${llegaron}" -eq 1 ]; then
			anota_fila OK; echo "13h window:  OK, with the window held open only one got past"
		else
			anota_fila FAILING; mal "13h window:  FAILING, with the window held open ${llegaron} got past"
		fi
		llegaron=$(a_la_vez "${ARNES_VIEJO}" "${CAJON}/a13i")
		if [ "${llegaron}" -eq 2 ]; then
			anota_fila OK; echo "13i red:     OK, with the old wait both got past"
		else
			anota_fila FAILING; mal "13i red:     FAILING, with the old wait ${llegaron} got past, so row 13h does not test the wait"
		fi
	fi
	rm -f "${ARNES}" "${ARNES_LARGO}" "${ARNES_SOLAPA}" "${ARNES_SIN_GUARDA}" "${ARNES_SIN_RET}" "${ARNES_VENTANA}" "${ARNES_VIEJO}"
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
[ "${fallos}" -eq 0 ] || { echo "test: ${fallos} fallo(s)" >&2; exit 1; }
echo "test: la guarda se niega por forma y no por lista, respeta una corrida viva, barre el resto de una muerta, preserva, y las mitades rojas muerden"
