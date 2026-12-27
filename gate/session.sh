#!/usr/bin/env bash
# session.sh: the gates over three hosts, one after another, and a table of
# what they found. The hosts are the ones that the variables of common.sh name,
# wherever they are.
#
# A gate that fails does not stop the ones after it. readindex.sh, tls.sh,
# checkquorum.sh and faithlog.sh run over the cluster that the gate before them
# left, so when that one failed, or was not asked for, the session makes a
# cluster first.
#
# What each gate prints goes to a file of gate/out/session-<id>, which the seal
# of a gate that has one names.
#
# Usage: ./gate/session.sh [gate]...    p2, persist, omnibus, readindex, tls,
#                                       servicehealth, checkquorum, faithlog, p1.
#                                       Without a name, all of them, in that order
# Exit:  0 when each gate ended with 0 and every verdict that it gave is pass
set -euo pipefail
export LC_ALL=C

GATE_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=common.sh
source "${GATE_DIR}/common.sh"

ALL="p2 persist omnibus readindex tls servicehealth checkquorum faithlog p1"
WANTED="${*:-${ALL}}"
for gate in ${WANTED}; do
	case " ${ALL} " in
		*" ${gate} "*) ;;
		*) echo "session: there is no gate ${gate}; they are ${ALL}" >&2; exit 2 ;;
	esac
done

ID="session-$(date -u '+%Y%m%dT%H%M%SZ')-$$"
OUT="${OUT_DIR}/${ID}"
mkdir -p "${OUT}"
BAD=0
# Whether the hosts have a cluster that a gate can go on from.
CLUSTER=0
TABLE=""

# quietly <name> <command>...: runs what prepares the hosts, with its output in
# a file, and shows the end of it when it fails.
quietly() {
	local name="$1"
	shift
	"$@" > "${OUT}/${name}.txt" 2>&1 < /dev/null && return 0
	echo "session: ${name} failed; the end of what it said:"
	tail -n 15 "${OUT}/${name}.txt" | sed 's/^/    | /'
	return 1
}

# hosts_ready: the hosts checked, with the programs of this tree and nothing of
# an earlier run. It leaves the cluster that p2.sh takes, whose vectors have
# another width than the ones of the other gates.
hosts_ready() { quietly "$1-hosts" "${GATE_DIR}/p2-preflight.sh" hot; }

# cluster_ready <gate>: a new cluster, with a leader.
cluster_ready() {
	local began="${SECONDS}"
	hosts_ready "$1" || return 1
	quietly "$1-stop" "${GATE_DIR}/cluster.sh" stop || return 1
	quietly "$1-start" "${GATE_DIR}/cluster.sh" start || return 1
	until grep -q 'role=leader' <<< "$("${GATE_DIR}/cluster.sh" status 2>&1 || true)"; do
		[ $((SECONDS - began)) -lt 300 ] || { echo "session: the new cluster has no leader"; return 1; }
		sleep 1
	done
}

# run_gate <gate>: runs it and adds its line to the table.
run_gate() {
	local gate="$1" file="${OUT}/$1.txt" rc=0 began="${SECONDS}" given passed word=pass
	local command=("${GATE_DIR}/${gate}.sh" all)
	# This one has no parts to choose from.
	[ "${gate}" != faithlog ] || command=("${GATE_DIR}/faithlog.sh")
	echo "session: ${gate}.sh begins, at $(date -u '+%H:%M:%SZ')"
	NAYLAMP_GATE_CONSOLE="${ID}/${gate}.txt" "${command[@]}" > "${file}" 2>&1 < /dev/null || rc=$?
	given="$(grep -cE '^gate: verdict [^ ]+ = [a-z]+$' "${file}" || true)"
	passed="$(grep -cE '^gate: verdict [^ ]+ = pass$' "${file}" || true)"
	if [ "${rc}" -ne 0 ] || [ "${given}" -eq 0 ] || [ "${passed}" -ne "${given}" ]; then
		word=FAIL
		BAD=$((BAD + 1))
		grep -E '^gate: (FAIL|NOT RUN|STOP|NOT A SUCCESS)' "${file}" | tail -n 12 | sed 's/^/    | /' || tail -n 15 "${file}" | sed 's/^/    | /'
	fi
	TABLE="${TABLE}$(printf '%-14s %s  %2d of %2d verdicts, status %d, %5d s' "${gate}" "${word}" "${passed}" "${given}" "${rc}" $((SECONDS - began)))"$'\n'
	echo "session: ${gate}.sh ends, ${word}"
	[ "${word}" = pass ]
}

say_run session.sh
for n in "${NODE_IDS[@]}"; do
	echo "session: host ${n} has $(read_on "$n" "0" 'echo "$(nproc) processors and $(awk "/^MemTotal/ { print int(\$2 / 1024) }" /proc/meminfo) MB of memory"' || echo 'not answered')"
done

for gate in ${WANTED}; do
	case "${gate}" in
		p2)
			if ! hosts_ready p2; then
				BAD=$((BAD + 1)); TABLE="${TABLE}$(printf '%-14s FAIL  its hosts were not ready' p2)"$'\n'
				continue
			fi ;;
		readindex|tls|checkquorum|faithlog)
			if [ "${CLUSTER}" -eq 0 ] && ! cluster_ready "${gate}"; then
				BAD=$((BAD + 1)); TABLE="${TABLE}$(printf '%-14s FAIL  there was no cluster for it' "${gate}")"$'\n'
				continue
			fi ;;
	esac
	CLUSTER=0
	if run_gate "${gate}"; then
		case "${gate}" in omnibus|readindex|tls|servicehealth|checkquorum) CLUSTER=1 ;; esac
	fi
done

echo
echo "==== what each gate found ===="
for gate in ${WANTED}; do
	[ -f "${OUT}/${gate}.txt" ] || continue
	echo "---- ${gate}"
	grep -E '^gate: (PASS|FAIL|NOT RUN) ' "${OUT}/${gate}.txt" | cut -c1-240 || echo "nothing"
done
echo
printf '%s' "${TABLE}"
if [ "${BAD}" -eq 0 ]; then
	echo "session: every gate passes"
else
	echo "session: NOT A SUCCESS, ${BAD} of them did not pass"
	exit 1
fi
