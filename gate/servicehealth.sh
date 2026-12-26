#!/usr/bin/env bash
# servicehealth.sh: checks on the three hosts that a leader that keeps its
# quorum but cannot answer the client gives up its place. The leader keeps its
# heartbeats and only its answers to the client are dropped, which CheckQuorum
# does not see. With the feature on, the leader steps down at its own term, a
# peer takes over, and the client is served while the rule that drops the
# answers is still there. With it off, the leader stays and the operation is
# never served.
#
# The feature is turned on in two places at once. -service-health on the node
# allows the step-down, and -service-health on the client drives a continuous
# load over one router that changes its target on a timeout. Either one alone
# does not recover, so the gate always turns on both, the node through
# cluster.sh and the client through its own wrapper.
#
# Only the answers of the leader to the client are dropped. The client shares
# the ip of host 1 with node 1, so a rule for the client in the other direction
# would also cut Raft to node 1. Cutting one node off from the client in both
# directions, or every node at once, is tested only in the simulation
# (engine/naylamp/servicehealth_dst_test.go).
#
# The times come from the tick and from the constants of the engine:
#
#   tick            10 ms, the same on the nodes and on the client
#   window          ElectionTicks = 10 ticks = 0.10 s, in which the leader looks
#                   at who reached the client
#   hysteresis      2 windows = 20 ticks = 0.20 s, before it steps down
#   rotation        2 timeouts without an answer, before the client
#                   leaves a target
#   retransmission  50 ticks = 0.50 s
#   operation       9 attempts, 3 for each member of the group, so one ends in
#                   about 4.5 s, before the step-down is over. That is why the
#                   load is continuous
#
# In 500 seeds of the simulation the slowest step-down came at 609 ticks (6.09
# s) and the slowest answer at 1847 ticks (18.47 s), with medians of 119 and 156
# ticks. A real cluster adds the time of the network and of fsync, so the budget
# here is 170 s. The recovery is not bounded: a muted leader can win again the
# election it gave up, and steps down again.
#
# Every check registers a verdict, and one that did not run counts as not
# passed. Each phase clears naylamp/data and naylamp/logs on the three hosts
# and first moves the leader to node 2 or 3, so that no line of an earlier
# phase is counted.
#
# Usage: servicehealth.sh <all|heal>
set -euo pipefail
export LC_ALL=C

GATE_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=common.sh
source "${GATE_DIR}/common.sh"
# shellcheck source=verdicts.sh
source "${GATE_DIR}/verdicts.sh"
# shellcheck source=cluster-common.sh
source "${GATE_DIR}/cluster-common.sh"

# ---- times ----
TICK_MS=10
ELECTION_TICKS=10       # window W
HYST_WINDOWS=2          # H, the node default -service-health-windows falls to
ROTATE_TIMEOUTS=2       # K
RETRANSMIT_TICKS=50     # R_rot, and the derived cooldown

# The same times in milliseconds. They are printed at the start of the run.
WINDOW_MS=$(( ELECTION_TICKS * TICK_MS ))
HYST_MS=$(( HYST_WINDOWS * ELECTION_TICKS * TICK_MS ))
ROTATE_MS=$(( ROTATE_TIMEOUTS * RETRANSMIT_TICKS * TICK_MS ))

# The length of each phase.
BITE_DL=3s              # several re-emissions so the DROP counter is unambiguous
NEG_LOAD_S=40           # healthy continuous load, tens of seconds (400 windows)
RETAIN_S=80            # the off-signal hold, the same order as the on budget
SERVICE_BUDGET_S=170    # the eventual service budget, above 2x the 80s DST floor
LOAD_COUNT=100000       # a high op cap; the deadline is the real bound

# The load writes the same id every time. Each write is a new operation of the
# router, and committing it again changes nothing.
MARKER_ID=411
VEC=1,0,0

