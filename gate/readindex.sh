#!/usr/bin/env bash
# readindex.sh: checks on the three hosts that a linearizable read is served
# only after the leader confirms with a majority that it still leads, and that
# it is withheld when that round cannot complete.
#
# A client search is a linearizable read. The node registers it with
# RequestRead, which takes the current commit index as the read index and sends
# the followers an append with a read context. confirmRead releases the read
# only after a majority answers that round, and the node serves the search only
# when the applied state has reached the read index (see beginClientSearch in
# engine/naylamp/node.go).
#
# When a round is confirmed the daemon logs "readindex ctx=<c> index=<i>" (see
# the ticker in engine/cmd/naylampd/node.go). The script looks for that line as
# well as for the answer, so its verdict is about the round itself and not about
# the loss of the majority.
#
#   green     with the majority intact, a client search is served (exit 0), the
#             answer names the seed id, and a new readindex line appears
#             (RI.green). The id counts because the client exits 0 with an empty
#             answer too
#   red       with the leader cut off from its majority, the same search is not
#             served (exit 1) and no new readindex line appears (RI.red)
#   negative  after the heal, with no partition, the read is served again, with
#             the id and the line (RI.negative)
#   held      the red one again, over nodes that are built without the quorum
#             check. The leader that is cut off stays the leader, and it has to
#             withhold the read all the same (RI.held)
#
# Usage: readindex.sh <all|short>
#
# short leaves RI.held out. omnibus.sh uses it, because what it audits later
# should not have been in the hands of another program.
#
# It needs a cluster that cluster.sh has started. It first moves the leader to
# node 1. The client runs on host 1 with node 1, so that is the only leader it can
# still reach after the leader is cut off from its peers. Whatever isolation this
# run installs is healed by the exit trap on every path.
#
# RI.held is there because the majority that the round needs is also the one that
# CheckQuorum watches. The cut stalls the read at once and makes the leader step
# down between two and three windows later, which is before a client can be
# started over ssh. So in RI.red the read may be withheld only because node 1 is
# no longer the leader. In RI.held it still is, and nothing but the round that no
# majority answers can withhold it.
#
# omnibus.sh runs this script inside its own audit, through four
# optional variables:
#
#   NAYLAMP_READINDEX_ID             the id of the seed write, 1 by default
#   NAYLAMP_READINDEX_VEC            its vector, which every search here asks
#                                    for; 3,1,2 by default. No other gate writes
#                                    one in that direction, so what they left in
#                                    the cluster is never nearer than the seed
#   NAYLAMP_READINDEX_MANIFEST       a local file that gets a line for the seed
#                                    write; none by default
#   NAYLAMP_READINDEX_RESTART_TRIES  how many restarts to try for a leader on
#                                    node 1, 8 by default
#
# The id is an input because omnibus.sh compares its committed log with a
# manifest of what its client sent. An id that the manifest does not name reads
# there as a phantom, and the value of an id with an unanswered operation is
# not checked. So the caller names the id, and this script reports how its own
# write ended.
set -euo pipefail
export LC_ALL=C

GATE_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=common.sh
source "${GATE_DIR}/common.sh"
# shellcheck source=verdicts.sh
source "${GATE_DIR}/verdicts.sh"
# shellcheck source=cluster-common.sh
source "${GATE_DIR}/cluster-common.sh"
# shellcheck source=mutant.sh
source "${GATE_DIR}/mutant.sh"

# The settle waits are far above DEMOTE_BOUND_MS, the longest that CheckQuorum
# takes to make a leader step down: three election windows.
TICK_MS=10
ELECTION_TICKS=10
DEMOTE_BOUND_MS=$(( 3 * ELECTION_TICKS * TICK_MS ))
SETTLE_S=5             # let a role change and its readindex line settle in the log
READ_DEADLINE=8s       # the client's own budget for one linearizable read

# An election is random, so landing the leader on node 1 can take several
# restarts. A caller that loses more by giving up can ask for more tries, and
# omnibus.sh does.
RESTART_TRIES="${NAYLAMP_READINDEX_RESTART_TRIES:-8}"

# ---- the workload ----
SEED_ID="${NAYLAMP_READINDEX_ID:-1}"
SEED_VEC="${NAYLAMP_READINDEX_VEC:-3,1,2}"
ACK_MANIFEST="${NAYLAMP_READINDEX_MANIFEST:-}"

# The inputs are checked here. Otherwise a bad one would reach the client,
# the seed write would be refused, and the script would report a cluster that
# does not serve.
#
# The vector is checked for its form and not for its width. Only the node knows
# how many components it takes, and it says so when it refuses one.
case "${SEED_ID}" in
	''|*[!0-9]*) echo "gate: NAYLAMP_READINDEX_ID must be digits only, got '${SEED_ID}'" >&2; exit 2 ;;
