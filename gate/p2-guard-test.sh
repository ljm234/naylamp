#!/usr/bin/env bash
# p2-guard-test.sh: the red arm of the rehearsal of gate/p2.sh.
#
# It runs guards of that script from both sides: a control that must stay green,
# and for each guard a mutation that must turn it red. Some guards have no row,
# and the total printed at the end says how many rows ran.
#
# Each row also says what the run does after the check. A failed check that
# stops the run is not the same as one that lets it go on, and the verdict alone
# does not tell them apart. Where going on is right, the row says why.
#
# The mutations never touch the source. Each row copies gate/p2.sh to a
# temporary folder, edits the copy and runs it. The rows do use this working
# tree: each one builds gate/out/p2-naylampd and makes an artifact under
# gate/out, which it removes when it ends, and gate/build.sh may renew the
# certificates of gate/out/certs. No row changes a file that git tracks.
#
# Every row runs a shorter workload, the control included, so a mutant differs
# from the control in the mutation and in nothing else. The whole rehearsal
# writes 30 puts and 3 deletes. Here it writes 3 and 1, enough for each guard to
# have something to find.
#
# Not every row runs the script. Some are refused before anything is made, and
# some only look at what is left behind. The end counts each kind and does not
# print the total unless the kinds add up to the rows that ran.
set -euo pipefail

# The first line names the bench, which tells a saved run from a
# text that quotes its rows.
echo "BANCO: p2-guard-test"

GATE_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
P2="${GATE_DIR}/p2.sh"
REPO_DIR="$(cd "${GATE_DIR}/.." && pwd)"
[ -f "${P2}" ] || { echo "guard: no encuentro ${P2}" >&2; exit 2; }

RUN_ID="$(date -u '+%Y%m%dT%H%M%SZ')-$$"
case "${RUN_ID}" in
	[0-9]*Z-[0-9]*) ;;
	*) echo "guard: refusing to run: the run id ${RUN_ID} is not the shape this script deletes by" >&2; exit 2 ;;
esac

# P2.hygiene looks in gate/out for artifacts of real machines with no seal, so
# one of them there turns every row of this bench red, the control too. The
# bench refuses to start and names what is in the way. It exits with 2, which
# means that the check could not be made.
if [ -d "${REPO_DIR}/gate/out" ]; then
	estorban=""
	for d in "${REPO_DIR}"/gate/out/p2-[0-9]*Z-[0-9]*; do
		[ -d "${d}" ] || continue
		[ -e "${d}/SEALED" ] && continue
		[ -n "$(ls -A "${d}" 2>/dev/null | grep -vx RUNNING)" ] || continue
		estorban="${estorban} $(basename "${d}")"
	done
	if [ -n "${estorban}" ]; then
		echo "guard: refusing to run: gate/out holds p2 iron artifacts with no SEALED file:${estorban}" >&2
		echo "guard: P2.hygiene barre gate/out, asi que esos artefactos pondrian roja la fila de" >&2
		echo "guard: control y todas las demas por una razon que no es la que cada fila mide." >&2
		echo "guard: sellalos, retiralos, o espera a que termine el banco que los este creando." >&2
		exit 2
	fi
fi
SCRATCH="${TMPDIR:-/tmp}/naylamp-p2-guard-${RUN_ID}"

# ---- one bench at a time ----
#
# This script opens no port, so two copies of it start without complaint. Their
# rows do open ports: each one runs a copy of gate/p2.sh, which refuses with
# status 2 when a port is taken. The clash would be found there, one row at a
# time, at the cost of a rehearsal each, and it would read as a defect of the
# gate. So it is refused here.
#
# The marker holds the pid of the bench, and what counts is the process, not the
# file. It is asked for with `kill -0` and with ps, because `kill -0` also fails
# on a live process of another user. A marker whose process is gone stops
# nothing: it is taken out, and a line says so.
#
# The name of the marker does not begin with naylamp-p2-guard-, which is how the
# folders of this bench are found when they are counted and removed.
MARCA_BANCO="${TMPDIR:-/tmp}/naylamp-p2-bench-EN-CURSO"

# otro_banco_vivo: when another bench is running, prints its pid and returns 0.
#
# A pid alone does not name a bench: the system gives an old pid to a new
# process. The command line of the process has to be that of a
# p2-guard-test.sh. That also leaves out a defunct process, which both `kill
# -0` and ps report as alive.
otro_banco_vivo() {
	local pid args
	[ -f "${MARCA_BANCO}" ] || return 1
	local _l
	pid=""
	while _l=""; IFS= read -r _l || [ -n "${_l}" ]; do
		case "${_l}" in
			'pid: ' | 'pid: '*[!0123456789]*) ;;
			'pid: '*) pid="${_l#pid: }"; break ;;
		esac
	done 2>/dev/null <"${MARCA_BANCO}" || false
	[ -n "${pid}" ] || { echo "guard: el marcador de banco no lleva pid legible; se retira" >&2; rm -f -- "${MARCA_BANCO}"; return 1; }
	args="$(ps -p "${pid}" -o args= 2>/dev/null || true)"
	case "${args}" in
		*p2-guard-test.sh*)
			printf '%s' "${pid}"
			return 0
			;;
		"")
			echo "guard: el marcador apunta al pid ${pid}, que ya no existe; se retira" >&2
			;;
		*)
			echo "guard: el marcador apunta al pid ${pid}, que existe y NO es un banco; se retira" >&2
			;;
	esac
	rm -f -- "${MARCA_BANCO}"
	return 1
}

