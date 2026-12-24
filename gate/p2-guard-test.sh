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
# some only look at what is left behind. The end counts each kind, and counts one
# more failure when the kinds do not add up to the rows that ran.
set -euo pipefail

# The first line names the bench, which tells a saved run from a
# text that quotes its rows.
echo "BENCH: p2-guard-test"

GATE_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
P2="${GATE_DIR}/p2.sh"
REPO_DIR="$(cd "${GATE_DIR}/.." && pwd)"
[ -f "${P2}" ] || { echo "guard: cannot find ${P2}" >&2; exit 2; }

RUN_ID="$(date -u '+%Y%m%dT%H%M%SZ')-$$"
case "${RUN_ID}" in
	[0-9]*Z-[0-9]*) ;;
	*) echo "guard: refusing to run: the run id ${RUN_ID} does not have the form of the folders this script removes" >&2; exit 2 ;;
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
		echo "guard: refusing to run: gate/out holds artifacts of real machines with no SEALED file:${estorban}" >&2
		echo "guard: P2.hygiene would find them and every row would fail, the control too." >&2
		echo "guard: seal them, remove them, or wait for the run that is making them." >&2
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
	[ -n "${pid}" ] || { echo "guard: the marker has no pid that can be read; removing it" >&2; rm -f -- "${MARCA_BANCO}"; return 1; }
	args="$(ps -p "${pid}" -o args= 2>/dev/null || true)"
	case "${args}" in
		*p2-guard-test.sh*)
			printf '%s' "${pid}"
			return 0
			;;
		"")
			echo "guard: the marker names pid ${pid}, which is gone; removing it" >&2
			;;
		*)
			echo "guard: the marker names pid ${pid}, which is not a bench; removing it" >&2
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
		echo "guard: no live bench holds the lock ${CERROJO}; removing it" >&2
		rmdir "${CERROJO}" 2>/dev/null || true
		mkdir "${CERROJO}" 2>/dev/null || { echo "guard: could not take the lock ${CERROJO}" >&2; exit 2; }
	fi
else
	OTRO="$(otro_banco_vivo)" || OTRO=""
fi
if [ -n "${OTRO}" ]; then
	echo "guard: refusing to run: another bench is already running, pid ${OTRO}" >&2
	echo "guard: the rows of two benches would use the same ports. Wait for it, or stop it by its pid." >&2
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
		echo "test: stopped before its total, so the rows above are not a result" >&2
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
assert s.count(a) == 1, 'the loop of the workload is not where this test looks for it'
s = s.replace(a, b)
a2 = 'for i in 3 11 19; do'
b2 = 'for i in 2; do'
assert s.count(a2) == 1, 'the loop of the deletes is not where this test looks for it'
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
	# gate/p2.sh loads two files from its own folder and refuses to run without
	# them, so the copy needs the three.
	cp "${P2%/*}/cert-margen.sh" "${P2%/*}/p2-common.sh" "${SCRATCH}/"
	corta_workload "${copia}"
	if [ -n "${2:-}" ]; then
		if ! /usr/bin/python3 - "${copia}" "$2" "$3" <<'PY'
import sys
p, viejo, nuevo = sys.argv[1], sys.argv[2], sys.argv[3]
s = open(p, encoding='utf-8').read()
n = s.count(viejo)
assert n == 1, 'the text of the mutation is there %d times and not once: %r' % (n, viejo[:60])
open(p, 'w', encoding='utf-8').write(s.replace(viejo, nuevo))
PY
		then
			echo "guard: the mutation of ${nombre} could not be applied, so the bench stops" >&2
			exit 3
		fi
	fi
	chmod +x "${copia}"
	printf '%s' "${copia}"
}

# nodos_vivos: how many of the nodes that a rehearsal starts are running, the ones
# of the tree and the ones of the mutant. It goes by the folder of their program,
# at the start of the command line. So it counts neither the nodes of another
# test that runs at the same time, nor a process that only mentions them, such as
# the shell that is looking.
nodos_vivos() {
	ps -ww -Ao args= | DEL_ARBOL="${REPO_DIR}/gate/out/" DEL_MUTANTE="${TMPDIR:-/tmp}/naylamp-p2-mut-" awk '
		(index($0, ENVIRON["DEL_ARBOL"]) == 1 || index($0, ENVIRON["DEL_MUTANTE"]) == 1) && / node -id / { n++ }
		END { print n + 0 }'
}

