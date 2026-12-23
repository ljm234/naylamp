#!/usr/bin/env bash
# omnibus.sh: runs the whole audit of the cluster on the three hosts, in one
# run. It checks that the cluster goes on serving through real failures, and
# then audits the state those failures left. An audit of a cluster that never
# failed would show little, so both go together.
#
#   F0  without the hosts: govulncheck and the seeded simulation of the cluster.
#       If the logic is broken, no time is spent on the hosts. `omnibus.sh pre`
#       runs only this, and works with the hosts off
#   F1  build, deploy, the same sha256 on the three hosts, and the commit,
#       which is written in the output. A run that cannot say which tree it ran
#       is refused
#   F2  wipe, and then three arms: serve, kill the leader, cut the leader off.
#       There is no wipe between them, because what is checked is that the same
#       data survives each failure
#   F3  the audit of the state that F2 left, with no wipe. The linearizable read
#       goes first, because it needs a cluster that answers. It needs the leader
#       on node 1, so it may restart the cluster several times; the data
#       survives that. Then the cluster is stopped and its state is read
#   F4  wipe, and a benchmark on a clean cluster
#   F5  hygiene: no partition rule is left, and the three hosts have one
#       binary. Nothing is cleaned before it, because that would remove what
#       it looks for
#
# Before every subcommand that needs the hosts, one short ssh to each asks
# whether they answer. The teardown takes twelve ssh round trips and never
# runs before F0.
#
# The manifest records what the client sent, and with it the audit knows what
# the log must hold. Two rules keep it right:
#
#   R1  every operation that was sent is recorded, as confirmed if it was
#       answered and as uncertain if it was not. A write that timed out may have
#       been committed. If the manifest left it out, its id in the log would
#       read as one nobody wrote
#   R2  an operation that may go unanswered uses an id of its own. The checker
#       does not check the value of an id that has an uncertain operation, so it
#       must not share one with a confirmed write. The ranges of ids below keep
#       them apart, and every id is written once
#
# The times come from the constants of the engine:
#
#   tick             10 ms, the -tick that cluster.sh passes to the nodes
#   election window  ElectionTicks = 10 ticks = 0.10 s. An election needs a
#                    random number of windows, and ELECT_TIMEOUT_S below is
#                    150 of them
#   emission         400 ms, after which the client sends an operation again
#                    (reemitInterval)
#   operation        9 attempts, 3 for each member of the group, about 4.5 s.
#                    The deadlines of the client are longer, so that it can
#                    use them all
#   failover         FAILOVER_S is 20 windows plus the time of an operation
#
# Leader Completeness and State Machine Safety are about every state the
# replicas went through, and not about the last one. A restart rebuilds
# the state from the log, so this gate cannot check them. The seeded
# simulation does.
set -euo pipefail

GATE_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=common.sh
source "${GATE_DIR}/common.sh"

REPO_DIR="$(cd "${GATE_DIR}/.." && pwd)"

# ---- times, from the constants above ----
TICK_MS=10
ELECTION_TICKS=10
WINDOW_MS=$(( ELECTION_TICKS * TICK_MS ))
POLL_S=1
ELECT_TIMEOUT_S=15          # 150x the election window
RELOCATE_SETTLE_S=5
RESTART_TRIES=8             # bounded redraws to land leadership off node 1
OP_DEADLINE=8s              # above the 4.5s the client spends on its own retries
FAILOVER_S=25               # 20x the window plus the client budget
HEAL_SETTLE_S=15            # time for the healed node to rejoin as a follower
QUIESCE_SETTLE_S=5          # let the last commits land before stopping
REACH_TIMEOUT_S=5           # per-host liveness probe, short on purpose: see below
BENCH_SAMPLES=20            # write-ack samples for the latency table
DIM=3
# How many restarts the read arm may use to land the leader on node 1. Node 1
# wins about one election in three, so the 8 that readindex.sh uses by default
# would give up in about one run out of 25, and here that would throw away the
# phases before it. With 12 it is less than one in a hundred.
READINDEX_TRIES=12

# ---- the ids of the workload, in ranges that do not overlap (R2) ----
# Each id is written once in the whole run. BASE ids are written on a healthy
# cluster and have to be answered. KILL and PART ids are written during a
# failure, and may or may not be.
#
# readindex.sh writes one id too, in the same log that the audit reads. It is
# given here, so that one table holds every id.
BASE_IDS=(7 8 9)
KILL_IDS=(21 22)
PART_IDS=(31 32)
READINDEX_ID=41             # the seed of the linearizable-read arm, on an id of its own
SURVIVOR_ID=7               # the datum every arm must keep serving

# Each id with a check of its own gets a vector with a direction of its own. The
# index orders by distance and does not break ties by id, so with two ids at
# distance zero a search could return either one, and the gate would report a
# lost vector on a healthy cluster.
#
# It has to be the direction and not the value. The index uses cosine distance,
# which ignores the length of a vector, so 2,0,0 and 1,0,0 are at distance zero.
#
# The ids of the benchmark all get 0.5,0.5,0.5. Nothing searches for them; they
# are only written and timed.
vec_for() {
	case "$1" in
		7)  printf '1,0,0' ;;
		8)  printf '0,1,0' ;;
		9)  printf '0,0,1' ;;
		21) printf '1,1,0' ;;
		22) printf '1,0,1' ;;
		31) printf '0,1,1' ;;
		32) printf '1,1,1' ;;
		41) printf '1,2,3' ;;
		*)  printf '0.5,0.5,0.5' ;;
	esac
}

MANIFEST_LOCAL="${OUT_DIR}/omnibus-manifest.txt"
MANIFEST_REMOTE="gate-omnibus-manifest.txt"
COLD_LOCAL="${OUT_DIR}/omnibus-cold"
LOGS_LOCAL="${OUT_DIR}/omnibus-logs"
READINDEX_LOCAL="${OUT_DIR}/omnibus-readindex.txt"
GIT_SHA=""
GIT_DIRTY=""
# Set once every host has answered. The exit trap reads it, so that a run that
# stopped because the hosts do not answer does not wait for twelve more
# connections.
HOSTS_REACHABLE=0
# Tells a wrong subcommand from a run that began and then stopped. Only the
# second has something to say about cleaning up.
RUN_STARTED=0

# ---- registry of verdicts, as in servicehealth.sh ----
VERDICTS=" "
EXPECTED=""
COMPLETED=0
CHECK_FAILED=0
FIRST_DIGEST=""
SAME_BINARY=0

pass() { echo "gate: PASS $*"; }
note() { echo "gate: $*"; }
fail() { echo "gate: FAIL $*" >&2; CHECK_FAILED=1; }
stop() { echo "gate: STOP $*" >&2; exit 1; }

record_verdict() { VERDICTS="${VERDICTS}$1=$2 "; }
verdict_of() {
	case "${VERDICTS}" in
		*" $1=fail "*) printf fail ;;
		*" $1=pass "*) printf pass ;;
		*) printf none ;;
	esac
}
begin_check() { CHECK_FAILED=0; }
end_check() {
	if [ "${CHECK_FAILED}" -eq 0 ]; then
		record_verdict "$1" pass
	else
		record_verdict "$1" fail
	fi
}

# An empty EXPECTED passes only before the run begins, which is the case of a
# wrong subcommand. After that it is a failure. EXPECTED is empty until the
# dispatch at the end of this file, so a signal that arrived before it would
# otherwise end the script with status 0 and no phase run. It also covers a
# subcommand that forgot to set EXPECTED.
emit_final_verdict() {
	if [ -z "${EXPECTED}" ]; then
		[ "${RUN_STARTED}" -eq 0 ] && return 0
		echo "gate: NOT A SUCCESS; the run began and ended with no verdict set, so nothing was checked and nothing can be attested" >&2
		return 1
	fi
	local id v bad=""
	for id in ${EXPECTED}; do
		v="$(verdict_of "${id}")"
		printf 'gate: verdict %s = %s\n' "${id}" "${v}" >&2
		if [ "${v}" != pass ]; then
			bad="${bad} ${id}(${v})"
		fi
	done
	if [ "${COMPLETED}" -eq 1 ] && [ -z "${bad}" ]; then
		echo "gate: all checks passed (${EXPECTED})"
		return 0
	fi
	if [ -n "${bad}" ]; then
		echo "gate: NOT A SUCCESS; checks without a passing verdict:${bad}" >&2
	else
		echo "gate: NOT A SUCCESS; the run did not reach a clean completion" >&2
	fi
	return 1
}