# The lock is a folder made with mkdir, which either makes it or fails.
# To look for the marker and then write it would leave a moment in which
# two benches both go on.
#
# The marker is written to another name and then renamed. A plain redirection
# empties the file before it writes, and whoever read it then would take it for
# unreadable and delete it.
CERROJO="${MARCA_BANCO}.lock"
if ! mkdir "${CERROJO}" 2>/dev/null; then
	# The copy that has the lock writes its marker a few milliseconds later. A
	# second copy waits for it, up to three seconds, before it treats the lock
	# as one that an old run left behind. While it waits, it asks for a live
	# bench and for nothing else: a marker that appears between two questions
	# belongs to the copy that is running. Rows 13g, 13h and 13i of
	# gate/clean-guard-test.sh start two copies at once.
	OTRO=""
	i_cerrojo=0
	while [ "${i_cerrojo}" -lt 30 ]; do
		if OTRO="$(otro_banco_vivo)"; then break; fi
		OTRO=""
		sleep 0.1
		i_cerrojo=$((i_cerrojo + 1))
	done
	if [ -z "${OTRO}" ]; then
		# The wait ran out with no live bench behind the lock, so an old run
		# left it.
		echo "guard: el cerrojo ${CERROJO} esta sin un banco vivo detras; se retira" >&2
		rmdir "${CERROJO}" 2>/dev/null || true
		mkdir "${CERROJO}" 2>/dev/null || { echo "guard: no pude tomar el cerrojo ${CERROJO}" >&2; exit 2; }
	fi
else
	OTRO="$(otro_banco_vivo)" || OTRO=""
fi
if [ -n "${OTRO}" ]; then
	echo "guard: refusing to run: another bench is already running, pid ${OTRO}" >&2
	echo "guard: two benches share the eight loopback ports through their rows, and the" >&2
	echo "guard: the loser of each row refuses with rc 2 and its row reports a mismatch," >&2
	echo "guard: like a defect of the gate instead of like two benches." >&2
	echo "guard: wait for it, or stop it by its pid." >&2
	exit 2
fi
printf 'pid: %s\nrun: %s\nstarted: %s\n' "$$" "${RUN_ID}" "$(date -u '+%Y-%m-%dT%H:%M:%SZ')" > "${MARCA_BANCO}.tmp.$$"
mv -f "${MARCA_BANCO}.tmp.$$" "${MARCA_BANCO}"
retira_marca_banco() {
	# Only the marker of this run, by its pid, so that a bench never takes away
	# the marker of another.
	if [ -f "${MARCA_BANCO}" ] && grep -q "^pid: $$\$" "${MARCA_BANCO}" 2>/dev/null; then
		rm -f -- "${MARCA_BANCO}"
		rmdir "${CERROJO}" 2>/dev/null || true
	fi
	rm -f -- "${MARCA_BANCO}.tmp.$$" 2>/dev/null || true
}

mkdir -p "${SCRATCH}"

# In bash 3.2 a script that stops under set -e or set -u exits through an EXIT
# trap with status 0. COMPLETO says whether the run reached its total.
COMPLETO=0
limpia_y_cierra() {
	if [ "${COMPLETO}" -ne 1 ]; then
		echo "test: ABORTADO antes del resumen; lo impreso arriba NO es un resultado" >&2
		retira_marca_banco
		exit 1
	fi
	retira_marca_banco
}
trap limpia_y_cierra EXIT

FILAS=0
ROJAS=0
MAL=0
# Each row leaves a line in ROW_LOG, and the totals are counted from it.
# FILAS and MAL are counted apart, by hand. A row that forgets one of
# the two shows at the end.
ROW_LOG="${SCRATCH}/bench-rows"
: > "${ROW_LOG}"
anota_fila() { printf '%s\n' "$1" >> "${ROW_LOG}"; }
# One counter for each kind of row.
NO_EMPIEZAN=0
SIGUEN=0
ABORTAN=0
SUPERVIV=0
# TECHO is apart from SUPERVIV: one asks whether too much is left on disk, and
# the other whether something is still running.
TECHO=0

# corta_workload shortens the loop in a copy, so that a row takes seconds and
# not a minute. The control is shortened too.
corta_workload() {
	/usr/bin/python3 - "$1" <<'PY'
import sys
p = sys.argv[1]
s = open(p, encoding='utf-8').read()
a = 'for i in $(seq 1 30); do'
b = 'for i in $(seq 1 3); do'
assert s.count(a) == 1, 'el bucle del workload no esta donde este test cree'
s = s.replace(a, b)
a2 = 'for i in 3 11 19; do'
b2 = 'for i in 2; do'
assert s.count(a2) == 1, 'el bucle de borrados no esta donde este test cree'
s = s.replace(a2, b2)
open(p, 'w', encoding='utf-8').write(s)
PY
}

