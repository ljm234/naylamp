#!/usr/bin/env bash
# sello-mutantes-p2.sh: tests the tests of gate/p2.sh. It puts one mistake at a
# time in a copy of gate/, runs gate/p2-iron-test.sh there, and says which rows
# fail. A mistake that makes no row fail is a decision that nobody checks.
#
# The copy is made without gate/out. The working tree is not touched.
#
# It is not a step of CI and is run by hand after a change in p2.sh. Each
# mistake is found by the exact text it replaces, so any edit of those lines
# needs an edit here, and CI would fail over a change that is right. The line
# before the total says how long it took.
#
# Usage:
#   bash gate/sello-mutantes-p2.sh <repository path> <parent directory>
set -uo pipefail

# What is removed is a folder that this script makes inside the one it is given,
# with a name of its own and the pid. The folder that is given has to exist and
# is not touched. Without arguments it prints the usage.
if [ "$#" -lt 2 ]; then
	cat >&2 <<'USO'
usage: bash gate/sello-mutantes-p2.sh <repository path> <parent directory>

The work goes in a folder that is made inside the parent directory and removed at
the end. The parent directory has to exist, and nothing else in it is touched.

Exit: 0 every mistake makes the bench fail as expected
      1 one does not, or the bench fails without any mistake
      2 the sweep could not run
USO
	exit 2
fi
REPO="$1"
PADRE="$2"
[ -d "${REPO}/gate" ] && [ -f "${REPO}/go.work" ] || {
	echo "sello-mutantes: ${REPO} does not look like the root of this repository" >&2; exit 2; }
[ -d "${PADRE}" ] || {
	echo "sello-mutantes: ${PADRE} does not exist, and this script does not create the parent directory" >&2; exit 2; }
# Each mistake has a name of its own. This is checked before anything is made,
# because two with the same name could not be told apart in the report.
IDS_REPES="$(grep -oE '^(mutante|mitad) M[0-9a-z]+' "$0" | awk '{print $2}' | sort | uniq -d | tr '\n' ' ')"
if [ -n "${IDS_REPES%% }" ]; then
	echo "sello-mutantes: these names are repeated: ${IDS_REPES}" >&2
	exit 2
fi
TALLER="${PADRE}/naylamp-sello-mutantes-$$"
case "${TALLER}" in
	"${PADRE}/naylamp-sello-mutantes-"[0-9]*) ;;
	*) echo "sello-mutantes: refusing to run: ${TALLER} does not have the form of the folders this script removes" >&2; exit 2 ;;
esac
rm -rf -- "${PADRE}/naylamp-sello-mutantes-$$"; mkdir -p "${TALLER}/gate/out"

T_INICIO="$(/usr/bin/python3 -c 'import time; print("%.3f" % time.time())' 2>/dev/null || echo 0)"
echo "SWEEP: gate/p2-iron-test.sh against one mistake at a time in gate/p2.sh"
echo "date: $(date -u '+%Y-%m-%dT%H:%M:%SZ')"
echo "machine: $(sysctl -n hw.model 2>/dev/null || uname -m), $(uname -sr)"
echo "tree: $(cd "${REPO}" && git rev-parse --short HEAD), $(cd "${REPO}" && git status --porcelain | wc -l | tr -d ' ') uncommitted entries"
echo "work folder: ${TALLER}"
echo