run_on_ok() {
	run_on "$@" || true
	return 0
}

# copy_from <node id> <remote path> <local path>: copies a path from a host.
# common.sh has only copy_to, and this gate has to bring copies and logs back to
# compare them in one place.
copy_from() {
	local n="$1" src="$2" dst="$3"
	scp -r "${SSH_OPTS[@]}" "${NAYLAMP_GATE_USER}@${HOSTS[$n]}:${src}" "${dst}"
}

# copy_dir_to <node id> <local folder> <remote path>: copies a folder to a host.
# copy_to is scp without -r and refuses a folder. The destination is removed
# first, because scp -r into a folder that exists puts the copy one level down.
copy_dir_to() {
	local n="$1" src="$2" dst="$3"
	run_on "$n" "rm -rf '${dst}'" || return 1
	scp -r "${SSH_OPTS[@]}" "${src}" "${NAYLAMP_GATE_USER}@${HOSTS[$n]}:${dst}"
}

# teardown removes any partition rule, and repeats each delete until there is
# none, so that it also clears what an earlier run left. It runs from the exit
# trap when the hosts answered, and before provenance, operability, audit and
# bench. It does not run before hygiene, which looks for those rules.
#
# The audit needs it because its read arm cuts node 1 off and heals it, and a
# rule left on any host would use up all its restarts. Inside a whole run that
# arm looks for rules itself, because operability can leave one when a heal
# stops half way.
teardown() {
	local n x
	for n in "${NODE_IDS[@]}"; do
		for x in "${NODE_IDS[@]}"; do
			[ "$x" = "$n" ] && continue
			run_on_ok "$n" "while sudo iptables -D INPUT -s ${PRIV[$x]} -j DROP 2>/dev/null; do :; done"
			run_on_ok "$n" "while sudo iptables -D OUTPUT -d ${PRIV[$x]} -j DROP 2>/dev/null; do :; done"
		done
	done
}

# require_hosts_reachable asks whether the three hosts answer, before anything
# that takes time. It runs its own ssh, with a short timeout and with BatchMode,
# so that a host that asks for a password fails at once.
require_hosts_reachable() {
	local n unreachable=""
	for n in "${NODE_IDS[@]}"; do
		# The options of this probe go first, because ssh keeps the first value
		# it gets for each one. The shared ones come after, and ssh takes from
		# them everything else.
		if ssh -o BatchMode=yes -o ConnectTimeout="${REACH_TIMEOUT_S}" "${SSH_OPTS[@]}" \
			"${NAYLAMP_GATE_USER}@${HOSTS[$n]}" true >/dev/null 2>&1; then
			note "reach: node ${n} (${HOSTS[$n]}) answers"
		else
			unreachable="${unreachable} ${n}(${HOSTS[$n]})"
		fi
	done
	if [ -n "${unreachable}" ]; then
		stop "unreachable host(s):${unreachable}. Check the instances are started and that NAYLAMP_GATE_HOSTS holds their current public addresses, which change on restart."
	fi
	HOSTS_REACHABLE=1
	note "reach: all three hosts answer within ${REACH_TIMEOUT_S}s"
}

cleanup() {
	local rc=$?
	set +e
	# The hosts are cleaned only if they answered. Otherwise a run that stopped
	# because they do not answer would wait for every connection again.
	if [ "${HOSTS_REACHABLE}" -eq 1 ]; then
		teardown
	elif [ "${RUN_STARTED}" -eq 1 ]; then
		# A run that began says so. A wrong subcommand has nothing to clean.
		echo "gate: skipping teardown; no host was ever confirmed reachable, so there is nothing to clean and nothing to wait for" >&2
	fi
	if ! emit_final_verdict; then
		[ "${rc}" -eq 0 ] && rc=1
	fi
	exit "${rc}"
}
trap cleanup EXIT INT TERM

# ---- what is read from the hosts ----

leader_role() {
	local out
	out="$(read_on "$1" "0 1" 'grep -E "role=" naylamp/logs/node.log 2>/dev/null | tail -1')" || return 2
	printf '%s' "${out}"
}

role_of() { leader_role "$1" | grep -oE 'role=(follower|candidate|leader)' | tail -1 | cut -d= -f2 || true; }

# find_leader gives one of three answers. 0: it prints the id of the node whose
# last role line says leader. 1: every host was read and none says it. 2: none
# says it, and at least one host could not be read.
find_leader() {
	local n ar rl unread=0
	for n in "${NODE_IDS[@]}"; do
		ar=0
		alive_on "$n" || ar=$?
		if [ "${ar}" -eq 2 ]; then
			echo "gate: find_leader: node ${n} could not be read and is skipped, which is not the same as dead" >&2
			unread=1
			continue
		fi
		[ "${ar}" -eq 1 ] && continue
		# A host can answer the probe above and still not let its log be read.
		# That is not the same as not being the leader.
		if ! rl="$(leader_role "$n")"; then
			echo "gate: find_leader: node ${n} answers alive but its role line could not be read, and is skipped; that is not the same as not being leader" >&2
			unread=1
			continue
		fi
		case "${rl}" in *role=leader*) printf '%s' "$n"; return 0 ;; esac
	done
	# "There is no leader" and "one of the three could not be read" are
	# different answers, and the caller has to know which one it got.
	if [ "${unread}" -eq 1 ]; then
		return 2
	fi
	return 1
}

# count_leaders prints two lines: how many nodes say they are the leader, and
# the nodes that could not be read. It returns 2 when there are any.
# find_leader stops at the first leader and would not see a second one. A node
# that cannot be read is named and not taken for dead, because it could be that
# second leader.
count_leaders() {
	local n c=0 ar log role unreadable=""
	for n in "${NODE_IDS[@]}"; do
		# The process first. The log is appended to, so a node that did not come
		# back up keeps its last role line, and if that line says leader it
		# would be counted as a second one.
		ar=0
		alive_on "$n" || ar=$?
		if [ "${ar}" -eq 2 ]; then
			unreadable="${unreadable} ${n}(liveness)"
			continue
		fi
		[ "${ar}" -eq 1 ] && continue
		if log="$(read_on "$n" 0 'cat naylamp/logs/node.log')"; then
			role="$(printf '%s' "${log}" | grep -oE 'role=(follower|candidate|leader)' | tail -1 | cut -d= -f2 || true)"
			[ "${role}" = leader ] && c=$((c + 1))
		else
			unreadable="${unreadable} ${n}(log)"
		fi
	done
	# The count goes to stdout because the caller captures it in a subshell,
	# where a variable would be lost. The nodes that could not be read go in the
	# second line.
	printf '%s\n%s\n' "${c}" "${unreadable}"
	if [ -n "${unreadable}" ]; then
		return 2
	fi
	return 0
}

wait_for_leader() {
	local waited=0
	while [ "${waited}" -lt "${ELECT_TIMEOUT_S}" ]; do
		[ -n "$(find_leader || true)" ] && return 0
		sleep "${POLL_S}"
		waited=$((waited + POLL_S))
	done
	return 1
}

# Whether a node is running is alive_on, from common.sh.

# ---- client wrappers ---------------------------------------------------------

group_natural() {
	local g="" x
	for x in "${NODE_IDS[@]}"; do
		[ -n "$g" ] && g="${g},"
		g="${g}${x}=${PRIV[$x]}:${NODE_PORT}"
	done
	printf '%s' "$g"
}