# teardown removes any rule that mutes nodes 2 or 3, and repeats the delete
# until there is none, so that it also clears what an earlier run left. It runs
# at the start and from the exit trap.
teardown() {
	local n
	for n in 2 3; do
		run_on_ok "$n" "while sudo iptables -D OUTPUT -d ${PRIV[1]} -p tcp --dport ${CLIENT_PORT} -j DROP 2>/dev/null; do :; done"
	done
}

# verify_unmuted says whether those rules are gone. teardown ignores the errors
# of its deletes, because a missing rule is not an error, and a delete that
# failed would not be seen before the hygiene check. It prints the nodes that
# still have the rule or that could not be read, and returns non-zero when
# there are any.
verify_unmuted() {
	local n ar bad=""
	for n in 2 3; do
		ar=0
		mute_installed "$n" || ar=$?
		case "${ar}" in
			0) bad="${bad} ${n}(rule)" ;;
			1) ;;
			2) bad="${bad} ${n}(unreadable)" ;;
		esac
	done
	printf '%s' "${bad}"
	[ -z "${bad}" ]
}

# cleanup runs on every exit path. It unmutes, prints the verdicts, and makes
# the exit status non-zero when the run did not pass whole.
cleanup() {
	local rc=$?
	trap '' INT TERM   # a second signal would leave the hosts half cleaned
	set +e
	teardown
	local left
	left="$(verify_unmuted || true)"
	if [ -n "${left}" ]; then
		echo "gate: WARNING: mute state remains or is unreadable on:${left}; the next run's start check will stop on it" >&2
	fi
	if ! emit_final_verdict; then
		[ "${rc}" -eq 0 ] && rc=1
	fi
	[ -z "${EXPECTED}" ] || say_end
	exit "${rc}"
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

# ---- what is read from the hosts ----

# alive_on, from common.sh, tells a muted leader from one that crashed. Neither
# writes a new role line, so only the pid tells them apart.

# ceded_count prints how many role=follower leader=0 lines a node has logged.
# Every node logs one when it starts, so a leader that never stepped down has
# one, and one that did has two or more. leader=0 is what the node logs when it
# steps down at its own term, without having heard of a higher one.
ceded_count() {
	local c
	c="$(read_on "$1" "0 1" 'grep -cE "role=follower leader=0" naylamp/logs/node.log 2>/dev/null')" || return 2
	printf '%s' "${c}" | tr -dc '0-9'
}

# leader_count prints how many role=leader lines a node has logged. A peer that
# takes over raises it above the count from before the mute, so a peer that led
# for a moment while the leader was being moved is not taken for the new one.
leader_count() {
	local c
	c="$(read_on "$1" "0 1" 'grep -cE "role=leader" naylamp/logs/node.log 2>/dev/null')" || return 2
	printf '%s' "${c}" | tr -dc '0-9'
}

# mute_installed asks whether the rule is there, so that no verdict is read
# after a mute that did not take: 0 it is, 1 it is not, 2 the host could
# not be read.
mute_installed() {
	ask_on "$1" "sudo iptables -C OUTPUT -d ${PRIV[1]} -p tcp --dport ${CLIENT_PORT} -j DROP"
}

# mute_pkts prints how many packets the rule has dropped, or 0 if there is no
# rule. Above zero, the rule dropped real traffic and was not only installed. It
# returns 2 when the read did not arrive whole. The status is the one of awk, so
# a sudo that fails reads as 0 packets, and the check that uses it fails.
mute_pkts() {
	local c
	c="$(read_on "$1" 0 "sudo iptables -L OUTPUT -v -n -x 2>/dev/null | awk '/DROP/ && /dpt:${CLIENT_PORT}/ {print \$1; exit}'")" || return 2
	printf '%s' "${c}" | tr -dc '0-9'
}

# field extracts the integer value of a key=NNN line from captured client output.
field() {
	printf '%s\n' "$2" | grep -oE "$1=[0-9]+" | tail -1 | cut -d= -f2
}

# ---- client wrappers --------------------------------------------------------

# group_natural prints the -group string in the order 1,2,3. With the leader on
# node 2 or 3, the first member is a follower, so the first attempt of every
# operation reaches a healthy node that redirects it.
group_natural() {
	local g="" x
	for x in "${NODE_IDS[@]}"; do
		[ -n "$g" ] && g="${g},"
		g="${g}${x}=${PRIV[$x]}:${NODE_PORT}"
	done
	printf '%s' "$g"
}

# group_leader_first prints the -group string with the leader first, so that the
# client of a single operation aims at it.
group_leader_first() {
	local L="$1" g x
	g="${L}=${PRIV[$L]}:${NODE_PORT}"
	for x in "${NODE_IDS[@]}"; do
		if [ "$x" != "$L" ]; then
			g="${g},${x}=${PRIV[$x]}:${NODE_PORT}"
		fi
	done
	printf '%s' "$g"
}

# client_reach runs the continuous load on host 1 as id 90: one router that
# lives for the whole load, ticked at the pace of the nodes, that writes up to
# count times before the deadline. It adds exit=N to the output.
client_reach() {
	local dl="$1" cnt="$2" group
	group="$(group_natural)"
	run_on 1 "cd naylamp && NAYLAMP_TLS_CERT=certs/node-${CLIENT_ID}.pem NAYLAMP_TLS_KEY=certs/node-${CLIENT_ID}-key.pem NAYLAMP_TLS_CA=certs/ca.pem ./bin/naylampd client -listen ${PRIV[1]}:${CLIENT_PORT} -group '${group}' -op put -id ${MARKER_ID} -vec ${VEC} -service-health -count ${cnt} -tick ${TICK_MS}ms -deadline ${dl}; echo exit=\$?" 2>&1
}

# client_single runs one operation on host 1 with the feature off, with the
# leader first in the group and a deadline, and adds exit=N to the output.
client_single() {
	local L="$1" dl="$2" group
	group="$(group_leader_first "$L")"
	run_on 1 "cd naylamp && NAYLAMP_TLS_CERT=certs/node-${CLIENT_ID}.pem NAYLAMP_TLS_KEY=certs/node-${CLIENT_ID}-key.pem NAYLAMP_TLS_CA=certs/ca.pem ./bin/naylampd client -listen ${PRIV[1]}:${CLIENT_PORT} -group '${group}' -op put -id ${MARKER_ID} -vec ${VEC} -deadline ${dl}; echo exit=\$?" 2>&1
}

# ---- starting and moving the cluster ----

# prepare_phase starts a clean cluster with the extra flags given for the nodes,
# none or -service-health, and moves the leader to node 2 or 3. The flags reach
# the nodes through cluster.sh, which reads NAYLAMP_GATE_NODE_FLAGS. It returns
# non-zero if no leader lands off node 1.
prepare_phase() {
	local flags="$1"
	export NAYLAMP_GATE_NODE_FLAGS="${flags}"
	"${GATE_DIR}/cluster.sh" stop >/dev/null 2>&1 || true
	wipe_hosts
	"${GATE_DIR}/cluster.sh" start >/dev/null 2>&1 || true
	wait_for_leader || return 1
	move_leader_to 2 3 || return 1
	return 0
}

# ---- phases -----------------------------------------------------------------

# pre builds one binary and deploys it to the three hosts, records its digest,
# and starts a cluster with the leader off node 1. If no leader lands there,
# the run stops.
pre() {
	note "SH.pre: homogeneous build and deploy, fresh cluster, leadership on node 2 or 3"
	"${GATE_DIR}/build.sh" || stop "SH.pre: build.sh failed; cannot run the gate"
	"${GATE_DIR}/deploy.sh" || stop "SH.pre: deploy.sh failed; cannot run the gate"
	record_binary_digests
	if [ "${SAME_BINARY}" -ne 1 ]; then
		stop "SH.pre: the three hosts do not have the same naylampd, or one of them could not be read; the notes above say which"
	fi
	if ! prepare_phase ""; then
		stop "SH.pre: the leader was not on node 2 or 3 after ${RESTART_TRIES} tries; move it by hand and run this again"
	fi
	note "SH.pre: ready, leader is node $(find_leader)"
}

# bite checks that the mute drops real traffic before a later verdict relies on
# it. A write to the muted leader has to fail and the rule has to count packets,
# which also shows that a new TCP connection does not get past it.
bite() {
	note "SH.bite: the rule that mutes the acknowledgements to the client has to work before the checks that use it"
	if ! prepare_phase ""; then
		stop "SH.bite: the leader was not on node 2 or 3 after ${RESTART_TRIES} tries"
	fi
	local L
	L="$(find_leader || true)"
	{ [ -n "$L" ] && [ "$L" != 1 ]; } || stop "SH.bite: no leader on node 2 or 3 to mute"
	note "SH.bite: leader is node ${L}; muting its ack path to the client"
	"${GATE_DIR}/partition.sh" mute "$L" >/dev/null
	local ar=0
	mute_installed "$L" || ar=$?
	if [ "${ar}" -eq 1 ]; then
		stop "SH.bite: the mute rule is not present on node ${L} after applying it"
	fi
	if [ "${ar}" -eq 2 ]; then
		stop "SH.bite: node ${L} could not be read after applying the mute"
	fi
	note "SH.bite: mute rule confirmed on node ${L}"

	begin_check
	local out ex pkts
	out="$(client_single "$L" "${BITE_DL}")"
	printf '%s\n' "${out}"
	ex="$(field exit "${out}")"
	pkts="$(mute_pkts "$L")" || {
		fail "SH.bite: the DROP counter on node ${L} could not be read"
		end_check SH.bite
		"${GATE_DIR}/partition.sh" unmute "$L" >/dev/null 2>&1 || true
		return
	}
	if [ "${ex:-}" = 1 ] && [ "${pkts:-0}" -gt 0 ]; then
		pass "SH.bite: a write to the muted leader ${L} gave exit ${ex} and the DROP rule counted ${pkts} packets, so the rule drops the acknowledgements, and a new TCP connection does not get around it"
	else
		fail "SH.bite: expected exit 1 with DROP packets above 0 (got exit=${ex:-none} pkts=${pkts:-0}), so the rule does not work"
	fi
	end_check SH.bite
	"${GATE_DIR}/partition.sh" unmute "$L" >/dev/null 2>&1 || true
}

# negative: a healthy cluster with the feature on, no mute, and a continuous
# load whose first attempt reaches a follower. The leader must not step down and
# every operation must be served.
negative() {
	note "SH.negative: healthy cluster, feature on, no mute; the leader never steps down and every operation is served"
	if ! prepare_phase "-service-health"; then
		stop "SH.negative: the leader was not on node 2 or 3 after ${RESTART_TRIES} tries with the feature on"
	fi
	local L
	L="$(find_leader || true)"
	{ [ -n "$L" ] && [ "$L" != 1 ]; } || stop "SH.negative: no leader on node 2 or 3"
	local rc_before counts_ok=1
	rc_before="$(role_line_count "$L")" || counts_ok=0
	note "SH.negative: leader is node ${L} (role lines ${rc_before:-0}); driving ${NEG_LOAD_S}s of continuous load"

	begin_check
	local out ex served attempted rc_after
	out="$(client_reach "${NEG_LOAD_S}s" "${LOAD_COUNT}")"
	printf '%s\n' "${out}"
	ex="$(field exit "${out}")"
	served="$(field served "${out}")"
	attempted="$(field attempted "${out}")"
	rc_after="$(role_line_count "$L")" || counts_ok=0
	local alive_rc=0
	alive_on "$L" || alive_rc=$?
	# The load ends at its deadline, so its last operation can be cut off. One
	# operation less than the number attempted is accepted, and no more.
	if [ "${ex:-}" = 0 ] &&
		[ -n "${served}" ] && [ -n "${attempted}" ] && [ "${served}" -gt 0 ] && [ "$((attempted - served))" -le 1 ] &&
		[ "${counts_ok}" -eq 1 ] && [ "${rc_after:-0}" = "${rc_before:-0}" ] && [ "${alive_rc}" -eq 0 ]; then
		pass "SH.negative: over ${NEG_LOAD_S}s the leader ${L} served every completed operation (${served}/${attempted}, at most one deadline-truncated) and never changed role (role lines held at ${rc_after}), so the signal does not unseat a healthy leader"
	else
		local alive
		case "${alive_rc}" in
			0) alive=yes ;;
			1) alive=no ;;
			2) alive=unreadable ;;
		esac
		local counts_note=""
		[ "${counts_ok}" -eq 1 ] || counts_note="; the role-line count could not be read, so the no-flap claim cannot be attested either way"
		fail "SH.negative: expected exit 0, served above 0 within one of attempted, and an unchanged role line count (got exit=${ex:-none} served=${served:-none} attempted=${attempted:-none} role lines ${rc_before:-0} to ${rc_after:-0} alive=${alive})${counts_note}"
	fi
	end_check SH.negative
}

