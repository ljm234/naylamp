#!/usr/bin/env bash
# sello-mutantes-p2.sh: tests the tests of gate/p2.sh. It puts one mistake at a
# time in a copy of gate/, runs gate/p2-iron-test.sh there, and says which rows
# fail. A mistake that makes no row fail is a decision that nobody checks.
#
# The copy is made without gate/out. The working tree is not touched.
#
# It is not a step of CI and is run by hand after a change in p2.sh. Each
# mistake is found by the exact text it replaces, so any edit of those lines
# needs an edit here, and CI would fail over a change that is right. The last
# line says how long it took.
#
# Usage:
#   bash gate/sello-mutantes-p2.sh <repository path> <parent directory>
set -uo pipefail

# What is removed is a folder that this script makes inside the one it is given,
# with a name of its own and the pid. The folder that is given has to exist and
# is not touched. Without arguments it prints the usage.
if [ "$#" -lt 2 ]; then
	cat >&2 <<'USO'
usage: bash gate/sello-mutantes-p2.sh <repository path> <parent directory for the workshop>

  The workshop is created INSIDE the parent, with a name of its own and the pid inside, and it is
  the only thing this script deletes. The parent has to exist already and is not touched.

  It exits 0 if the control stays at zero and no mutant comes out silent, 1 if not, and 2 if
  the check could not be made, which is neither a pass nor a failure.
USO
	exit 2
fi
REPO="$1"
PADRE="$2"
[ -d "${REPO}/gate" ] && [ -f "${REPO}/go.work" ] || {
	echo "sello-mutantes: ${REPO} does not look like the root of this repository" >&2; exit 2; }
[ -d "${PADRE}" ] || {
	echo "sello-mutantes: ${PADRE} does not exist, and this script does not create the parent directory" >&2; exit 2; }
TALLER="${PADRE}/naylamp-sello-mutantes-$$"
case "${TALLER}" in
	"${PADRE}/naylamp-sello-mutantes-"[0-9]*) ;;
	*) echo "sello-mutantes: the workshop ${TALLER} does not have the shape this script deletes by" >&2; exit 2 ;;