# client_op runs one client operation on host 1 and prints its output followed
# by exit=<code>.
client_op() {
	run_on 1 "cd naylamp && NAYLAMP_TLS_CERT=certs/node-${CLIENT_ID}.pem NAYLAMP_TLS_KEY=certs/node-${CLIENT_ID}-key.pem NAYLAMP_TLS_CA=certs/ca.pem ./bin/naylampd client -listen ${PRIV[1]}:${CLIENT_PORT} -group '$(group_natural)' $* ; echo exit=\$?" 2>&1
}

answered() { printf '%s' "$1" | grep -q 'exit=0$'; }

# manifest_put writes an id and records it (rule R1): confirmed if the write was
# answered, uncertain if it was not. The line is always added.
manifest_put() {
	local id="$1" vec="$2" out
	# The outcome of the operation is in its text, and a non-zero status here
	# means that ssh failed. The line below has to be reached in that case too.
	out="$(client_op -op put -id "${id}" -vec "${vec}" -deadline "${OP_DEADLINE}" || true)"
	printf '%s\n' "${out}"
	if answered "${out}"; then
		echo "put ${id} ${vec} confirmed" >> "${MANIFEST_LOCAL}"
		return 0
	fi
	echo "put ${id} ${vec} uncertain" >> "${MANIFEST_LOCAL}"
	return 1
}

# search_ok says whether a search returns the id asked for.
search_ok() {
	local want="$1" out
	out="$(client_op -op search -vec "$(vec_for "${want}")" -k 3 -deadline "${OP_DEADLINE}")"
	printf '%s\n' "${out}"
	printf '%s' "${out}" | grep -q "id=${want}"
}

# ---- starting and moving the cluster ----

wipe_hosts() {
	local n
	for n in "${NODE_IDS[@]}"; do
		run_on "$n" 'cd naylamp && rm -rf data logs data.cold data.cold.* && mkdir -p data logs' \
			|| stop "the wipe of node ${n} failed; a host that kept a previous run's data would carry ids this run never emitted, and the audit would report them as phantoms"
	done
}

# ensure_leader_off_1 restarts the cluster until node 2 or 3 leads, up to a
# limit, and reads the role lines again after every restart. The client runs on
# host 1, so cutting node 1 off would cut the client off too.
ensure_leader_off_1() {
	local tries=0 L rc=0
	L="$(find_leader)" || rc=$?
	while [ -z "${L}" ] || [ "${L}" = 1 ]; do
		tries=$((tries + 1))
		[ "${tries}" -le "${RESTART_TRIES}" ] || return 1
		# When a host cannot be read, the note says so. The run can still end
		# well after it, and "there is no leader" would then be a false line
		# in its record.
		if [ "${rc}" -eq 2 ]; then
			note "the leader could NOT BE NAMED: a node's role line could not be read, which is not the same as there being no leader; redrawing (attempt ${tries} of ${RESTART_TRIES}) to land it on node 2 or 3"
		elif [ -z "${L}" ]; then
			note "no node reports the leader role; redrawing (attempt ${tries} of ${RESTART_TRIES}) to land it on node 2 or 3"
		else
			note "leader is on node ${L}; redrawing (attempt ${tries} of ${RESTART_TRIES}) to land it on node 2 or 3"
		fi
		"${GATE_DIR}/cluster.sh" stop >/dev/null 2>&1 || true
		"${GATE_DIR}/cluster.sh" start >/dev/null 2>&1 || true
		wait_for_leader || return 1
		sleep "${RELOCATE_SETTLE_S}"
		rc=0
		L="$(find_leader)" || rc=$?
	done
	return 0
}

record_binary_digests() {
	local n d rc
	SAME_BINARY=1
	FIRST_DIGEST=""
	for n in "${NODE_IDS[@]}"; do
		# The status is kept. Under pipefail and set -e an ssh that fails would
		# end the script on this line, before the note below names the host and
		# before the caller records its verdict. A host that cannot be read has
		# no digest, and that is not an empty one either.
		d="$(run_on "$n" 'sha256sum naylamp/bin/naylampd 2>/dev/null | cut -d" " -f1' 2>/dev/null | tr -dc '0-9a-f')" && rc=0 || rc=$?
		if [ "${rc}" -ne 0 ]; then
			note "node ${n} naylampd sha256 could not be read (ssh exited ${rc}); an unreadable host is not a matching build"
			SAME_BINARY=0
			continue
		fi
		note "node ${n} naylampd sha256 ${d:-unknown}"
		if [ -z "${FIRST_DIGEST}" ]; then
			FIRST_DIGEST="${d}"
		fi
		if [ -z "${d}" ] || [ "${d}" != "${FIRST_DIGEST}" ]; then
			SAME_BINARY=0
		fi
	done
}

peers_of() {
	local self="$1" g="" x
	for x in "${NODE_IDS[@]}"; do
		if [ "$x" != "${self}" ]; then
			[ -n "$g" ] && g="${g},"
			g="${g}${x}=${PRIV[$x]}:${NODE_PORT}"
		fi
	done
	printf '%s' "$g"
}

# ---- F0: without the hosts ----

phase_pre() {
	note "OM.pre: off-cloud preconditions, before any host work is done"
	begin_check

	# These variables can change the size of the sweep, so the run refuses
	# them. NAYLAMP_CLUSTER_SEEDS sets the number of seeds, and `go test`
	# without -v prints only ok, so a sweep of forty would look like one of
	# five hundred. GOFLAGS can hold -short, which has the same effect.
	# TestClusterDST_Seeded refuses NAYLAMP_CLUSTER_SEED by itself; here the
	# cause is named in one line.
	local var
	for var in NAYLAMP_CLUSTER_SEED NAYLAMP_CLUSTER_SEEDS GOFLAGS; do
		if [ -n "${!var:-}" ]; then
			stop "OM.pre: ${var} is exported as ${!var}, and it can decide the size of the sealed sweep. This gate runs the budget the code sets, never a trimmed one; unset it and re-run"
		fi
	done

	# The number of seeds goes into the output, read from the source of the
	# test, so that both say the same. The search stays inside
	# TestClusterDST_Seeded: the flag of awk is cleared at every func line. If
	# that assignment is not found the result is empty and the run fails.
	local seedsrc seedbudget
	seedsrc="${REPO_DIR}/engine/naylamp/cluster_dst_test.go"
	seedbudget="$(awk '/^func /{f=0} /^func TestClusterDST_Seeded\(/{f=1} f && /^[[:space:]]*seeds := [0-9]+$/{print $3; exit}' "${seedsrc}" 2>/dev/null || true)"
	if [ -n "${seedbudget}" ]; then
		note "OM.pre: the sealed sweep is ${seedbudget} seeds, read from the seeds assignment inside func TestClusterDST_Seeded in engine/naylamp/cluster_dst_test.go. The invocation below passes no -short and GOFLAGS was refused above, so the short budget in that same function does not apply"
	else
		fail "OM.pre: the seed budget could not be read out of func TestClusterDST_Seeded in engine/naylamp/cluster_dst_test.go, so this run cannot state the size of the sweep it seals"
	fi

	note "OM.pre: govulncheck over the whole engine (item 4.5.6)"
	if ( cd "${REPO_DIR}/engine" && go run golang.org/x/vuln/cmd/govulncheck@latest ./... ); then
		pass "OM.pre: govulncheck is clean over the engine"
	else
		fail "OM.pre: govulncheck reported a finding; the gate does not run against a vulnerable tree"
	fi

	note "OM.pre: the sealed distributed DST of 3.5 must still be green (item 4.5.5)"
	if ( cd "${REPO_DIR}/engine" && go test ./naylamp/ -run '^TestClusterDST_Seeded$' -count=1 -timeout 60m ); then
		pass "OM.pre: the sealed cluster DST is green, so the logic did not regress"
	else
		fail "OM.pre: the sealed cluster DST is red; the logic regressed and no hardware result would mean anything"
	fi

	end_check OM.pre
	[ "$(verdict_of OM.pre)" = pass ] || stop "OM.pre failed; the off-cloud preconditions gate the whole run"
}

