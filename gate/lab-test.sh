#!/usr/bin/env bash
# lab-test.sh: runs the gates that cut no power, whole, against the three hosts
# that lab.sh makes on this machine.
#
# The first rows run every gate, one after the other. Each has to pass over what
# the one before it left on the hosts, which is how they are run on real ones.
#
# Each of the other rows runs a gate over something broken: a rule of the
# firewall that was left behind, or an engine with one line changed. The verdict
# that has to see it is the one that must fail.
#
# It needs Linux, root or sudo, and what lab.sh needs, and also tcpdump, openssl
# and nc on this machine.
#
# Usage: ./gate/lab-test.sh [row]...    every row, or the ones named
# Exit:  0 when every row gives what it has to
set -uo pipefail
export LC_ALL=C

# The first line names the bench, which tells a saved run from a text that
# quotes its rows.
echo "BENCH: lab-test"

# lab.sh makes one set of hosts on a machine, so there is one test at a time.
exec 9> /tmp/naylamp-lab.lock
flock -n 9 || { echo "lab-test: another one is running on this machine" >&2; exit 2; }

REPO="$(cd "$(dirname "$0")/.." && pwd)"
WORK="$(mktemp -d "${TMPDIR:-/tmp}/naylamp-lab.XXXXXX")" || exit 2
ROWS=0
FAILING=0
WHOLE=0
AS_ROOT=()
[ "$(id -u)" -eq 0 ] || AS_ROOT=(sudo)

cleanup() {
	local rc=$?
	trap '' INT TERM
	"${AS_ROOT[@]+"${AS_ROOT[@]}"}" "${REPO}/gate/lab.sh" down
	case "${WORK}" in */naylamp-lab.*) rm -rf -- "${WORK}" ;; esac
	if [ "${WHOLE}" -ne 1 ]; then
		echo "lab-test: stopped before its total, so the rows above are not a result" >&2
		[ "${rc}" -eq 0 ] && rc=1
	fi
	exit "${rc}"
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

# verdicts <log>: the ones that a run printed as failed, or pass when it ended
# with every one passed.
verdicts() {
	local bad
	bad="$(sed -n 's/^gate: verdict \(.*\) = fail$/\1/p' "$1" | sort -u | tr '\n' ' ')"
	if [ -n "${bad}" ]; then printf '%s' "${bad% }"
	elif grep -q '^gate: NOT A SUCCESS' "$1"; then printf 'stopped'
	else printf 'pass'; fi
}

# row <name> <wanted> <what it shows> <folder of the tree> <command>...: runs a
# gate from that tree. wanted is pass, or the verdicts that have to fail. It
# prints what each check saw, and why it failed when it has to, and each try
# that said nothing, with what the nodes said then. When the row fails it prints
# everything, because the hosts are gone when somebody reads it.
row() {
	local name="$1" wanted="$2" what="$3" tree="$4" log rc got began="${SECONDS}"
	shift 4
	log="${WORK}/${name}.log"
	( cd "${tree}" && "$@" ) > "${log}" 2>&1 < /dev/null
	rc=$?
	got="$(verdicts "${log}")"
	[ "${got}" = pass ] && [ "${rc}" -ne 0 ] && got="status ${rc}"
	[ "${got}" != pass ] && [ "${rc}" -eq 0 ] && got="${got}, and status 0"
	ROWS=$((ROWS + 1))
	if [ "${got}" = "${wanted}" ]; then
		printf 'ROW %-14s OK    %4s s  %s\n' "${name}" "$((SECONDS - began))" "${what}"
		sed -n -e 's/^gate: PASS /    | /p' -e 's/^gate: FAIL /    | fails: /p' \
			-e 's/^gate: .* says nothing$/    | again: &/p' -e 's/^node [123]: .* lost=.*/    | &/p' "${log}"
	else
		printf 'ROW %-14s FAILING  %s (wanted [%s], got [%s])\n' "${name}" "${what}" "${wanted}" "${got}"
		sed 's/^/    | /' "${log}"
		FAILING=$((FAILING + 1))
	fi
}

on_host() { ssh -n -o StrictHostKeyChecking=accept-new -o BatchMode=yes -i "${NAYLAMP_GATE_KEY}" "root@$(cut -d, -f"$1" <<< "${NAYLAMP_GATE_HOSTS}")" "$2"; }

