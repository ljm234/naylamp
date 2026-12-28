#!/usr/bin/env bash
# seal.sh: how p1.sh, p2.sh and persist.sh protect what a run writes. The folder
# of a run is gate/out/<gate>-<run id>, or gate/out/<gate>-local-<run id> in a
# rehearsal, and `make clean` looks at two files in it.
#
#   RUNNING  is there while the run is alive, and `make clean` leaves the folder
#            alone while the process that it names is. After a kill -9 the
#            process is gone, and the folder can be removed. If the system gives
#            the same pid to another process, the folder stays until the file is
#            removed by hand.
#   SEALED   the seal. `make clean` keeps the folder of a run on the hosts that
#            has it, and refuses to remove one that does not, because that output
#            cannot be made again without the machines. A run that failed gets one
#            too. A rehearsal never does.
#
# The seal has the checks that the run expected and the verdicts that it gave. It
# is written while the run is alive, before the last verdict, and finished when
# the run ends. So a run that got to its end has as many verdicts as checks, a
# line `closed:` and the sha256 of every file of the folder, and one that was
# killed has none of that.
#
# The gate loads verdicts.sh first. It sets GATE to its name, RUN_ID, OUT_DIR, and
# OUT_LOCAL, which is the folder; and then, as it learns them, SUBCOMMAND,
# STARTED_AT, PROV_HEAD and PROV_DIRTY, for the seal. HOSTS_ARE comes from say_run
# of common.sh, and says what each host is. The gate defines seal_facts, which
# prints the lines that only its seal has.

SEAL_WRITTEN_HERE=0   # 1 when this run wrote the seal

# ---- the marker ----

write_running() {
	# Not in a folder that is sealed. `p1.sh hygiene <run id>` works in the one of
	# another run, and if that call were killed, its marker would stay where `make
	# clean` never removes anything, and would be reported from then on.
	if [ -e "${OUT_LOCAL}/SEALED" ]; then
		echo "gate: no RUNNING marker written: ${OUT_LOCAL} is a sealed artifact of another run" >&2
		return 0
	fi
	printf 'pid: %s\nrun: %s\nstarted: %s\nscript: %s\nhost: %s\n' \
		"$$" "$(basename "${OUT_LOCAL}")" "$(date -u '+%Y-%m-%dT%H:%M:%SZ')" \
		"gate/${GATE}.sh" "$(hostname)" > "${OUT_LOCAL}/RUNNING"
}

# remove_running is called after the seal is finished, so that there is no moment
# without either file. It removes the marker only when it has the pid of this
# process and the folder has one of the two names.
remove_running() {
	local kind
	for kind in '' local-; do
		[ "${OUT_LOCAL}" = "${OUT_DIR}/${GATE}-${kind}${RUN_ID}" ] || continue
		if grep -q "^pid: $$\$" "${OUT_LOCAL}/RUNNING" 2>/dev/null; then
			rm -f -- "${OUT_DIR:?}/${GATE:?}-${kind}${RUN_ID:?}/RUNNING"
		fi
		return 0
	done
	echo "gate: RUNNING marker NOT removed: ${OUT_LOCAL} is neither ${GATE}-${RUN_ID} nor ${GATE}-local-${RUN_ID}" >&2
}

# ---- the seal ----

# is_iron_artifact <name>: whether it is the name of a folder of a run of this
# gate on the hosts. The one of a rehearsal is ruled out first.
is_iron_artifact() {
	case "$1" in
		"${GATE}"-local-*) return 1 ;;
		"${GATE}"-[0-9]*Z-[0-9]*) return 0 ;;
		*) return 1 ;;
	esac
}

# has_content <folder>: RUNNING does not count. The Makefile leaves it out too,
# or a folder with only that file could be neither sealed nor removed.
has_content() { [ -n "$(find "$1" -mindepth 1 -maxdepth 1 ! -name RUNNING 2>/dev/null)" ]; }