# ---- F1: which build, and from which commit ----

phase_provenance() {
	note "OM.provenance: build, deploy, homogeneous fleet, and the commit this run is anchored to"
	begin_check

	# The nodes are stopped before the deploy. A run that ended leaves them up,
	# and scp cannot write over a binary that is running: the kernel answers
	# ETXTBSY, and scp prints only
	#
	#   scp: dest open "naylamp/bin/naylampd": Failure
	#
	# In a whole run the next phase wipes and starts them again anyway. After
	# `omnibus.sh provenance` alone they stay down.
	#
	# cluster.sh stop goes by the pid file and sends TERM, so a daemon with no
	# pid file, or one that ignores the signal, still makes the deploy fail.
	"${GATE_DIR}/cluster.sh" stop >/dev/null 2>&1 || true
	note "OM.provenance: the fleet is stopped before deploy, so scp is not writing over a running naylampd"

	GIT_SHA="$(git -C "${REPO_DIR}" rev-parse HEAD 2>/dev/null || true)"
	if [ -n "$(git -C "${REPO_DIR}" status --porcelain 2>/dev/null)" ]; then
		GIT_DIRTY=" plus uncommitted changes"
	fi
	if [ -z "${GIT_SHA}" ]; then
		fail "OM.provenance: the repository HEAD could not be read; a run that cannot name its tree is not evidence"
	else
		note "OM.provenance: head: ${GIT_SHA}${GIT_DIRTY}"
		pass "OM.provenance: this run is anchored to ${GIT_SHA}${GIT_DIRTY}"
	fi

	"${GATE_DIR}/build.sh" || stop "OM.provenance: build.sh failed; cannot run the gate"
	"${GATE_DIR}/deploy.sh" || stop "OM.provenance: deploy.sh failed; cannot run the gate"

	record_binary_digests
	if [ "${SAME_BINARY}" -eq 1 ] && [ -n "${FIRST_DIGEST}" ]; then
		pass "OM.provenance: all three hosts carry the same naylampd (sha256 ${FIRST_DIGEST})"
	else
		fail "OM.provenance: the three hosts are not known to carry the same naylampd; one or more of them differs or could not be read, and the notes above say which. A mixed or unreadable fleet invalidates every later verdict"
	fi

	end_check OM.provenance
	[ "$(verdict_of OM.provenance)" = pass ] || stop "OM.provenance failed; the run cannot be anchored or the fleet is mixed"
}

# ---- F2: failures, on one state, with no wipe between them ----

phase_serve() {
	note "OM.serve: a wiped three-host cluster forms quorum and serves the public API (item 4.5.1)"
	begin_check

	: > "${MANIFEST_LOCAL}"
	"${GATE_DIR}/cluster.sh" stop >/dev/null 2>&1 || true
	wipe_hosts
	"${GATE_DIR}/cluster.sh" start >/dev/null 2>&1 || true
	if ! wait_for_leader; then
		fail "OM.serve: no leader appeared within ${ELECT_TIMEOUT_S}s on a healthy fresh cluster"
		end_check OM.serve
		return
	fi
	if ! ensure_leader_off_1; then
		stop "OM.serve: no leader landed on node 2 or 3 within ${RESTART_TRIES} redraws. Node 1 co-locates the client and must never be the partitioned host, so relocate leadership by hand and re-run rather than partitioning the client's own host."
	fi
	note "OM.serve: leader is node $(find_leader)"

	local id ok=1
	for id in "${BASE_IDS[@]}"; do
		manifest_put "${id}" "$(vec_for "${id}")" || ok=0
	done
	if [ "${ok}" -ne 1 ]; then
		fail "OM.serve: a write to a healthy cluster was not answered; the baseline must commit before any failure is injected"
	fi
	if search_ok "${SURVIVOR_ID}"; then
		pass "OM.serve: the cluster formed quorum across three hosts and the public API served a read of id=${SURVIVOR_ID}"
	else
		fail "OM.serve: the public API did not return id=${SURVIVOR_ID} on a healthy cluster"
	fi

	end_check OM.serve
}

phase_kill() {
	note "OM.kill: kill -9 the leader; a survivor takes office and the API serves the same datum (item 4.5.2)"
	begin_check

	local L newl waited
	L="$(find_leader || true)"
	if [ -z "${L}" ]; then
		fail "OM.kill: no leader to kill"
		end_check OM.kill
		return
	fi
	note "OM.kill: leader before the kill is node ${L}"

	run_on "${L}" 'kill -9 "$(cat naylamp/naylampd.pid)" 2>/dev/null; echo killed' || true
	local alive_rc=0
	alive_on "${L}" || alive_rc=$?
	if [ "${alive_rc}" -eq 0 ]; then
		fail "OM.kill: node ${L} is still running after the kill; the failure was not injected"
		end_check OM.kill
		return
	fi
	if [ "${alive_rc}" -eq 2 ]; then
		fail "OM.kill: node ${L} could not be read after the kill, so the kill cannot be attested either way; an unreadable node is not a dead one"
		end_check OM.kill
		return
	fi

	waited=0
	newl=""
	while [ "${waited}" -lt "${FAILOVER_S}" ]; do
		local c
		for c in "${NODE_IDS[@]}"; do
			[ "$c" = "${L}" ] && continue
			if [ "$(role_of "$c")" = leader ]; then newl="$c"; break; fi
		done
		[ -n "${newl}" ] && break
		sleep "${POLL_S}"
		waited=$((waited + POLL_S))
	done

	if [ -z "${newl}" ]; then
		fail "OM.kill: no survivor took office within ${FAILOVER_S}s of the leader being killed"
		end_check OM.kill
		return
	fi
	note "OM.kill: node ${newl} took office ${waited}s after the kill"

	# These ids may or may not be answered while the cluster recovers, so they
	# have a range of their own.
	local id
	for id in "${KILL_IDS[@]}"; do
		manifest_put "${id}" "$(vec_for "${id}")" || note "OM.kill: id=${id} was not answered during the failover; recorded as uncertain"
	done

	if search_ok "${SURVIVOR_ID}"; then
		pass "OM.kill: node ${newl} took office after the leader was killed and the API still served id=${SURVIVOR_ID}, the same datum written before the failure"
	else
		fail "OM.kill: the API did not serve id=${SURVIVOR_ID} after the failover; a datum acknowledged before the kill was lost to the caller"
	fi

	note "OM.kill: reintegrating node ${L}"
	"${GATE_DIR}/cluster.sh" start-node "${L}" >/dev/null 2>&1 || true
	sleep "${HEAL_SETTLE_S}"
	# If node L cannot be read, the note says so. "It rejoined as a follower"
	# would be a false line in the record of a run that passed.
	local rl rlrc=0 role=""
	rl="$(leader_role "${L}")" || rlrc=$?
	role="$(printf '%s' "${rl}" | grep -oE 'role=(follower|candidate|leader)' | tail -1 | cut -d= -f2 || true)"
	if [ "${rlrc}" -ne 0 ]; then
		note "OM.kill: node ${L} could not be read after the restart, so whether it rejoined is NOT KNOWN; that is not the same as having rejoined"
	elif [ "${role}" = leader ]; then
		note "OM.kill: node ${L} came back and won office again; that is legal and the run continues"
	else
		note "OM.kill: node ${L} rejoined as ${role:-no role line yet}"
	fi

	end_check OM.kill
}

