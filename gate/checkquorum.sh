#!/usr/bin/env bash
# checkquorum.sh: checks on the three hosts that a leader that reaches no
# majority steps down. It cuts the leader off from its two peers with
# `partition.sh apply` and reads what happens from the role log of each node.
#
#   red    with a binary from before the quorum check (commit d19bb19), the
#          leader that is cut off stays leader: its last role line is still
#          role=leader and no new one appears (CQ.red)
#   green  with a binary that has the check (commit 8f01feb), the old leader
#          goes to role=follower leader=0 within the bound (CQ.demote), the
#          majority elects another one while the partition is still there
#          (CQ.elect), and after the heal the old leader comes back as a
#          follower of the new one (CQ.rejoin). With no partition the leader
#          does not step down (CQ.negative)
#
# Usage: checkquorum.sh <red|green>
#
# The operator deploys the older binary and runs red, then deploys the newer one
# and runs green. This script builds and deploys nothing. It needs a cluster
# that cluster.sh has started and that has a leader.
#
# No verdict reads a term. The log shows one only on a change of role or leader,
# and the two binaries named above do not print it at all. What is needed comes
# from the changes:
#
#   same term    the leader that is cut off goes to role=follower leader=0. It
#                hears neither peer, so it cannot have heard of a higher term,
#                and only the quorum check makes it step down. After a message
#                from a leader with a higher term it would read leader=<id>
#   higher term  a new role=leader on another node. A node becomes leader only
#                by winning an election, and that raises the term
#
# The bound: a tick is 10 ms and ElectionTicks is 10, so a window is 100 ms. The
# two windows of the check and the one in which the cut falls make about 30
# ticks, near 300 ms. SETTLE_S is far longer, to leave room for ssh and for the
# log to be written.
#
# Whatever isolation this run installs is healed by the exit trap on every path.
set -euo pipefail

GATE_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=common.sh
source "${GATE_DIR}/common.sh"

# BOUND_MS is the time the step-down is expected to take, from the tick and the
# election window. The waits below are far above it.
TICK_MS=10
ELECTION_TICKS=10
HYST_WINDOWS=2
BOUND_TICKS=$(( (HYST_WINDOWS + 1) * ELECTION_TICKS ))
BOUND_MS=$(( BOUND_TICKS * TICK_MS ))
SETTLE_S=10            # about 33x the 300ms bound; the red hold and the negative control
DEMOTE_TIMEOUT_S=15    # poll budget for the green step-down (true bound is sub-second)
ELECT_TIMEOUT_S=15     # poll budget for the majority to elect a new leader
CONVERGE_TIMEOUT_S=30  # poll budget for reconvergence after heal
POLL_S=1

# The registry of verdicts, as in tls.sh. record_verdict is called once per
# check. EXPECTED is the set the subcommand must pass. COMPLETED is set
# only after the last check. CHECK_FAILED is the flag that fail() raises
# within a check.
VERDICTS=" "
EXPECTED=""
COMPLETED=0
CHECK_FAILED=0
WAITED=0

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