CONTROL=0; MUTANTES=0; MUDOS=0; MITADES=0; MITADES_MAL=0
corre() {
	# The bench runs with the PATH as it is. It does not need go.
	bash "${TALLER}/gate/p2-iron-test.sh" 2>/dev/null
}
control() {
	cp "${REPO}"/gate/*.sh "${TALLER}/gate/"
	local n salida
	salida="$(corre)"
	n="$(printf '%s' "${salida}" | grep -cE '^ROW .* FAILING ' || true)"
	CONTROL="${n}"
	if ! [[ ${salida} == 'RESULT: '* || ${salida} == *$'\n''RESULT: '* ]]; then
		echo "CONTROL   the bench does not reach its total without any mistake, so this sweep says nothing" >&2
		CONTROL=-1
		return
	fi
	printf 'CONTROL   without any mistake %s rows fail\n' "${n}"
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
	MUTANTES=$((MUTANTES + 1))
	MITADES=$((MITADES + 1))
	cp "${REPO}/gate/p2.sh" "${TALLER}/gate/p2.sh"
	if ! aplica_mutacion "${TALLER}/gate/p2.sh" "${viejo}" "${nuevo}"; then
		printf '%-5s NOT APPLIED   %s\n' "${etiqueta}" "${glosa}"
		MITADES_MAL=$((MITADES_MAL + 1))
		return
	fi
	salida="$(corre)"
	caidas="$(printf '%s' "${salida}" | grep -E '^ROW .* FAILING ' | awk '{print $2}' | tr '\n' ' ')"
	if ! [[ ${salida} == 'RESULT: '* || ${salida} == *$'\n''RESULT: '* ]]; then
		printf '%-5s UNEXPECTED  the bench does not reach its total   %s\n' "${etiqueta}" "${glosa}"
		MITADES_MAL=$((MITADES_MAL + 1))
	elif [ -z "${caidas}" ]; then
		printf '%-5s HALF   no row fails, as expected: the other check stops it   %s\n' "${etiqueta}" "${glosa}"
	else
		printf '%-5s UNEXPECTED  fails %-14s and the other check should have stopped it   %s\n' "${etiqueta}" "${caidas}" "${glosa}"
		MITADES_MAL=$((MITADES_MAL + 1))
	fi
}

mutante() {
	local etiqueta="$1" viejo="$2" nuevo="$3" caidas
	MUTANTES=$((MUTANTES + 1))
	cp "${REPO}/gate/p2.sh" "${TALLER}/gate/p2.sh"
	if ! aplica_mutacion "${TALLER}/gate/p2.sh" "${viejo}" "${nuevo}"; then
		printf '%-5s NOT APPLIED   %s\n' "${etiqueta}" "$4"
		MUDOS=$((MUDOS + 1))
		return
	fi
	local salida
	salida="$(corre)"
	caidas="$(printf '%s' "${salida}" | grep -E '^ROW .* FAILING ' | awk '{print $2}' | tr '\n' ' ')"
	if ! [[ ${salida} == 'RESULT: '* || ${salida} == *$'\n''RESULT: '* ]]; then
		printf '%-5s SEEN   the bench does not reach its total   %s\n' "${etiqueta}" "$4"
	elif [ -z "${caidas}" ]; then
		printf '%-5s MISSED  no row fails   %s\n' "${etiqueta}" "$4"
		MUDOS=$((MUDOS + 1))
	else
		printf '%-5s SEEN   fails %-18s %s\n' "${etiqueta}" "${caidas}" "$4"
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
' 'the seal is written after the search'

mutante M2 '			[ -n "$(ls -A "${d}" 2>/dev/null | grep -vx RUNNING)" ] || continue' \
'			[ -n "$(ls -A "${d}" 2>/dev/null)" ] || continue' 'the search counts the marker as content'

mutante M3 "					printf 'closed:      %s\n' \"\${marca}\" ;;" '					;;' 'the seal is finished without its closed line'

mutante M4 "					printf 'verdicts:    %s\n' \"\${VERDICTS# }\"" "					printf '%s\n' \"\${linea}\"" 'the seal is finished without the new verdicts'

mutante M5 '	[ -n "$(ls -A "${OUT_LOCAL}" 2>/dev/null | grep -vx RUNNING)" ] || return 0
	if [ -e "${OUT_LOCAL}/SEALED" ]; then' '	if [ -e "${OUT_LOCAL}/SEALED" ]; then' 'an empty output is sealed too'

mutante M6 '	elif [ "$(grep -m1 '"'"'^expected:'"'"' "${OUT_DIR}/p2-${RUN_ID}/SEALED.a-medias" 2>/dev/null)" = "${esperada}" ] \
		&& [ "$(grep -c '"'"''"'"' "${OUT_DIR}/p2-${RUN_ID}/SEALED.a-medias" 2>/dev/null)" -ge "$(grep -c '"'"''"'"' "${OUT_DIR}/p2-${RUN_ID}/SEALED" 2>/dev/null)" ]; then' \
'	elif true; then' 'the condition for using the rewrite is gone'

mutante M6b '		&& [ "$(grep -c '"'"''"'"' "${OUT_DIR}/p2-${RUN_ID}/SEALED.a-medias" 2>/dev/null)" -ge "$(grep -c '"'"''"'"' "${OUT_DIR}/p2-${RUN_ID}/SEALED" 2>/dev/null)" ]; then' \
'		; then' 'only the count of lines of that condition is gone'

mutante M7 '		[ "${SELLO_ESCRITO_AQUI}" -eq 1 ] && return 0
		echo "gate: ${OUT_LOCAL}/SEALED exists and this run did not write it, so it is left as it is" >&2
		return 0' '		return 0' 'a seal that this run did not write is not reported'

mutante M8 '	case "${OUT_LOCAL}" in
		"${OUT_DIR}/p2-${RUN_ID}") ;;
		*)
			echo "gate: the seal was written but NOT completed: ${OUT_LOCAL} is not p2-${RUN_ID}" >&2
			return 0 ;;
	esac' '	:' 'completa_el_sello takes a folder of any name'

mutante M9 '		rm -f -- "${OUT_DIR}/p2-${RUN_ID}/SEALED.a-medias"
		echo "gate: the seal could not be completed; it keeps the verdicts the hygiene phase wrote" >&2
		echo "gate: the rewrite did not match the seal it came from, so it was not used" >&2' \
'		rm -f -- "${OUT_DIR}/p2-${RUN_ID}/SEALED"
		echo "gate: the seal could not be completed; it keeps the verdicts the hygiene phase wrote" >&2
		echo "gate: the rewrite did not match the seal it came from, so it was not used" >&2' \
'a rewrite that is refused removes the seal, and not the file beside it'

mutante M10 '	elif [ "${vistas}" -eq 0 ]; then
		rm -f -- "${OUT_DIR}/p2-${RUN_ID}/SEALED.a-medias"
		echo "gate: the seal has no verdicts line, so it was left as it was" >&2' \
'	elif false; then
		:' 'a seal with no verdicts line is not reported'

mutante M11 '	[ "${SELLO_ESCRITO_AQUI}" -eq 1 ] || return 0
	[ -f "${OUT_LOCAL}/SEALED" ] || return 0' '	[ -f "${OUT_LOCAL}/SEALED" ] || return 0' \
'completa_el_sello does not ask whether this run wrote the seal'

# M12 takes out the branch for a folder that cannot be written, so the message
# gives another cause. Row 17p sees it.
mutante M12 '	if [ ! -s "${OUT_DIR}/p2-${RUN_ID}/SEALED.a-medias" ]; then
		rm -f -- "${OUT_DIR}/p2-${RUN_ID}/SEALED.a-medias"
		echo "gate: the seal could not be completed; it keeps the verdicts the hygiene phase wrote" >&2
		echo "gate: nothing could be written beside it, so that seal now looks like one of a run that did not reach its end" >&2
	elif [ "${vistas}" -eq 0 ]; then' '	if [ "${vistas}" -eq 0 ]; then' \
'a folder that cannot be written gets the message of another cause'

# M13 and M14: the two messages of veredicto_del_sello.
mutante M13 '		fail "P2.hygiene: p2 iron artifacts under gate/out with no SEALED file:${sin}"' \
'		note "P2.hygiene: p2 iron artifacts under gate/out with no SEALED file:${sin}"' \
'the outputs with no seal are named and the phase does not fail'

mutante M14 '	if [ "${ES_FIERRO}" -eq 1 ] && [ ! -e "${OUT_LOCAL}/SEALED" ] \
		&& [ -d "${OUT_LOCAL}" ] && [ -n "$(ls -A "${OUT_LOCAL}" 2>/dev/null | grep -vx RUNNING)" ]; then' \
'	if [ "${ES_FIERRO}" -eq 1 ]; then' \
'the message about this run comes out without looking at its seal'

# M15 to M17: the message for a run without its own seal, and the two checks of
# the seal that is written.
mutante M15 '	if [ "${ES_FIERRO}" -eq 1 ] && [ ! -e "${OUT_LOCAL}/SEALED" ] \
		&& [ -d "${OUT_LOCAL}" ] && [ -n "$(ls -A "${OUT_LOCAL}" 2>/dev/null | grep -vx RUNNING)" ]; then
		fail "P2.hygiene: this run wrote an artifact and did not seal it"
	fi' '	:' \
'the message about this run is gone'

mutante M16 '		while IFS= read -r linea || [ -n "${linea}" ]; do' '		while IFS= read -r linea; do' \
'a last line without a line feed is lost'

mutante M17 '	if [ ! -s "${OUT_LOCAL}/SEALED" ]; then
		rm -f -- "${OUT_LOCAL}/SEALED"
		echo "gate: the seal could not be written at ${OUT_LOCAL}/SEALED, and make clean refuses while an artifact has none" >&2
		return 0
	fi' '	:' \
'a seal that could not be written is announced'

# M19 to M23: how many rehearsals are kept.
mutante M19 '		[ "${nombre}" = "${propio}" ] && continue' '		:' \
'the output of the current run can be removed'

mutante M20 '		[ "${n}" -le "${CONSERVA_ENSAYOS}" ] && continue' '		[ "${n}" -le 0 ] && continue' \
'every output but the current one is removed'

mutante M21 '	[ "${ES_FIERRO}" -eq 1 ] && { printf '"'"'0'"'"'; return 0; }' '	:' \
'an iron run removes rehearsals too'

# M22: two checks keep the output of a run on the hosts from being removed, the
# pattern that lists the folders and the `case` that looks at each name. With
# either one left it survives, so each half alone changes nothing, and M22c
# removes both.
mitad M22 '	for nombre in $(cd "${OUT_DIR}" 2>/dev/null && ls -dt p2-local-[0-9]*Z-[0-9]* 2>/dev/null); do
		d="${OUT_DIR}/${nombre}"
		[ -d "${d}" ] || continue' '	for nombre in $(cd "${OUT_DIR}" 2>/dev/null && ls -dt p2-[0-9a-z]*Z-[0-9]* 2>/dev/null); do
		d="${OUT_DIR}/${nombre}"
		[ -d "${d}" ] || continue' \
'the first of two checks: the pattern lists iron runs too'

mitad M22b '		case "${nombre}" in
			p2-local-[0-9]*Z-[0-9]*)
				rm -rf -- "${OUT_DIR}/${nombre}" && retirados=$((retirados + 1)) ;;
			*)
				echo "gate: not removing ${d}: not a rehearsal artifact of this gate" >&2 ;;
		esac' '		rm -rf -- "${OUT_DIR}/${nombre}" && retirados=$((retirados + 1))' \
'the second of two checks: the name is not looked at'

mutante M22c '	for nombre in $(cd "${OUT_DIR}" 2>/dev/null && ls -dt p2-local-[0-9]*Z-[0-9]* 2>/dev/null); do
		d="${OUT_DIR}/${nombre}"
		[ -d "${d}" ] || continue
		[ "${nombre}" = "${propio}" ] && continue
		n=$((n + 1))
		[ "${n}" -le "${CONSERVA_ENSAYOS}" ] && continue
		case "$(marcador_de "${d}")" in
			vivo)
				echo "gate: not removing ${d}: its run is still alive" >&2
				continue ;;
			ilegible)
				echo "gate: not removing ${d}: the pid in its marker cannot be read" >&2
				continue ;;
			muerto)
				echo "gate: removing ${d}, which is one too many: it has the marker of an unfinished run" >&2 ;;
		esac
		case "${nombre}" in
			p2-local-[0-9]*Z-[0-9]*)
				rm -rf -- "${OUT_DIR}/${nombre}" && retirados=$((retirados + 1)) ;;
			*)
				echo "gate: not removing ${d}: not a rehearsal artifact of this gate" >&2 ;;
		esac
	done' '	for nombre in $(cd "${OUT_DIR}" 2>/dev/null && ls -dt p2-[0-9a-z]*Z-[0-9]* 2>/dev/null); do
		d="${OUT_DIR}/${nombre}"
		[ -d "${d}" ] || continue
		[ "${nombre}" = "${propio}" ] && continue
		n=$((n + 1))
		[ "${n}" -le "${CONSERVA_ENSAYOS}" ] && continue
		rm -rf -- "${OUT_DIR}/${nombre}" && retirados=$((retirados + 1))
	done' \
'neither check: every output is listed and removed'

mutante M23 '		[ -d "${OUT_DIR}/p2-local-${id}" ] && continue' '		:' \
'a folder of nodes goes while its output is there'

# M24 to M27: a run that is alive is not removed.
mutante M24 '		case "$(marcador_de "${d}")" in
			vivo)
				echo "gate: not removing ${d}: its run is still alive" >&2
				continue ;;
			ilegible)
				echo "gate: not removing ${d}: the pid in its marker cannot be read" >&2
				continue ;;
			muerto)
				echo "gate: removing ${d}, which is one too many: it has the marker of an unfinished run" >&2 ;;
		esac' '		:' \
'the marker is not looked at'

mutante M25 '			ilegible)
				echo "gate: not removing ${d}: the pid in its marker cannot be read" >&2
				continue ;;' '			ilegible) ;;' \
'a pid that cannot be read counts as a dead one'

mutante M26 '	if kill -0 "${pid}" 2>/dev/null || ps -p "${pid}" >/dev/null 2>&1; then
		printf '"'"'vivo'"'"'
	else
		printf '"'"'muerto'"'"'
	fi' '	printf '"'"'muerto'"'"'' \
'every marker counts as the one of a dead run'

mutante M27 '	[ -f "${d}/RUNNING" ] || { printf '"'"'sin-marcador'"'"'; return 0; }' '	[ -f "${d}/RUNNING" ] && { printf '"'"'vivo'"'"'; return 0; }' \
'every marker counts as the one of a live run'

# M28 to M33: what a run on the hosts prints, how its canary is made, and what
# the writer writes down.
mutante M28 '	if [ "${ES_FIERRO}" -eq 1 ]; then
		banner_fierro
		banner_fierro >&2
	else' '	if false; then
		:
	else' \
'an iron run prints the text of a rehearsal'

mutante M29 '		if [ "${ES_FIERRO}" -eq 1 ]; then
			echo "gate: all IRON checks passed (${EXPECTED})"
		else
			echo "gate: all rehearsal checks passed (${EXPECTED})"
		fi' '		echo "gate: all rehearsal checks passed (${EXPECTED})"' \
'the last line of an iron run says rehearsal'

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
'the canary syncs the whole machine'

mutante M32 '		if committed "${out}"; then
			echo "put ${id} ${vec} confirmed" >> "${MANIFEST}"' '		echo "put ${id} ${vec} uncertain" >> "${MANIFEST}"
		if committed "${out}"; then
			echo "put ${id} ${vec} confirmed" >> "${MANIFEST}"' \
'an id is written as uncertain before it is sent'

mutante M33 '			seguidos=$(( seguidos + 1 ))
			[ "${seguidos}" -ge "${EN_VUELO_FALLOS_SEGUIDOS}" ] && break' '			seguidos=$(( seguidos + 1 ))' \
'the writer does not stop after three failures'

# M38 to M43: the manifest, the range of ids of the writer, and its verdict.
mutante M38 '    if estado == INCIERTO:
        if p[0] == '"'"'del'"'"':
            dudosos.add(p[1])
    elif p[0]' '    if p[0]' \
'the list of ids has the uncertain ones'

mutante M65 '            dudosos.add(p[1])' '            pass' \
'the list has an id whose delete got no answer'

mutante M66 '        if p[0] == '"'"'del'"'"':
            dudosos.add(p[1])' '        dudosos.add(p[1])' \
'the list lacks an id whose write had to be sent twice'

mutante M39 'ID_EN_VUELO_DESDE=100' 'ID_EN_VUELO_DESDE=500' \
'the ids of the writer begin at 500'

mutante M40 '	choques="$(comprueba_rango_en_vuelo)"
	if [ "${choques}" != "0 0" ]; then' '	choques="0 0"
	if false; then' \
'the range of ids is not checked before writing'

mutante M41 '		printf '"'"'%s %s\n'"'"' "${id}" "${vec}" >> "${OUT_LOCAL}/${EN_VUELO}-enviados.txt"' '		:' \
'an id is not written down before it is sent'

mutante M42 '		grep -q "^put ${id} ${vec} confirmed\$" "${MANIFEST}" 2>/dev/null && continue
		grep -q "^put ${id} ${vec} uncertain\$" "${MANIFEST}" 2>/dev/null && continue' '		grep -q "^put ${id} ${vec} confirmed\$" "${MANIFEST}" 2>/dev/null && continue' \
'the ids with no answer are added again on a second call'

mutante M43 '	if [ "${acks_en_vuelo:-0}" -gt 0 ] && [ "${sin_ack:-0}" -gt 0 ]; then' '	if true; then' \
'P2.cut.envuelo passes with no acknowledged write'

# M52: the exit trap has to stop the writer.
mutante M52 '	if [ -n "${PID_EN_VUELO:-}" ]; then
		kill "${PID_EN_VUELO}" 2>/dev/null || true
		wait "${PID_EN_VUELO}" 2>/dev/null || true
	fi' '	:' \
'the exit trap does not stop the writer'

# M56: the verdict of the writer, on its other side.
mutante M56 '	if [ "${acks_en_vuelo:-0}" -gt 0 ] && [ "${sin_ack:-0}" -gt 0 ]; then' \
'	if [ "${acks_en_vuelo:-0}" -gt 999 ]; then' \
'P2.cut.envuelo never passes'

# M57 takes -durable out of the call to verify-log. Row 17ja sees it: without the
# flag a copy is judged by what it calls committed and not by what it has on
# disk.
mutante M57 '-manifest "${MANIFEST}" -dim "${DIM}" -durable' \
'-manifest "${MANIFEST}" -dim "${DIM}"' \
'verify-log is asked for what the hard state calls committed, and not for what is on disk'

# M60: the rehearsal says nothing about one of the verdicts it does not give,
# which row 17bi sees.
mutante M60 'reason: P2.pre.sysrq, P2.cut.bytes, P2.cut.envuelo, P2.red.barrier and' \
'reason: P2.pre.sysrq, P2.cut.bytes, P2.red.barrier and' \
'the text of the rehearsal leaves out P2.cut.envuelo'

# M61 to M64: which binary runs, the status of the client, and the verdicts that
# are not given.
mutante M61 '[ "$1" = "$2" ] && [ "$1" != "$3" ]' '[ "$1" != "$3" ]' \
'any file that is not the real build counts as the mutant'

mutante M62 '	case "$(printf '"'"'%s'"'"' "$1" | tail -1)" in
		__RC__=0) printf 0 ;;' '	case "$1" in
		*__RC__=0*) printf 0 ;;' \
'the status of the client is looked for anywhere in its output'

mutante M63 '	elif [ "$(verdict_of "$1")" != none ] || [[ "${VERDICTS}" != *" $1="* ]]; then' '	else' \
'a check that did not run gets a second word in the seal'

mutante M64 '	if [ "${acks_en_vuelo:-0}" -gt 0 ] && [ "${sin_ack:-0}" -gt 0 ]; then' '	if [ "${acks_en_vuelo:-0}" -gt 0 ]; then' \
'P2.cut.envuelo passes when the writer had ended before the cut'

# M67 to M69: what an older run left, which is removed at the end.
mutante M67 '				rm -rf -- "${OUT_DIR}/${nombre}" && retirados=$((retirados + 1)) ;;' '				rm -rf -- "${OUT_DIR}/${nombre}"; retirados=$((retirados + 1)) ;;' \
'an output that could not be removed is counted'

mutante M68 '"${base}"/naylamp-p2-mut-*) rm -rf -- "${d}" && retirados=$((retirados + 1)) ;;' '"${base}"/naylamp-p2-mut-*) rm -rf -- "${d}"; retirados=$((retirados + 1)) ;;' \
'the tree of a mutant that cannot be removed ends the run'

mutante M69 '		if kill -0 "${pid}" 2>/dev/null || ps -p "${pid}" >/dev/null 2>&1; then
			note "mutant tree ${d##*/} belongs to pid' '		if false; then
			note "mutant tree ${d##*/} belongs to pid' \
'the tree of a mutant goes while its run is alive'

# M70: a signal that comes while the exit trap works.
mutante M70 "	trap '' INT TERM" '	:' \
'a second signal ends the exit trap half way'

echo
# The last line has the form that gate/msg-cifras.sh reads: the rows, and how
# many of them fail. A failing row here is a mistake that no row of the bench
# sees.
echo "without any mistake ${CONTROL} rows of the bench fail"
if [ "${MITADES}" -ne 0 ]; then
	echo "${MITADES} of the mistakes remove one of two checks and should fail no row; ${MITADES_MAL} did"
fi
T_FIN="$(/usr/bin/python3 -c 'import time; print("%.3f" % time.time())' 2>/dev/null || echo 0)"
/usr/bin/python3 -c "print('%.0f s for %s runs of the bench' % (${T_FIN} - ${T_INICIO}, ${MUTANTES} + 1))" 2>/dev/null || true
echo "RESULT: ${MUTANTES} rows, $((MUDOS + MITADES_MAL)) failing"
rm -rf -- "${PADRE}/naylamp-sello-mutantes-$$"
[ "${MUDOS}" -eq 0 ] && [ "${MITADES_MAL}" -eq 0 ] && [ "${CONTROL}" -eq 0 ] || exit 1
exit 0