phase_partition() {
	note "OM.partition: a real firewall partition of the leader is inherited and then heals (item 4.5.3)"
	begin_check

	if ! ensure_leader_off_1; then
		stop "OM.partition: leadership could not be landed on node 2 or 3 within ${RESTART_TRIES} redraws, and node 1 must never be the partitioned host because the client shares its address."
	fi
	local L newl waited
	L="$(find_leader || true)"
	note "OM.partition: partitioning the leader, node ${L}"

	"${GATE_DIR}/partition.sh" apply "${L}" || { fail "OM.partition: the partition rules did not apply"; end_check OM.partition; return; }

	waited=0
	newl=""
	while [ "${waited}" -lt "${FAILOVER_S}" ]; do
		local c
		for c in "${NODE_IDS[@]}"; do
			[ "$c" = "${L}" ] && continue
			if [ "$(role_of "$c")" = leader ]; then newl="$c"; break; fi
		done
		[ -n "${newl}" ] && break
		sleep "${POLL_S}"
		waited=$((waited + POLL_S))
	done

	if [ -z "${newl}" ]; then
		fail "OM.partition: the majority elected no leader within ${FAILOVER_S}s while node ${L} was isolated"
	else
		note "OM.partition: the majority elected node ${newl} while node ${L} stayed isolated"
	fi

	local id
	for id in "${PART_IDS[@]}"; do
		manifest_put "${id}" "$(vec_for "${id}")" || note "OM.partition: id=${id} was not answered under the partition; recorded as uncertain"
	done

	if search_ok "${SURVIVOR_ID}"; then
		note "OM.partition: the majority served id=${SURVIVOR_ID} while the partition was still installed"
	else
		fail "OM.partition: the majority did not serve id=${SURVIVOR_ID} while node ${L} was isolated"
	fi

	"${GATE_DIR}/partition.sh" heal "${L}" || fail "OM.partition: the partition rules did not clear"
	sleep "${HEAL_SETTLE_S}"

	# The cluster has settled when exactly one node says it is the leader. None
	# means that it did not, and two that the healed node did not accept that it
	# lost the lead.
	local lead_after n_leaders cl_out cl_rc=0
	lead_after="$(find_leader || true)"
	cl_out="$(count_leaders)" || cl_rc=$?
	n_leaders="$(printf '%s\n' "${cl_out}" | sed -n '1p')"
	if [ "${cl_rc}" -eq 2 ]; then
		fail "OM.partition: the leader count cannot be attested; unreadable:$(printf '%s\n' "${cl_out}" | sed -n '2p'); a leader nobody could read is not counted and is not absent"
		end_check OM.partition
		return
	fi
	if [ "${n_leaders}" -eq 1 ] && [ -n "${lead_after}" ]; then
		pass "OM.partition: the partition was inherited while the rules were installed, and after the heal exactly one node reports the leader role, node ${lead_after}"
	elif [ "${n_leaders}" -eq 0 ]; then
		fail "OM.partition: no node reports the leader role after the heal; the cluster did not reconverge"
	else
		fail "OM.partition: ${n_leaders} nodes report the leader role after the heal; the healed node did not accept that it lost the term"
	fi

	end_check OM.partition
}

# ---- F3: the audit of the state that F2 left ----

# phase_readindex runs gate/readindex.sh, which has the whole check of a
# linearizable read, instead of writing it again here. Inside this run its
# verdict belongs to the same commit as the others.
#
# It goes before the stop. The other four checks read copies of a stopped
# cluster, and a read needs one that answers. It uses the data of this run and
# not the exact cluster that F2 left: readindex.sh restarts it until node 1
# leads, and the data is on disk.
#
# It cuts off node 1, which the other arms never do. They check that the
# majority goes on serving, so the client must reach the majority. This one
# checks that a leader that was cut off withholds the read, so the client, which
# runs on host 1, must reach that leader.
#
# The verdict takes the exit status of the script and its four verdicts. One
# that is missing is a failure.
phase_readindex() {
	note "OM.readindex: a linearizable read is served only behind a confirmed majority round, and is withheld when that round cannot complete"
	begin_check

	local vec rc=0 before stale
	vec="$(vec_for "${READINDEX_ID}")"
	note "OM.readindex: handing gate/readindex.sh id=${READINDEX_ID} vec=${vec}, the manifest this run is building, and a redraw budget of ${READINDEX_TRIES}"

	# A rule that was there before this arm is not its failure, and
	# OM.partition already reported it. It has to go all the same: with a peer
	# that cannot be reached no leader lands on node 1, and readindex.sh would
	# use up its restarts.
	stale="$(rules_left)"
	if [ -n "${stale}" ]; then
		note "OM.readindex: partition rules were still installed before this arm ran (${stale}); clearing them, since a peer that cannot be reached is what keeps office from landing anywhere"
		teardown
	fi

	# How many lines this id has in the manifest now, to compare it afterwards.
	# A second audit in the same folder would find the line of the first one.
	before="$(grep -c "^put ${READINDEX_ID} " "${MANIFEST_LOCAL}" 2>/dev/null || true)"
	before="${before:-0}"

	# The file is emptied here. If tee could not open it, tee would warn and go
	# on, and the verdicts would be read from the file of an earlier run. If it
	# cannot be written, the run stops.
	: > "${READINDEX_LOCAL}" || stop "OM.readindex: ${READINDEX_LOCAL} cannot be written, and the sub-verdicts are read back out of it; a run that cannot record this arm must not report it"

	# The status of the script is read, so set -e is off here, and PIPESTATUS is
	# taken on the next line, before another command replaces it. The verdicts
	# are read from the file that tee writes.
	set +e
	(
		export NAYLAMP_READINDEX_ID="${READINDEX_ID}"
		export NAYLAMP_READINDEX_VEC="${vec}"
		export NAYLAMP_READINDEX_MANIFEST="${MANIFEST_LOCAL}"
		export NAYLAMP_READINDEX_RESTART_TRIES="${READINDEX_TRIES}"
		"${GATE_DIR}/readindex.sh"
	) 2>&1 | tee "${READINDEX_LOCAL}"
	rc="${PIPESTATUS[0]}"
	set -e

	local id v why seeded short=""
	for id in RI.pre RI.green RI.red RI.negative; do
		# grep -F because the ids have a dot. A check that did not report leaves
		# no line, and grep would then exit 1 and end the run instead of being
		# counted below.
		v="$(grep -F "verdict ${id} = " "${READINDEX_LOCAL}" | tail -1 | awk '{print $NF}' || true)"
		note "OM.readindex: sub-verdict ${id} = ${v:-absent}"
		[ "${v}" = pass ] || short="${short} ${id}(${v:-absent})"
	done

	# The write of readindex.sh has to be in the manifest, or its id would read
	# as one nobody wrote and OM.faithful would fail without saying why. It has
	# to be there once, because every id is written once, and it has to be
	# confirmed, because the value of an uncertain one is not checked.
	local after
	after="$(grep -c "^put ${READINDEX_ID} " "${MANIFEST_LOCAL}" 2>/dev/null || true)"
	after="${after:-0}"
	seeded=""
	if [ "${after}" -eq 1 ] && [ "${before}" -eq 0 ]; then
		seeded="$(grep "^put ${READINDEX_ID} " "${MANIFEST_LOCAL}" | tail -1 | awk '{print $NF}' || true)"
	fi
	note "OM.readindex: the ack oracle holds ${before} -> ${after} lines for id=${READINDEX_ID}, standing ${seeded:-absent}"

	# The cut has to be gone, and this is checked before the verdict.
	# readindex.sh heals node 1 from its exit trap with one ssh, and if that
	# fails nothing says so. With node 1 still cut off, the checks that follow
	# would fail and blame something else.
	local leftover
	leftover="$(rules_left)"
	if [ -n "${leftover}" ]; then
		fail "OM.readindex: a partition rule is still installed after the arm finished (${leftover}), so its heal did not take. Clearing it now, because everything below reads a cluster and would otherwise red on a cut nobody declared"
		teardown
	else
		note "OM.readindex: no host carries a partition rule; the cut this arm installed is gone"
	fi

	# The commit belongs to the run and not to this arm. `omnibus.sh audit`
	# does not run the phase that records it, and then this note says that
	# there is none.
	if [ -n "${GIT_SHA}" ]; then
		note "OM.readindex: this verdict lands under ${GIT_SHA}${GIT_DIRTY}, the head the provenance phase recorded"
	else
		note "OM.readindex: no head was recorded, because this subcommand did not run the provenance phase; the verdict below names no tree"
	fi

	if [ "${rc}" -eq 0 ] && [ -z "${short}" ] && [ "${seeded}" = confirmed ]; then
		pass "OM.readindex: the read-index gate ran green inside this run. On the healthy majority the read was served and a new readindex line appeared; with node 1 cut from both peers the read was withheld and NO readindex line appeared, so the round never confirmed; after the heal the read was served again. Its seed id=${READINDEX_ID} is in the ack oracle as ${seeded}, so the faithfulness check below reads it as a write this run made. Scope: this exercises the read-index MECHANISM and the gate on it, not linearizability. One client, one read at a time, no concurrent history, and the answer is checked for the datum but never against an index, so it falsifies a read answered without a confirmable quorum and cannot falsify staleness inside a read that was served. The literal claim, that the served state reflects a prefix at or beyond the read index, needs the read-index accessor and stays with the seeded simulation, where TestClusterDST_ReadIndexLinearizableLiteral closed DEFER-014 in 4.3; this arm does not carry that claim onto hardware"
	else
		if [ -n "${short}" ]; then
			why="sub-verdicts short of pass:${short}. RI.pre, RI.green and RI.negative failing is the instrument outright: office never landing on node 1, a read served on a healthy majority with no readindex line to witness it, or a healed cluster that will not serve again. Any of those and the red attests nothing, so this verdict is not a finding about the read path. RI.red is where the property lives, and it is the one that has to be READ rather than assumed, because it has failure branches of both kinds. It is a linearizability regression when the read was ANSWERED, or a readindex line was LOGGED, while the leader could reach no majority. It is the instrument when office left node 1 before the cut, or when the read exited neither 0 nor 1, which is a load or argument error and not a refusal. Its own FAIL line above says which of the four it was, and this verdict does not presume"
		elif [ "${seeded}" != confirmed ]; then
			why="every sub-verdict passed, and the ack oracle does not hold exactly one confirmed line for id=${READINDEX_ID} (${before} -> ${after} lines, standing ${seeded:-absent}) after that gate put the id on the wire. None means the hand-off of NAYLAMP_READINDEX_MANIFEST broke, and left alone OM.faithful would red on that id as a phantom and say nothing about this arm; more than one means the audit ran twice over one manifest, and the id was written once but is claimed twice. Either way the fault is here and not in the read path"
		else
			why="every sub-verdict reported pass, so the status alone is the failure: that script exits non-zero when its run did not reach a clean completion, which means it stopped somewhere after the last check registered. Read the text above this line"
		fi
		fail "OM.readindex: the read-index gate did not end all-pass (exit ${rc}); ${why}"
	fi

	# Node 1 was cut off and healed, so it gets the same time to catch up that
	# OM.partition gives its own node. A replica that is behind is not one
	# that differs.
	note "OM.readindex: letting node 1 rejoin for ${HEAL_SETTLE_S}s before the state is read"
	sleep "${HEAL_SETTLE_S}"

	end_check OM.readindex
}