# sin_supervivientes asks what the verdict cannot say: whether something the
# script started is still running after it ended. A run can end with the right
# red verdict and leave three nodes listening.
sin_supervivientes() {
	local etiqueta="$1" glosa="$2" n
	FILAS=$((FILAS + 1))
	SUPERVIV=$((SUPERVIV + 1))
	sleep 1
	n="$(nodos_vivos)" || n="an unknown number of"
	if [ "${n}" = 0 ]; then
		anota_fila OK
		printf '%-26s %s\n' "${etiqueta}-no-survivors" "no node is left running ${glosa}   OK"
	else
		anota_fila FAILING
		printf '%-26s %s\n' "${etiqueta}-no-survivors" "FAILING: ${n} nodes are still running ${glosa}"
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
		printf '%-26s %s\n' "rehearsals-kept" "FAILING: CONSERVA_ENSAYOS cannot be read from ${P2}"
		MAL=$((MAL + 1))
		return
	fi
	quedan="$(find "${REPO_DIR}/gate/out/" -maxdepth 1 -name 'p2-local-[0-9]*Z-[0-9]*' | wc -l | tr -d ' ')"
	if [ "${quedan}" -le "${techo}" ]; then
		anota_fila OK
		printf '%-26s %s\n' "rehearsals-kept" "after $((SIGUEN + ABORTAN)) rehearsals ${quedan} artifacts are left, of ${techo} at most   OK"
	else
		anota_fila FAILING
		printf '%-26s %s\n' "rehearsals-kept" "FAILING: ${quedan} artifacts are left and the limit of gate/p2.sh is ${techo}"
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
	[ -z "${v}" ] && v="(no verdict)"
	# Whether the run reached its own end or was cut short. The script says it
	# in its output, also when it prints the verdicts from its exit trap.
	if [[ ${salida} == *'the run stopped before its verdicts'* ]]; then
		llego_final=abort
	else
		llego_final=carry
	fi
	# A row whose verdict is red must never end with the line of success.
	if [[ ${salida} == *'all rehearsal checks passed'* ]]; then cierre=green; else cierre=red; fi

	local bien=yes
	[ "${v}" = "${espera}" ] || bien=no
	[ "${llego_final}" = "${flujo}" ] || bien=no
	case "${rc_espera}" in
		nonzero) [ "${rc}" -ne 0 ] || bien=no ;;
		*) [ "${rc}" = "${rc_espera}" ] || bien=no ;;
	esac
	[ "${espera}" = fail ] && [ "${cierre}" = green ] && bien=no
	if [ "${bien}" = no ]; then anota_fila FAILING; MAL=$((MAL + 1)); else anota_fila OK; fi
	[ "${v}" = fail ] && ROJAS=$((ROJAS + 1))
	if [ "${llego_final}" = abort ]; then ABORTAN=$((ABORTAN + 1)); else SIGUEN=$((SIGUEN + 1)); fi

	printf '%-26s %-21s verdict %s/%s, run %s/%s, status %s/%s, last line %s   %s\n' \
		"${nombre}" "${veredicto}" "${espera}" "${v}" "${flujo}" "${llego_final}" "${rc_espera}" "${rc}" "${cierre}" \
		"$([ "${bien}" = yes ] && echo OK || echo FAILING)"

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
		*) echo "guard: not removing ${rid}: it does not have the form of a run id" >&2; return 0 ;;
	esac
	if [ ! -f "${REPO_DIR}/go.work" ] || [ ! -d "${REPO_DIR}/gate/out" ]; then
		echo "guard: removing nothing: ${REPO_DIR} does not look like this repository" >&2
		return 0
	fi
	rm -rf -- "${REPO_DIR}/gate/out/p2-local-${rid}"
	rm -rf -- "${REPO_DIR}/gate/out/p2-local-fleet-${rid}"
}