# prepara copies gate/p2.sh, shortens it and applies the mutation of the
# row. The mutation is an exact replacement of text, never a pattern
# that could match twice.
prepara() {
	local nombre="$1" copia="${SCRATCH}/$1.sh"
	cp "${P2}" "${copia}"
	# gate/p2.sh loads gate/cert-margen.sh from its own folder and refuses to
	# run without it, so the copy needs both.
	cp "${P2%/*}/cert-margen.sh" "${SCRATCH}/cert-margen.sh"
	corta_workload "${copia}"
	if [ -n "${2:-}" ]; then
		if ! /usr/bin/python3 - "${copia}" "$2" "$3" <<'PY'
import sys
p, viejo, nuevo = sys.argv[1], sys.argv[2], sys.argv[3]
s = open(p, encoding='utf-8').read()
n = s.count(viejo)
assert n == 1, 'la mutacion no muerde donde este test cree: %d apariciones de %r' % (n, viejo[:60])
open(p, 'w', encoding='utf-8').write(s.replace(viejo, nuevo))
PY
		then
			echo "guard: la mutacion de ${nombre} no mordio; se para en vez de puntuar una copia sin mutar" >&2
			exit 3
		fi
	fi
	chmod +x "${copia}"
	printf '%s' "${copia}"
}

# sin_supervivientes asks what the verdict cannot say: whether something the
# script started is still running after it ended. A run can end with the right
# red verdict and leave three nodes listening.
sin_supervivientes() {
	local etiqueta="$1" glosa="$2" n
	FILAS=$((FILAS + 1))
	SUPERVIV=$((SUPERVIV + 1))
	sleep 1
	# Both fleets count, the one of the tree and the mutant one. The
	# pattern is anchored to the start of the command line: a search for
	# the words alone also finds any process that mentions them, such as
	# the shell that is looking.
	n=$(ps -Ao args= 2>/dev/null | grep -cE '^[^ ]*/(p2-naylampd|naylampd-mutante) node -id ' || true)
	[ -z "${n}" ] && n=0
	if [ "${n}" -eq 0 ]; then
		anota_fila OK
		printf '%-26s %s\n' "${etiqueta}-sin-supervivientes" "0 nodos vivos ${glosa}   OK"
	else
		anota_fila FAILING
		printf '%-26s %s\n' "${etiqueta}-sin-supervivientes" "NO CUADRA: ${n} nodos siguen vivos tras terminar el guion"
		MAL=$((MAL + 1))
	fi
}

# techo_de_ensayos counts the rehearsal artifacts left under gate/out once every
# row has run. gate/p2-iron-test.sh tests the same limit on a gate/out of its
# own and calls the cleaning by hand. Here it is reached as in a real run, from
# the exit trap of gate/p2.sh, so this row fails if that call goes away.
#
# The limit is read from the script, so that there is no second copy of the
# number.
techo_de_ensayos() {
	local techo quedan
	FILAS=$((FILAS + 1))
	TECHO=$((TECHO + 1))
	local _l
	techo=""
	exec 3<"${P2}"
	while _l=""; IFS= read -r -u 3 _l || [ -n "${_l}" ]; do
		case "${_l}" in
			CONSERVA_ENSAYOS=*[!0123456789]*) ;;
			CONSERVA_ENSAYOS=*) techo="${_l#CONSERVA_ENSAYOS=}"; break ;;
		esac
	done
	exec 3<&-
	if [ -z "${techo}" ]; then
		anota_fila FAILING
		printf '%-26s %s\n' "techo-de-ensayos" "NO CUADRA: no se puede leer CONSERVA_ENSAYOS de ${P2}, asi que esta fila no mide nada"
		MAL=$((MAL + 1))
		return
	fi
	quedan="$(find "${REPO_DIR}/gate/out/" -maxdepth 1 -name 'p2-local-[0-9]*Z-[0-9]*' | wc -l | tr -d ' ')"
	if [ "${quedan}" -le "${techo}" ]; then
		anota_fila OK
		printf '%-26s %s\n' "techo-de-ensayos" "quedan ${quedan} artefactos de ensayo bajo un techo de ${techo}, tras 18 corridas del ensayo   OK"
	else
		anota_fila FAILING
		printf '%-26s %s\n' "techo-de-ensayos" "NO CUADRA: quedan ${quedan} artefactos de ensayo y el techo de gate/p2.sh es ${techo}"
		MAL=$((MAL + 1))
	fi
}