# rules_left prints the pairs of nodes that still have a partition rule, and
# nothing when there is none. A host that cannot be read is named too, because
# it is not a host without rules.
rules_left() {
	local n x ar found=""
	for n in "${NODE_IDS[@]}"; do
		for x in "${NODE_IDS[@]}"; do
			[ "$x" = "$n" ] && continue
			ar=0
			ask_on "$n" "sudo iptables -C INPUT -s ${PRIV[$x]} -j DROP || sudo iptables -C OUTPUT -d ${PRIV[$x]} -j DROP" || ar=$?
			case "${ar}" in
				0) found="${found} ${n}-x-${x}" ;;
				1) ;;
				2) found="${found} ${n}-x-${x}(unreadable)" ;;
			esac
		done
	done
	printf '%s' "${found}"
}

# quiesce_and_copy stops the nodes and copies the data folder of each one. The
# tools open the storage for writing and cut a torn tail, so they never work on
# an original. The nodes have to be stopped, because running replicas are at
# different points of the log.
quiesce_and_copy() {
	sleep "${QUIESCE_SETTLE_S}"
	"${GATE_DIR}/cluster.sh" stop >/dev/null 2>&1 || true
	local n
	for n in "${NODE_IDS[@]}"; do
		run_on "$n" 'cd naylamp && rm -rf data.cold && cp -R data data.cold' || return 1
	done
	return 0
}

phase_faithful() {
	note "OM.faithful: every replica's committed log is a faithful record of the acknowledged workload"
	begin_check

	note "OM.faithful: the manifest this run wrote is"
	cat "${MANIFEST_LOCAL}" || true
	local nconf nunc
	nconf="$(grep -c ' confirmed$' "${MANIFEST_LOCAL}" || true)"
	nunc="$(grep -c ' uncertain$' "${MANIFEST_LOCAL}" || true)"
	note "OM.faithful: ${nconf} answered and ${nunc} unanswered operations; unanswered ones carry their own ids, so no id's value is both required and unpredictable"

	local n
	for n in "${NODE_IDS[@]}"; do
		copy_to "$n" "${MANIFEST_LOCAL}" "naylamp/${MANIFEST_REMOTE}" || { fail "OM.faithful: could not place the manifest on node ${n}"; end_check OM.faithful; return; }
	done

	local out
	for n in "${NODE_IDS[@]}"; do
		out="$(run_on "$n" "cd naylamp && ./bin/naylampd verify-log -dir data.cold -id ${n} -peers '$(peers_of "$n")' -dim ${DIM} -manifest '${MANIFEST_REMOTE}' ; echo exit=\$?" 2>&1)"
		printf '%s\n' "${out}"
		if printf '%s' "${out}" | grep -q 'exit=0$'; then
			pass "OM.faithful: node ${n} committed log is faithful"
		else
			fail "OM.faithful: node ${n} committed log is not faithful; an acknowledged write is missing or an id nobody emitted is present"
		fi
	done

	end_check OM.faithful
}

phase_digest() {
	note "OM.digest: the three replicas hold the same committed data"
	begin_check

	local n out d first="" same=1
	for n in "${NODE_IDS[@]}"; do
		out="$(run_on "$n" "cd naylamp && ./bin/naylampd state-hash -dir data.cold -id ${n} -peers '$(peers_of "$n")' -dim ${DIM} ; echo exit=\$?" 2>&1)"
		printf '%s\n' "${out}"
		if ! printf '%s' "${out}" | grep -q 'exit=0$'; then
			fail "OM.digest: node ${n} could not be digested"
			same=0
			continue
		fi
		# grep exits 1 when there is no match, and here that is a result: the
		# binary answered and printed no digest. Under pipefail and set -e it
		# would end the phase before the verdict is recorded.
		d="$(printf '%s' "${out}" | grep -oE 'digest=[0-9a-f]+' | tail -1 | cut -d= -f2)" || d=""
		[ -z "${first}" ] && first="${d}"
		if [ -z "${d}" ] || [ "${d}" != "${first}" ]; then
			same=0
		fi
	done

	if [ "${same}" -eq 1 ] && [ -n "${first}" ]; then
		pass "OM.digest: all three replicas report the same committed-data digest ${first}. This CATCHES a divergence that survived to the final state; it does not prove state machine safety, because a divergent value whose id a later committed write overwrote converges to the same digest"
	else
		fail "OM.digest: the replicas do not agree on the committed-data digest; a divergence survived to the end of the run"
	fi

	end_check OM.digest
}

