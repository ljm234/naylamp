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
#   F2  wipe, and then three arms: serve, kill the leader, cut the leader off
#       for a minute and have it back. There is no wipe between them, because
#       what is checked is that the same data survives each failure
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
# whether they answer. To clear the rules of a cut takes six more, and is never
# done before F0.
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
#       them apart, and every id is written once, but for one of the benchmark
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
#   failover         FAILOVER_S leaves room for an election and five operations
#
# Leader Completeness and State Machine Safety are about every state the
# replicas went through, and not about the last one. A restart rebuilds
# the state from the log, so this gate cannot check them. The seeded
# simulation does.
set -euo pipefail
export LC_ALL=C

GATE_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=common.sh
source "${GATE_DIR}/common.sh"
# shellcheck source=verdicts.sh
source "${GATE_DIR}/verdicts.sh"
# shellcheck source=cluster-common.sh
source "${GATE_DIR}/cluster-common.sh"

REPO_DIR="$(cd "${GATE_DIR}/.." && pwd)"

# ---- times, from the constants above ----
TICK_MS=10
ELECTION_TICKS=10
WINDOW_MS=$(( ELECTION_TICKS * TICK_MS ))
POLL_S=1
OP_DEADLINE=8s              # above the 4.5s the client spends on its own retries
FAILOVER_S=25               # an election and five operations of the client
HEAL_SETTLE_S=15            # time for a node that was away to rejoin as a follower
PARTITION_S=60              # how long the leader stays cut off
BACK_DEADLINE=5s            # for the first write after it; a dial gives up after 2s
QUIESCE_SETTLE_S=5          # let the last commits land before stopping
REACH_TIMEOUT_S=5           # per-host liveness probe, short on purpose: see below
BENCH_SAMPLES=20            # clients that make one write each, for the table of times
BENCH_STAYS=200             # writes of the client that makes many
DIM=3
# How many restarts the read arm may use to land the leader on node 1. Node 1
# wins about one election in three, so the 8 that readindex.sh uses by default
# would give up in about one run out of 25, and here that would throw away the
# phases before it. With 12 it is less than one in a hundred.
READINDEX_TRIES=12

# ---- the ids of the workload, in ranges that do not overlap (R2) ----
# Each id is written once in the whole run, but for the one that a client of the
# benchmark writes many times. BASE ids are written on a healthy cluster and have
# to be answered. KILL and PART ids are written during a failure, and may or may
# not be.
#
# readindex.sh writes one id too, in the same log that the audit reads. It is
# given here, so that one table holds every id.
BASE_IDS=(7 8 9)
KILL_IDS=(21 22)
PART_IDS=(31 32)
BACK_ID=33                  # written as soon as the cut heals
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
# The ids of the benchmark, from 1000 on, all get 0.5,0.5,0.5. Nothing searches for
# them; they are only written and timed.
vec_for() {
	case "$1" in
		7)  printf '1,0,0' ;;
		8)  printf '0,1,0' ;;
		9)  printf '0,0,1' ;;
		21) printf '1,1,0' ;;
		22) printf '1,0,1' ;;
		31) printf '0,1,1' ;;
		32) printf '1,1,1' ;;
		33) printf '3,2,1' ;;
		41) printf '1,2,3' ;;
		*)  printf '0.5,0.5,0.5' ;;
	esac
}

# What a run writes here goes in a folder of its own, gate/out/omnibus-<run id>.
# `all` and `operability` make one. `audit` and `bench` use the last one, whose
# name is in gate/out/omnibus-current. The other parts write nothing.
RUN_ID="$(date -u '+%Y%m%dT%H%M%SZ')-$$"
CURRENT="${OUT_DIR}/omnibus-current"
RUN_DIR=""
MANIFEST_REMOTE="gate-omnibus-manifest.txt"
choose_folder() {
	case "$1" in
		pre|provenance|hygiene) return 0 ;;
		audit|bench) RUN_DIR="$(cat "${CURRENT}" 2>/dev/null || true)" ;;
	esac
	if [ -z "${RUN_DIR}" ]; then
		RUN_DIR="omnibus-${RUN_ID}"
		mkdir -p "${OUT_DIR}/${RUN_DIR}"
		printf '%s\n' "${RUN_DIR}" > "${CURRENT}"
	fi
	RUN_DIR="${OUT_DIR}/${RUN_DIR}"
	MANIFEST_LOCAL="${RUN_DIR}/manifest.txt"
	COLD_LOCAL="${RUN_DIR}/cold"
	LOGS_LOCAL="${RUN_DIR}/logs"
	READINDEX_LOCAL="${RUN_DIR}/readindex.txt"
	TIMING_LOCAL="${RUN_DIR}/timing.txt"
	STAYS_LOCAL="${RUN_DIR}/timing-stays.txt"
	ALONE_LOCAL="${RUN_DIR}/one-process.txt"
}
# Set once every host has answered. The exit trap reads it, so that a run that
# stopped because the hosts do not answer does not wait for twelve more
# connections.
HOSTS_REACHABLE=0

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