# fila runs one row and scores it. espera is pass or fail, and flujo is what the
# run has to do after the check: stop or carry.
fila() {
	local nombre="$1" espera="$2" flujo="$3" veredicto="$4" copia="$5" rc_espera="$6" sub="${7:-all}"
	local salida rc v llego_final cierre
	FILAS=$((FILAS + 1))
	set +e
	salida="$(NAYLAMP_P2_LOCAL=1 NAYLAMP_P2_REPO="${REPO_DIR}" "${copia}" "${sub}" 2>&1)"
	rc=$?
	set -e
	printf '%s\n' "${salida}" > "${SCRATCH}/${nombre}.log"

	v="$(printf '%s' "${salida}" | grep -o "verdict ${veredicto} = [a-z]*" | tail -1 | awk '{print $4}')"
	[ -z "${v}" ] && v="(sin veredicto)"
	# Whether the run reached its own end or was cut short. The script says it
	# in its output, also when it prints the verdicts from its exit trap.
	if [[ ${salida} == *'the run ABORTED before reaching its verdict block'* ]]; then
		llego_final=abort
	else
		llego_final=carry
	fi
	# A row whose verdict is red must never end with the line of success.
	if [[ ${salida} == *'all rehearsal checks passed'* ]]; then cierre=verde; else cierre=rojo; fi

	local bien=si
	[ "${v}" = "${espera}" ] || bien=no
	[ "${llego_final}" = "${flujo}" ] || bien=no
	case "${rc_espera}" in
		no-cero) [ "${rc}" -ne 0 ] || bien=no ;;
		*) [ "${rc}" = "${rc_espera}" ] || bien=no ;;
	esac
	[ "${espera}" = fail ] && [ "${cierre}" = verde ] && bien=no
	if [ "${bien}" = no ]; then anota_fila FAILING; MAL=$((MAL + 1)); else anota_fila OK; fi
	[ "${v}" = fail ] && ROJAS=$((ROJAS + 1))
	if [ "${llego_final}" = abort ]; then ABORTAN=$((ABORTAN + 1)); else SIGUEN=$((SIGUEN + 1)); fi

	printf '%-26s %-22s ver %-5s/%-14s flujo %-5s/%-5s rc %s/%-3s cierre %-5s %s\n' \
		"${nombre}" "${veredicto}" "${espera}" "${v}" "${flujo}" "${llego_final}" "${rc_espera}" "${rc}" "${cierre}" \
		"$([ "${bien}" = si ] && echo OK || echo 'NO CUADRA')"

	retira_artefacto "${salida}"
}

# retira_artefacto removes the artifact folder that the row has just made.
#
# The path is built from a variable, so it is checked before anything is
# deleted: the root has to hold a go.work, and the run id has to have
# the exact form of the ones gate/p2.sh gives. Otherwise nothing is
# removed, and the row says so.
retira_artefacto() {
	local rid
	rid="$(printf '%s' "$1" | grep -o 'run id p2-local-[0-9]\{8\}T[0-9]\{6\}Z-[0-9]\{1,\}' | tail -1 | sed 's/^run id p2-local-//')"
	if [ -z "${rid}" ]; then
		return 0   # the row printed no run id, so there is nothing to remove
	fi
	case "${rid}" in
		[0-9]*Z-[0-9]*) ;;
		*) echo "guard: no retiro ${rid}: no es la forma por la que este banco borra" >&2; return 0 ;;
	esac
	if [ ! -f "${REPO_DIR}/go.work" ] || [ ! -d "${REPO_DIR}/gate/out" ]; then
		echo "guard: no retiro nada: ${REPO_DIR} no parece este repositorio" >&2
		return 0
	fi
	rm -rf -- "${REPO_DIR}/gate/out/p2-local-${rid}"
	rm -rf -- "${REPO_DIR}/gate/out/p2-local-fleet-${rid}"
}

echo "brazo rojo de gate/p2.sh, corrida ${RUN_ID}"
echo "maquina: $(sysctl -n hw.model 2>/dev/null || uname -m), $(uname -sr)"
echo "toolchain: $(go version)"
echo "carga al arrancar: $(uptime | sed 's/.*load averages*: //')"
echo "banco: ${SCRATCH}; el arbol de trabajo no se toca"
echo "el workload va acortado a 3 puts y 1 borrado en TODAS las filas, control incluido"
echo

# ---- rows that need no fleet, and so come first ----

echo "--- las que ni siquiera arrancan la flota ---"

# F0: `p2.sh all` without the hosts of the fleet has to refuse. gate/common.sh
# does it and names the variable that is missing. No phase may run.
unset NAYLAMP_GATE_HOSTS NAYLAMP_GATE_PRIVATE NAYLAMP_GATE_KEY 2>/dev/null || true
set +e
salida="$(env -u NAYLAMP_GATE_HOSTS -u NAYLAMP_GATE_PRIVATE -u NAYLAMP_GATE_KEY "${P2}" all 2>&1)"; rc=$?
set -e
FILAS=$((FILAS + 1))
if [ "${rc}" -eq 2 ] && [[ ${salida} == *'NAYLAMP_GATE_HOSTS is required'* ]] && ! [[ ${salida} == *'gate: verdict '* ]]; then
	anota_fila OK; echo "F0-fierro-sin-identidad      sin las variables de la flota     rc=2, ninguna fase corrio, ningun veredicto   OK"
	NO_EMPIEZAN=$((NO_EMPIEZAN + 1))
else
	anota_fila FAILING; echo "F0-fierro-sin-identidad      NO CUADRA: rc=${rc}"; MAL=$((MAL + 1))
fi