phase_logmatch() {
	note "OM.logmatch: the replicas agree over the span of committed commands they share"
	begin_check

	rm -rf "${COLD_LOCAL}"
	mkdir -p "${COLD_LOCAL}"
	local n
	for n in 2 3; do
		copy_from "$n" "naylamp/data.cold" "${COLD_LOCAL}/c${n}" || { fail "OM.logmatch: could not pull the cold copy of node ${n}"; end_check OM.logmatch; return; }
		copy_dir_to 1 "${COLD_LOCAL}/c${n}" "naylamp/data.cold.${n}" || { fail "OM.logmatch: could not place the cold copy of node ${n} on host 1"; end_check OM.logmatch; return; }
	done

	local out
	out="$(run_on 1 "cd naylamp && ./bin/naylampd compare-logs -replica 1=data.cold -replica 2=data.cold.2 -replica 3=data.cold.3 -peers '$(peers_of 1)' -dim ${DIM} ; echo exit=\$?" 2>&1)"
	printf '%s\n' "${out}"
	if printf '%s' "${out}" | grep -q 'exit=0$'; then
		pass "OM.logmatch: every replica carries the same command at every position of the shared prefix. Scope: this compares the decoded client command stream, not the raft log, so it falsifies a disagreement in what the replicas will apply and cannot falsify log matching in the formal sense"
	else
		fail "OM.logmatch: two replicas disagree inside the span they share, which lag does not explain"
	fi

	# The copy of node 1 is kept too, so that the three inputs of the check
	# above are on this machine. The next phase wipes the hosts. A copy that
	# fails is only noted, because it does not change the verdict, and the `if`
	# keeps set -e from ending the run over it.
	if copy_from 1 "naylamp/data.cold" "${COLD_LOCAL}/c1"; then
		note "OM.logmatch: the cold copy of node 1 is archived beside 2 and 3, so all three inputs to the verdict above leave the hosts"
	else
		note "OM.logmatch: the cold copy of node 1 could not be pulled for the archive. The verdict above stands; it was computed in place on host 1. But the evidence keeps only nodes 2 and 3, and the third input dies with the next wipe"
	fi

	end_check OM.logmatch
}

phase_election() {
	note "OM.election: at most one leader per term, read from the terms the three hosts logged"
	begin_check

	rm -rf "${LOGS_LOCAL}"
	mkdir -p "${LOGS_LOCAL}"
	local n
	for n in "${NODE_IDS[@]}"; do
		# The log has to arrive whole. read_on accepts it only if the read
		# ended, so a node that did not answer is not taken for one that never
		# led, and a log that was cut is not taken for a complete one.
		if ! read_on "$n" 0 'cat naylamp/logs/node.log' > "${LOGS_LOCAL}/node${n}.txt"; then
			fail "OM.election: node ${n} log could not be read whole; a partial or missing log cannot defend a no-duplicate-term verdict"
			end_check OM.election
			return
		fi
	done

	# One line for each term in which a node was the leader. The log of a node
	# is appended to across restarts, so every leader of the run is in it.
	local claims dup
	claims="${LOGS_LOCAL}/claims.txt"
	: > "${claims}"
	for n in "${NODE_IDS[@]}"; do
		# A node that never led has no such line, and grep exits 1. That is not
		# an error, so the status is dropped.
		grep -h 'role=leader' "${LOGS_LOCAL}/node${n}.txt" 2>/dev/null \
			| grep -oE 'term=[0-9]+' | cut -d= -f2 | sort -u \
			| while read -r t; do printf '%s %s\n' "${t}" "${n}" >> "${claims}"; done || true
	done

	if [ ! -s "${claims}" ]; then
		fail "OM.election: no node ever logged taking office with a term; the check has nothing to read and cannot attest anything"
		end_check OM.election
		return
	fi

	note "OM.election: office claims as term/node pairs"
	# awk and not sed: a sed that replaces the first space would hit the one of
	# the "gate: " prefix.
	sort -n "${claims}" | awk '{printf "gate:   term=%s node=%s\n", $1, $2}'

	dup="$(cut -d' ' -f1 "${claims}" | sort | uniq -d || true)"
	if [ -z "${dup}" ]; then
		pass "OM.election: $(wc -l < "${claims}" | tr -d ' ') office claims and no term was claimed by two nodes. Scope: this is a MONITOR, not a proof; it catches the violations the logs happened to record, and a leader that died before its ticker emitted a line leaves none"
	else
		local t
		for t in ${dup}; do
			fail "OM.election: term ${t} was claimed by more than one node: $(grep "^${t} " "${claims}" | cut -d' ' -f2 | tr '\n' ' ')"
		done
	fi

	end_check OM.election
}

# ---- F4: the benchmark ----

phase_bench() {
	note "OM.bench: real-infrastructure benchmark on a wiped cluster (items 4.5.4 and 4.5.7)"
	begin_check

	"${GATE_DIR}/cluster.sh" stop >/dev/null 2>&1 || true
	wipe_hosts
	"${GATE_DIR}/cluster.sh" start >/dev/null 2>&1 || true
	if ! wait_for_leader; then
		fail "OM.bench: no leader on the benchmark cluster"
		end_check OM.bench
		return
	fi

	local samples="${OUT_DIR}/omnibus-timing.txt"
	: > "${samples}"
	local i out bid
	i=0
	while [ "${i}" -lt "${BENCH_SAMPLES}" ]; do
		i=$((i + 1))
		bid=$((1000 + i))
		# The outcome of the operation is in its text. With set -e an ssh that
		# failed would end the run here, after the write may have reached the
		# cluster and before the line below records it.
		out="$(client_op -op put -id "${bid}" -vec "$(vec_for "${bid}")" -deadline "${OP_DEADLINE}" -timing || true)"
		# These ids are sent, so they are recorded (R1), as uncertain because
		# the benchmark gives no verdict on them. If a wipe failed they would be
		# in the log of a later run.
		echo "put ${bid} $(vec_for "${bid}") uncertain" >> "${MANIFEST_LOCAL}"
		printf '%s\n' "${out}" | grep '^timing ' >> "${samples}" || true
	done

	local n_ok
	n_ok="$(grep -c 'status=ok' "${samples}" || true)"
	if [ "${n_ok}" -lt 1 ]; then
		fail "OM.bench: no timed write-ack sample completed; there is nothing to report"
		end_check OM.bench
		return
	fi

	note "OM.bench: raw samples"
	cat "${samples}"

	# Only the operations answered at the first attempt measure the write. One
	# that was sent again also measures how long the client waited, so the two
	# groups are reported apart.
	local first_us all_us n_first
	first_us="$(awk '/status=ok/ && /attempts=1/ {gsub(/elapsed_us=/,"",$4); s+=$4; c++} END{if(c>0) printf "%d", s/c}' "${samples}" || true)"
	n_first="$(grep -c 'attempts=1' "${samples}" || true)"
	all_us="$(awk '/status=ok/ {gsub(/elapsed_us=/,"",$4); s+=$4; c++} END{if(c>0) printf "%d", s/c}' "${samples}" || true)"

	note ""
	note "OM.bench: real infrastructure against the simulated numbers of Subphase 3.5"
	note "  quantity                  simulated (3.5)        real (this run)         comparable"
	note "  write-ack, 3 replicas     about 41ms             ${first_us:-none} us mean over ${n_first:-0} first-attempt samples   YES, both are wall clock on the same operation"
	note "  write-ack, all samples    not measured           ${all_us:-none} us mean over ${n_ok} samples                  NO, includes re-emission windows that belong to the client's targeting"
	note "  failover                  14.64 rounds           measured in seconds by this gate                              NO, and it is not converted; a round is one tick for every participant inside the simulator only"
	note "  scatter-gather vs K       K1 about 62us          OUT OF SCOPE                                                  NO, the harness fixes three nodes and one shard, and the simulated baseline does not separate K1 from K2"
	note ""

	if [ -n "${first_us}" ]; then
		pass "OM.bench: the real-infrastructure table exists with ${n_first} first-attempt write-ack samples, and it declares which rows are commensurable with 3.5 and which are not"
	else
		fail "OM.bench: no first-attempt sample completed, so the one commensurable row cannot be filled"
	fi

	end_check OM.bench
}