# require_hosts_reachable asks whether the three hosts answer, before anything
# that takes time. It runs its own ssh, with a short timeout and with BatchMode,
# so that a host that asks for a password fails at once.
require_hosts_reachable() {
	local n unreachable=""
	for n in "${NODE_IDS[@]}"; do
		# The options of this probe go first, because ssh keeps the first value
		# it gets for each one. The shared ones come after, and ssh takes from
		# them everything else.
		if ssh -n -o BatchMode=yes -o ConnectTimeout="${REACH_TIMEOUT_S}" "${SSH_OPTS[@]}" \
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

# seal_run writes SEALED in the folder of a whole run: what ran, when, over which
# commit and hosts, each verdict, and the sha256 of every file. `make clean` keeps
# a folder that has it. A run that failed is sealed too.
seal_run() {
	[ "${cmd:-}" = all ] && [ -n "${RUN_DIR}" ] || return 0
	{
		echo "Artifact of gate/omnibus.sh all, sealed by the script."
		echo
		echo "started:   ${RUN_ID%-*}"
		echo "sealed:    $(date -u '+%Y%m%dT%H%M%SZ')"
		echo "binary:    naylampd with sha256 ${FIRST_DIGEST:-not known}"
		echo "console:   ${NAYLAMP_GATE_CONSOLE:-not named}"
		echo "expected:  ${EXPECTED:-nothing, because it ended before its first check}"
		echo "verdicts: ${VERDICTS% }"
		echo "whole:     $([ "${COMPLETED}" -eq 1 ] && echo yes || echo 'no, it ended before its last check')"
		echo
		echo "run.txt has the commit and the three hosts. The files, by their sha256:"
		( cd "${RUN_DIR}" && find . -type f ! -name 'SEALED*' -exec shasum -a 256 {} + | LC_ALL=C sort -k 2 )
		echo
		echo "make clean keeps a folder that has this file. Remove it by hand when nothing"
		echo "cites the run any more."
	} > "${RUN_DIR}/SEALED.new" && mv -f "${RUN_DIR}/SEALED.new" "${RUN_DIR}/SEALED" \
		&& echo "gate: sealed in ${RUN_DIR}"
}

cleanup() {
	local rc=$?
	trap '' INT TERM   # a second signal would leave the hosts half cleaned
	set +e
	# The hosts are cleaned only if they answered. Otherwise a run that stopped
	# because they do not answer would wait for every connection again.
	if [ "${HOSTS_REACHABLE}" -eq 1 ]; then
		clear_cuts
	elif [ "${RUN_STARTED}" -eq 1 ]; then
		# A run that began says so. A wrong subcommand has nothing to clean.
		echo "gate: the hosts are not cleaned; none was ever confirmed reachable, so there is nothing to clean and nothing to wait for" >&2
	fi
	if ! emit_final_verdict; then
		[ "${rc}" -eq 0 ] && rc=1
	fi
	seal_run || { echo "gate: the folder of this run could not be sealed" >&2; rc=1; }
	[ "${RUN_STARTED}" -eq 0 ] || say_end
	exit "${rc}"
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

# ---- what is read from the hosts ----

# all_leaders prints two lines: the nodes that say they are the leader, and the
# ones that could not be read. It returns 2 when there are any of those.
# find_leader stops at the first leader and would not see a second one. A node
# that cannot be read is named and not taken for dead, because it could be that
# second leader.
all_leaders() {
	local n ar log role leads="" unreadable=""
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
			[ "${role}" = leader ] && leads="${leads} ${n}"
		else
			unreadable="${unreadable} ${n}(log)"
		fi
	done
	printf '%s\n%s\n' "${leads# }" "${unreadable# }"
	if [ -n "${unreadable}" ]; then
		return 2
	fi
	return 0
}

# Whether a node is running is alive_on, from common.sh.

# wait_for_other <node id>: waits until one of the other nodes leads, FAILOVER_S
# seconds at most. OTHER is that node, or nothing, and WAITED the seconds.
wait_for_other() {
	WAITED=0
	until OTHER="$(other_leader "$1")" || [ "${WAITED}" -ge "${FAILOVER_S}" ]; do
		sleep "${POLL_S}"
		WAITED=$((WAITED + POLL_S))
	done
}

# ---- client wrappers ---------------------------------------------------------

# manifest_put <id> <vector> [deadline] writes an id and records it (rule R1):
# confirmed if the write was answered, uncertain if it was not. The line is always
# added.
manifest_put() {
	local id="$1" vec="$2" out
	# The outcome of the operation is in its text, and a non-zero status here
	# means that ssh failed. The line below has to be reached in that case too.
	out="$(client_op -op put -id "${id}" -vec "${vec}" -deadline "${3:-${OP_DEADLINE}}" || true)"
	printf '%s\n' "${out}"
	if served "${out}"; then
		echo "put ${id} ${vec} confirmed" >> "${MANIFEST_LOCAL}"
		return 0
	fi
	echo "put ${id} ${vec} uncertain" >> "${MANIFEST_LOCAL}"
	return 1
}

# search_ok <id>: whether a search for its vector is served and finds it.
search_ok() {
	local want="$1" out
	out="$(client_op -op search -vec "$(vec_for "${want}")" -k 3 -deadline "${OP_DEADLINE}")"
	printf '%s\n' "${out}"
	served "${out}" && found "${want}" "${out}"
}

# ---- starting and moving the cluster ----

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
	note "OM.pre: checks made here, before any host is used"
	begin_check

	# These variables can change the size of the sweep, so the run refuses
	# them. NAYLAMP_CLUSTER_SEEDS sets the number of seeds, and `go test`
	# without -v prints only ok, so a sweep of forty would look like one of
	# five hundred. GOFLAGS can hold -short, which has the same effect, and
	# `go env -w` can keep it outside the environment.
	# TestClusterDST_Seeded refuses NAYLAMP_CLUSTER_SEED by itself; here the
	# cause is named in one line.
	local var goflags
	for var in NAYLAMP_CLUSTER_SEED NAYLAMP_CLUSTER_SEEDS; do
		if [ -n "${!var:-}" ]; then
			stop "OM.pre: ${var} is set to ${!var}, and it can change the size of the sweep. Unset it and run this again"
		fi
	done
	goflags="$(go env GOFLAGS)" || stop "OM.pre: go does not run"
	[ -z "${goflags}" ] || stop "OM.pre: GOFLAGS is ${goflags}, and it can change the size of the sweep. Take it out of the environment and of go env, and run this again"

	# The number of seeds goes into the output, read from the source of the
	# test, so that both say the same. The search stays inside
	# TestClusterDST_Seeded: the flag of awk is cleared at every func line. If
	# that assignment is not found the result is empty and the run fails.
	local seedsrc seedbudget
	seedsrc="${REPO_DIR}/engine/naylamp/cluster_dst_test.go"
	seedbudget="$(awk '/^func /{f=0} /^func TestClusterDST_Seeded\(/{f=1} f && /^[[:space:]]*seeds := [0-9]+$/{print $3; exit}' "${seedsrc}" 2>/dev/null || true)"
	if [ -n "${seedbudget}" ]; then
		note "OM.pre: the sweep is ${seedbudget} seeds, which is what TestClusterDST_Seeded in engine/naylamp/cluster_dst_test.go runs without -short"
	else
		fail "OM.pre: the number of seeds could not be read from TestClusterDST_Seeded in engine/naylamp/cluster_dst_test.go"
	fi

	note "OM.pre: govulncheck over the whole engine"
	if ( cd "${REPO_DIR}/engine" && go run golang.org/x/vuln/cmd/govulncheck@latest ./... ); then
		pass "OM.pre: govulncheck is clean over the engine"
	else
		fail "OM.pre: govulncheck found a vulnerability or could not look for one; what it said is above"
	fi

	note "OM.pre: the simulation of the whole cluster"
	if ( cd "${REPO_DIR}/engine" && go test ./naylamp/ -run '^TestClusterDST_Seeded$' -count=1 -timeout 60m ); then
		pass "OM.pre: the simulation of the whole cluster passes"
	else
		fail "OM.pre: the simulation of the whole cluster fails"
	fi

	end_check OM.pre
	[ "$(verdict_of OM.pre)" = pass ] || stop "OM.pre failed, and nothing else runs without it"
}

# ---- F1: which build, and from which commit ----

phase_provenance() {
	note "OM.provenance: build, deploy, the same binary on the three hosts, and the commit it comes from"
	begin_check

	# A run that ended leaves the nodes up. They are stopped, so that none goes
	# on with the binary it had. In a whole run the next phase starts them
	# again. After `omnibus.sh provenance` alone they stay down.
	"${GATE_DIR}/cluster.sh" stop >/dev/null 2>&1 || true
	note "OM.provenance: the nodes are stopped, so that none goes on with the binary it had"

	if git -C "${REPO_DIR}" rev-parse -q --verify HEAD >/dev/null 2>&1; then
		pass "OM.provenance: the tree is commit $(tree_commit)"
	else
		fail "OM.provenance: the commit of the tree could not be read"
	fi

	"${GATE_DIR}/build.sh" || stop "OM.provenance: build.sh failed; cannot run the gate"
	"${GATE_DIR}/deploy.sh" || stop "OM.provenance: deploy.sh failed; cannot run the gate"

	record_binary_digests
	if [ "${SAME_BINARY}" -eq 1 ] && [ -n "${FIRST_DIGEST}" ]; then
		pass "OM.provenance: all three hosts carry the same naylampd (sha256 ${FIRST_DIGEST})"
	else
		fail "OM.provenance: the three hosts do not have the same naylampd, or one of them could not be read; the notes above say which"
	fi

	end_check OM.provenance
	[ "$(verdict_of OM.provenance)" = pass ] || stop "OM.provenance failed, and nothing else runs without it"
}

# ---- F2: failures, on one state, with no wipe between them ----

phase_serve() {
	note "OM.serve: a wiped three-host cluster forms quorum and serves the public API"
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
	if ! move_leader_to 2 3; then
		stop "OM.serve: the leader was not on node 2 or 3 after ${RESTART_TRIES} tries. The client runs on node 1, so that one cannot be cut off; move the leader by hand and run this again"
	fi
	note "OM.serve: leader is node $(leader_name)"

	local id ok=1
	for id in "${BASE_IDS[@]}"; do
		manifest_put "${id}" "$(vec_for "${id}")" || ok=0
	done
	if [ "${ok}" -ne 1 ]; then
		fail "OM.serve: a write to a healthy cluster was not answered"
	fi
	if search_ok "${SURVIVOR_ID}"; then
		pass "OM.serve: the cluster formed quorum across three hosts and the public API served a read of id=${SURVIVOR_ID}"
	else
		fail "OM.serve: the public API did not return id=${SURVIVOR_ID} on a healthy cluster"
	fi

	end_check OM.serve
}

phase_kill() {
	note "OM.kill: kill -9 the leader; a survivor takes office and the API serves the same data"
	begin_check

	# The lead can move between the look that finds the leader and the kill, and a
	# leader among the others says nothing then. So it is done again.
	local L rl rlrc=0 role="" try again=1
	for ((try = 1; try <= CUT_TRIES && again == 1; try++)); do
		again=0
		L="$(find_leader || true)"
		if [ -z "${L}" ]; then
			fail "OM.kill: no leader was found to kill"
			end_check OM.kill
			return
		fi
		note "OM.kill: leader before the kill is node ${L}"
		if ! kill_node "${L}"; then
			: # it has said why
		elif led_until_now "${L}"; then
			after_kill "${L}"
		else
			again=1
			show_roles
			note "OM.kill: the lead moved before the kill, so try ${try} of ${CUT_TRIES} says nothing"
		fi

		# Whatever came of it, what comes after this needs the three nodes.
		note "OM.kill: reintegrating node ${L}"
		"${GATE_DIR}/cluster.sh" start-node "${L}" >/dev/null 2>&1 || true
		sleep "${HEAL_SETTLE_S}"
	done
	[ "${again}" -eq 0 ] || fail "OM.kill: in each of ${CUT_TRIES} tries the node that was killed had lost the lead before"
	# If node L cannot be read, the note says so. "It rejoined as a follower"
	# would be a false line in the record of a run that passed.
	rl="$(leader_role "${L}")" || rlrc=$?
	role="$(printf '%s' "${rl}" | grep -oE 'role=(follower|candidate|leader)' | tail -1 | cut -d= -f2 || true)"
	if [ "${rlrc}" -ne 0 ]; then
		note "OM.kill: node ${L} could not be read after the restart, so it is not known whether it rejoined"
	elif [ "${role}" = leader ]; then
		note "OM.kill: node ${L} came back and is the leader again, which is allowed"
	else
		note "OM.kill: node ${L} rejoined as ${role:-no role line yet}"
	fi

	end_check OM.kill
}

# kill_node <node id>: kills it, and returns 1 when it is not seen to end.
kill_node() {
	local L="$1" alive_rc=0
	run_on "${L}" 'kill -9 "$(cat naylamp/naylampd.pid)" 2>/dev/null; echo killed' || true
	alive_on "${L}" || alive_rc=$?
	case "${alive_rc}" in
		0) fail "OM.kill: node ${L} is still running after the kill"; return 1 ;;
		2) fail "OM.kill: node ${L} could not be read after the kill, so it is not known whether it died"; return 1 ;;
	esac
}