echo "red arm of gate/p2.sh, run ${RUN_ID}"
echo "machine: $(sysctl -n hw.model 2>/dev/null || uname -m), $(uname -sr)"
echo "toolchain: $(go version)"
echo "load at the start: $(uptime | sed 's/.*load averages*: //')"
echo "work folder: ${SCRATCH}"
echo "every row writes 3 points and deletes 1, the control too"
echo "each pair is what was expected and what was found"
echo

# ---- rows that need no fleet, and so come first ----

echo "--- rows that start no node ---"

# F0: `p2.sh all` without the hosts of the fleet has to refuse. gate/common.sh
# does it and names the variable that is missing. No phase may run.
unset NAYLAMP_GATE_HOSTS NAYLAMP_GATE_PRIVATE NAYLAMP_GATE_KEY 2>/dev/null || true
set +e
salida="$(env -u NAYLAMP_GATE_HOSTS -u NAYLAMP_GATE_PRIVATE -u NAYLAMP_GATE_KEY "${P2}" all 2>&1)"; rc=$?
set -e
FILAS=$((FILAS + 1))
if [ "${rc}" -eq 2 ] && [[ ${salida} == *'NAYLAMP_GATE_HOSTS is required'* ]] && ! [[ ${salida} == *'gate: verdict '* ]]; then
	anota_fila OK; echo "F0-no-hosts                without the hosts it exits 2 and runs no phase   OK"
	NO_EMPIEZAN=$((NO_EMPIEZAN + 1))
else
	anota_fila FAILING; echo "F0-no-hosts                FAILING: status ${rc}"; MAL=$((MAL + 1))
fi

# F0b, the other half: with the hosts given, the run on real machines does
# start. A script that always refused would pass F0. The addresses are of
# the range kept for documentation and NAYLAMP_RED_ARM is set, so no
# machine is reached. The row only looks at the path the script takes and
# at the name of its artifact.
FILAS=$((FILAS + 1))
llave_falsa="${SCRATCH}/key"
: > "${llave_falsa}"; chmod 600 "${llave_falsa}"
set +e
salida="$(NAYLAMP_RED_ARM=1 \
	NAYLAMP_GATE_HOSTS=192.0.2.1,192.0.2.2,192.0.2.3 \
	NAYLAMP_GATE_PRIVATE=198.51.100.1,198.51.100.2,198.51.100.3 \
	NAYLAMP_GATE_KEY="${llave_falsa}" \
	NAYLAMP_P2_SOURCE_ONLY=1 bash -c "source '${P2}'; echo ES_FIERRO=\${ES_FIERRO}; basename \"\${OUT_LOCAL}\"" 2>&1)"; rc=$?
set -e
if [ "${rc}" -eq 0 ] && [[ ${salida} == *'ES_FIERRO=1'* ]] && [[ ${salida} == 'p2-'[0123456789]* || ${salida} == *$'\n''p2-'[0123456789]* ]]; then
	anota_fila OK; echo "F0b-hosts-given            with the hosts it takes the path for them and names p2-<run id>   OK"
	NO_EMPIEZAN=$((NO_EMPIEZAN + 1))
else
	anota_fila FAILING; echo "F0b-hosts-given            FAILING: status ${rc} [$(printf '%s' "${salida}" | tr '\n' '|' | cut -c1-90)]"; MAL=$((MAL + 1))
fi

set +e
salida="$(NAYLAMP_P2_LOCAL=1 "${P2}" 2>&1)"; rc=$?
set -e
FILAS=$((FILAS + 1))
if [ "${rc}" -eq 2 ] && [[ ${salida} == *'usage:'* ]] && ! [[ ${salida} == *'gate: verdict '* ]]; then
	anota_fila OK; echo "F1-no-subcommand           it exits 2 and prints the usage   OK"
	NO_EMPIEZAN=$((NO_EMPIEZAN + 1))
else
	anota_fila FAILING; echo "F1-no-subcommand           FAILING: status ${rc}"; MAL=$((MAL + 1))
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
	anota_fila OK; echo "F1b-unknown-subcommand     it exits 2, prints the usage and leaves nothing in gate/out   OK"
	NO_EMPIEZAN=$((NO_EMPIEZAN + 1))
else
	anota_fila FAILING; echo "F1b-unknown-subcommand     FAILING: status ${rc}, ${antes} folders in gate/out before and ${despues} after"; MAL=$((MAL + 1))
fi

