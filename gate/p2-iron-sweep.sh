#!/usr/bin/env bash
# p2-iron-sweep.sh: tests the tests of gate/p2.sh. It puts one mistake at a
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
#   bash gate/p2-iron-sweep.sh <repository path> <parent directory>
set -uo pipefail

# What is removed is a folder that this script makes inside the one it is given,
# with a name of its own and the pid. The folder that is given has to exist and
# is not touched. Without arguments it prints the usage.
if [ "$#" -lt 2 ]; then
	cat >&2 <<'USAGE'
usage: bash gate/p2-iron-sweep.sh <repository path> <parent directory>

The work goes in a folder that is made inside the parent directory and removed at
the end. The parent directory has to exist, and nothing else in it is touched.

Exit: 0 every mistake makes the bench fail as expected
      1 one does not, or the bench fails without any mistake
      2 the sweep could not run
USAGE
	exit 2
fi
REPO="$1"
PARENT="$2"
[ -d "${REPO}/gate" ] && [ -f "${REPO}/go.work" ] || {
	echo "p2-iron-sweep: ${REPO} does not look like the root of this repository" >&2; exit 2; }
[ -d "${PARENT}" ] || {
	echo "p2-iron-sweep: ${PARENT} does not exist, and this script does not create the parent directory" >&2; exit 2; }
# Each mistake has a name of its own. This is checked before anything is made,
# because two with the same name could not be told apart in the report.
REPEATED_IDS="$(grep -oE '^(mistake|half) M[0-9a-z]+' "$0" | awk '{print $2}' | sort | uniq -d | tr '\n' ' ')"
if [ -n "${REPEATED_IDS%% }" ]; then
	echo "p2-iron-sweep: these names are repeated: ${REPEATED_IDS}" >&2
	exit 2
fi
WORK="${PARENT}/naylamp-p2-iron-sweep-$$"
case "${WORK}" in
	"${PARENT}/naylamp-p2-iron-sweep-"[0-9]*) ;;
	*) echo "p2-iron-sweep: refusing to run: ${WORK} does not have the form of the folders this script removes" >&2; exit 2 ;;
esac
rm -rf -- "${PARENT}/naylamp-p2-iron-sweep-$$"; mkdir -p "${WORK}/gate/out"

T_START="$(/usr/bin/python3 -c 'import time; print("%.3f" % time.time())' 2>/dev/null || echo 0)"
echo "SWEEP: gate/p2-iron-test.sh against one mistake at a time in gate/p2.sh"
echo "date: $(date -u '+%Y-%m-%dT%H:%M:%SZ')"
echo "machine: $(sysctl -n hw.model 2>/dev/null || uname -m), $(uname -sr)"
echo "tree: $(cd "${REPO}" && git rev-parse --short HEAD), $(cd "${REPO}" && git status --porcelain | wc -l | tr -d ' ') uncommitted entries"
echo "work folder: ${WORK}"
echo