# seal_artifact writes the seal. A run calls it in its hygiene and in its exit
# trap, for the runs that do not get to the hygiene, and the second call finds
# the seal there. An empty folder gets none, because `make clean` would then keep
# it for good.
seal_artifact() {
	[ "${RUN_STARTED}" -eq 1 ] && is_iron_artifact "$(basename "${OUT_LOCAL}")" || return 0
	[ -d "${OUT_LOCAL}" ] && has_content "${OUT_LOCAL}" || return 0
	if [ -e "${OUT_LOCAL}/SEALED" ]; then
		[ "${SEAL_WRITTEN_HERE}" -eq 1 ] ||
			echo "gate: ${OUT_LOCAL}/SEALED exists and this run did not write it, so it is left as it is" >&2
		return 0
	fi
	{
		echo "Artifact of gate/${GATE}.sh, sealed by the script."
		echo
		echo "run id:      ${RUN_ID}"
		echo "subcommand:  ${SUBCOMMAND:-unknown}"
		echo "started:     ${STARTED_AT:-not recorded}"
		echo "sealed:      $(date -u '+%Y-%m-%dT%H:%M:%SZ')"
		echo "HEAD:        ${PROV_HEAD:-not recorded}"
		echo "uncommitted: ${PROV_DIRTY:-not recorded}"
		echo "hosts:       ${NAYLAMP_GATE_HOSTS:-not recorded}"
		printf '%s' "${HOSTS_ARE:-}"
		seal_facts
		echo "console:     ${NAYLAMP_GATE_CONSOLE:-not named}"
		echo "expected:    ${EXPECTED:-not recorded}"
		echo "verdicts:    ${VERDICTS# }"
		echo
		echo "make clean keeps a folder that has this file. It is written when a run"
		echo "fails too. The verdicts line is written again when the run ends, and the"
		echo "closed line is added then, so a seal with no closed line is of a run that"
		echo "did not reach its end. Remove this file by hand when nothing cites the"
		echo "run any more."
	} > "${OUT_LOCAL}/SEALED" || true
	# `|| true`, because a redirection that fails ends the script under set -e in
	# some versions of bash and not in others. The next line decides, and asks for
	# content: a full disk can leave an empty file, and the run would end well with
	# a seal that says nothing.
	if [ ! -s "${OUT_LOCAL}/SEALED" ]; then
		rm -f -- "${OUT_LOCAL}/SEALED"
		echo "gate: the seal could not be written at ${OUT_LOCAL}/SEALED, and make clean refuses while an artifact has none" >&2
		return 0
	fi
	SEAL_WRITTEN_HERE=1
	note "sealed the artifact: ${OUT_LOCAL}/SEALED"
}

# finish_seal puts in the seal every verdict of the run, the line `closed:`, and
# the sums of the files. It does nothing to a seal that is closed, or that this run
# did not write: `p1.sh hygiene <run id>` would leave one verdict where there were
# all of them.
#
# The new text is written beside the seal, checked, and moved over it in one step.
# An edit in place that died half way would leave a seal that still stops `make
# clean` and has lost what it said.
finish_seal() {
	[ "${SEAL_WRITTEN_HERE}" -eq 1 ] && [ -f "${OUT_LOCAL}/SEALED" ] || return 0
	! grep -q '^closed:' "${OUT_LOCAL}/SEALED" || return 0
	local folder="${OUT_DIR:?}/${GATE:?}-${RUN_ID:?}" wanted line seen=0 sums
	if [ "${OUT_LOCAL}" != "${folder}" ]; then
		echo "gate: the seal was written but NOT completed: ${OUT_LOCAL} is not ${GATE}-${RUN_ID}" >&2
		return 0
	fi
	# One that a process left when it died here. Nothing else would remove it.
	rm -f -- "${folder}/SEALED.part"
	wanted="$(grep -m1 '^expected:' "${folder}/SEALED")" || wanted=""
	# `|| [ -n "${line}" ]` keeps a last line that has no line feed: `read` returns
	# false on it, and the count of lines below would not show that it is missing,
	# because the line `closed:` makes up for it.
	{
		while IFS= read -r line || [ -n "${line}" ]; do
			case "${line}" in
				verdicts:*)
					seen=$((seen + 1))
					printf 'verdicts:    %s\n' "${VERDICTS# }"
					printf 'closed:      %s\n' "$(date -u '+%Y-%m-%dT%H:%M:%SZ')" ;;
				*) printf '%s\n' "${line}" ;;
			esac
		done < "${folder}/SEALED"
	} > "${folder}/SEALED.part" || true
	sums="$(sums_of "${folder}")" || sums=unread
	# The order of the questions matters. In a folder that cannot be written the
	# loop does not run, and asking for the verdicts first would blame the seal.
	if [ ! -s "${folder}/SEALED.part" ]; then
		not_finished "nothing could be written beside it, so it now looks like the one of a run that did not reach its end"
	elif [ "${seen}" -eq 0 ]; then
		not_finished "it has no verdicts line"
	elif [ "$(grep -m1 '^expected:' "${folder}/SEALED.part")" != "${wanted}" ] \
		|| [ "$(grep -c '' "${folder}/SEALED.part")" -lt "$(grep -c '' "${folder}/SEALED")" ]; then
		not_finished "the new text did not match the seal that it came from"
	elif [ "${sums}" = unread ] || ! printf '\nThe files, by their sha256:\n%s\n' "${sums}" >> "${folder}/SEALED.part"; then
		not_finished "the sums of its files could not be added"
	elif ! mv -f -- "${folder}/SEALED.part" "${folder}/SEALED"; then
		not_finished "the new text could not be moved on top of it"
	fi
}