copia="$(prepara run-id \
	'	[0-9]*Z-[0-9]*) ;;' \
	'	never-matches) ;;')"
set +e
salida="$(NAYLAMP_P2_LOCAL=1 NAYLAMP_P2_REPO="${REPO_DIR}" "${copia}" all 2>&1)"; rc=$?
set -e
FILAS=$((FILAS + 1))
if [ "${rc}" -eq 2 ] && [[ ${salida} == *'does not have the form of the folders this script removes'* ]] && ! [[ ${salida} == *'gate: verdict '* ]]; then
	anota_fila OK; echo "F2-run-id                  a run id of another form: it exits 2 before it makes anything   OK"
	NO_EMPIEZAN=$((NO_EMPIEZAN + 1))
else
	anota_fila FAILING; echo "F2-run-id                  FAILING: status ${rc}"; MAL=$((MAL + 1))
fi

# F3: a node that outlives its run is counted. Two processes take the command
# lines of a node of each kind, with the paths that gate/p2.sh gives them, and a
# third one the line of a node of gate/p2-hosts-test.sh, which is not of a
# rehearsal.
FILAS=$((FILAS + 1))
rutas="$(NAYLAMP_P2_LOCAL=1 NAYLAMP_P2_SOURCE_ONLY=1 bash -c 'source "$1"; printf "%s\n" "${BIN}" "${MUTANTE}"' rutas "${P2}")"
rutas="${rutas}
${TMPDIR:-/tmp}/naylamp-hosts.other/nativo/naylampd-mutante"
imitados=""
while IFS= read -r ruta; do
	# Without descriptor 9, or it would keep the lock of a bench that was killed.
	bash -c 'exec -a "$1 node -id 1" sleep 60' imita "${ruta}" 9>&- &
	imitados="${imitados} $!"
done <<< "${rutas}"
sleep 1
con="$(nodos_vivos)" || con="an unknown number"
# shellcheck disable=SC2086
kill ${imitados} 2>/dev/null || true
# shellcheck disable=SC2086
wait ${imitados} 2>/dev/null || true
sin="$(nodos_vivos)" || sin="an unknown number"
if [ "${con}" = 2 ] && [ "${sin}" = 0 ]; then
	anota_fila OK; echo "F3-survivors-seen          a node of the tree and one of the mutant are counted, and one of another test is not   OK"
	NO_EMPIEZAN=$((NO_EMPIEZAN + 1))
else
	anota_fila FAILING; echo "F3-survivors-seen          FAILING: it counts ${con} with them and ${sin} without them, and it has to count 2 and 0"; MAL=$((MAL + 1))
fi

echo
echo "--- rows that run a rehearsal ---"

copia="$(prepara control)"
fila control pass carry P2.workload.acked "${copia}" 0

# The manifest stops getting the acknowledged writes. The oracle would be empty
# and every later check would pass with nothing to look at.
copia="$(prepara silent-manifest \
	'			echo "$*" >> "${MANIFEST}"' \
	'			: # mutation: the write is acknowledged and is not in the manifest')"
fila silent-manifest fail carry P2.workload.acked "${copia}" 1

# An acknowledged id that does not come back: an id nobody wrote is added to
# the list of live ones.
copia="$(prepara id-that-is-lost \
	"	done < \"\${OUT_LOCAL}/live-ids.txt\"" \
	"	done < <(cat \"\${OUT_LOCAL}/live-ids.txt\"; echo 424242)")"
fila id-that-is-lost fail carry P2.recover.acked "${copia}" 1

# The manifest names a write that the run never made. verify-log must not accept
# it.
copia="$(prepara phantom-in-the-manifest \
	'	local t0 t1 i n_ok=0 n_try=0' \
	'	local t0 t1 i n_ok=0 n_try=0
	trap "echo \"put 777777 1,0,0,0,0,0,0,0\" >> \"${MANIFEST}\"" RETURN')"
fila phantom-in-the-manifest fail carry P2.recover.faithful "${copia}" 1

# Hygiene stops killing. The mutation takes out both passes, the plain kill and
# the `kill -9` that follows it: either one alone still stops the nodes, and the
# verdict would be pass.
copia="$(prepara hygiene-that-kills-nothing \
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
	'	: # mutation: nothing is killed')"