esac
case "${RESTART_TRIES}" in
	''|*[!0-9]*) echo "gate: NAYLAMP_READINDEX_RESTART_TRIES must be digits only, got '${RESTART_TRIES}'" >&2; exit 2 ;;
esac
case "${SEED_VEC}" in
	''|*[!0-9.,-]*) echo "gate: NAYLAMP_READINDEX_VEC must be a comma separated vector, got '${SEED_VEC}'" >&2; exit 2 ;;
esac

# heal_node1 removes any isolation from node 1. It repeats each delete until
# there is no rule left, so a missing or a repeated rule does not stop it.
# `partition.sh heal` would stop at the first missing rule and leave the rest
# of a partial apply in place. It runs at the start, in the red check and from
# the exit trap.
heal_node1() {
	local x
	for x in 2 3; do
		run_on 1 "while sudo iptables -D INPUT -s ${PRIV[$x]} -j DROP 2>/dev/null; do :; done; while sudo iptables -D OUTPUT -d ${PRIV[$x]} -j DROP 2>/dev/null; do :; done" >/dev/null 2>&1 || true
	done
	return 0
}

# cleanup runs on every exit path. It heals, prints the verdicts, and makes the
# exit status non-zero when the run did not pass whole.
cleanup() {
	local rc=$?
	trap '' INT TERM   # a second signal would leave the hosts half cleaned
	set +e
	[ -n "${EXPECTED}" ] || exit "${rc}"   # a wrong subcommand, and nothing was done
	heal_node1
	end_mutant
	if ! emit_final_verdict; then
		[ "${rc}" -eq 0 ] && rc=1
	fi
	say_end
	exit "${rc}"
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

# readindex_count prints how many readindex lines a node has logged. A count
# that goes up across a read means that a majority confirmed the round. It
# returns 2 when the count cannot be read, because that is not a count of 0.
# grep exits 1 when there is no such line yet, which is a valid 0.
readindex_count() {
	local c
	c="$(read_on "$1" "0 1" 'grep -cE "readindex " naylamp/logs/node.log 2>/dev/null')" || return 2
	printf '%s' "${c}" | tr -dc '0-9'
}

# The log is appended to across restarts, so a node that was stopped keeps its
# last role line, and that line may say leader. alive_on, from common.sh, says
# whether the node is running.

# record_ack adds the seed write to the manifest of the caller, with how it
# ended, and does nothing when no manifest was named. It is called when the
# write was answered and when it was not: a write that was sent and is missing
# from the manifest would read there as an id nobody wrote. The searches write
# nothing, so this is the only line.
record_ack() {
	[ -n "${ACK_MANIFEST}" ] || return 0
	printf 'put %s %s %s\n' "${SEED_ID}" "${SEED_VEC}" "$1" >> "${ACK_MANIFEST}"
}

# ---- precondition -----------------------------------------------------------

precondition() {
	note "RI.pre: cluster of three healthy, leader relocated onto node 1, seed id=${SEED_ID} vec=${SEED_VEC} written, one linearizable read served"
	begin_check
	wait_for_leader || stop "RI.pre: no leader; run cluster.sh start and wait until cluster.sh status shows a leader"
	if ! move_leader_to 1; then
		stop "RI.pre: the leader was not on node 1 after ${RESTART_TRIES} tries. The client runs on that host, and once its peers are cut it can only reach a leader there"
	fi
	note "RI.pre: leader is node $(find_leader)"
	# client_op ends its remote command with echo exit=$?, so the outcome of the
	# operation is in the text, and a non-zero status here means that ssh
	# failed. With set -e that would end the script between the write and
	# record_ack, and the write would be missing from the manifest.
	local put_out
	put_out="$(client_op -op put -id "${SEED_ID}" -vec "${SEED_VEC}" -deadline 20s || true)"
	printf '%s\n' "${put_out}"
	if served "${put_out}"; then
		record_ack confirmed
	else
		record_ack uncertain
		stop "RI.pre: the seed write did not commit (no exit=0), so the cluster is not serving"
	fi
	local base_out
	base_out="$(client_op -op search -vec "${SEED_VEC}" -k 1 -deadline "${READ_DEADLINE}")"
	printf '%s\n' "${base_out}"
	if served "${base_out}" && found "${SEED_ID}" "${base_out}"; then
		pass "RI.pre: a linearizable read was served on the healthy cluster and it came back with id=${SEED_ID}"
	elif served "${base_out}"; then
		fail "RI.pre: the read exited 0 and did not return id=${SEED_ID}"
	else
		fail "RI.pre: a linearizable read was not served on the healthy cluster"
	fi
	end_check RI.pre
}

# ---- green ------------------------------------------------------------------

green() {
	note "RI.green: with the majority intact, a linearizable read is served and a new readindex line appears, so the majority round confirmed before the answer"
	begin_check
	local ri_before ri_after out
	ri_before="$(readindex_count 1)" || {
		fail "RI.green: the count of readindex lines on node 1 could not be read before the read"
		end_check RI.green
		return
	}
	out="$(client_op -op search -vec "${SEED_VEC}" -k 1 -deadline "${READ_DEADLINE}")"
	printf '%s\n' "${out}"
	sleep "${SETTLE_S}"
	ri_after="$(readindex_count 1)" || {
		fail "RI.green: the count of readindex lines on node 1 could not be read after the read"
		end_check RI.green
		return
	}
	if served "${out}" && found "${SEED_ID}" "${out}" && [ "${ri_after:-0}" -gt "${ri_before:-0}" ]; then
		pass "RI.green: the read was served with id=${SEED_ID} in the answer and node 1 logged a new readindex line (${ri_before} -> ${ri_after}); the majority read-index round confirmed and only then was the read answered"
	elif ! served "${out}"; then
		fail "RI.green: the read was not served on a healthy majority (no exit=0); either the cluster lost its leader or the read path is broken"
	elif ! found "${SEED_ID}" "${out}"; then
		fail "RI.green: the read exited 0 on a healthy majority and did not return id=${SEED_ID}"
	else
		fail "RI.green: the read was served and no new readindex line appeared (${ri_before} -> ${ri_after}), so nothing shows that a majority confirmed it"
	fi
	end_check RI.green
}

# ---- red --------------------------------------------------------------------

red() {
	note "RI.red: with node 1 cut from its majority, the read is withheld and no new readindex line appears, so the round never confirmed"
	begin_check
	# If node 1 cannot be read, the lead may still be there.
	local L rc=0 n1rc=0
	L="$(find_leader)" || rc=$?
	if [ "${L}" != 1 ]; then
		# find_leader returns 2 when any host was not read, and the question
		# here is about node 1, so node 1 is asked.
		leader_role 1 >/dev/null || n1rc=$?
		if [ "${n1rc}" -ne 0 ]; then
			fail "RI.red: node 1 could not be read before the cut, so it is not known whether it is still the leader; run this again"
		else
			fail "RI.red: node 1 was no longer the leader before the cut (leader ${L:-no node}); run this again"
		fi
		end_check RI.red
		return
	fi
	local before after ri_before ri_after out
	before="$(role_of 1)"
	"${GATE_DIR}/partition.sh" apply 1
	ri_before="$(readindex_count 1)" || {
		fail "RI.red: the count of readindex lines on node 1 could not be read after the cut"
		heal_node1
		end_check RI.red
		return
	}
	note "RI.red: node 1 is cut from nodes 2 and 3; sending the read while it is still the leader, which lasts about ${DEMOTE_BOUND_MS}ms"
	out="$(client_op -op search -vec "${SEED_VEC}" -k 1 -deadline "${READ_DEADLINE}")"
	printf '%s\n' "${out}"
	sleep "${SETTLE_S}"
	ri_after="$(readindex_count 1)" || {
		fail "RI.red: the count of readindex lines on node 1 could not be read after the wait"
		heal_node1
		end_check RI.red
		return
	}
	after="$(role_of 1)"
	if refused "${out}" && [ "${ri_after:-0}" -eq "${ri_before:-0}" ]; then
		pass "RI.red: the read was withheld (exit=1) and node 1 logged no new readindex line (${ri_before} -> ${ri_after}), so no majority confirmed it. The role of node 1 was [${before}] before and [${after}] after"
	elif [ "${ri_after:-0}" -gt "${ri_before:-0}" ]; then
		fail "RI.red: a readindex line appeared while node 1 was cut from its majority (${ri_before} -> ${ri_after}), so a read was confirmed with no majority in reach, which breaks linearizability"
	elif served "${out}"; then
		fail "RI.red: the read was served while node 1 was cut from its majority (exit=0), which breaks linearizability"
	else
		fail "RI.red: the read exited neither 0 nor 1, so the client did not start, because of its certificates, its address or its arguments; see the output"
	fi
	heal_node1
	end_check RI.red
}

# ---- negative control -------------------------------------------------------

negative() {
	note "RI.negative: after heal, a healthy cluster serves the read and logs its readindex line again, so the red came from the partition and not from a broken read path"
	begin_check
	wait_for_leader || { fail "RI.negative: no leader after heal within ${ELECT_TIMEOUT_S}s"; end_check RI.negative; return; }
	sleep "${SETTLE_S}"
	local ri_before ri_after out lead
	lead="$(find_leader || true)"
	if [ -z "${lead}" ]; then
		fail "RI.negative: no leader could be named after the heal"
		end_check RI.negative
		return
	fi
	ri_before="$(readindex_count "${lead}")" || {
		fail "RI.negative: the count of readindex lines on node ${lead} could not be read before the read"
		end_check RI.negative
		return
	}
	out="$(client_op -op search -vec "${SEED_VEC}" -k 1 -deadline "${READ_DEADLINE}")"
	printf '%s\n' "${out}"
	sleep "${SETTLE_S}"
	ri_after="$(readindex_count "${lead}")" || {
		fail "RI.negative: the count of readindex lines on node ${lead} could not be read after the read"
		end_check RI.negative
		return
	}
	if served "${out}" && found "${SEED_ID}" "${out}" && [ "${ri_after:-0}" -gt "${ri_before:-0}" ]; then
		pass "RI.negative: the healed cluster served the read again with id=${SEED_ID} in the answer and leader node ${lead} logged a new readindex line (${ri_before} -> ${ri_after}), so what withheld the read was the partition"
	else
		fail "RI.negative: the healed cluster did not serve the read with id=${SEED_ID} and a fresh readindex line (served=$(served "${out}" && echo yes || echo no), returned id=$(found "${SEED_ID}" "${out}" && echo yes || echo no), ${ri_before} -> ${ri_after}), so the partition may not be what withheld the read"
	fi
	end_check RI.negative
}

# ---- the leader that does not step down --------------------------------------

held() {
	note "RI.held: over nodes without the quorum check, node 1 is cut from its majority and stays the leader, and it withholds the read"
	start_mutant naylampd-no-quorum-check naylamp/node.go 'raftOpts.CheckQuorum = true' 'raftOpts.CheckQuorum = false' \
		|| stop "RI.held: the nodes without the quorum check did not start"
	wait_for_leader || stop "RI.held: no leader within ${ELECT_TIMEOUT_S}s over the nodes without the quorum check"
	move_leader_to 1 || stop "RI.held: the leader was not on node 1 after ${RESTART_TRIES} tries"
	begin_check
	local before after ri_before ri_after out
	"${GATE_DIR}/partition.sh" apply 1
	sleep "${SETTLE_S}"
	before="$(role_of 1)"
	ri_before="$(readindex_count 1)" || {
		fail "RI.held: the count of readindex lines on node 1 could not be read after the cut"
		heal_node1
		end_check RI.held
		return
	}
	note "RI.held: node 1 has been cut from nodes 2 and 3 for ${SETTLE_S}s, far more than the ${DEMOTE_BOUND_MS}ms in which the check would take its place away, and its role is [${before}]; sending the read"
	out="$(client_op -op search -vec "${SEED_VEC}" -k 1 -deadline "${READ_DEADLINE}")"
	printf '%s\n' "${out}"
	ri_after="$(readindex_count 1)" || {
		fail "RI.held: the count of readindex lines on node 1 could not be read after the read"
		heal_node1
		end_check RI.held
		return
	}
	after="$(role_of 1)"
	if [ "${before}" != leader ] || [ "${after}" != leader ]; then
		fail "RI.held: node 1 did not stay the leader (role [${before}] before the read and [${after}] after), so this says nothing about the read"
	elif refused "${out}" && [ "${ri_after:-0}" -eq "${ri_before:-0}" ]; then
		pass "RI.held: node 1 was the leader before and after, and it withheld the read (exit=1) with no new readindex line (${ri_before} -> ${ri_after}), because no majority answered its round"
	elif served "${out}" || [ "${ri_after:-0}" -gt "${ri_before:-0}" ]; then
		fail "RI.held: a leader with no majority confirmed or answered a read (readindex lines ${ri_before} -> ${ri_after}, served=$(served "${out}" && echo yes || echo no)), which breaks linearizability"
	else
		fail "RI.held: the read exited neither 0 nor 1, so the client did not start, because of its certificates, its address or its arguments; see the output"
	fi
	heal_node1
	end_check RI.held
}

# ---- main -------------------------------------------------------------------

cmd="${1:-}"
case "${cmd}" in
	all) EXPECTED="RI.pre RI.green RI.red RI.negative RI.held" ;;
	short) EXPECTED="RI.pre RI.green RI.red RI.negative" ;;
	*) echo "usage: readindex.sh <all|short>" >&2; exit 2 ;;
esac
say_run "readindex.sh ${cmd}"
heal_node1
precondition
green
red
negative
[ "${cmd}" = short ] || held
COMPLETED=1