# F0b, the other half: with the hosts given, the run on real machines does
# start. A script that always refused would pass F0. The addresses are of
# the range kept for documentation and NAYLAMP_RED_ARM is set, so no
# machine is reached. The row only looks at the path the script takes and
# at the name of its artifact.
FILAS=$((FILAS + 1))
llave_falsa="${SCRATCH}/llave-de-mentira"
: > "${llave_falsa}"; chmod 600 "${llave_falsa}"
set +e
salida="$(NAYLAMP_RED_ARM=1 \
	NAYLAMP_GATE_HOSTS=192.0.2.1,192.0.2.2,192.0.2.3 \
	NAYLAMP_GATE_PRIVATE=198.51.100.1,198.51.100.2,198.51.100.3 \
	NAYLAMP_GATE_KEY="${llave_falsa}" \
	NAYLAMP_P2_SOURCE_ONLY=1 bash -c "source '${P2}'; echo ES_FIERRO=\${ES_FIERRO}; basename \"\${OUT_LOCAL}\"" 2>&1)"; rc=$?
set -e
if [ "${rc}" -eq 0 ] && [[ ${salida} == *'ES_FIERRO=1'* ]] && [[ ${salida} == 'p2-'[0123456789]* || ${salida} == *$'\n''p2-'[0123456789]* ]]; then
	anota_fila OK; echo "F0b-fierro-elegido           con la identidad de la flota      toma el camino de fierro y nombra p2-<run id>  OK"
	NO_EMPIEZAN=$((NO_EMPIEZAN + 1))
else
	anota_fila FAILING; echo "F0b-fierro-elegido           NO CUADRA: rc=${rc} [$(printf '%s' "${salida}" | tr '\n' '|' | cut -c1-90)]"; MAL=$((MAL + 1))
fi

set +e
salida="$(NAYLAMP_P2_LOCAL=1 "${P2}" 2>&1)"; rc=$?
set -e
FILAS=$((FILAS + 1))
if [ "${rc}" -eq 2 ] && [[ ${salida} == *'usage:'* ]] && ! [[ ${salida} == *'gate: verdict '* ]]; then
	anota_fila OK; echo "F1-sin-subcomando            invocacion desnuda               rc=2, uso impreso, ningun veredicto           OK"
	NO_EMPIEZAN=$((NO_EMPIEZAN + 1))
else
	anota_fila FAILING; echo "F1-sin-subcomando            NO CUADRA: rc=${rc}"; MAL=$((MAL + 1))
fi

# A subcommand that the usage does not list has to be refused in the same way
# and leave nothing behind, no folder under gate/out either.
antes="$(ls -d "${REPO_DIR}"/gate/out/p2-local-* 2>/dev/null | wc -l | tr -d ' ' || true)"
set +e
salida="$(NAYLAMP_P2_LOCAL=1 "${P2}" hygiene 2>&1)"; rc=$?
set -e
FILAS=$((FILAS + 1))
despues="$(ls -d "${REPO_DIR}"/gate/out/p2-local-* 2>/dev/null | wc -l | tr -d ' ' || true)"
if [ "${rc}" -eq 2 ] && [ "${despues}" = "${antes}" ] && [[ ${salida} == *'usage:'* ]] && ! [[ ${salida} == *'gate: verdict '* ]]; then
	anota_fila OK; echo "F1b-subcomando-no-cableado   'hygiene', que el uso no anuncia   rc=2 y ningun veredicto                      OK"
	NO_EMPIEZAN=$((NO_EMPIEZAN + 1))
else
	anota_fila FAILING; echo "F1b-subcomando-no-cableado   NO CUADRA: rc=${rc}"; MAL=$((MAL + 1))
fi

copia="$(prepara runid-roto \
	'	[0-9]*Z-[0-9]*) ;;' \
	'	nunca-casa-esto) ;;')"
set +e
salida="$(NAYLAMP_P2_LOCAL=1 NAYLAMP_P2_REPO="${REPO_DIR}" "${copia}" all 2>&1)"; rc=$?
set -e
FILAS=$((FILAS + 1))
if [ "${rc}" -eq 2 ] && [[ ${salida} == *'not the shape this script deletes by'* ]] && ! [[ ${salida} == *'gate: verdict '* ]]; then
	anota_fila OK; echo "F2-runid-fuera-de-forma      la guarda del borrado            rc=2, antes de crear nada, ningun veredicto   OK"
	NO_EMPIEZAN=$((NO_EMPIEZAN + 1))
else
	anota_fila FAILING; echo "F2-runid-fuera-de-forma      NO CUADRA: rc=${rc}"; MAL=$((MAL + 1))
fi

echo
echo "--- las que corren el ensayo entero, con el workload acortado ---"
printf '%-26s %-30s %s\n' fila veredicto resultado

copia="$(prepara control)"
fila control-sin-mutar pass carry P2.workload.acked "${copia}" 0

# The manifest stops getting the acknowledged writes. The oracle would be empty
# and every later check would pass with nothing to look at.
copia="$(prepara manifiesto-mudo \
	'		echo "put ${id} ${vec}" >> "${MANIFEST}"' \
	'		: # mutacion: la operacion se ackea y no entra en el manifiesto')"
fila manifiesto-mudo fail carry P2.workload.acked "${copia}" 1

# An acknowledged id that does not come back: an id nobody wrote is added to
# the list of live ones.
copia="$(prepara id-que-no-vuelve \
	"	done < \"\${OUT_LOCAL}/live-ids.txt\"" \
	"	done < <(cat \"\${OUT_LOCAL}/live-ids.txt\"; echo 424242)")"
fila id-que-no-vuelve fail carry P2.recover.acked "${copia}" 1