fila hygiene-that-kills-nothing fail carry P2.hygiene "${copia}" 1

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
copia="$(prepara rehearsal-taken-for-a-run 	'		p2-local-*) return 1 ;;' \
	'		p2-local-*) return 0 ;;')"
fila rehearsal-taken-for-a-run fail carry P2.hygiene "${copia}" 1

# One replica runs another binary. The mutation has a node run a copy with
# another name, and the check of identity has to see it.
copia="$(prepara another-binary \
	'	local dir="${FLEET}/node${n}"' \
	'	local dir="${FLEET}/node${n}"
	if [ "${n}" = 3 ]; then cp "${BIN}" "${OUT_LOCAL}/another-naylampd"; local BIN="${OUT_LOCAL}/another-naylampd"; fi')"
fila another-binary fail carry P2.pre.identity "${copia}" 1

# Where the binary comes from. The mutation hides the tree from the check.
copia="$(prepara no-tree \
	'	head="$(cd "${REPO_DIR}" && git rev-parse HEAD 2>/dev/null || true)"' \
	'	head=""')"
fila no-tree fail carry P2.provenance "${copia}" 1

# The one row where the run has to stop. The mutation calls a command that does
# not exist in the middle of a phase. The script has to say that it was cut
# short, still print its verdicts, and not exit with 0.
copia="$(prepara stop-in-the-middle \
	'	t0="$(ahora)"
	for i in $(seq 1 3); do' \
	'	t0="$(no-such-command)"
	for i in $(seq 1 3); do')"
fila stop-in-the-middle none abort P2.workload.acked "${copia}" nonzero

# P2.build: the binary is not where the phase looks for it.
copia="$(prepara build-with-no-binary \
	'[ -x "${BIN}" ] || fail "P2.build:' \
	'[ -x "${BIN}.missing" ] || fail "P2.build:')"
fila build-with-no-binary fail carry P2.build "${copia}" 1 build

# P2.pre.fleet: one replica cannot listen, because the address is not of this
# machine.
copia="$(prepara node-that-cannot-listen \
	'-listen "${HOSTADDR}:${NODE_PORTS[$n]}"' \
	'-listen "203.0.113.9:${NODE_PORTS[$n]}"')"
fila node-that-cannot-listen fail carry P2.pre.fleet "${copia}" 1 pre

# P2.recover.boots: the replicas that were cut are not started again.
copia="$(prepara nodes-not-restarted \
	'	for n in 1 2; do
		launch_node "${n}"
	done' \
	'	for n in 1 2; do
		: # mutation: the replica is not started
	done')"
fila nodes-not-restarted fail carry P2.recover.boots "${copia}" 1

# P2.recover.elects: the query that shows there is a leader is no longer valid.
copia="$(prepara query-that-is-not-valid \
	'	if espera_consulta 3; then' \
	'	if espera_consulta 0; then')"
fila query-that-is-not-valid fail carry P2.recover.elects "${copia}" 1

# P2.recover.idem: the second reading is made on another replica, so the two
# digests do not have to match.
copia="$(prepara digest-of-another-copy \
	'h2="$("${BIN}" state-hash -id 1 -peers "$(peers_of 1)" -dir "${copia}"' \
	'h2="$("${BIN}" state-hash -id 2 -peers "$(peers_of 2)" -dir "${OUT_LOCAL}/cold-node2"')"
fila digest-of-another-copy fail carry P2.recover.idem "${copia}" 1

# The rows of phase_red use the subcommand `red`, which runs that phase alone and
# takes some twenty seconds.
#
# P2.red.mutation: the mutant does not build.
copia="$(prepara mutant-that-does-not-build \
	'b = """	// red arm mutation: the AppendEntries barrier removed.' \
	'b = """	this is not Go')"
fila mutant-that-does-not-build fail carry P2.red.mutation "${copia}" 1 red