# changed_tree <name> <file> <text> <new text> [<text> <new text>]...: a copy of the
# tree with those lines of the file changed, committed, and built and started on
# the three hosts.
changed_tree() {
	local tree="${WORK}/$1" file="$2"
	shift 2
	mkdir -p "${tree}"
	( cd "${REPO}" && git ls-files -z | xargs -0 tar cf - ) | ( cd "${tree}" && tar xf - ) || return 1
	while [ $# -gt 0 ]; do
		OLD="$1" NEW="$2" awk 'BEGIN { old = ENVIRON["OLD"] }
			{ at = index($0, old); if (at) { n++; $0 = substr($0, 1, at - 1) ENVIRON["NEW"] substr($0, at + length(old)) } print }
			END { exit n == 1 ? 0 : 1 }' "${tree}/${file}" > "${WORK}/changed" || { echo "lab-test: ${file} does not have this text in one line and no other: $1" >&2; return 1; }
		cat "${WORK}/changed" > "${tree}/${file}"
		shift 2
	done
	( cd "${tree}" && export GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_NOSYSTEM=1 \
		&& git init -q && git add -A && git -c user.name=test -c user.email=test@localhost commit -q -m 'the tree under test' ) || return 1
	start_with "${tree}"
}

# start_with <folder of a tree>: the hosts with what that tree builds, running.
start_with() {
	( cd "$1" && ./gate/build.sh && ./gate/deploy.sh && ./gate/cluster.sh stop && ./gate/cluster.sh start ) > "${WORK}/start.log" 2>&1 && return 0
	echo "lab-test: the nodes of $1 did not start:" >&2
	tail -n 20 "${WORK}/start.log" >&2
	return 1
}

# ---- every gate, one after the other ----

row_omnibus() {
	local part
	for part in provenance operability audit bench hygiene; do
		row "${part}" pass "omnibus.sh ${part}" "${REPO}" ./gate/omnibus.sh "${part}"
	done
}
row_readindex() { row readindex pass "readindex.sh all, over the cluster that is running" "${REPO}" ./gate/readindex.sh all; }
row_tls() { row tls pass "tls.sh all, over the same cluster" "${REPO}" ./gate/tls.sh all; }
row_servicehealth() { row servicehealth pass "servicehealth.sh all, which copies the binary over nodes that run" "${REPO}" ./gate/servicehealth.sh all; }
row_checkquorum() { row checkquorum pass "checkquorum.sh all, over the cluster that servicehealth.sh left" "${REPO}" ./gate/checkquorum.sh all; }
row_faithlog() { row faithlog pass "faithlog.sh, over hosts with the ids of every gate before it" "${REPO}" ./gate/faithlog.sh; }

# ---- what each gate has to see ----

row_left-rule() {
	local rule
	rule="INPUT -s $(cut -d, -f3 <<< "${NAYLAMP_GATE_PRIVATE}") -j DROP"
	on_host 2 "iptables -I ${rule}"
	row left-rule OM.hygiene "a rule of the firewall that was left on a host" "${REPO}" ./gate/omnibus.sh hygiene
	on_host 2 "iptables -D ${rule} 2>/dev/null; true"
}

row_no-quorum() {
	changed_tree no-quorum engine/naylamp/node.go 'raftOpts.CheckQuorum = true' 'raftOpts.CheckQuorum = false' || exit 2
	row no-quorum CQ.demote "a leader that does not look whether it has a majority" "${WORK}/no-quorum" ./gate/checkquorum.sh green
	start_with "${REPO}" || exit 2
}

row_no-round() {
	changed_tree no-round engine/raft/raft.go 'confirmed := majority(acks, r.cfg.Quorum())' 'confirmed := acks[0]' || exit 2
	row no-round RI.held "a leader that confirms a read without its majority" "${WORK}/no-round" ./gate/readindex.sh all
	start_with "${REPO}" || exit 2
}

row_any-peer() {
	changed_tree any-peer engine/cluster/tcp.go 'tls.RequireAndVerifyClientCert' 'tls.RequireAnyClientCert' || exit 2
	row any-peer T4.1 "a node that takes a certificate of any CA" "${WORK}/any-peer" ./gate/tls.sh peer
	start_with "${REPO}" || exit 2
}

row_old-link() {
	changed_tree old-link engine/cluster/tcp.go 'go t.watch(ob, c)' 't.wg.Done()' || exit 2
	row old-link OM.bench "a node that writes to the client that ended" "${WORK}/old-link" ./gate/omnibus.sh bench
	start_with "${REPO}" || exit 2
}

row_slow-link() {
	changed_tree slow-link engine/cluster/tcp.go 'const defaultAckTimeout = 5 * time.Second' 'const defaultAckTimeout = time.Hour' \
		'const defaultSocketTimeout = 30 * time.Second' 'const defaultSocketTimeout = time.Hour' || exit 2
	row slow-link OM.partition "a node that after a long cut waits for TCP" "${WORK}/slow-link" ./gate/omnibus.sh operability
	start_with "${REPO}" || exit 2
}

ALL="omnibus readindex tls servicehealth checkquorum faithlog left-rule no-quorum no-round any-peer old-link slow-link"
# shellcheck disable=SC2086
[ $# -gt 0 ] || set -- ${ALL}
for r in "$@"; do
	case " ${ALL} " in
		*" ${r} "*) ;;
		*) echo "lab-test: there is no row ${r}. The rows are: ${ALL}" >&2; exit 2 ;;
	esac
done

"${AS_ROOT[@]+"${AS_ROOT[@]}"}" "${REPO}/gate/lab.sh" up || exit 2
eval "$("${REPO}/gate/lab.sh" env)"
start_with "${REPO}" || exit 2
for r in "$@"; do "row_${r}"; done
echo "RESULT: ${ROWS} rows, ${FAILING} failing"
WHOLE=1
[ "${ROWS}" -gt 0 ] && [ "${FAILING}" -eq 0 ]