# The manifest names a write that the run never made. verify-log must not accept
# it.
copia="$(prepara fantasma-en-el-manifiesto \
	'	local t0 t1 i n_ok=0 n_try=0' \
	'	local t0 t1 i n_ok=0 n_try=0
	trap "echo \"put 777777 1,0,0,0,0,0,0,0\" >> \"${MANIFEST}\"" RETURN')"
fila fantasma-en-el-manifiesto fail carry P2.recover.faithful "${copia}" 1

# Hygiene stops killing. The mutation takes out both passes, the plain kill and
# the `kill -9` that follows it: with one of them left, the row would pass.
copia="$(prepara higiene-que-no-mata \
	'	for n in "${NODE_IDS[@]}"; do
		if node_alive "$n"; then
			kill "$(node_pid "$n")" 2>/dev/null || true
		fi
	done
	sleep 1
	for n in "${NODE_IDS[@]}"; do
		if node_alive "$n"; then
			kill -9 "$(node_pid "$n")" 2>/dev/null || true
		fi
	done' \
	'	: # mutacion: la higiene no mata a nadie, ni con senal ni con -9')"
fila higiene-que-no-mata fail carry P2.hygiene "${copia}" 1

# The check for artifacts with no seal, which P2.hygiene makes on this machine.
# The mutation makes es_artefacto_de_fierro take a rehearsal for an artifact of
# real machines. A rehearsal has no seal, so the check has to name it.
#
# The rehearsal itself never writes a seal. The rows about writing it are in
# gate/p2-iron-test.sh, which loads gate/p2.sh as it runs on real machines.
#
# The run goes on after this verdict. An artifact with no seal is
# read at the end and sealed or removed by hand; to stop would lose
# the phases that are left.
copia="$(prepara sello-que-cuenta-el-ensayo 	'		p2-local-*) return 1 ;;' \
	'		p2-local-*) return 0 ;;')"
fila sello-que-cuenta-el-ensayo fail carry P2.hygiene "${copia}" 1

# One replica runs another binary. The mutation has a node run a copy with
# another name, and the check of identity has to see it.
copia="$(prepara identidad-cambiada \
	'	local n="$1" dir="${FLEET}/node${n}"' \
	'	local n="$1" dir="${FLEET}/node${n}"
	if [ "${n}" = 3 ]; then cp "${BIN}" "${OUT_LOCAL}/otro-naylampd"; local BIN="${OUT_LOCAL}/otro-naylampd"; fi')"
fila identidad-cambiada fail carry P2.pre.identity "${copia}" 1

# Where the binary comes from. The mutation hides the tree from the check.
copia="$(prepara procedencia-sin-arbol \
	'	head="$(cd "${REPO_DIR}" && git rev-parse HEAD 2>/dev/null || true)"' \
	'	head=""')"
fila procedencia-sin-arbol fail carry P2.provenance "${copia}" 1

# The one row where the run has to stop. The mutation calls a command that does
# not exist in the middle of a phase. The script has to say that it was cut
# short, still print its verdicts, and not exit with 0.
copia="$(prepara aborto-a-media-fase \
	'	t0="$(ahora)"
	for i in $(seq 1 3); do' \
	'	t0="$(no-existe-esta-orden)"
	for i in $(seq 1 3); do')"
fila aborto-a-media-fase none abort P2.workload.acked "${copia}" no-cero

# The rows of phase_red, which are the red arm of the red arm. They use the
# subcommand `red`, which runs that phase alone and takes some twenty seconds.

# Rows for five verdicts that had none.

# P2.build: the binary is not where the phase looks for it.
copia="$(prepara build-sin-binario \
	'[ -x "${BIN}" ] || fail "P2.build:' \
	'[ -x "${BIN}.no-existe" ] || fail "P2.build:')"
fila build-sin-binario fail carry P2.build "${copia}" 1 build

# P2.pre.fleet: one replica cannot listen, because the address is not of this
# machine.
copia="$(prepara flota-que-no-escucha \
	'-listen "${HOSTADDR}:${NODE_PORTS[$n]}"' \
	'-listen "203.0.113.9:${NODE_PORTS[$n]}"')"
fila flota-que-no-escucha fail carry P2.pre.fleet "${copia}" 1 pre

# P2.recover.boots: the replicas that were cut are not started again.
copia="$(prepara recover-que-no-arranca \
	'	for n in 1 2; do
		launch_node "${n}"
	done' \
	'	for n in 1 2; do
		: # mutacion: la replica cortada no se relanza
	done')"
fila recover-que-no-arranca fail carry P2.recover.boots "${copia}" 1

# P2.recover.elects: the query that shows there is a leader is no longer valid.
copia="$(prepara eleccion-que-no-sirve \
	'client_op -op search -vec "$(vec_for 1)" -k 3' \
	'client_op -op search -vec "$(vec_for 1)" -k 0')"
fila eleccion-que-no-sirve fail carry P2.recover.elects "${copia}" 1