# ---- F5: hygiene ----

phase_hygiene() {
	note "OM.hygiene: nothing left behind on the hosts"
	begin_check

	local n x ar left=0
	for n in "${NODE_IDS[@]}"; do
		for x in "${NODE_IDS[@]}"; do
			[ "$x" = "$n" ] && continue
			# A host that does not answer is not a host without the rule.
			ar=0
			ask_on "$n" "sudo iptables -C INPUT -s ${PRIV[$x]} -j DROP" || ar=$?
			case "${ar}" in
				0)
					fail "OM.hygiene: node ${n} still drops input from node ${x}"
					left=1
					;;
				1) ;;
				2)
					fail "OM.hygiene: node ${n} could not be read on the input probe for node ${x}; an unreadable host is not a clean one"
					left=1
					;;
			esac
			ar=0
			ask_on "$n" "sudo iptables -C OUTPUT -d ${PRIV[$x]} -j DROP" || ar=$?
			case "${ar}" in
				0)
					fail "OM.hygiene: node ${n} still drops output to node ${x}"
					left=1
					;;
				1) ;;
				2)
					fail "OM.hygiene: node ${n} could not be read on the output probe for node ${x}; an unreadable host is not a clean one"
					left=1
					;;
			esac
		done
	done

	record_binary_digests
	if [ "${SAME_BINARY}" -ne 1 ]; then
		fail "OM.hygiene: the three hosts no longer carry the same naylampd"
	fi

	if [ "${left}" -eq 0 ] && [ "${SAME_BINARY}" -eq 1 ]; then
		pass "OM.hygiene: no partition rule remains on any host and all three still run the same naylampd (sha256 ${FIRST_DIGEST})"
	fi

	end_check OM.hygiene
}

# ---- main ----
#
# There is no default subcommand. This gate wipes the data of three machines, so
# a call without arguments prints the usage and exits 2.
usage() {
	cat >&2 <<'USAGE'
usage: omnibus.sh <all|pre|provenance|operability|audit|bench|hygiene>

  all           every phase below, in the order they are listed
  pre           off-cloud only: govulncheck and the sealed cluster DST.
                The one subcommand that needs no hosts at all
  provenance    build, deploy, homogeneous sha256, and the commit anchor
  operability   WIPES, then serves, kills a leader, and partitions one.
                The three arms share one cluster state on purpose
  audit         the linearizable read on the live cluster, then the Arc 4.8
                invariant audit over the state operability left
  bench         WIPES, then the real-infrastructure benchmark
  hygiene       no rule left behind, one binary on all three

THE SUBCOMMANDS ARE NOT INDEPENDENT. The order in "all" is the only order in
which they all mean something:

  audit READS THE STATE operability LEFT. Run on a freshly wiped cluster it
  attests nothing, because the acks oracle is the record of the client
  operations operability itself issued. It refuses to run without that
  manifest rather than produce an empty green.

  audit ALSO NEEDS THAT CLUSTER STILL RUNNING. Its first arm is a linearizable
  read, which no stopped cluster can answer, and it is that arm which stops the
  cluster for the four that follow. operability leaves the nodes up, so an
  audit that follows it finds what it needs; an audit run after a hand
  cluster.sh stop reds on its own precondition instead, saying there is no
  leader to read from.

  bench WIPES BEFORE IT RUNS. Running it before audit destroys exactly what
  audit needs. Two of the three orderings are caught: audit refuses a manifest
  with no acknowledged write, and an operability-then-bench-then-audit run reds
  in verify-log on the confirmed ids the wipe removed. Stated here because the
  ordering is still the operator's to get right.

  operability WIPES BEFORE IT RUNS, so it discards whatever a previous phase
  left. It is the intended start of a fresh run and the wrong thing to re-run
  in the middle of one.
USAGE
}

cmd="${1:-}"

# The name is checked here, before anything is printed. The dispatch below has
# its own list, and a name that is in one and not in the other exits 2.
case "${cmd}" in
	pre|provenance|operability|audit|bench|hygiene|all) ;;
	*) usage; exit 2 ;;
esac
RUN_STARTED=1

echo "=== NAYLAMP PHASE 4 OMNIBUS GATE, with the Arc 4.8 invariant audit, $(date -u) ==="
echo "subcommand: ${cmd}"
echo "hosts (pub): ${NAYLAMP_GATE_HOSTS}"
echo "hosts (priv): ${NAYLAMP_GATE_PRIVATE}"
echo "budgets: tick=${TICK_MS}ms window=${ELECTION_TICKS}t/${WINDOW_MS}ms elect=${ELECT_TIMEOUT_S}s failover=${FAILOVER_S}s heal=${HEAL_SETTLE_S}s client-deadline=${OP_DEADLINE} bench-samples=${BENCH_SAMPLES} reach=${REACH_TIMEOUT_S}s"
echo "grading: Subphase 4.5 grades Phase 4 on operability; Arc 4.8 grades Phase 3 on the invariants this same state admits"
echo "not claimed: leader completeness and state machine safety are properties of the execution, and a restart replay rebuilds the corrected state, so no hardware gate falsifies them; they remain the seeded simulation's"

# Whether the hosts answer is asked before anything that takes time. The
# teardown goes after F0. pre touches no host.
if [ "${cmd}" != pre ]; then
	require_hosts_reachable
fi

# require_operability_state refuses an audit that has nothing to audit.
# operability writes the manifest and the audit reads it, so without it either
# operability did not run or it ran in another folder.
require_operability_state() {
	# It looks for a confirmed line and not only for a file. The benchmark adds
	# its ids as uncertain, so after a bench alone the file exists and the audit
	# would pass over a cluster that was just wiped.
	grep -q " confirmed$" "${MANIFEST_LOCAL}" 2>/dev/null || stop "audit: ${MANIFEST_LOCAL} holds no acknowledged write, so the operability phase did not run in this working directory. The audit reads the state operability leaves and the acks it recorded; over a wiped cluster it would attest nothing. Run 'omnibus.sh all', or run operability first."
}

run_audit() {
	require_operability_state
	# The read goes first. What follows reads copies, and taking them stops
	# the cluster.
	phase_readindex
	quiesce_and_copy || stop "the cluster could not be quiesced and copied; the rest of the invariant audit reads cold copies only"
	phase_faithful
	phase_digest
	phase_logmatch
	phase_election
}

case "${cmd}" in
	pre)
		EXPECTED="OM.pre"
		phase_pre
		;;
	provenance)
		EXPECTED="OM.provenance"
		teardown
		phase_provenance
		;;
	operability)
		EXPECTED="OM.serve OM.kill OM.partition"
		teardown
		phase_serve
		phase_kill
		phase_partition
		;;
	audit)
		EXPECTED="OM.readindex OM.faithful OM.digest OM.logmatch OM.election"
		teardown
		run_audit
		;;
	bench)
		EXPECTED="OM.bench"
		teardown
		phase_bench
		;;
	hygiene)
		EXPECTED="OM.hygiene"
		phase_hygiene
		;;
	all)
		EXPECTED="OM.pre OM.provenance OM.serve OM.kill OM.partition OM.readindex OM.faithful OM.digest OM.logmatch OM.election OM.bench OM.hygiene"
		phase_pre
		teardown
		phase_provenance
		phase_serve
		phase_kill
		phase_partition
		run_audit
		phase_bench
		phase_hygiene
		;;
	*)
		usage
		exit 2
		;;
esac

COMPLETED=1
echo "=== OMNIBUS GATE COMPLETE (${cmd}) $(date -u) ==="