# after_kill <node id>: what OM.kill asks for when the leader has ended.
after_kill() {
	local L="$1" id
	wait_for_other "${L}"
	if [ -z "${OTHER}" ]; then
		fail "OM.kill: no survivor took office within ${FAILOVER_S}s of the leader being killed"
		return
	fi
	note "OM.kill: node ${OTHER} took office ${WAITED}s after the kill"

	# These ids may or may not be answered while the cluster recovers, so they
	# have a range of their own.
	for id in "${KILL_IDS[@]}"; do
		manifest_put "${id}" "$(vec_for "${id}")" || note "OM.kill: id=${id} was not answered during the failover; recorded as uncertain"
	done

	if search_ok "${SURVIVOR_ID}"; then
		pass "OM.kill: node ${OTHER} took office after the leader was killed and the API still served id=${SURVIVOR_ID}, which was written before"
	else
		fail "OM.kill: the API did not serve id=${SURVIVOR_ID} after the failover, and it was acknowledged before the kill"
	fi
}

phase_partition() {
	note "OM.partition: the leader is cut off with firewall rules, another node takes its place, and the cut heals"
	begin_check

	# Node 1 cannot be cut off, because the client runs there.
	local L cut
	if ! cut_leader 2 3; then
		fail "OM.partition: neither node 2 nor node 3 was cut off while it led, in ${CUT_TRIES} tries"
		clear_cuts
		end_check OM.partition
		return
	fi
	L="${CUT}"
	cut="${SECONDS}"
	note "OM.partition: the leader, node ${L}, is cut off"

	wait_for_other "${L}"
	if [ -z "${OTHER}" ]; then
		fail "OM.partition: the majority elected no leader within ${FAILOVER_S}s while node ${L} was isolated"
	else
		note "OM.partition: the majority elected node ${OTHER} while node ${L} stayed isolated"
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

	# TCP waits twice as long each time before it sends again. So after a cut of
	# some seconds every link is soon of use, and only a long one shows a link
	# that is still waiting when the network is back.
	while [ $((SECONDS - cut)) -lt "${PARTITION_S}" ]; do sleep "${POLL_S}"; done
	# The lead can have moved between the other two since then.
	wait_for_other "${L}"
	"${GATE_DIR}/partition.sh" heal "${L}" || fail "OM.partition: the partition rules did not clear"
	if [ -n "${OTHER}" ]; then
		check_back "${L}" "${OTHER}"
	else
		fail "OM.partition: neither of the other two led when the cut healed, so whether node ${L} counts for the majority again was not seen"
	fi

	# The cluster has settled when exactly one node says it is the leader. None
	# means that it did not, and two that the healed node did not accept that it
	# lost the lead. A host that stopped for a moment can still say it while
	# another one leads already, so two are counted again.
	local lead said rc
	for _ in 1 2; do
		sleep "${HEAL_SETTLE_S}"
		rc=0
		said="$(all_leaders)" || rc=$?
		lead="$(printf '%s\n' "${said}" | sed -n '1p')"
		[[ ${rc} -eq 0 && ${lead} == *" "* ]] || break
	done
	if [ "${rc}" -eq 2 ]; then
		fail "OM.partition: the leaders could not be counted; unreadable: $(printf '%s\n' "${said}" | sed -n '2p')"
	elif [ -z "${lead}" ]; then
		fail "OM.partition: no node reports the leader role after the heal; the cluster did not reconverge"
	elif [[ ${lead} == *" "* ]]; then
		fail "OM.partition: nodes ${lead// / and } report the leader role after the heal; the healed node did not accept that it lost the term"
	elif [ "${CHECK_FAILED}" -eq 0 ]; then
		pass "OM.partition: another node took office while the rules were in place, the one that was cut off counts for the majority again, and only node ${lead} reports the leader role"
	fi

	end_check OM.partition
}