# emit_final_verdict prints one line per expected check and returns 0 only when
# the run completed and every expected check passed. It has no side effects; the
# trap sets the exit code.
emit_final_verdict() {
	[ -z "${EXPECTED}" ] && return 0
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

# run_on_ok runs a remote command whose failure must not abort the gate, for
# teardown only: a delete of a rule that is not there is not an error.
run_on_ok() {
	run_on "$@" || true
	return 0
}

# teardown removes any peer isolation this run may have left on any node, looping
# the delete so it clears even duplicate rules from an earlier aborted run. It runs
# at start and from the exit trap, so a run killed mid-partition never leaves a
# node isolated.
teardown() {
	local n x
	for n in "${NODE_IDS[@]}"; do
		for x in "${NODE_IDS[@]}"; do
			if [ "$x" != "$n" ]; then
				run_on_ok "$n" "while sudo iptables -D INPUT -s ${PRIV[$x]} -j DROP 2>/dev/null; do :; done; while sudo iptables -D OUTPUT -d ${PRIV[$x]} -j DROP 2>/dev/null; do :; done"
			fi
		done
	done
}

# cleanup runs on every exit path: it heals, then emits the final verdict, and
# forces a non-zero exit whenever the run did not end all-pass, so a run that died
# partway or left a check without a verdict can never print success.
cleanup() {
	local rc=$?
	set +e
	teardown
	if ! emit_final_verdict; then
		[ "${rc}" -eq 0 ] && rc=1
	fi
	exit "${rc}"
}
trap cleanup EXIT INT TERM

# leader_role prints a node's last role line, empty if none yet. It returns 2
# when the read cannot be made whole; polls ignore that and treat it as "not
# yet", which costs them a timeout at worst, while verdicts check the status.
leader_role() {
	local out
	out="$(read_on "$1" "0 1" 'grep -E "role=" naylamp/logs/node.log 2>/dev/null | tail -1')" || return 2
	printf '%s' "${out}"
}

# role_of prints the role word (follower, candidate, or leader) of a node's last
# role line; leaderfield_of prints the leader= id of that same line. Both reduce
# to the exact field so ssh noise cannot masquerade as a value.
role_of() { leader_role "$1" | grep -oE 'role=(follower|candidate|leader)' | tail -1 | cut -d= -f2 || true; }
leaderfield_of() { leader_role "$1" | grep -oE 'leader=[0-9]+' | tail -1 | cut -d= -f2 || true; }

# role_line_count prints how many role lines a node has logged. The daemon logs
# one only on a change, so a count that does not move during the wait shows that
# the node did not lose the lead and win it back. It returns 2 when the count
# cannot be read: two empty strings would compare equal, and the check would
# pass on data nobody read. grep exits 1 when there is no role line yet, which
# is a valid 0.
role_line_count() {
	local c
	c="$(read_on "$1" "0 1" 'grep -cE "role=" naylamp/logs/node.log 2>/dev/null')" || return 2
	printf '%s' "${c}" | tr -dc '0-9'
}

# find_leader gives one of three answers. 0: it prints the id of the node whose
# last role line says leader. 1: every host was read and none says it. 2: none
# says it, and at least one host could not be read.
find_leader() {
	local n rl unread=0
	for n in "${NODE_IDS[@]}"; do
		# leader_role returns 2 for a host that cannot be read, which is not the
		# same as a follower.
		if ! rl="$(leader_role "$n")"; then
			echo "gate: find_leader: node ${n} could not be read and is skipped; that is not the same as not being leader" >&2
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

# alive_on, from common.sh, tells a leader that is cut off from one that
# crashed. Neither writes a new role line, so only the pid tells them apart.

# partition_installed checks that the DROP rules toward both peers are there, in
# both directions, so that no verdict is read after an apply that did not take.
partition_installed() {
	local n="$1" x
	for x in "${NODE_IDS[@]}"; do
		[ "$x" = "$n" ] && continue
		run_on "$n" "sudo iptables -C INPUT -s ${PRIV[$x]} -j DROP 2>/dev/null" || return 1
		run_on "$n" "sudo iptables -C OUTPUT -d ${PRIV[$x]} -j DROP 2>/dev/null" || return 1
	done
	return 0
}

# cluster_converged gives one of three answers. 0: exactly one node says it is
# leader and all three name it. 1: the fleet says something else. 2: a host
# could not be read, so the question was not answered. Each node is read once
# for both fields.
cluster_converged() {
	local n L="" leadcount=0 rl role lf
	local -a lines=()
	for n in "${NODE_IDS[@]}"; do
		rl="$(leader_role "$n")" || return 2
		lines[n]="${rl}"
		role="$(printf '%s' "${rl}" | grep -oE 'role=(follower|candidate|leader)' | tail -1 | cut -d= -f2 || true)"
		if [ "${role}" = leader ]; then
			leadcount=$((leadcount + 1))
			L="$n"
		fi
	done
	[ "${leadcount}" -eq 1 ] || return 1
	for n in "${NODE_IDS[@]}"; do
		lf="$(printf '%s' "${lines[n]}" | grep -oE 'leader=[0-9]+' | tail -1 | cut -d= -f2 || true)"
		[ "${lf}" = "${L}" ] || return 1
	done
	return 0
}

# wait_converged polls cluster_converged until it holds or the time runs out. An
# unreadable answer does not end it, because the host may answer on the next
# turn. It returns 1 when the fleet said that it has not converged, and 2 when
# the last read was still missing.
wait_converged() {
	local timeout="$1" start now rc unread=0
	start=$(date +%s)
	while :; do
		rc=0
		cluster_converged || rc=$?
		if [ "${rc}" -eq 0 ]; then
			return 0
		fi
		# unread speaks of the last reading and not of the ones before it. If it
		# stayed set, one unreadable host in the first turn would decide the
		# answer, even when every later turn read the three hosts and found that
		# they had not converged.
		if [ "${rc}" -eq 2 ]; then
			unread=1
		else
			unread=0
		fi
		now=$(date +%s)
		if [ $(( now - start )) -ge "${timeout}" ]; then
			if [ "${unread}" -eq 1 ]; then
				return 2
			fi
			return 1
		fi
		sleep "${POLL_S}"
	done
}

# wait_role_leader polls a node until its last role line reports the wanted role
# and, when a leader field is given, that exact leader id. It sets WAITED to the
# elapsed seconds so a caller can report how long the transition took.
wait_role_leader() {
	local node="$1" want_role="$2" want_lf="$3" timeout="$4" start now
	start=$(date +%s)
	while :; do
		if [ "$(role_of "${node}")" = "${want_role}" ] && { [ -z "${want_lf}" ] || [ "$(leaderfield_of "${node}")" = "${want_lf}" ]; }; then
			WAITED=$(( $(date +%s) - start ))
			return 0
		fi
		now=$(date +%s)
		if [ $(( now - start )) -ge "${timeout}" ]; then WAITED=$(( now - start )); return 1; fi
		sleep "${POLL_S}"
	done
}

# assert_stays_leader waits, and passes only if the node is still leader and has
# no new role line. red and the negative control both use it. A count, a role or
# a host that cannot be read is named as unreadable and does not pass.
assert_stays_leader() {
	local node="$1" seconds="$2" id="$3" why="$4" before after counts_ok=1
	before="$(role_line_count "${node}")" || counts_ok=0
	note "waiting ${seconds}s (at least 3x the ~${BOUND_MS}ms bound) to watch node ${node} for a degradation"
	sleep "${seconds}"
	after="$(role_line_count "${node}")" || counts_ok=0
	local roleline role="" role_ok=1
	roleline="$(leader_role "${node}")" || role_ok=0
	role="$(printf '%s' "${roleline}" | grep -oE 'role=(follower|candidate|leader)' | tail -1 | cut -d= -f2 || true)"
	note "node ${node} last role line: ${roleline}"
	note "node ${node} role-line count before=${before:-unread} after=${after:-unread}"
	begin_check
	local alive_rc=0
	alive_on "${node}" || alive_rc=$?
	if [ "${counts_ok}" -ne 1 ]; then
		fail "${id}: the role-line count on node ${node} could not be read; a no-degradation claim cannot be attested on an unread count"
	elif [ "${alive_rc}" -eq 2 ]; then
		fail "${id}: liveness on node ${node} could not be read; a node nobody can reach is not the phenomenon and is not a pass"
	elif [ "${alive_rc}" -eq 1 ]; then
		fail "${id}: the daemon on node ${node} is not running; a crashed process leaves the same static role log as a mute leader, so liveness is checked explicitly and a dead node is not the phenomenon"
	elif [ "${role_ok}" -ne 1 ]; then
		fail "${id}: the role of node ${node} could not be read; a still-leader claim cannot be attested either way"
	elif [ "${role}" = leader ] && [ "${after}" = "${before}" ]; then
		pass "${id}: ${why}"
	else
		fail "${id}: node ${node} changed role or emitted new role lines (role=${role:-none}, count ${before} -> ${after})"
	fi
	end_check "${id}"
}

# LEADER and BASE_COUNT are the F0 baseline: the leader id and its role-line count.
LEADER=""
BASE_COUNT=0

# precondition (F0) requires a converged cluster of three with one leader, and
# records the leader and its count of role lines. The header says why it
# records no term.
precondition() {
	note "F0 precondition: cluster of three healthy, one leader elected, baseline captured"
	local n
	for n in "${NODE_IDS[@]}"; do
		# The role line does not say that the node is running. The log is
		# appended to, so a host whose daemon did not start still has the lines
		# of an earlier run. The pid says whether the process is there.
		local alive_rc=0
		alive_on "$n" || alive_rc=$?
		if [ "${alive_rc}" -eq 2 ]; then
			stop "F0: node ${n} could not be read; an unreadable node is not a dead one, and the run stops here either way"
		fi
		if [ "${alive_rc}" -eq 1 ]; then
			stop "F0: node ${n} is not running; run cluster.sh start and wait until cluster.sh status shows a leader"
		fi
		# A host that is alive and whose log cannot be read is not a host
		# without a role line.
		local rl0 rl0rc=0
		rl0="$(leader_role "$n")" || rl0rc=$?
		if [ "${rl0rc}" -ne 0 ]; then
			stop "F0: node ${n} answers alive but its role line could not be read, so whether it has one is not known; make the three hosts readable before this gate"
		fi
		[ -n "${rl0}" ] || stop "F0: node ${n} has no role line yet; run cluster.sh start and wait until cluster.sh status shows a leader"
	done
	local f0wc=0
	wait_converged "${CONVERGE_TIMEOUT_S}" || f0wc=$?
	if [ "${f0wc}" -eq 2 ]; then
		stop "F0: whether the cluster converged on a single leader could not be told within ${CONVERGE_TIMEOUT_S}s because a host could not be read; run cluster.sh status and make the three hosts readable before this gate"
	elif [ "${f0wc}" -ne 0 ]; then
		stop "F0: cluster did not converge on a single leader within ${CONVERGE_TIMEOUT_S}s"
	fi
	LEADER="$(find_leader || true)"
	[ -n "${LEADER}" ] || stop "F0: no leader found after convergence"
	BASE_COUNT="$(role_line_count "${LEADER}")" || stop "F0: the role-line count on the leader could not be read; the baseline cannot be taken"
	note "F0: leader is node ${LEADER}; baseline role-line count on the leader is ${BASE_COUNT}"
	note "F0: no verdict here reads a term field; a term is printed only by a daemon at dca7e2b or later, and only at a role or leader transition, so term equality and growth are read from the transitions themselves, which grades an old binary and a new one alike, see the header"
}

# f1_red (old binary): isolates the leader, waits, and requires it to be leader
# still; then heals and notes whether the cluster converged again.
f1_red() {
	local L="${LEADER}"
	note "F1 red: isolating leader node ${L} from its two peers with the OLD binary (pre-quorum-check d19bb19)"
	"${GATE_DIR}/partition.sh" apply "${L}"
	partition_installed "${L}" || stop "F1: the isolation rules are not installed on node ${L}; apply did not take, so no verdict can be trusted"
	note "F1: isolation confirmed on node ${L}"
	assert_stays_leader "${L}" "${SETTLE_S}" CQ.red "node ${L} is still role=leader with no new role transition after ${SETTLE_S}s of isolation; without the quorum check the isolated leader holds its term as a mute leader, the phenomenon the fix removes"
	note "F1: healing node ${L}"
	"${GATE_DIR}/partition.sh" heal "${L}"
	# There are three answers, and each gives a note of its own. None is a
	# verdict: CQ.red is already recorded, so a wrong note would stay in the
	# record of a run that passed.
	local wc=0
	wait_converged "${CONVERGE_TIMEOUT_S}" || wc=$?
	if [ "${wc}" -eq 0 ]; then
		# find_leader can answer 2 here as well, and "no leader" would
		# then be false.
		local nl nlrc=0
		nl="$(find_leader)" || nlrc=$?
		if [ "${nlrc}" -eq 0 ]; then
			note "F1: cluster reconverged after heal, leader is node ${nl}"
		elif [ "${nlrc}" -eq 2 ]; then
			note "F1: cluster reconverged after heal, and the leader could NOT BE NAMED because a node's role line could not be read; that is not the same as there being none"
		else
			note "F1: cluster reconverged after heal, and no node reports the leader role"
		fi
	elif [ "${wc}" -eq 2 ]; then
		note "F1: whether the cluster reconverged after heal could NOT BE TOLD within ${CONVERGE_TIMEOUT_S}s, because a host could not be read; that is not the same as it having failed to reconverge"
	else
		note "F1: cluster did not reconverge within ${CONVERGE_TIMEOUT_S}s after heal; inspect the node logs"
	fi
}

# f3_green (new binary): isolate the leader and read the three green signatures off
# the logs with the partition still live for (a) and (b), then heal for (c).
f3_green() {
	local L="${LEADER}" newl="" newleader="" t0 now
	note "F3 green: isolating leader node ${L} from its two peers with the NEW binary (quorum check on)"
	"${GATE_DIR}/partition.sh" apply "${L}"
	partition_installed "${L}" || stop "F3: the isolation rules are not installed on node ${L}; apply did not take"
	note "F3: isolation confirmed on node ${L}"

	# (a) CQ.demote: the isolated leader self-degrades to follower leader=0.
	begin_check
	if wait_role_leader "${L}" follower 0 "${DEMOTE_TIMEOUT_S}"; then
		pass "CQ.demote: node ${L} self-degraded to role=follower leader=0 within ${WAITED}s of isolation (mechanism bound about ${BOUND_MS}ms; the observed number is bounded by ssh and the ${POLL_S}s poll). Isolated it could not hear a higher term and it dropped to leader=0, so this is the same-term quorum-check step-down"
		note "CQ.demote evidence, last role lines on node ${L}:"
		run_on_ok "${L}" "grep -E 'role=' naylamp/logs/node.log 2>/dev/null | tail -3"
	else
		fail "CQ.demote: node ${L} did not reach role=follower leader=0 within ${DEMOTE_TIMEOUT_S}s of isolation; the new binary should self-degrade at the same term"
	fi
	end_check CQ.demote

	# (b) CQ.elect: the majority elects a new leader with the partition still live.
	t0=$(date +%s)
	while :; do
		newl="$(find_leader || true)"
		[ -n "${newl}" ] && [ "${newl}" != "${L}" ] && { newleader="${newl}"; break; }
		now=$(date +%s); [ $(( now - t0 )) -ge "${ELECT_TIMEOUT_S}" ] && break
		sleep "${POLL_S}"
	done
	begin_check
	if [ -n "${newleader}" ] && partition_installed "${L}"; then
		pass "CQ.elect: node ${newleader} is a new role=leader elected by the majority while node ${L} is still isolated, no heal. A new leader wins by campaigning at a higher term, so its term is above the old leader's"
		note "CQ.elect evidence, last role line on node ${newleader}: $(leader_role "${newleader}")"
	else
		fail "CQ.elect: no new leader distinct from ${L} appeared on the majority side within ${ELECT_TIMEOUT_S}s with the partition live (found '${newl}')"
	fi
	end_check CQ.elect

	# (c) CQ.rejoin: after heal the old leader rejoins as a follower of the new one.
	note "F3: healing node ${L}"
	"${GATE_DIR}/partition.sh" heal "${L}"
	begin_check
	# A 2 from wait_converged means that a host could not be read, and not that
	# the node failed to come back.
	local rj=1
	if [ -n "${newleader}" ] && wait_role_leader "${L}" follower "${newleader}" "${CONVERGE_TIMEOUT_S}"; then
		rj=0
		wait_converged "${CONVERGE_TIMEOUT_S}" || rj=$?
	fi
	if [ "${rj}" -eq 0 ]; then
		pass "CQ.rejoin: after heal node ${L} is role=follower leader=${newleader} and the cluster converged on leader ${newleader}; the old leader rejoined as a follower at the new term"
		note "CQ.rejoin evidence, last role line on node ${L}: $(leader_role "${L}")"
	elif [ "${rj}" -eq 2 ]; then
		fail "CQ.rejoin: whether node ${L} reintegrated as a follower of ${newleader} and the cluster converged could NOT BE TOLD within ${CONVERGE_TIMEOUT_S}s, because a host could not be read"
	else
		fail "CQ.rejoin: node ${L} did not reintegrate as a follower of ${newleader:-the new leader} and converge within ${CONVERGE_TIMEOUT_S}s"
	fi
	end_check CQ.rejoin
}

# f4_negative (new binary, healthy cluster): with no partition the leader must
# not step down.
f4_negative() {
	local hl
	note "F4 negative control: healthy cluster, no partition; the leader must not degrade"
	hl="$(find_leader || true)"
	[ -n "${hl}" ] || { begin_check; fail "CQ.negative: no healthy leader to observe"; end_check CQ.negative; return; }
	assert_stays_leader "${hl}" "${SETTLE_S}" CQ.negative "node ${hl} stayed role=leader with no new role transition over ${SETTLE_S}s on a healthy cluster; the quorum check does not fire while a majority is reachable"
}

cmd="${1:-}"
case "$cmd" in
	red)
		teardown
		EXPECTED="CQ.red"
		precondition
		f1_red
		COMPLETED=1
		;;
	green)
		teardown
		EXPECTED="CQ.demote CQ.elect CQ.rejoin CQ.negative"
		precondition
		f3_green
		f4_negative
		COMPLETED=1
		;;
	*)
		echo "usage: checkquorum.sh <red|green>" >&2
		echo "  red    run against the OLD binary (d19bb19): isolated leader stays a mute leader (CQ.red)" >&2
		echo "  green  run against the NEW binary (8f01feb): self-degrade, majority elects, rejoin, negative control" >&2
		exit 2
		;;
esac