# P2.recover.idem: the second reading is made on another replica, so the two
# digests do not have to match.
copia="$(prepara idem-sobre-otro-directorio \
	'h2="$("${BIN}" state-hash -id 1 -peers "$(peers_of 1)" -dir "${copia}"' \
	'h2="$("${BIN}" state-hash -id 2 -peers "$(peers_of 2)" -dir "${OUT_LOCAL}/cold-node2"')"
fila idem-sobre-otro-directorio fail carry P2.recover.idem "${copia}" 1

copia="$(prepara mutante-que-no-construye \
	'b = """	// red arm mutation: the AppendEntries barrier removed.' \
	'b = """	esto no es go y no debe compilar')"
fila mutante-que-no-construye fail carry P2.red.mutation "${copia}" 1 red

# A mutation that changes nothing: it adds a comment and leaves the barrier
# where it was. The binary changes and the tests of the tree stay green, and
# P2.red.bites has to see it. Without that check the phase would certify a
# mutation that never arrived.
copia="$(prepara mutacion-que-no-muerde \
	'b = """	// red arm mutation: the AppendEntries barrier removed.
	s.lastIndex = entries[len(entries)-1].Index"""' \
	'b = """	// red arm mutation: this one deliberately does not remove anything.
	if err := s.active.Sync(); err != nil {
		return fmt.Errorf("raft: fsync entries: %w", err)
	}
	s.lastIndex = entries[len(entries)-1].Index"""')"
fila mutacion-que-no-muerde fail carry P2.red.bites "${copia}" 1 red

# A mutant that does not form a cluster. Its data folder cannot be written, so
# the nodes stop as they start.
copia="$(prepara mutante-que-no-arranca \
	'-dir "${MUT_ROOT}/flota/node${n}/data" -dim' \
	'-dir "/dev/null/no-se-puede-escribir-aqui" -dim')"
fila mutante-que-no-arranca fail carry P2.red.daemon "${copia}" 1 red

copia="$(prepara corte-que-falla-en-una \
	'	for n in 1 2; do
		kill -9 "${PID_BEFORE[$n]}" 2>/dev/null || true
	done' \
	'	for n in 2; do
		kill -9 "${PID_BEFORE[$n]}" 2>/dev/null || true
	done')"
fila corte-que-falla-en-una fail carry P2.cut.fired "${copia}" 1
sin_supervivientes F9 "tras un corte que dejo una replica viva"

# A hygiene that does not kill leaves three nodes running, and only the cleaning
# at the exit can stop them. It needs their pids, which are kept outside the
# folder that hygiene removes. This row checks that it finds them.
sin_supervivientes F8 "al cerrar el banco, tras las filas de higiene y de corte parcial"

# F10 runs the count of techo_de_ensayos by itself, on a gate/out that holds
# nothing and on one that holds three artifacts. In a fresh clone the row of the
# limit counts no artifact at all, so it says little about the count.
#
# The count uses find and not a glob: find returns 0 when no name matches, and
# fails with a message when gate/out cannot be read. The slash at the end makes
# it follow a link, and fail when the link leads nowhere.
#
# The line is taken from the function with declare -f, so this row runs the same
# text and not a copy. It runs in a subshell with the options of the bench, and
# its status is read with errexit off, so a count that fails is a failed row and
# not the end of the bench.
#
# STEPS counts it apart: it is one step of another row and runs no rehearsal.
STEPS=0
FILAS=$((FILAS + 1))
STEPS=$((STEPS + 1))
count_dir="${SCRATCH}/F10-ceiling-count"
mkdir -p "${count_dir}/empty/gate/out"
for i in 1 2 3; do
	mkdir -p "${count_dir}/three/gate/out/p2-local-20260101T00000${i}Z-${i}"
done
set +e
count_line="$(declare -f techo_de_ensayos | sed -n 's/^[[:space:]]*\(quedan="\$(.*)"\);*$/\1/p')"
found="$(printf '%s\n' "${count_line}" | grep -c '^quedan=')"
# The two counts run only when exactly one such line was found.
got_empty=""; rc_empty=""; got_three=""; rc_three=""
if [ "${found}" = 1 ]; then
	got_empty="$(set -euo pipefail; REPO_DIR="${count_dir}/empty"; eval "${count_line}"; printf '%s' "${quedan}")"
	rc_empty=$?
	got_three="$(set -euo pipefail; REPO_DIR="${count_dir}/three"; eval "${count_line}"; printf '%s' "${quedan}")"
	rc_three=$?
fi
set -e
if [ "${found}" = 1 ] && [ "${rc_empty}" -eq 0 ] && [ "${got_empty}" = 0 ] && [ "${rc_three}" -eq 0 ] && [ "${got_three}" = 3 ]; then
	anota_fila OK
	printf '%-26s %s\n' "F10-ceiling-count" "0 in an empty gate/out and 3 in one holding three artifacts, status 0 both times   OK"
elif [ "${found}" = 1 ]; then
	anota_fila FAILING
	printf '%-26s %s\n' "F10-ceiling-count" "FAILING: count lines found ${found}; empty gate/out: status ${rc_empty}, count [${got_empty}]; three artifacts: status ${rc_three}, count [${got_three}]"
	MAL=$((MAL + 1))
else
	anota_fila FAILING
	printf '%-26s %s\n' "F10-ceiling-count" "FAILING: count lines found ${found}, so neither count was run"
	MAL=$((MAL + 1))
fi
# Both folders go with the row. SCRATCH keeps the logs of the rows,
# and these are not logs.
rm -rf -- "${SCRATCH}/F10-ceiling-count"
techo_de_ensayos

echo
# The kinds of row are added up before the total is printed, so that the total
# already counts the failure if they do not match.
if [ "$((NO_EMPIEZAN + SIGUEN + ABORTAN + SUPERVIV + TECHO + STEPS))" -ne "${FILAS}" ]; then
	echo "guard: el reparto por categorias no suma las filas corridas" >&2
	anota_fila FAILING
	MAL=$((MAL + 1))
fi

# Both totals come from ROW_LOG and are compared with FILAS and MAL.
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
if [ "${n_filas}" -ne "${FILAS}" ]; then
	echo "test: el registro tiene ${n_filas} filas y el contador dice ${FILAS}; alguna fila no se anoto o se anoto dos veces" >&2
	exit 1
fi
if [ "${n_falla}" -ne "${MAL}" ]; then
	echo "test: el registro cuenta ${n_falla} fallas y el acumulador ${MAL}; las dos cuentas tienen que casar" >&2
	exit 1
fi
echo "filas: ${FILAS}, veredictos rojos obtenidos: ${ROJAS}, filas que no cuadran: ${MAL}"
echo
printf 'LA PREGUNTA DEL FLUJO, contestada fila a fila y contada, no recitada:\n'
printf '  %d filas NO EMPIEZAN, y deben: ninguna crea un directorio, enciende un nodo ni\n' "${NO_EMPIEZAN}"
printf '  registra un veredicto, y todas lo comprueban por la ausencia de una sola linea\n'
printf '  "gate: verdict". La forma de la negativa NO es la misma en todas y decir que si\n'
printf '  era falso: las que se niegan salen con rc=2, y F0b sale con rc=0 porque su objeto\n'
printf '  es el contrario, que CON la identidad de la flota el camino de fierro se elige.\n'
printf '  %d filas SIGUEN hasta su propio final, y deben. Este gate registra un veredicto por\n' "${SIGUEN}"
printf '  clausula y su valor es el de la clausula, no el del guion: parar en el primer rojo\n'
printf '  se llevaria por delante los veredictos de las fases de detras. Es la misma\n'
printf '  respuesta que DEFER-083 midio para phase_digest y por la misma razon.\n'
printf '  %d fila PARA, y es la que hacia falta: hasta que existio, todas esperaban lo mismo\n' "${ABORTAN}"
printf '  y la pregunta se contestaba con una constante.\n'
printf '  %d filas no miran veredicto sino lo que queda vivo despues, porque un rojo correcto\n' "${SUPERVIV}"
printf '  y tres daemons huerfanos caben en la misma corrida.\n'
printf '  %d fila no mira lo que queda vivo sino lo que queda ESCRITO: que el techo de\n' "${TECHO}"
printf '  artefactos de ensayo se cumplio despues de correr el ensayo dieciocho veces.\n'
printf '  %d row runs one step of another row by itself: the count of the ceiling row, on\n' "${STEPS}"
printf '  an empty gate/out and on one holding three artifacts, both built for it.\n'
printf '  suma: %d, y FILAS dice %d\n' "$((NO_EMPIEZAN + SIGUEN + ABORTAN + SUPERVIV + TECHO + STEPS))" "${FILAS}"
echo
echo "LO QUE ESTE BANCO COMPRUEBA DE CADA FILA, y no solo el veredicto: el codigo de"
echo "salida, si la corrida llego a su final o aborto, y que una fila roja NO cierre con"
echo "'all rehearsal checks passed'."
echo
echo "el banco queda en ${SCRATCH} para que se puedan leer los logs de cada fila"

# ---- old folders are removed ----
#
# The bench keeps its folder after every run, because the logs are all that is
# left of a failed row. The CONSERVA most recent ones stay and the rest go, each
# by the exact name this script gives them.
#
# Five cover a day of work. The logs of a failed row are read that day or the
# next.
CONSERVA=5
barre_bancos_viejos() {
	local base="${TMPDIR:-/tmp}" d n=0 retirados=0
	# The list is ordered by date, the most recent first, and the first
	# CONSERVA are skipped. The folder of this run is the most recent,
	# so it is never removed.
	for d in $(ls -dt "${base}"/naylamp-p2-guard-[0-9]* 2>/dev/null); do
		n=$((n + 1))
		[ "${n}" -le "${CONSERVA}" ] && continue
		case "${d}" in
			"${base}"/naylamp-p2-guard-[0-9]*)
				rm -rf -- "${d}"
				retirados=$((retirados + 1))
				;;
			*)
				echo "guard: NO retiro ${d}: no es un banco de este guion" >&2
				;;
		esac
	done
	printf '%s' "${retirados}"
}
RETIRADOS="$(barre_bancos_viejos)"
QUEDAN="$(ls -d "${TMPDIR:-/tmp}"/naylamp-p2-guard-[0-9]* 2>/dev/null | wc -l | tr -d ' ')"
echo "bancos de corridas anteriores retirados: ${RETIRADOS}; quedan ${QUEDAN} de un techo de ${CONSERVA}"

[ "${MAL}" -eq 0 ] || exit 1
exit 0