# attribution: the same mute with the feature off, and no heal. The leader stays
# for a time of the same order as the budget of the check below, and the
# operation is never served.
attribution() {
	note "SH.attribution: feature off (the deployed default), muted all the time; the leader stays and the operation is never served"
	if ! prepare_phase ""; then
		stop "SH.attribution: the leader was not on node 2 or 3 after ${RESTART_TRIES} tries"
	fi
	local L
	L="$(find_leader || true)"
	{ [ -n "$L" ] && [ "$L" != 1 ]; } || stop "SH.attribution: no leader on node 2 or 3 to mute"
	local rc_before counts_ok=1
	rc_before="$(role_line_count "$L")" || counts_ok=0
	note "SH.attribution: leader is node ${L} (role lines ${rc_before:-0}); muting its ack path"
	"${GATE_DIR}/partition.sh" mute "$L" >/dev/null
	local ar=0
	mute_installed "$L" || ar=$?
	if [ "${ar}" -eq 1 ]; then
		stop "SH.attribution: the mute rule is not present on node ${L} after applying it"
	fi
	if [ "${ar}" -eq 2 ]; then
		stop "SH.attribution: node ${L} could not be read after applying the mute"
	fi

	begin_check
	note "SH.attribution: holding one write against the muted leader for ${RETAIN_S}s with the feature off"
	local out ex rc_after pkts alive alive_rc=0
	out="$(client_single "$L" "${RETAIN_S}s")"
	printf '%s\n' "${out}"
	ex="$(field exit "${out}")"
	rc_after="$(role_line_count "$L")" || counts_ok=0
	pkts="$(mute_pkts "$L")" || {
		fail "SH.attribution: the DROP counter on node ${L} could not be read"
		end_check SH.attribution
		"${GATE_DIR}/partition.sh" unmute "$L" >/dev/null 2>&1 || true
		return
	}
	alive_on "$L" || alive_rc=$?
	case "${alive_rc}" in
		0) alive=yes ;;
		1) alive=no ;;
		2) alive=unreadable ;;
	esac
	if [ "${ex:-}" = 1 ] && [ "${counts_ok}" -eq 1 ] && [ "${rc_after:-0}" = "${rc_before:-0}" ] && [ "${alive}" = yes ] && [ "${pkts:-0}" -gt 0 ]; then
		pass "SH.attribution: with the feature off the muted leader ${L} held office for ${RETAIN_S}s (role lines unchanged at ${rc_after}, pid alive, DROP counted ${pkts} packets) and the write was never served (exit ${ex})"
	else
		local counts_note=""
		[ "${counts_ok}" -eq 1 ] || counts_note="; the role-line count could not be read, so the held-office claim cannot be attested either way"
		fail "SH.attribution: expected exit 1, an unchanged role line count, a live pid, and DROP packets above 0 (got exit=${ex:-none} role lines ${rc_before:-0} to ${rc_after:-0} alive=${alive} pkts=${pkts:-0})${counts_note}"
	fi
	end_check SH.attribution
	"${GATE_DIR}/partition.sh" unmute "$L" >/dev/null 2>&1 || true
}