# sums_of <folder>: a line for each file but the two of this script, in the form
# that `shasum -a 256 -c` reads. It returns 1 if one could not be read.
sums_of() {
	local sums
	sums="$(cd "$1" && find . -type f ! -name 'SEALED*' ! -name RUNNING -exec shasum -a 256 {} + | LC_ALL=C sort -k 2)" || return 1
	[ "$(grep -c . <<< "${sums}")" -eq "$(find "$1" -type f ! -name 'SEALED*' ! -name RUNNING | grep -c .)" ] || return 1
	printf '%s' "${sums}"
}

# not_finished <why>: the seal stays as it was, and nothing is left beside it.
not_finished() {
	rm -f -- "${OUT_DIR:?}/${GATE:?}-${RUN_ID:?}/SEALED.part"
	echo "gate: the seal could not be completed, and it stays as it was: $1" >&2
}

# ---- the seals of every run ----

# unsealed_iron_artifacts prints how many folders of runs of this gate on the
# hosts have something in them, and then the ones without a seal. With no folder
# at all the caller can then say so, and not that all of them are sealed.
unsealed_iron_artifacts() {
	local d out="" seen=0
	for d in "${OUT_DIR}"/*; do
		[ -d "${d}" ] && is_iron_artifact "$(basename "${d}")" && has_content "${d}" || continue
		seen=$((seen + 1))
		[ -e "${d}/SEALED" ] || out="${out} $(basename "${d}")"
	done
	printf '%s%s' "${seen}" "${out}"
}

# verdict_of_the_seal <check>: seals the folder of this run and looks afterwards,
# so that the search includes it. It fails the check when a folder has no seal.
# In a rehearsal there is nothing to seal, and only the search runs.
verdict_of_the_seal() {
	local unsealed seen
	seal_artifact
	# It looks at the file and not at SEAL_WRITTEN_HERE, which is 0 when the seal
	# was already there.
	if [[ "$(basename "${OUT_LOCAL}")" != "${GATE}"-local-* ]] && [ ! -e "${OUT_LOCAL}/SEALED" ] \
		&& [ -d "${OUT_LOCAL}" ] && has_content "${OUT_LOCAL}"; then
		fail "$1: this run wrote an artifact and did not seal it"
	fi
	unsealed="$(unsealed_iron_artifacts)"
	seen="${unsealed%% *}"
	unsealed="${unsealed#"${seen}"}"
	if [ -n "${unsealed}" ]; then
		fail "$1: ${GATE} iron artifacts under gate/out with no SEALED file:${unsealed}"
	elif [ "${seen}" -eq 0 ]; then
		note "$1: there is no ${GATE} iron artifact under gate/out, so there are no seals to look at"
	else
		note "$1: all ${seen} ${GATE} iron artifacts under gate/out are sealed"
	fi
}