esac
rm -rf -- "${PADRE}/naylamp-sello-mutantes-$$"; mkdir -p "${TALLER}/gate/out"
for f in "${REPO}"/gate/*.sh "${REPO}"/gate/*.txt; do cp "${f}" "${TALLER}/gate/"; done
cp "${REPO}/go.work" "${TALLER}/" 2>/dev/null || true
# The sources of the engine go too, because row 17db looks in engine/ for the
# text that p2-preflight.sh waits for. Nothing is compiled.
(cd "${REPO}" && find engine -name '*.go' -print0) | while IFS= read -r -d '' g; do
	mkdir -p "${TALLER}/$(dirname "${g}")"
	cp "${REPO}/${g}" "${TALLER}/${g}"
done

# Each mistake has a name of its own. This is checked before anything is copied,
# because two with the same name could not be told apart in the report.
IDS_REPES="$(grep -oE '^(mutante|mitad) M[0-9a-z]+' "$0" | awk '{print $2}' | sort | uniq -d | tr '\n' ' ')"
if [ -n "${IDS_REPES%% }" ] && [ -n "${IDS_REPES}" ]; then
	echo "sello-mutantes: there are repeated mutant ids and the report could not be read: ${IDS_REPES}" >&2
	echo "sello-mutantes: each mutant or half carries an id of its own; the highest in use is seen with grep -oE '^(mutante|mitad) M[0-9]+' over this file" >&2
	exit 2
fi

T_INICIO="$(/usr/bin/python3 -c 'import time; print("%.3f" % time.time())' 2>/dev/null || echo 0)"
echo "MUTATION SWEEP: the seal of gate/p2.sh against gate/p2-iron-test.sh"
echo "date: $(date -u '+%Y-%m-%dT%H:%M:%SZ')"
echo "machine: $(sysctl -n hw.model 2>/dev/null || uname -m), $(uname -sr)"
echo "tree: $(cd "${REPO}" && git rev-parse --short HEAD), $(cd "${REPO}" && git status --porcelain | wc -l | tr -d ' ') uncommitted entries"
echo "workshop: ${TALLER}"
echo

CONTROL=0; MUTANTES=0; MUDOS=0; MITADES=0; MITADES_MAL=0
corre() {
	# The bench runs with the PATH as it is. It does not need go.
	bash "${TALLER}/gate/p2-iron-test.sh" 2>/dev/null
}
control() {
	# Every script is restored, because a mistake can be in more than one.
	for f in "${REPO}"/gate/*.sh; do cp "${f}" "${TALLER}/gate/"; done
	cp "${REPO}/gate/p2.sh" "${TALLER}/gate/p2.sh"
	local n salida
	salida="$(corre)"
	n="$(printf '%s' "${salida}" | grep -cE '^ROW .* FAILING ' || true)"
	CONTROL="${n}"
	if ! [[ ${salida} == 'RESULTADO: '* || ${salida} == *$'\n''RESULTADO: '* ]]; then
		echo "CONTROL   unmutated: the bench ABORTS. Without a green control this sweep says nothing" >&2
		CONTROL=-1
		return
	fi
	printf 'CONTROL   unmutated: %s rows failing, and the bench reaches its summary\n' "${n}"
	echo
}
# One function applies the mistakes, for `mutante` and for `mitad`.
aplica_mutacion() {
	/usr/bin/python3 - "$1" "$2" "$3" <<'FINDELPYTHON'
import sys
p, viejo, nuevo = sys.argv[1], sys.argv[2], sys.argv[3]
s = open(p, encoding='utf-8').read()
# The text is looked for in the code alone. The lines that hold nothing but a
# comment are left out, so a comment of the script can change without a change
# here. donde[i] is the place in the file of the character i of the code.
codigo = ''
donde = []
pos = 0
for linea in s.splitlines(True):
    if not linea.lstrip().startswith('#'):
        codigo += linea
        donde.extend(range(pos, pos + len(linea)))
    pos += len(linea)
veces = codigo.count(viejo)
if veces != 1:
    sys.stderr.write('the text of the mutation is there %d times and not once\n' % veces)
    raise SystemExit(3)
i = codigo.index(viejo)
antes, despues = donde[i], donde[i + len(viejo) - 1] + 1
open(p, 'w', encoding='utf-8').write(s[:antes] + nuevo + s[despues:])
FINDELPYTHON
}

# `mitad` is for a decision that two checks protect. Removing one of them must
# not make a row fail, because the other one stops it, and it is reported if it
# does. The mistake that removes both goes apart, as an ordinary one.
mitad() {
	local etiqueta="$1" viejo="$2" nuevo="$3" glosa="$4" salida caidas
	local objeto="${5:-p2.sh}"
	MUTANTES=$((MUTANTES + 1))
	MITADES=$((MITADES + 1))
	for f in "${REPO}"/gate/*.sh; do cp "${f}" "${TALLER}/gate/"; done
	cp "${REPO}/gate/${objeto}" "${TALLER}/gate/${objeto}"
	if ! aplica_mutacion "${TALLER}/gate/${objeto}" "${viejo}" "${nuevo}"; then
		printf '%-5s MOUNT FAILURE: the mutation could not be applied   %s\n' "${etiqueta}" "${glosa}"
		MITADES_MAL=$((MITADES_MAL + 1))
		return
	fi
	salida="$(corre)"
	caidas="$(printf '%s' "${salida}" | grep -E '^ROW .* FAILING ' | awk '{print $2}' | tr '\n' ' ')"
	if ! [[ ${salida} == 'RESULTADO: '* || ${salida} == *$'\n''RESULTADO: '* ]]; then
		printf '%-5s UNEXPECTED  the bench ABORTS with half a guard removed   %s\n' "${etiqueta}" "${glosa}"
		MITADES_MAL=$((MITADES_MAL + 1))
	elif [ -z "${caidas}" ]; then
		printf '%-5s HALF  silent AS EXPECTED: the other guard alone stops it   %s\n' "${etiqueta}" "${glosa}"
	else
		printf '%-5s UNEXPECTED  BITES, fall: %-14s the defence was NOT double   %s\n' "${etiqueta}" "${caidas}" "${glosa}"
		MITADES_MAL=$((MITADES_MAL + 1))
	fi
}

mutante() {
	local etiqueta="$1" viejo="$2" nuevo="$3" caidas
	# The fifth argument is the file, p2.sh by default. Two of the decisions are
	# in p2-preflight.sh. The file is restored after each mistake.
	local objeto="${5:-p2.sh}"
	MUTANTES=$((MUTANTES + 1))
	for f in "${REPO}"/gate/*.sh; do cp "${f}" "${TALLER}/gate/"; done
	cp "${REPO}/gate/${objeto}" "${TALLER}/gate/${objeto}"
	if ! aplica_mutacion "${TALLER}/gate/${objeto}" "${viejo}" "${nuevo}"; then
		printf '%-5s MOUNT FAILURE: the mutation could not be applied   %s\n' "${etiqueta}" "$4"
		MUDOS=$((MUDOS + 1))
		return
	fi
	local salida
	salida="$(corre)"
	caidas="$(printf '%s' "${salida}" | grep -E '^ROW .* FAILING ' | awk '{print $2}' | tr '\n' ' ')"
	if ! [[ ${salida} == 'RESULTADO: '* || ${salida} == *$'\n''RESULTADO: '* ]]; then
		printf '%-5s BITES  the bench ABORTS and does not reach its summary   %s\n' "${etiqueta}" "$4"
	elif [ -z "${caidas}" ]; then
		printf '%-5s SILENT  NO ROW FALLS   <-- nobody watches that decision   %s\n' "${etiqueta}" "$4"
		MUDOS=$((MUDOS + 1))
	else
		printf '%-5s BITES  fall: %-18s %s\n' "${etiqueta}" "${caidas}" "$4"
	fi
}

control

mutante M1 'veredicto_del_sello() {
	seal_artifact
' 'veredicto_del_sello() {
	mira_los_sellos
	seal_artifact
}
mira_los_sellos() {
' 'sealing AFTER sweeping, not before'

mutante M2 '			[ -n "$(ls -A "${d}" 2>/dev/null | grep -vx RUNNING)" ] || continue' \
'			[ -n "$(ls -A "${d}" 2>/dev/null)" ] || continue' 'the sweep counts the RUNNING marker as content'

mutante M3 "					printf 'closed:      %s\n' \"\${marca}\" ;;" '					;;' 'the seal is finished WITHOUT a closed line'

mutante M4 "					printf 'verdicts:    %s\n' \"\${VERDICTS# }\"" "					printf '%s\n' \"\${linea}\"" 'the seal is finished without rewriting the verdicts'

mutante M5 '	[ -n "$(ls -A "${OUT_LOCAL}" 2>/dev/null | grep -vx RUNNING)" ] || return 0
	if [ -e "${OUT_LOCAL}/SEALED" ]; then' '	if [ -e "${OUT_LOCAL}/SEALED" ]; then' 'seal_artifact seals an empty artifact too'

mutante M6 '	elif [ "$(grep -m1 '"'"'^expected:'"'"' "${OUT_DIR}/p2-${RUN_ID}/SEALED.a-medias" 2>/dev/null)" = "${esperada}" ] \
		&& [ "$(grep -c '"'"''"'"' "${OUT_DIR}/p2-${RUN_ID}/SEALED.a-medias" 2>/dev/null)" -ge "$(grep -c '"'"''"'"' "${OUT_DIR}/p2-${RUN_ID}/SEALED" 2>/dev/null)" ]; then' \
'	elif true; then' 'the whole condition that decides whether the rewrite is published is removed'

mutante M6b '		&& [ "$(grep -c '"'"''"'"' "${OUT_DIR}/p2-${RUN_ID}/SEALED.a-medias" 2>/dev/null)" -ge "$(grep -c '"'"''"'"' "${OUT_DIR}/p2-${RUN_ID}/SEALED" 2>/dev/null)" ]; then' \
'		; then' 'only the line COUNT half of that condition'

mutante M7 '		[ "${SELLO_ESCRITO_AQUI}" -eq 1 ] && return 0
		echo "gate: ${OUT_LOCAL}/SEALED exists and THIS run did not write it, so nothing here is touched and no seal is completed" >&2
		return 0' '		return 0' 'the branch that confesses a seal this run did not write is removed'

mutante M8 '	case "${OUT_LOCAL}" in
		"${OUT_DIR}/p2-${RUN_ID}") ;;
		*)
			echo "gate: the seal was written but NOT completed: ${OUT_LOCAL} is not p2-${RUN_ID}" >&2
			return 0 ;;
	esac' '	:' 'completa_el_sello accepts any artifact name'

mutante M9 '		rm -f -- "${OUT_DIR}/p2-${RUN_ID}/SEALED.a-medias"
		echo "gate: the seal could not be completed; it keeps the verdicts the hygiene phase wrote" >&2
		echo "gate: the rewrite did not match the seal it came from, so nothing was moved on top of it" >&2' \
'		rm -f -- "${OUT_DIR}/p2-${RUN_ID}/SEALED"
		echo "gate: the seal could not be completed; it keeps the verdicts the hygiene phase wrote" >&2
		echo "gate: the rewrite did not match the seal it came from, so nothing was moved on top of it" >&2' \
'the rejection branch DELETES the seal instead of the file beside it'

mutante M10 '	elif [ "${vistas}" -eq 0 ]; then
		rm -f -- "${OUT_DIR}/p2-${RUN_ID}/SEALED.a-medias"
		echo "gate: the seal has no verdicts line, so it was left exactly as it was and carries no closed line" >&2' \
'	elif false; then
		:' 'the anti-vacuity of a seal with no verdicts line is removed'

mutante M11 '	[ "${SELLO_ESCRITO_AQUI}" -eq 1 ] || return 0
	[ -f "${OUT_LOCAL}/SEALED" ] || return 0' '	[ -f "${OUT_LOCAL}/SEALED" ] || return 0' \
'completa_el_sello without the clause 30 flag'

# M12 takes out the branch for a folder that cannot be written, so the message
# gives another cause. Row 17p sees it.
mutante M12 '	if [ ! -s "${OUT_DIR}/p2-${RUN_ID}/SEALED.a-medias" ]; then
		rm -f -- "${OUT_DIR}/p2-${RUN_ID}/SEALED.a-medias"
		echo "gate: the seal could not be completed; it keeps the verdicts the hygiene phase wrote" >&2
		echo "gate: nothing could be written beside it, so that seal now looks like one from a run that did not reach its end, and there is no way to say otherwise from inside a directory that cannot be written" >&2
	elif [ "${vistas}" -eq 0 ]; then' '	if [ "${vistas}" -eq 0 ]; then' \
'the branch that separates "nothing could be written beside it" from the other negatives is removed'

# M18 puts back an ask_on whose status ends the phase under set -e. Only row 17r
# runs the whole phase and sees it.
mutante M18 '		rc_a="$(ask_on "$n" '"'"'pid=$(cat naylamp/naylampd-mutante.pid 2>/dev/null); [ -n "${pid}" ] && kill -0 "${pid}"'"'"'; echo $?)"' \
'		ask_on "$n" '"'"'pid=$(cat naylamp/naylampd-mutante.pid 2>/dev/null); [ -n "${pid}" ] && kill -0 "${pid}"'"'"'
		rc_a=$?' \
'the ask_on of the first loop of the iron hygiene is a bare command again'

# M13 and M14: the two messages of veredicto_del_sello.
mutante M13 '		fail "P2.hygiene: p2 iron artifacts under gate/out with no SEALED file, which make clean will refuse to sweep:${sin}"' \
'		note "P2.hygiene: p2 iron artifacts under gate/out with no SEALED file:${sin}"' \
'the sweep NAMES the unsealed artifacts but stops turning the phase red'

mutante M14 '	if [ "${ES_FIERRO}" -eq 1 ] && [ ! -e "${OUT_LOCAL}/SEALED" ] \
		&& [ -d "${OUT_LOCAL}" ] && [ -n "$(ls -A "${OUT_LOCAL}" 2>/dev/null | grep -vx RUNNING)" ]; then' \
'	if [ "${ES_FIERRO}" -eq 1 ]; then' \
'the "this run did not seal" line fires without asking whether there is a seal or whether there was anything to seal'

# M15 to M17: the message for a run without its own seal, and the two checks of
# the seal that is written.
mutante M15 '	if [ "${ES_FIERRO}" -eq 1 ] && [ ! -e "${OUT_LOCAL}/SEALED" ] \
		&& [ -d "${OUT_LOCAL}" ] && [ -n "$(ls -A "${OUT_LOCAL}" 2>/dev/null | grep -vx RUNNING)" ]; then
		fail "P2.hygiene: this run wrote an artifact and did not seal it, so make clean will refuse to sweep gate/out until somebody seals it by hand"
	fi' '	:' \
'the only guard that speaks of the run in progress is removed WHOLE'

mutante M16 '		while IFS= read -r linea || [ -n "${linea}" ]; do' '		while IFS= read -r linea; do' \
'the rewrite loses the last line when it does not end in a newline'

mutante M17 '	if [ ! -s "${OUT_LOCAL}/SEALED" ]; then
		rm -f -- "${OUT_LOCAL}/SEALED"
		echo "gate: the seal could NOT be written at ${OUT_LOCAL}/SEALED, so this run'"'"'s artifact is unsealed and make clean will refuse to sweep gate/out" >&2
		return 0
	fi' '	:' \
'seal_artifact announces the seal without checking that it was written'

# M19 to M23: how many rehearsals are kept.
mutante M19 '		[ "${nombre}" = "${propio}" ] && continue' '		:' \
'the cap can take away the artifact of the run IN PROGRESS'

mutante M20 '		[ "${n}" -le "${CONSERVA_ENSAYOS}" ] && continue' '		[ "${n}" -le 0 ] && continue' \
'the cap drops to zero and takes away everything that is not from this run'

mutante M21 '	[ "${ES_FIERRO}" -eq 1 ] && { printf '"'"'0'"'"'; return 0; }' '	:' \
'the rehearsal sweep runs on an iron run too'

# M22: two checks keep the output of a run on the hosts from being removed, the
# pattern that lists the folders and the `case` that looks at each name. With
# either one left it survives, so each half alone changes nothing, and M22c
# removes both.
mitad M22 '	for nombre in $(cd "${OUT_DIR}" 2>/dev/null && ls -dt p2-local-[0-9]*Z-[0-9]* 2>/dev/null); do
		d="${OUT_DIR}/${nombre}"
		[ -d "${d}" ] || continue' '	for nombre in $(cd "${OUT_DIR}" 2>/dev/null && ls -dt p2-[0-9a-z]*Z-[0-9]* 2>/dev/null); do
		d="${OUT_DIR}/${nombre}"
		[ -d "${d}" ] || continue' \
'FIRST HALF: the cap pattern is widened and brings the IRON artifacts into the loop'

mitad M22b '		case "${nombre}" in
			p2-local-[0-9]*Z-[0-9]*)
				rm -rf -- "${OUT_DIR}/${nombre}"
				retirados=$((retirados + 1)) ;;
			*)
				echo "gate: NOT removing ${d}: not a rehearsal artifact of this gate" >&2 ;;
		esac' '		rm -rf -- "${OUT_DIR}/${nombre}"
		retirados=$((retirados + 1))' \
'SECOND HALF: the case that refuses what is not a rehearsal name is removed'

mutante M22c '	for nombre in $(cd "${OUT_DIR}" 2>/dev/null && ls -dt p2-local-[0-9]*Z-[0-9]* 2>/dev/null); do
		d="${OUT_DIR}/${nombre}"
		[ -d "${d}" ] || continue
		[ "${nombre}" = "${propio}" ] && continue
		n=$((n + 1))
		[ "${n}" -le "${CONSERVA_ENSAYOS}" ] && continue
		case "$(marcador_de "${d}")" in
			vivo)
				echo "gate: NOT removing ${d}: its run is still alive, marker and live pid inside" >&2
				continue ;;
			ilegible)
				echo "gate: NOT removing ${d}: it carries a marker whose pid cannot be read, and that is not the same as being dead" >&2
				continue ;;
			muerto)
				echo "gate: removing ${d} under the cap: it carries the marker of an unfinished run" >&2 ;;
		esac
		case "${nombre}" in
			p2-local-[0-9]*Z-[0-9]*)
				rm -rf -- "${OUT_DIR}/${nombre}"
				retirados=$((retirados + 1)) ;;
			*)
				echo "gate: NOT removing ${d}: not a rehearsal artifact of this gate" >&2 ;;
		esac
	done' '	for nombre in $(cd "${OUT_DIR}" 2>/dev/null && ls -dt p2-[0-9a-z]*Z-[0-9]* 2>/dev/null); do
		d="${OUT_DIR}/${nombre}"
		[ -d "${d}" ] || continue
		[ "${nombre}" = "${propio}" ] && continue
		n=$((n + 1))
		[ "${n}" -le "${CONSERVA_ENSAYOS}" ] && continue
		rm -rf -- "${OUT_DIR}/${nombre}"
		retirados=$((retirados + 1))
	done' \
'BOTH AT ONCE: the cap looks at everything starting with p2- and deletes without checking the shape or the marker'

mutante M23 '		[ -d "${OUT_DIR}/p2-local-${id}" ] && continue' '		:' \
'the fleet is retired even though its artifact is still there'

# M24 to M27: a run that is alive is not removed.
mutante M24 '		case "$(marcador_de "${d}")" in
			vivo)
				echo "gate: NOT removing ${d}: its run is still alive, marker and live pid inside" >&2
				continue ;;
			ilegible)
				echo "gate: NOT removing ${d}: it carries a marker whose pid cannot be read, and that is not the same as being dead" >&2
				continue ;;
			muerto)
				echo "gate: removing ${d} under the cap: it carries the marker of an unfinished run" >&2 ;;
		esac' '		:' \
'the cap deletes by age again without looking at the marker: the incident for the THIRD time'

mutante M25 '			ilegible)
				echo "gate: NOT removing ${d}: it carries a marker whose pid cannot be read, and that is not the same as being dead" >&2
				continue ;;' '			ilegible) ;;' \
'an unreadable pid is treated as dead: two answers where there are three'

mutante M26 '	if kill -0 "${pid}" 2>/dev/null || ps -p "${pid}" >/dev/null 2>&1; then
		printf '"'"'vivo'"'"'
	else
		printf '"'"'muerto'"'"'
	fi' '	printf '"'"'muerto'"'"'' \
'marcador_de says DEAD always, which means no marker protects'

mutante M27 '	[ -f "${d}/RUNNING" ] || { printf '"'"'sin-marcador'"'"'; return 0; }' '	[ -f "${d}/RUNNING" ] && { printf '"'"'vivo'"'"'; return 0; }' \
'the predicate becomes the FILE and not the process: an orphan marker blocks the cap forever'

# M28 to M37: what a run on the hosts prints, where its client runs, and the
# steps of p2-preflight.sh.
mutante M28 '	if [ "${ES_FIERRO}" -eq 1 ]; then
		banner_fierro
	else
		banner_ensayo
	fi' '	banner_ensayo' \
'the banner loses its iron branch: the artifact declares itself a loopback rehearsal again'

mutante M29 '		if [ "${ES_FIERRO}" -eq 1 ]; then
			echo "gate: all IRON checks passed (${EXPECTED})"
		else
			echo "gate: all rehearsal checks passed (${EXPECTED})"
		fi' '		echo "gate: all rehearsal checks passed (${EXPECTED})"' \
'the LAST line of the log says rehearsal again on an iron run'

mutante M30 '		out="$(run_on 1 "cd naylamp && NAYLAMP_TLS_CERT=certs/node-${CLIENT_ID}.pem NAYLAMP_TLS_KEY=certs/node-${CLIENT_ID}-key.pem NAYLAMP_TLS_CA=certs/ca.pem ./bin/naylampd client -listen ${PRIV[1]}:${MUT_CLIENT_PORT_FIERRO} -group '"'"'${mgroup}'"'"' -dim ${DIM} -op put -id 7 -vec '"'"'$(vec_for 7)'"'"' ; echo __RC__=\$?" 2>&1)"' \
'		out="$("${BIN}" client -listen "${PRIV[1]}:${MUT_CLIENT_PORT_FIERRO}" -group "${mgroup}" -dim "${DIM}" -op put -id 7 -vec "$(vec_for 7)" </dev/null 2>&1)"' \
'the mutant client runs on this laptop again, against an address this machine does not have'

# M31 leaves a script that still runs. A mistake that broke the syntax would
# stop the bench and show nothing about the row.
mutante M31 '	ask_on "${n}" "python3 -c \"
import os
d = os.path.dirname('"'"'${TESTIGO_REMOTO}'"'"') or '"'"'.'"'"'
f = os.open('"'"'${TESTIGO_REMOTO}'"'"', os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o644)
os.write(f, b'"'"'\\0'"'"' * ${TESTIGO_SEMILLA})
os.fsync(f)
os.close(f)
h = os.open(d, os.O_RDONLY)
os.fsync(h)
os.close(h)
\""' '	ask_on "${n}" "head -c ${TESTIGO_SEMILLA} /dev/zero > ${TESTIGO_REMOTO} && sync"' \
'the witness goes back to the GLOBAL sync: the instrument annulling what it measures'

mutante M32 '		if committed "${out}"; then
			echo "put ${id} ${vec} confirmed" >> "${MANIFEST}"' '		echo "put ${id} ${vec} uncertain" >> "${MANIFEST}"
		if committed "${out}"; then
			echo "put ${id} ${vec} confirmed" >> "${MANIFEST}"' \
'the in-flight writer notes uncertain BEFORE sending: every id becomes ambiguous, including the ones that came back with their ack'

mutante M33 '			seguidos=$(( seguidos + 1 ))
			[ "${seguidos}" -ge "${EN_VUELO_FALLOS_SEGUIDOS}" ] && break' '			seguidos=$(( seguidos + 1 ))' \
'the in-flight writer loses its bound of consecutive failures and goes on against three machines that no longer answer'

mutante M34 '	if "${GATE_DIR}/deploy.sh" >/dev/null 2>&1; then' '	if true; then' \
'the hot half stops deploying the binary and the certificates' p2-preflight.sh

mutante M35 '	if "${GATE_DIR}/cluster.sh" start >/dev/null 2>&1; then' '	if true; then' \
'the hot half stops raising the fleet' p2-preflight.sh

mutante M36 '	paso "naylamp/data, naylamp/logs and naylamp/data-mutante EMPTY on the three, checked and not assumed"' \
'	paso "naylamp/data not looked at"' \
'the hot half stops demanding the starting state of the hosts' p2-preflight.sh

mutante M37 '			'"'"'sudo -n test -w /proc/sysrq-trigger'"'"' >/dev/null 2>&1; then' \
'			'"'"'true'"'"' >/dev/null 2>&1; then' \
'the sudo of the cut stops being exercised before the cut' p2-preflight.sh

# M38 to M44: the manifest, the range of ids of the writer, and the waits
# after a cut.
mutante M38 '    if estado == INCIERTO:
        continue' '    pass' \
'the live set stops looking at the state again: the uncertain lines are demanded present and the run comes out red saying the engine lost an acked write'

mutante M39 'ID_EN_VUELO_DESDE=100' 'ID_EN_VUELO_DESDE=500' \
'the in-flight range goes back to 500: id 512 gives the ZERO vector and thirty ids collide with those of the workload'

mutante M40 '	choques="$(comprueba_rango_en_vuelo)"
	if [ "${choques}" != "0 0" ]; then' '	choques="0 0"
	if false; then' \
'the range guard stops running before writing'

mutante M41 '		printf '"'"'%s %s\n'"'"' "${id}" "${vec}" >> "${OUT_LOCAL}/en-vuelo-enviados.txt"' '		:' \
'what was sent stops being noted before sending it: a death between the ack and its line leaves a committed id out of the manifest'

mutante M42 '		grep -q "^put ${id} ${vec} confirmed\$" "${MANIFEST}" 2>/dev/null && continue
		grep -q "^put ${id} ${vec} uncertain\$" "${MANIFEST}" 2>/dev/null && continue' '		grep -q "^put ${id} ${vec} confirmed\$" "${MANIFEST}" 2>/dev/null && continue' \
'the fold stops being idempotent and duplicates lines when called twice'

mutante M43 '	if [ "${acks_en_vuelo}" -gt 0 ]; then' '	if true; then' \
'P2.cut.envuelo turns green without there having been a single in-flight ack'

mutante M44 '	wait ${pids_corte_rojo}' '	wait' \
'phase_red_fierro waits again with a bare wait behind its cut'

# M45 to M49: the order of the verdicts in the phase of the cut, and the checks
# of p2-preflight.sh.
mutante M45 '	end_check P2.cut.fired

	veredicto_en_vuelo' '	veredicto_en_vuelo
	end_check P2.cut.fired' \
'veredicto_en_vuelo goes back INSIDE the P2.cut.fired block and its begin_check erases the FAILs of the phase'

mutante M46 '			'"'"'find naylamp/data naylamp/logs naylamp/data-mutante -mindepth 1 2>/dev/null | grep -c . ; echo __FIN__'"'"' 2>/dev/null || true)"
		case "${antes}" in' \
'			'"'"'ls -A naylamp/data naylamp/logs naylamp/data-mutante 2>/dev/null | grep -c . ; echo __FIN__'"'"' 2>/dev/null || true)"
		case "${antes}" in' \
'the precondition counts with ls -A again, which gives three over three empty directories' p2-preflight.sh

mutante M47 '		ok "the fleet elected a leader, and host ${quien} wrote it with ${LITERAL_LIDER}; the three were asked because only the one that WINS leaves that line"' \
'		ok "the fleet elected a leader, read from host 1"' \
'the leader message stops saying which of the three was read' p2-preflight.sh

# M50 to M53: the writer that runs while the cut happens, and the marker
# of a live run.
mutante M50 '	veredicto_en_vuelo' '	# the verdict goes away from here' \
'the phase stops calling the in-flight verdict: P2.cut.envuelo is not registered and the iron list misses it'

mutante M51 '	if grep -q '"'"'^ack '"'"' "${OUT_LOCAL}/en-vuelo.txt" 2>/dev/null; then
		note "the in-flight writer has at least one acknowledged write; cutting now, so its age at the cut is as close to zero as this gate can put it"' \
'	if false; then
		note "the in-flight writer has at least one acknowledged write; cutting now, so its age at the cut is as close to zero as this gate can put it"' \
'the cut stops waiting for the first ack of the in-flight writer'

mutante M52 '	if [ -n "${PID_EN_VUELO:-}" ]; then
		kill "${PID_EN_VUELO}" 2>/dev/null || true
		wait "${PID_EN_VUELO}" 2>/dev/null || true
	fi' '	:' \
'the trap stops killing the in-flight writer, which survives the abort writing behind the seal'

# M53 is expected to make no row fail. The bench does not run phase_build, which
# would build and copy binaries, and gate/sitio-test.sh declares that call for
# the same reason.
mitad M53 '	escribe_running
	if [ "${ES_FIERRO}" -eq 1 ]; then' '	if [ "${ES_FIERRO}" -eq 1 ]; then' \
'phase_build stops writing the RUNNING marker: its place is DECLARED exempt in gate/sitio-test.sh'

# M47b and M54 to M56: one mistake for each of the rows 17db, 17ic, 17ib
# and 17ie.

mutante M47b "	local LITERAL_LIDER='role=leader'" \
"	local LITERAL_LIDER='became leader'" \
'the leader literal goes back to the phrase the engine does NOT write' p2-preflight.sh

mutante M54 '		( if testigo_arma "$n"; then echo 0 > "${OUT_LOCAL}/arma-rc-${n}"; else echo 1 > "${OUT_LOCAL}/arma-rc-${n}"; fi ) &' \
'		( testigo_arma "$n"; echo $? > "${OUT_LOCAL}/arma-rc-${n}" ) &' \
'the parallel arming loses its errexit exemption: with one arm failing, the subshell dies before writing its rc'

mutante M55 '	wait ${pids_arma}' \
'	:' \
'the arms are launched in the background and NOT waited for: the cut comes before the seeds are in place'

mutante M56 '	if [ "${acks_en_vuelo}" -gt 0 ]; then' \
'	if [ "${acks_en_vuelo}" -gt 999 ]; then' \
'the in-flight verdict never reaches pass, even with acks'

# M57 and M58 take -durable out of one of the two calls to verify-log. Row 17ja
# sees the first and row 17jb the second: without the flag a copy is judged by
# what it calls committed and not by what it has on disk.
mutante M57 '-manifest "${MANIFEST}" -dim "${DIM}" -durable' \
'-manifest "${MANIFEST}" -dim "${DIM}"' \
'P2.recover.faithful audits what the hard state calls committed: a correct replica cut right after an ack verifies unfaithful'

mutante M58 '-manifest "${OUT_LOCAL}/manifest-mutante.txt" -dim "${DIM}" -durable' \
'-manifest "${OUT_LOCAL}/manifest-mutante.txt" -dim "${DIM}"' \
'the red arm audits what the hard state calls committed: a mutant that kept its acked write on disk counts as a loss'

# M59: the redirection over the whole `if`, which row 17if sees.
mutante M59 '		( if testigo_arma "$n"; then echo 0 > "${OUT_LOCAL}/arma-rc-${n}"; else echo 1 > "${OUT_LOCAL}/arma-rc-${n}"; fi ) &' \
'		( if testigo_arma "$n"; then echo 0; else echo 1; fi > "${OUT_LOCAL}/arma-rc-${n}" ) &' \
'the file with the status of the arming also takes what testigo_arma prints'

# M60: the rehearsal says nothing about one of the verdicts it does not give,
# which row 17bi sees.
mutante M60 'P2.pre.sysrq, P2.cut.bytes, P2.cut.envuelo, P2.red.barrier and P2.red.fires.' \
'P2.pre.sysrq, P2.cut.bytes, P2.red.barrier and P2.red.fires.' \
'the text of the rehearsal leaves out P2.cut.envuelo'

echo
# The last line has the form that gate/msg-cifras.sh reads: the rows, and how
# many of them fail. A failing row here is a mistake that no row of the bench
# sees.
echo "and the unmutated CONTROL gave ${CONTROL} rows failing over the whole bench"
if [ "${MITADES}" -ne 0 ]; then
	echo "${MITADES} of those are HALVES of a double defence: they are expected silent, and ${MITADES_MAL} came out otherwise"
fi
T_FIN="$(/usr/bin/python3 -c 'import time; print("%.3f" % time.time())' 2>/dev/null || echo 0)"
/usr/bin/python3 -c "print('clock: %.1f s end to end, %s bench runs, the control run included' % (${T_FIN} - ${T_INICIO}, ${MUTANTES} + 1))" 2>/dev/null || true
echo "RESULTADO: ${MUTANTES} rows, $((MUDOS + MITADES_MAL)) failing"
rm -rf -- "${PADRE}/naylamp-sello-mutantes-$$"
[ "${MUDOS}" -eq 0 ] && [ "${MITADES_MAL}" -eq 0 ] && [ "${CONTROL}" -eq 0 ] || exit 1
exit 0