# check_back <node that was cut off> <leader>: whether that node counts for the
# majority again as soon as the cut heals. The third one is killed, so no write
# is acknowledged without it. To be a follower in its own log is not enough,
# because it can hear the leader while its answers do not arrive.
check_back() {
	local back="$1" leader="$2" third="" n rc=0 began="${SECONDS}"
	for n in "${NODE_IDS[@]}"; do
		[ "$n" = "${back}" ] || [ "$n" = "${leader}" ] || third="$n"
	done
	run_on "${third}" 'kill -9 "$(cat naylamp/naylampd.pid)" 2>/dev/null; echo killed' || true
	alive_on "${third}" || rc=$?
	if [ "${rc}" -ne 1 ]; then
		fail "OM.partition: node ${third} did not end, or could not be read, so a write does not say whether node ${back} counts again"
	elif manifest_put "${BACK_ID}" "$(vec_for "${BACK_ID}")" "${BACK_DEADLINE}"; then
		note "OM.partition: with node ${third} killed, node ${leader} and node ${back} acknowledged a write $((SECONDS - began))s after the cut healed"
	else
		fail "OM.partition: with node ${third} killed, no write was acknowledged in the $((SECONDS - began))s after the cut healed, so node ${back} does not count for the majority yet"
	fi
	"${GATE_DIR}/cluster.sh" start-node "${third}" >/dev/null 2>&1 || true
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
	note "OM.readindex: gate/readindex.sh gets id=${READINDEX_ID} vec=${vec}, the manifest of this run, and ${READINDEX_TRIES} tries to move the leader"

	# A rule that was there before this arm is not its failure, and
	# OM.partition already reported it. It has to go all the same: with a peer
	# that cannot be reached no leader lands on node 1, and readindex.sh would
	# use up its restarts.
	stale="$(rules_left)"
	if [ -n "${stale}" ]; then
		note "OM.readindex: there were still partition rules on the hosts (${stale}); clearing them"
		clear_cuts
	fi

	# How many lines this id has in the manifest now, to compare it afterwards.
	# A second audit in the same folder would find the line of the first one.
	before="$(grep -c "^put ${READINDEX_ID} " "${MANIFEST_LOCAL}" 2>/dev/null || true)"
	before="${before:-0}"

	# The file is emptied here. If tee could not open it, tee would warn and go
	# on, and the verdicts would be read from the file of an earlier run. If it
	# cannot be written, the run stops.
	: > "${READINDEX_LOCAL}" || stop "OM.readindex: ${READINDEX_LOCAL} cannot be written, and the verdicts of readindex.sh are read from it"

	# The status of the script is read, so set -e is off here, and PIPESTATUS is
	# taken on the next line, before another command replaces it. The verdicts
	# are read from the file that tee writes.
	set +e
	(
		export NAYLAMP_READINDEX_ID="${READINDEX_ID}"
		export NAYLAMP_READINDEX_VEC="${vec}"
		export NAYLAMP_READINDEX_MANIFEST="${MANIFEST_LOCAL}"
		export NAYLAMP_READINDEX_RESTART_TRIES="${READINDEX_TRIES}"
		"${GATE_DIR}/readindex.sh" short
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
	note "OM.readindex: the manifest had ${before} lines for id=${READINDEX_ID} and has ${after}, the last one ${seeded:-absent}"

	# The cut has to be gone, and this is checked before the verdict.
	# readindex.sh clears it from its exit trap with an ssh for each rule, and
	# if one fails nothing says so. With node 1 still cut off, the checks
	# that follow would fail and blame something else.
	local leftover
	leftover="$(rules_left)"
	if [ -n "${leftover}" ]; then
		fail "OM.readindex: readindex.sh left a partition rule in place (${leftover}). Clearing it now, because the checks below need the three nodes connected"
		clear_cuts
	else
		note "OM.readindex: no host has a partition rule"
	fi

	if [ "${rc}" -eq 0 ] && [ -z "${short}" ] && [ "${seeded}" = confirmed ]; then
		pass "OM.readindex: gate/readindex.sh passes. The read was served on the healthy majority with a new readindex line, was withheld with none while node 1 was cut from its peers, and was served again after the heal. Its write id=${READINDEX_ID} is ${seeded} in the manifest, so the check of the logs below counts it. This tests the mechanism with one client that reads one value at a time. Linearizability itself is tested in the simulation, by TestClusterDST_ReadIndexLinearizableLiteral"
	else
		if [ -n "${short}" ]; then
			why="these did not pass:${short}, and the FAIL line of each is above. RI.pre, RI.green and RI.negative fail when the cluster or the script does not work, and then RI.red says nothing. RI.red can fail for the same reasons, and it also fails when a read was answered or confirmed with no majority, which breaks linearizability"
		elif [ "${seeded}" != confirmed ]; then
			why="its four verdicts passed, and the manifest should have one confirmed line for id=${READINDEX_ID} and has ${after}, ${before} of them from before, the last one ${seeded:-absent}. With none, readindex.sh did not get the manifest, and OM.faithful would take that id for one that nobody wrote. With more than one, the audit ran twice with one manifest"
		else
			why="its four verdicts passed, so it stopped after its last check; see the text above"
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
			ask_on "$n" "sudo iptables -C INPUT -s ${PRIV[$x]} -j DROP" || ar=$?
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
	local nconf unconfirmed
	nconf="$(grep -c ' confirmed$' "${MANIFEST_LOCAL}" || true)"
	unconfirmed="$(grep -c ' uncertain$' "${MANIFEST_LOCAL}" || true)"
	note "OM.faithful: ${nconf} operations were answered and ${unconfirmed} were not; each of these has an id of its own"

	local n
	for n in "${NODE_IDS[@]}"; do
		copy_to "$n" "${MANIFEST_LOCAL}" "naylamp/${MANIFEST_REMOTE}" || { fail "OM.faithful: could not place the manifest on node ${n}"; end_check OM.faithful; return; }
	done

	local out
	for n in "${NODE_IDS[@]}"; do
		out="$(told_on "$n" "cd naylamp && ./bin/naylampd verify-log -dir data.cold -id ${n} -peers '$(peers_of "$n")' -dim ${DIM} -manifest '${MANIFEST_REMOTE}'")"
		printf '%s\n' "${out}"
		if ended 0 "${out}"; then
			pass "OM.faithful: node ${n} committed log is faithful"
		else
			fail "OM.faithful: node ${n} committed log is not faithful; an acknowledged write is missing, or there is an id that nobody wrote"
		fi
	done

	end_check OM.faithful
}

phase_digest() {
	note "OM.digest: the three replicas hold the same committed data"
	begin_check

	local n out d first="" same=1
	for n in "${NODE_IDS[@]}"; do
		out="$(told_on "$n" "cd naylamp && ./bin/naylampd state-hash -dir data.cold -id ${n} -peers '$(peers_of "$n")' -dim ${DIM}")"
		printf '%s\n' "${out}"
		if ! ended 0 "${out}"; then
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
		pass "OM.digest: all three replicas report the same committed-data digest ${first}. It finds a difference that is there at the end, and not one that a later write to the same id has covered"
	else
		fail "OM.digest: the replicas do not agree on the committed-data digest"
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
	out="$(told_on 1 "cd naylamp && ./bin/naylampd compare-logs -replica 1=data.cold -replica 2=data.cold.2 -replica 3=data.cold.3 -peers '$(peers_of 1)' -dim ${DIM}")"
	printf '%s\n' "${out}"
	if ended 0 "${out}"; then
		pass "OM.logmatch: every replica carries the same command at every position of the shared prefix. It compares the commands of the clients and not the raft log itself"
	else
		fail "OM.logmatch: two replicas disagree inside the span they share, and being behind does not explain that"
	fi

	# The copy of node 1 is kept too, so that the three inputs of the check
	# above are on this machine. The next phase wipes the hosts. A copy that
	# fails is only noted, because it does not change the verdict, and the `if`
	# keeps set -e from ending the run over it.
	if copy_from 1 "naylamp/data.cold" "${COLD_LOCAL}/c1"; then
		note "OM.logmatch: the cold copy of node 1 is archived beside 2 and 3, so the three inputs of the verdict above are kept"
	else
		note "OM.logmatch: the cold copy of node 1 could not be pulled for the archive. The verdict above was computed on host 1 and stands, but only the copies of nodes 2 and 3 are kept"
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
			fail "OM.election: node ${n} log could not be read whole"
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
		fail "OM.election: no node logged taking office with a term, so there is nothing to check"
		end_check OM.election
		return
	fi

	note "OM.election: office claims as term/node pairs"
	# awk and not sed: a sed that replaces the first space would hit the one of
	# the "gate: " prefix.
	sort -n "${claims}" | awk '{printf "gate:   term=%s node=%s\n", $1, $2}'

	dup="$(cut -d' ' -f1 "${claims}" | sort | uniq -d || true)"
	if [ -z "${dup}" ]; then
		pass "OM.election: $(wc -l < "${claims}" | tr -d ' ') office claims and no term was claimed by two nodes. It only sees what the logs recorded, and a leader that died before it wrote a line is not in them"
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
	note "OM.bench: how long a write takes, on an empty cluster"
	begin_check

	"${GATE_DIR}/cluster.sh" stop >/dev/null 2>&1 || true
	wipe_hosts
	"${GATE_DIR}/cluster.sh" start >/dev/null 2>&1 || true
	if ! wait_for_leader; then
		fail "OM.bench: no leader on the benchmark cluster"
		end_check OM.bench
		return
	fi

	# Clients that make one write and end, and then one that makes many. Its first
	# write waits for its connections, like the ones of the others, and is left
	# out.
	local i=0
	: > "${TIMING_LOCAL}"
	while [ "${i}" -lt "${BENCH_SAMPLES}" ]; do
		i=$((i + 1))
		timed_writes $((1000 + i)) 1 >> "${TIMING_LOCAL}"
	done
	timed_writes 1000 "${BENCH_STAYS}" > "${STAYS_LOCAL}"

	# The same write with the three replicas in one process, over the disk of host
	# 1. It is a benchmark of the engine, so what runs is its test binary.
	local alone=""
	if ( cd "${REPO_DIR}/engine" && for_hosts go test -c -o "${OUT_DIR}/naylamp.test" ./naylamp/ ) \
		&& run_on 1 'mkdir -p naylamp/bench' && copy_to 1 "${OUT_DIR}/naylamp.test" naylamp/bench/naylamp.test; then
		run_on 1 "cd naylamp/bench && chmod +x naylamp.test && TMPDIR=\$PWD ./naylamp.test -test.run '^\$' -test.bench '^BenchmarkWriteAckReplicated3\$' -test.benchtime ${BENCH_STAYS}x" > "${ALONE_LOCAL}" 2>&1 || true
		alone="$(awk '/^BenchmarkWriteAckReplicated3/ && $4 == "ns/op" { printf "%d", $3 / 1000 }' "${ALONE_LOCAL}")"
	fi
	run_on 1 'rm -rf naylamp/bench' || true

	local n_ok first stays stays_ok leader
	leader="$(find_leader || true)"
	n_ok="$(grep -c 'status=ok' "${TIMING_LOCAL}" || true)"
	stays_ok="$(grep -c 'status=ok' "${STAYS_LOCAL}" || true)"
	first="$(times_of "${TIMING_LOCAL}" 1)"
	stays="$(times_of "${STAYS_LOCAL}" 2)"
	note "OM.bench: the time of a write, in microseconds. Node ${leader:-?} leads, and a new client asks node ${NODE_IDS[0]} first"
	bench_row "who makes it" writes mean least median most
	# shellcheck disable=SC2086  # five numbers each
	bench_row "clients that have just started" ${first}
	# shellcheck disable=SC2086
	bench_row "a client that stays, after its first write" ${stays}
	bench_row "no client: three replicas in one process" "${BENCH_STAYS}" "${alone:-none}"
	note "  Only the writes that were acknowledged at the first attempt are in the first"
	note "  two rows. An attempt ends after 400 ms, and in it a node may send the client"
	note "  on to the leader. The ones of the first row also waited for their connections."
	note "  In the last one there is no network, and the three logs are synced one after"
	note "  another."

	# Each new client takes the address of the one before it. A node that still has
	# its link to that one loses the first answer, and then nearly every write is
	# sent twice or more.
	if [ "${n_ok}" -ne "${BENCH_SAMPLES}" ]; then
		fail "OM.bench: ${n_ok} of the ${BENCH_SAMPLES} writes of new clients were acknowledged"
	elif [ $((${first%% *} * 2)) -lt "${n_ok}" ]; then
		fail "OM.bench: ${first%% *} of the ${BENCH_SAMPLES} writes of new clients were acknowledged at the first attempt, so the nodes lose the first answer to a client"
	elif [ "${stays_ok}" -ne "${BENCH_STAYS}" ]; then
		fail "OM.bench: a client that stays had ${stays_ok} of its ${BENCH_STAYS} writes acknowledged"
	elif [ -z "${alone}" ]; then
		fail "OM.bench: the benchmark of the engine did not run on host 1: $(tail -n 1 "${ALONE_LOCAL}" 2>/dev/null)"
	else
		pass "OM.bench: ${first%% *} of the ${BENCH_SAMPLES} writes of new clients were acknowledged at the first attempt, and the ${BENCH_STAYS} of one that stays were acknowledged"
	fi

	end_check OM.bench
}

# timed_writes <id> <how many>: one client writes that id so many times, and the
# lines with the time of each write are printed.
#
# The id is sent, so it is recorded (R1), as uncertain because the benchmark gives
# no verdict on it. If a wipe failed it would be in the log of a later run. It is
# recorded before, because an ssh that failed can have reached the cluster.
timed_writes() {
	echo "put $1 $(vec_for "$1") uncertain" >> "${MANIFEST_LOCAL}"
	client_op -op put -id "$1" -vec "$(vec_for "$1")" -deadline "${OP_DEADLINE}" -timing -count "$2" | grep '^timing ' || true
}

# times_of <file> <first line>: of the writes from that line on that were
# acknowledged at the first attempt, how many there are, and their mean, least,
# median and longest time in microseconds. The number of attempts is compared
# whole, because attempts=12 begins with attempts=1 too.
times_of() {
	tail -n "+$2" "$1" | awk '$3 == "status=ok" && $5 == "attempts=1" { sub(/^elapsed_us=/, "", $4); print $4 }' | sort -n | awk '
		{ v[NR] = $1; s += $1 }
		END { if (NR) print NR, int(s / NR), v[1], v[int((NR + 1) / 2)], v[NR]; else print "0 none none none none" }'
}

bench_row() { note "  $(printf '%-43s %7s %7s %7s %7s %7s' "$1" "${2:-}" "${3:-}" "${4:-}" "${5:-}" "${6:-}" | sed 's/ *$//')"; }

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
					fail "OM.hygiene: node ${n} could not be read, so it is not known whether it drops input from node ${x}"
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

  all           every phase below, in this order
  pre           govulncheck and the simulation of the whole cluster. The only
                subcommand that needs no hosts
  provenance    builds, deploys, compares the binary of the three hosts and
                records the commit
  operability   removes the data, and then serves, kills a leader and cuts one
                off
  audit         a linearizable read on the running cluster, and the checks of
                the invariants over the state that operability left
  bench         removes the data, and then measures the real machines
  hygiene       no firewall rule left behind, and one binary on the three hosts

The order matters:

  audit reads what operability left. It needs the manifest of its writes and
  the cluster still running, and refuses to run without that manifest. It stops
  the cluster to copy the data.

  operability and bench remove the data when they start. Run bench between
  operability and audit, and there is nothing left to audit.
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

# Whether the hosts answer is asked before anything that takes time. pre touches
# no host.
#
# clear_cuts goes after F0 and before every part but hygiene, which looks for the
# rules. The audit needs it because its read arm cuts node 1 off, and a rule left
# on any host would use up all its restarts. Inside a whole run that arm looks for
# rules itself, because operability can leave one when a heal stops half way.
if [ "${cmd}" = pre ]; then
	say_run "omnibus.sh pre" no-hosts
else
	require_hosts_reachable
	choose_folder "${cmd}"
	if [ -n "${RUN_DIR}" ]; then
		say_run "omnibus.sh ${cmd}" | tee -a "${RUN_DIR}/run.txt"
	else
		say_run "omnibus.sh ${cmd}"
	fi
fi
echo "hosts (pub): ${NAYLAMP_GATE_HOSTS}"
echo "hosts (priv): ${NAYLAMP_GATE_PRIVATE}"
echo "budgets: tick=${TICK_MS}ms window=${ELECTION_TICKS}t/${WINDOW_MS}ms elect=${ELECT_TIMEOUT_S}s failover=${FAILOVER_S}s partition=${PARTITION_S}s heal=${HEAL_SETTLE_S}s client-deadline=${OP_DEADLINE} bench-samples=${BENCH_SAMPLES} reach=${REACH_TIMEOUT_S}s"
echo "checked: that the cluster can be operated, and what its final state shows of the invariants of Raft"
echo "not checked: leader completeness and state machine safety, which the state after a run cannot show. The simulation tests them"

# require_operability_state refuses an audit that has nothing to audit.
# operability writes the manifest and the audit reads it, so without it either
# operability did not run or it ran in another folder.
require_operability_state() {
	# It looks for a confirmed line and not only for a file. The benchmark adds
	# its ids as uncertain, so after a bench alone the file exists and the audit
	# would pass over a cluster that was just wiped.
	grep -q " confirmed$" "${MANIFEST_LOCAL}" 2>/dev/null || stop "audit: ${MANIFEST_LOCAL} has no acknowledged write, so the operability phase did not run in this folder. Run 'omnibus.sh all', or run operability first."
}

run_audit() {
	require_operability_state
	# The read goes first. What follows reads copies, and taking them stops
	# the cluster.
	phase_readindex
	quiesce_and_copy || stop "the cluster could not be stopped and copied, and the rest of the audit reads the copies"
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
		clear_cuts
		phase_provenance
		;;
	operability)
		EXPECTED="OM.serve OM.kill OM.partition"
		clear_cuts
		phase_serve
		phase_kill
		phase_partition
		;;
	audit)
		EXPECTED="OM.readindex OM.faithful OM.digest OM.logmatch OM.election"
		clear_cuts
		run_audit
		;;
	bench)
		EXPECTED="OM.bench"
		clear_cuts
		phase_bench
		;;
	hygiene)
		EXPECTED="OM.hygiene"
		phase_hygiene
		;;
	all)
		EXPECTED="OM.pre OM.provenance OM.serve OM.kill OM.partition OM.readindex OM.faithful OM.digest OM.logmatch OM.election OM.bench OM.hygiene"
		phase_pre
		clear_cuts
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