CONTROL=0; MISTAKES=0; SILENT=0; HALVES=0; HALVES_WRONG=0
run_one() {
	# The bench runs with the PATH as it is. It does not need go.
	bash "${WORK}/gate/p2-iron-test.sh" 2>/dev/null
}
control() {
	cp "${REPO}"/gate/*.sh "${WORK}/gate/"
	local n output
	output="$(run_one)"
	n="$(printf '%s' "${output}" | grep -cE '^ROW .* FAILING ' || true)"
	CONTROL="${n}"
	if ! [[ ${output} == 'RESULT: '* || ${output} == *$'\n''RESULT: '* ]]; then
		echo "CONTROL   the bench does not reach its total without any mistake, so this sweep says nothing" >&2
		CONTROL=-1
		return
	fi
	printf 'CONTROL   without any mistake %s rows fail\n' "${n}"
	echo
}
# One function applies the mistakes, for `mistake` and for `half`.
apply_mistake() {
	/usr/bin/python3 - "$1" "$2" "$3" <<'PYTHON'
import sys
p, old, new = sys.argv[1], sys.argv[2], sys.argv[3]
s = open(p, encoding='utf-8').read()
# The text is looked for in the code alone. The lines that hold nothing but a
# comment are left out, so a comment of the script can change without a change
# here. where[i] is the place in the file of the character i of the code.
code = ''
where = []
pos = 0
for line in s.splitlines(True):
    if not line.lstrip().startswith('#'):
        code += line
        where.extend(range(pos, pos + len(line)))
    pos += len(line)
times = code.count(old)
if times != 1:
    sys.stderr.write('the text of the mutation is there %d times and not once\n' % times)
    raise SystemExit(3)
i = code.index(old)
before, after = where[i], where[i + len(old) - 1] + 1
open(p, 'w', encoding='utf-8').write(s[:before] + new + s[after:])
PYTHON
}

# `half` is for a decision that two checks protect. Removing one of them must
# not make a row fail, because the other one stops it, and it is reported if it
# does. The mistake that removes both goes apart, as an ordinary one.
half() {
	local label="$1" old="$2" new="$3" what="$4" output failed
	MISTAKES=$((MISTAKES + 1))
	HALVES=$((HALVES + 1))
	cp "${REPO}/gate/p2.sh" "${WORK}/gate/p2.sh"
	if ! apply_mistake "${WORK}/gate/p2.sh" "${old}" "${new}"; then
		printf '%-5s NOT APPLIED   %s\n' "${label}" "${what}"
		HALVES_WRONG=$((HALVES_WRONG + 1))
		return
	fi
	output="$(run_one)"
	failed="$(printf '%s' "${output}" | grep -E '^ROW .* FAILING ' | awk '{print $2}' | tr '\n' ' ')"
	if ! [[ ${output} == 'RESULT: '* || ${output} == *$'\n''RESULT: '* ]]; then
		printf '%-5s UNEXPECTED  the bench does not reach its total   %s\n' "${label}" "${what}"
		HALVES_WRONG=$((HALVES_WRONG + 1))
	elif [ -z "${failed}" ]; then
		printf '%-5s HALF   no row fails, as expected: the other check stops it   %s\n' "${label}" "${what}"
	else
		printf '%-5s UNEXPECTED  fails %-14s and the other check should have stopped it   %s\n' "${label}" "${failed}" "${what}"
		HALVES_WRONG=$((HALVES_WRONG + 1))
	fi
}

mistake() {
	local label="$1" old="$2" new="$3" failed
	MISTAKES=$((MISTAKES + 1))
	cp "${REPO}/gate/p2.sh" "${WORK}/gate/p2.sh"
	if ! apply_mistake "${WORK}/gate/p2.sh" "${old}" "${new}"; then
		printf '%-5s NOT APPLIED   %s\n' "${label}" "$4"
		SILENT=$((SILENT + 1))
		return
	fi
	local output
	output="$(run_one)"
	failed="$(printf '%s' "${output}" | grep -E '^ROW .* FAILING ' | awk '{print $2}' | tr '\n' ' ')"
	if ! [[ ${output} == 'RESULT: '* || ${output} == *$'\n''RESULT: '* ]]; then
		printf '%-5s SEEN   the bench does not reach its total   %s\n' "${label}" "$4"
	elif [ -z "${failed}" ]; then
		printf '%-5s MISSED  no row fails   %s\n' "${label}" "$4"
		SILENT=$((SILENT + 1))
	else
		printf '%-5s SEEN   fails %-18s %s\n' "${label}" "${failed}" "$4"
	fi
}

control

mistake M1 'verdict_of_the_seal() {
	seal_artifact
' 'verdict_of_the_seal() {
	look_at_seals
	seal_artifact
}
look_at_seals() {
' 'the seal is written after the search'

mistake M2 '			[ -n "$(ls -A "${d}" 2>/dev/null | grep -vx RUNNING)" ] || continue' \
'			[ -n "$(ls -A "${d}" 2>/dev/null)" ] || continue' 'the search counts the marker as content'

mistake M3 "					printf 'closed:      %s\n' \"\${mark}\" ;;" '					;;' 'the seal is finished without its closed line'

mistake M4 "					printf 'verdicts:    %s\n' \"\${VERDICTS# }\"" "					printf '%s\n' \"\${line}\"" 'the seal is finished without the new verdicts'

mistake M5 '	[ -n "$(ls -A "${OUT_LOCAL}" 2>/dev/null | grep -vx RUNNING)" ] || return 0
	if [ -e "${OUT_LOCAL}/SEALED" ]; then' '	if [ -e "${OUT_LOCAL}/SEALED" ]; then' 'an empty output is sealed too'

mistake M6 '	elif [ "$(grep -m1 '"'"'^expected:'"'"' "${OUT_DIR}/p2-${RUN_ID}/SEALED.part" 2>/dev/null)" = "${wanted}" ] \
		&& [ "$(grep -c '"'"''"'"' "${OUT_DIR}/p2-${RUN_ID}/SEALED.part" 2>/dev/null)" -ge "$(grep -c '"'"''"'"' "${OUT_DIR}/p2-${RUN_ID}/SEALED" 2>/dev/null)" ]; then' \
'	elif true; then' 'the condition for using the rewrite is gone'

mistake M6b '		&& [ "$(grep -c '"'"''"'"' "${OUT_DIR}/p2-${RUN_ID}/SEALED.part" 2>/dev/null)" -ge "$(grep -c '"'"''"'"' "${OUT_DIR}/p2-${RUN_ID}/SEALED" 2>/dev/null)" ]; then' \
'		; then' 'only the count of lines of that condition is gone'

mistake M7 '		[ "${SEAL_WRITTEN_HERE}" -eq 1 ] && return 0
		echo "gate: ${OUT_LOCAL}/SEALED exists and this run did not write it, so it is left as it is" >&2
		return 0' '		return 0' 'a seal that this run did not write is not reported'

mistake M8 '	case "${OUT_LOCAL}" in
		"${OUT_DIR}/p2-${RUN_ID}") ;;
		*)
			echo "gate: the seal was written but NOT completed: ${OUT_LOCAL} is not p2-${RUN_ID}" >&2
			return 0 ;;
	esac' '	:' 'finish_seal takes a folder of any name'

mistake M9 '		rm -f -- "${OUT_DIR}/p2-${RUN_ID}/SEALED.part"
		echo "gate: the seal could not be completed; it keeps the verdicts the hygiene phase wrote" >&2
		echo "gate: the rewrite did not match the seal it came from, so it was not used" >&2' \
'		rm -f -- "${OUT_DIR}/p2-${RUN_ID}/SEALED"
		echo "gate: the seal could not be completed; it keeps the verdicts the hygiene phase wrote" >&2
		echo "gate: the rewrite did not match the seal it came from, so it was not used" >&2' \
'a rewrite that is refused removes the seal, and not the file beside it'

mistake M10 '	elif [ "${seen}" -eq 0 ]; then
		rm -f -- "${OUT_DIR}/p2-${RUN_ID}/SEALED.part"
		echo "gate: the seal has no verdicts line, so it was left as it was" >&2' \
'	elif false; then
		:' 'a seal with no verdicts line is not reported'

mistake M11 '	[ "${SEAL_WRITTEN_HERE}" -eq 1 ] || return 0
	[ -f "${OUT_LOCAL}/SEALED" ] || return 0' '	[ -f "${OUT_LOCAL}/SEALED" ] || return 0' \
'finish_seal does not ask whether this run wrote the seal'

# M12 takes out the branch for a folder that cannot be written, so the message
# gives another cause. Row 17p sees it.
mistake M12 '	if [ ! -s "${OUT_DIR}/p2-${RUN_ID}/SEALED.part" ]; then
		rm -f -- "${OUT_DIR}/p2-${RUN_ID}/SEALED.part"
		echo "gate: the seal could not be completed; it keeps the verdicts the hygiene phase wrote" >&2
		echo "gate: nothing could be written beside it, so that seal now looks like one of a run that did not reach its end" >&2
	elif [ "${seen}" -eq 0 ]; then' '	if [ "${seen}" -eq 0 ]; then' \
'a folder that cannot be written gets the message of another cause'

# M13 and M14: the two messages of verdict_of_the_seal.
mistake M13 '		fail "P2.hygiene: p2 iron artifacts under gate/out with no SEALED file:${unsealed}"' \
'		note "P2.hygiene: p2 iron artifacts under gate/out with no SEALED file:${unsealed}"' \
'the outputs with no seal are named and the phase does not fail'

mistake M14 '	if [ "${IS_IRON}" -eq 1 ] && [ ! -e "${OUT_LOCAL}/SEALED" ] \
		&& [ -d "${OUT_LOCAL}" ] && [ -n "$(ls -A "${OUT_LOCAL}" 2>/dev/null | grep -vx RUNNING)" ]; then' \
'	if [ "${IS_IRON}" -eq 1 ]; then' \
'the message about this run comes out without looking at its seal'

# M15 to M17: the message for a run without its own seal, and the two checks of
# the seal that is written.
mistake M15 '	if [ "${IS_IRON}" -eq 1 ] && [ ! -e "${OUT_LOCAL}/SEALED" ] \
		&& [ -d "${OUT_LOCAL}" ] && [ -n "$(ls -A "${OUT_LOCAL}" 2>/dev/null | grep -vx RUNNING)" ]; then
		fail "P2.hygiene: this run wrote an artifact and did not seal it"
	fi' '	:' \
'the message about this run is gone'

mistake M16 '		while IFS= read -r line || [ -n "${line}" ]; do' '		while IFS= read -r line; do' \
'a last line without a line feed is lost'

mistake M17 '	if [ ! -s "${OUT_LOCAL}/SEALED" ]; then
		rm -f -- "${OUT_LOCAL}/SEALED"
		echo "gate: the seal could not be written at ${OUT_LOCAL}/SEALED, and make clean refuses while an artifact has none" >&2
		return 0
	fi' '	:' \
'a seal that could not be written is announced'

# M19 to M23: how many rehearsals are kept.
mistake M19 '		[ "${name}" = "${own}" ] && continue' '		:' \
'the output of the current run can be removed'

mistake M20 '		[ "${n}" -le "${KEEP_REHEARSALS}" ] && continue' '		[ "${n}" -le 0 ] && continue' \
'every output but the current one is removed'

mistake M21 '	[ "${IS_IRON}" -eq 1 ] && { printf '"'"'0'"'"'; return 0; }' '	:' \
'an iron run removes rehearsals too'

# M22: two checks keep the output of a run on the hosts from being removed, the
# pattern that lists the folders and the `case` that looks at each name. With
# either one left it survives, so each half alone changes nothing, and M22c
# removes both.
half M22 '	for name in $(cd "${OUT_DIR}" 2>/dev/null && ls -dt p2-local-[0-9]*Z-[0-9]* 2>/dev/null); do
		d="${OUT_DIR}/${name}"
		[ -d "${d}" ] || continue' '	for name in $(cd "${OUT_DIR}" 2>/dev/null && ls -dt p2-[0-9a-z]*Z-[0-9]* 2>/dev/null); do
		d="${OUT_DIR}/${name}"
		[ -d "${d}" ] || continue' \
'the first of two checks: the pattern lists iron runs too'

half M22b '		case "${name}" in
			p2-local-[0-9]*Z-[0-9]*)
				rm -rf -- "${OUT_DIR}/${name}" && removed=$((removed + 1)) ;;
			*)
				echo "gate: not removing ${d}: not a rehearsal artifact of this gate" >&2 ;;
		esac' '		rm -rf -- "${OUT_DIR}/${name}" && removed=$((removed + 1))' \
'the second of two checks: the name is not looked at'

mistake M22c '	for name in $(cd "${OUT_DIR}" 2>/dev/null && ls -dt p2-local-[0-9]*Z-[0-9]* 2>/dev/null); do
		d="${OUT_DIR}/${name}"
		[ -d "${d}" ] || continue
		[ "${name}" = "${own}" ] && continue
		n=$((n + 1))
		[ "${n}" -le "${KEEP_REHEARSALS}" ] && continue
		case "$(marker_of "${d}")" in
			alive)
				echo "gate: not removing ${d}: its run is still alive" >&2
				continue ;;
			unreadable)
				echo "gate: not removing ${d}: the pid in its marker cannot be read" >&2
				continue ;;
			dead)
				echo "gate: removing ${d}, which is one too many: it has the marker of an unfinished run" >&2 ;;
		esac
		case "${name}" in
			p2-local-[0-9]*Z-[0-9]*)
				rm -rf -- "${OUT_DIR}/${name}" && removed=$((removed + 1)) ;;
			*)
				echo "gate: not removing ${d}: not a rehearsal artifact of this gate" >&2 ;;
		esac
	done' '	for name in $(cd "${OUT_DIR}" 2>/dev/null && ls -dt p2-[0-9a-z]*Z-[0-9]* 2>/dev/null); do
		d="${OUT_DIR}/${name}"
		[ -d "${d}" ] || continue
		[ "${name}" = "${own}" ] && continue
		n=$((n + 1))
		[ "${n}" -le "${KEEP_REHEARSALS}" ] && continue
		rm -rf -- "${OUT_DIR}/${name}" && removed=$((removed + 1))
	done' \
'neither check: every output is listed and removed'

mistake M23 '		[ -d "${OUT_DIR}/p2-local-${id}" ] && continue' '		:' \
'a folder of nodes goes while its output is there'

# M24 to M27: a run that is alive is not removed.
mistake M24 '		case "$(marker_of "${d}")" in
			alive)
				echo "gate: not removing ${d}: its run is still alive" >&2
				continue ;;
			unreadable)
				echo "gate: not removing ${d}: the pid in its marker cannot be read" >&2
				continue ;;
			dead)
				echo "gate: removing ${d}, which is one too many: it has the marker of an unfinished run" >&2 ;;
		esac' '		:' \
'the marker is not looked at'

mistake M25 '			unreadable)
				echo "gate: not removing ${d}: the pid in its marker cannot be read" >&2
				continue ;;' '			unreadable) ;;' \
'a pid that cannot be read counts as a dead one'

mistake M26 '	if kill -0 "${pid}" 2>/dev/null || ps -p "${pid}" >/dev/null 2>&1; then
		printf '"'"'alive'"'"'
	else
		printf '"'"'dead'"'"'
	fi' '	printf '"'"'dead'"'"'' \
'every marker counts as the one of a dead run'

mistake M27 '	[ -f "${d}/RUNNING" ] || { printf '"'"'no-marker'"'"'; return 0; }' '	[ -f "${d}/RUNNING" ] && { printf '"'"'alive'"'"'; return 0; }' \
'every marker counts as the one of a live run'

# M28 to M33: what a run on the hosts prints, how its canary is made, and what
# the writer writes down.
mistake M28 '	if [ "${IS_IRON}" -eq 1 ]; then
		banner_iron
		banner_iron >&2
	else' '	if false; then
		:
	else' \
'an iron run prints the text of a rehearsal'

mistake M29 '		if [ "${IS_IRON}" -eq 1 ]; then
			echo "gate: all IRON checks passed (${EXPECTED})"
		else
			echo "gate: all rehearsal checks passed (${EXPECTED})"
		fi' '		echo "gate: all rehearsal checks passed (${EXPECTED})"' \
'the last line of an iron run says rehearsal'

# M31 leaves a script that still runs. A mistake that broke the syntax would
# stop the bench and show nothing about the row.
mistake M31 '	ask_on "${n}" "python3 -c \"
import os
d = os.path.dirname('"'"'${CANARY_REMOTE}'"'"') or '"'"'.'"'"'
f = os.open('"'"'${CANARY_REMOTE}'"'"', os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o644)
os.write(f, b'"'"'\\0'"'"' * ${CANARY_SEED})
os.fsync(f)
os.close(f)
h = os.open(d, os.O_RDONLY)
os.fsync(h)
os.close(h)
\""' '	ask_on "${n}" "head -c ${CANARY_SEED} /dev/zero > ${CANARY_REMOTE} && sync"' \
'the canary syncs the whole machine'

mistake M32 '		if committed "${out}"; then
			echo "put ${id} ${vec} confirmed" >> "${MANIFEST}"' '		echo "put ${id} ${vec} uncertain" >> "${MANIFEST}"
		if committed "${out}"; then
			echo "put ${id} ${vec} confirmed" >> "${MANIFEST}"' \
'an id is written as uncertain before it is sent'

mistake M33 '			in_a_row=$(( in_a_row + 1 ))
			[ "${in_a_row}" -ge "${IN_FLIGHT_FAILURES_MAX}" ] && break' '			in_a_row=$(( in_a_row + 1 ))' \
'the writer does not stop after three failures'

# M38 to M43: the manifest, the range of ids of the writer, and its verdict.
mistake M38 '    if state == UNCERTAIN:
        if p[0] == '"'"'del'"'"':
            doubtful.add(p[1])
    elif p[0]' '    if p[0]' \
'the list of ids has the uncertain ones'

mistake M65 '            doubtful.add(p[1])' '            pass' \
'the list has an id whose delete got no answer'

mistake M66 '        if p[0] == '"'"'del'"'"':
            doubtful.add(p[1])' '        doubtful.add(p[1])' \
'the list lacks an id whose write had to be sent twice'

mistake M39 'IN_FLIGHT_FIRST_ID=100' 'IN_FLIGHT_FIRST_ID=500' \
'the ids of the writer begin at 500'

mistake M40 '	clashes="$(check_range_in_flight)"
	if [ "${clashes}" != "0 0" ]; then' '	clashes="0 0"
	if false; then' \
'the range of ids is not checked before writing'

mistake M41 '		printf '"'"'%s %s\n'"'"' "${id}" "${vec}" >> "${OUT_LOCAL}/${IN_FLIGHT}-sent.txt"' '		:' \
'an id is not written down before it is sent'

mistake M42 '		grep -q "^put ${id} ${vec} confirmed\$" "${MANIFEST}" 2>/dev/null && continue
		grep -q "^put ${id} ${vec} uncertain\$" "${MANIFEST}" 2>/dev/null && continue' '		grep -q "^put ${id} ${vec} confirmed\$" "${MANIFEST}" 2>/dev/null && continue' \
'the ids with no answer are added again on a second call'

mistake M43 '	if [ "${acks_in_flight:-0}" -gt 0 ] && [ "${unacked:-0}" -gt 0 ]; then' '	if true; then' \
'P2.cut.inflight passes with no acknowledged write'

# M52: the exit trap has to stop the writer.
mistake M52 '	if [ -n "${IN_FLIGHT_PID:-}" ]; then
		kill "${IN_FLIGHT_PID}" 2>/dev/null || true
		wait "${IN_FLIGHT_PID}" 2>/dev/null || true
	fi' '	:' \
'the exit trap does not stop the writer'

# M56: the verdict of the writer, on its other side.
mistake M56 '	if [ "${acks_in_flight:-0}" -gt 0 ] && [ "${unacked:-0}" -gt 0 ]; then' \
'	if [ "${acks_in_flight:-0}" -gt 999 ]; then' \
'P2.cut.inflight never passes'

# M57 takes -durable out of the call to verify-log. Row 17ja sees it: without the
# flag a copy is judged by what it calls committed and not by what it has on
# disk.
mistake M57 '-manifest "${MANIFEST}" -dim "${DIM}" -durable' \
'-manifest "${MANIFEST}" -dim "${DIM}"' \
'verify-log is asked for what the hard state calls committed, and not for what is on disk'

# M60: the rehearsal says nothing about one of the verdicts it does not give,
# which row 17bi sees.
mistake M60 'reason: P2.pre.sysrq, P2.cut.bytes, P2.cut.inflight, P2.red.barrier and' \
'reason: P2.pre.sysrq, P2.cut.bytes, P2.red.barrier and' \
'the text of the rehearsal leaves out P2.cut.inflight'

# M61 to M64: which binary runs, the status of the client, and the verdicts that
# are not given.
mistake M61 '[ "$1" = "$2" ] && [ "$1" != "$3" ]' '[ "$1" != "$3" ]' \
'any file that is not the real build counts as the mutant'

mistake M62 '	case "$(printf '"'"'%s'"'"' "$1" | tail -1)" in
		__RC__=0) printf 0 ;;' '	case "$1" in
		*__RC__=0*) printf 0 ;;' \
'the status of the client is looked for anywhere in its output'

mistake M63 '	elif [ "$(verdict_of "$1")" != none ] || [[ "${VERDICTS}" != *" $1="* ]]; then' '	else' \
'a check that did not run gets a second word in the seal'

mistake M64 '	if [ "${acks_in_flight:-0}" -gt 0 ] && [ "${unacked:-0}" -gt 0 ]; then' '	if [ "${acks_in_flight:-0}" -gt 0 ]; then' \
'P2.cut.inflight passes when the writer had ended before the cut'

# M67 to M69: what an older run left, which is removed at the end.
mistake M67 '				rm -rf -- "${OUT_DIR}/${name}" && removed=$((removed + 1)) ;;' '				rm -rf -- "${OUT_DIR}/${name}"; removed=$((removed + 1)) ;;' \
'an output that could not be removed is counted'

mistake M68 '"${base}"/naylamp-p2-mut-*) rm -rf -- "${d}" && removed=$((removed + 1)) ;;' '"${base}"/naylamp-p2-mut-*) rm -rf -- "${d}"; removed=$((removed + 1)) ;;' \
'the tree of a mutant that cannot be removed ends the run'

mistake M69 '		if kill -0 "${pid}" 2>/dev/null || ps -p "${pid}" >/dev/null 2>&1; then
			note "mutant tree ${d##*/} belongs to pid' '		if false; then
			note "mutant tree ${d##*/} belongs to pid' \
'the tree of a mutant goes while its run is alive'

# M70: a signal that comes while the exit trap works.
mistake M70 "	trap '' INT TERM" '	:' \
'a second signal ends the exit trap half way'

echo
# The last line has the form of the other benches: the rows, and how
# many of them fail. A failing row here is a mistake that no row of the bench
# sees.
echo "without any mistake ${CONTROL} rows of the bench fail"
if [ "${HALVES}" -ne 0 ]; then
	echo "${HALVES} of the mistakes remove one of two checks and should fail no row; ${HALVES_WRONG} did"
fi
T_END="$(/usr/bin/python3 -c 'import time; print("%.3f" % time.time())' 2>/dev/null || echo 0)"
/usr/bin/python3 -c "print('%.0f s for %s runs of the bench' % (${T_END} - ${T_START}, ${MISTAKES} + 1))" 2>/dev/null || true
echo "RESULT: ${MISTAKES} rows, $((SILENT + HALVES_WRONG)) failing"
rm -rf -- "${PARENT}/naylamp-p2-iron-sweep-$$"
[ "${SILENT}" -eq 0 ] && [ "${HALVES_WRONG}" -eq 0 ] && [ "${CONTROL}" -eq 0 ] || exit 1
exit 0