# A mutation that changes nothing: it adds a comment and leaves the barrier
# where it was. The binary changes and the tests of the tree stay green, and
# P2.red.bites has to see it. Without that check the phase would certify a
# mutation that never arrived.
copia="$(prepara mutation-with-no-effect \
	'b = """	// red arm mutation: the AppendEntries barrier removed.
	s.lastIndex = entries[len(entries)-1].Index"""' \
	'b = """	// red arm mutation: this one deliberately does not remove anything.
	if err := s.active.Sync(); err != nil {
		return fmt.Errorf("raft: fsync entries: %w", err)
	}
	s.lastIndex = entries[len(entries)-1].Index"""')"
fila mutation-with-no-effect fail carry P2.red.bites "${copia}" 1 red

# A mutant that does not form a cluster. Its data folder cannot be written, so
# the nodes stop as they start.
copia="$(prepara mutant-that-does-not-start \
	'-dir "${MUT_ROOT}/flota/node${n}/data" -dim' \
	'-dir "/dev/null/cannot-write-here" -dim')"
fila mutant-that-does-not-start fail carry P2.red.daemon "${copia}" 1 red

copia="$(prepara cut-that-misses-one \
	'	for n in 1 2; do
		kill -9 "${PID_BEFORE[$n]}" 2>/dev/null || true
	done' \
	'	for n in 2; do
		kill -9 "${PID_BEFORE[$n]}" 2>/dev/null || true
	done')"
fila cut-that-misses-one fail carry P2.cut.fired "${copia}" 1
sin_supervivientes F9 "after a cut that left a replica alive"

# A hygiene that does not kill leaves three nodes running, and only the cleaning
# at the exit can stop them. It needs their pids, which are kept outside the
# folder that hygiene removes. This row checks that it finds them.
sin_supervivientes F8 "after every row"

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
count_dir="${SCRATCH}/F10-count"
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
	printf '%-26s %s\n' "F10-count" "it counts 0 in an empty gate/out and 3 in one with three artifacts   OK"
elif [ "${found}" = 1 ]; then
	anota_fila FAILING
	printf '%-26s %s\n' "F10-count" "FAILING: empty: status ${rc_empty}, count [${got_empty}]; with three: status ${rc_three}, count [${got_three}]"
	MAL=$((MAL + 1))
else
	anota_fila FAILING
	printf '%-26s %s\n' "F10-count" "FAILING: the line that counts was found ${found} times and not once"
	MAL=$((MAL + 1))
fi
# Both folders go with the row. SCRATCH keeps the logs of the rows,
# and these are not logs.
rm -rf -- "${SCRATCH}/F10-count"
techo_de_ensayos

echo
# The kinds of row are added up before the total is printed, so that the total
# already counts the failure if they do not match.
if [ "$((NO_EMPIEZAN + SIGUEN + ABORTAN + SUPERVIV + TECHO + STEPS))" -ne "${FILAS}" ]; then
	echo "guard: the kinds of row do not add up to the rows that ran" >&2
	anota_fila FAILING
	MAL=$((MAL + 1))
fi

# Both totals come from ROW_LOG and are compared with FILAS and MAL.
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
if [ "${n_filas}" -ne "${FILAS}" ]; then
	echo "test: the log has ${n_filas} rows and the counter ${FILAS}" >&2
	exit 1
fi
if [ "${n_falla}" -ne "${MAL}" ]; then
	echo "test: the log has ${n_falla} failures and the counter ${MAL}" >&2
	exit 1
fi
echo "red verdicts: ${ROJAS}"
echo "${NO_EMPIEZAN} rows start no node, $((SIGUEN + ABORTAN)) run a rehearsal and ${ABORTAN} of those is cut short,"
echo "${SUPERVIV} look for nodes left running, ${TECHO} counts the artifacts that are kept and ${STEPS} runs that count by itself"
echo "the output of each row is in ${SCRATCH}"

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
				rm -rf -- "${d}" && retirados=$((retirados + 1))
				;;
			*)
				echo "guard: not removing ${d}: this script did not make it" >&2
				;;
		esac
	done
	printf '%s' "${retirados}"
}
RETIRADOS="$(barre_bancos_viejos)"
QUEDAN="$(ls -d "${TMPDIR:-/tmp}"/naylamp-p2-guard-[0-9]* 2>/dev/null | wc -l | tr -d ' ')"
echo "work folders of old runs removed: ${RETIRADOS}; ${QUEDAN} are left, of ${CONSERVA} at most"

[ "${MAL}" -eq 0 ] || exit 1
exit 0