# positive: the feature on, a mute that is never lifted, and a continuous load.
# The leader steps down at its own term, a peer takes over, and the client is
# served within the budget while the rule is still there and counts packets. If
# the old leader wins again, it is muted again and steps down again.
positive() {
	note "SH.positive: feature on, muted all the time; the leader steps down and a peer serves the client"
	if ! prepare_phase "-service-health"; then
		stop "SH.positive: the leader was not on node 2 or 3 after ${RESTART_TRIES} tries with the feature on"
	fi
	local L n
	L="$(find_leader || true)"
	{ [ -n "$L" ] && [ "$L" != 1 ]; } || stop "SH.positive: no leader on node 2 or 3 to mute"
	local rc_before cede_before counts_ok=1
	rc_before="$(role_line_count "$L")" || counts_ok=0
	cede_before="$(ceded_count "$L")" || counts_ok=0
	# The count of each peer before the mute, so that a peer that led for a
	# moment while the leader was being moved is not taken for the new one.
	local -a lead_base
	for n in "${NODE_IDS[@]}"; do
		lead_base[n]="$(leader_count "$n")" || counts_ok=0
	done
	note "SH.positive: leader is node ${L} (role lines ${rc_before:-0}, cedes ${cede_before:-0}); muting its ack path, then driving up to ${SERVICE_BUDGET_S}s of continuous load"
	"${GATE_DIR}/partition.sh" mute "$L" >/dev/null
	local ar=0
	mute_installed "$L" || ar=$?
	if [ "${ar}" -eq 1 ]; then
		stop "SH.positive: the mute rule is not present on node ${L} after applying it"
	fi
	if [ "${ar}" -eq 2 ]; then
		stop "SH.positive: node ${L} could not be read after applying the mute"
	fi

	begin_check
	local out ex served rc_after cede_after newl="" pkts=0 pkts_ok=1 ok=1
	if [ "${counts_ok}" -ne 1 ]; then
		fail "SH.positive: the counts before the load could not be read on ${L} and its peers"
		ok=0
	fi
	out="$(client_reach "${SERVICE_BUDGET_S}s" "${LOAD_COUNT}")"
	printf '%s\n' "${out}"
	ex="$(field exit "${out}")"
	served="$(field served "${out}")"
	rc_after="$(role_line_count "$L")" || counts_ok=0
	cede_after="$(ceded_count "$L")" || counts_ok=0
	pkts="$(mute_pkts "$L")" || {
		fail "SH.positive: the DROP counter on node ${L} could not be read"
		ok=0
		pkts_ok=0
	}
	local peers_ok=1 lc
	for n in "${NODE_IDS[@]}"; do
		[ "$n" = "$L" ] && continue
		lc="$(leader_count "$n")" || {
			peers_ok=0
			continue
		}
		if [ "${lc:-0}" -gt "${lead_base[n]:-0}" ]; then
			newl="$n"
			break
		fi
	done
	[ "${ex:-}" = 0 ] || { fail "SH.positive: the client was never served (exit ${ex:-none}); no operation completed within ${SERVICE_BUDGET_S}s"; ok=0; }
	if [ "${counts_ok}" -eq 1 ]; then
		[ "${cede_after:-0}" -gt "${cede_before:-0}" ] || { fail "SH.positive: node ${L} logged no new role=follower leader=0 (cedes ${cede_before:-0} to ${cede_after:-0}); the muted leader did not step down"; ok=0; }
		[ "${rc_after:-0}" -gt "${rc_before:-0}" ] || { fail "SH.positive: node ${L} role line count did not move (${rc_before:-0} to ${rc_after:-0}); no role change observed"; ok=0; }
	else
		fail "SH.positive: the counts of node ${L} could not be read before and after, so it is not known whether it stepped down"
		ok=0
	fi
	[ "${peers_ok}" -eq 1 ] || { fail "SH.positive: the count of leader lines of a peer could not be read, so it is not known whether one took office"; ok=0; }
	[ "${peers_ok}" -eq 1 ] && [ -z "${newl}" ] && { fail "SH.positive: no peer other than ${L} took the term after the step-down"; ok=0; }
	ar=0
	mute_installed "$L" || ar=$?
	[ "${ar}" -eq 1 ] && { fail "SH.positive: the DROP rule on ${L} was gone when the write was acknowledged"; ok=0; }
	[ "${ar}" -eq 2 ] && { fail "SH.positive: node ${L} could not be read when the write was acknowledged, so it is not known whether the rule was still there"; ok=0; }
	[ "${pkts_ok}" -eq 1 ] && [ "${pkts:-0}" -le 0 ] && { fail "SH.positive: the DROP rule on ${L} counted 0 packets"; ok=0; }
	if [ "${ok}" -eq 1 ]; then
		pass "SH.positive: the muted leader ${L} stepped down to role=follower leader=0 (cedes ${cede_before:-0} to ${cede_after:-0}), node ${newl} took the term, and the client was served (exit ${ex}, ${served}) within ${SERVICE_BUDGET_S}s while the DROP rule stayed in place and counted ${pkts} packets"
	fi
	end_check SH.positive
	"${GATE_DIR}/partition.sh" unmute "$L" >/dev/null 2>&1 || true
}

# hygiene: the rules are gone from nodes 2 and 3, and the three hosts
# ran one binary.
hygiene() {
	note "SH.hygiene: rules removed, iptables clean on nodes 2 and 3, one binary across the fleet"
	begin_check
	teardown
	local n ar clean=1 leftover=""
	for n in 2 3; do
		# A host that does not answer is not a host without the rule.
		ar=0
		mute_installed "$n" || ar=$?
		case "${ar}" in
			0)
				clean=0
				leftover="${leftover} ${n}"
				;;
			1) ;;
			2)
				clean=0
				leftover="${leftover} ${n}(unreadable)"
				;;
		esac
	done
	if [ "${clean}" -eq 1 ] && [ "${SAME_BINARY}" = 1 ] && [ -n "${FIRST_DIGEST}" ]; then
		pass "SH.hygiene: no client-ack DROP rule remains on nodes 2 or 3, and all three hosts ran the same naylampd (sha256 ${FIRST_DIGEST})"
	else
		fail "SH.hygiene: a mute rule remained on node(s)${leftover:- none}, or the fleet was not homogeneous (same_binary=${SAME_BINARY} digest=${FIRST_DIGEST:-none}); a node marked unreadable could not be read"
	fi
	end_check SH.hygiene
}

# ---- main ----

teardown
left="$(verify_unmuted || true)"
if [ -n "${left}" ]; then
	stop "servicehealth: nodes 2 and 3 are not free of the mute rule at the start:${left}. Check the hosts and run 'servicehealth.sh heal'"
fi

cmd="${1:-all}"
case "$cmd" in
	all)
		note "budgets: tick=${TICK_MS}ms window=${ELECTION_TICKS}t/${WINDOW_MS}ms hysteresis=${HYST_WINDOWS}win/${HYST_MS}ms rotate=${ROTATE_TIMEOUTS}x${RETRANSMIT_TICKS}t/${ROTATE_MS}ms; bite=${BITE_DL} negative=${NEG_LOAD_S}s retain=${RETAIN_S}s service=${SERVICE_BUDGET_S}s"
		EXPECTED="SH.bite SH.negative SH.attribution SH.positive SH.hygiene"
		say_run "servicehealth.sh all"
		pre
		bite
		negative
		attribution
		positive
		hygiene
		COMPLETED=1
		;;
	heal)
		note "removed any client-ack mute rule left on nodes 2 and 3; the start check confirmed both clean"
		;;
	*)
		echo "usage: servicehealth.sh <all|heal>" >&2
		exit 2
		;;
esac
