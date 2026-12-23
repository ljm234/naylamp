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
#
# Usage: readindex.sh
#
# It builds and deploys nothing, and needs a cluster that cluster.sh has
# started. It first moves the leader to node 1. The client runs on host 1 with
# node 1, so that is the only leader it can still reach after the leader is cut
# off from its peers. Whatever isolation this run installs is healed by the exit
# trap on every path.
#
# The majority that the round needs is the one that CheckQuorum watches, so
# the cut stalls the read at once and makes the leader step down about two
# windows later. A short deadline could not tell one from the other over ssh.
# The readindex line can: it is written only for a confirmed round, so its
# absence says that the round was not confirmed, whether or not the node has
# stepped down.
#
# omnibus.sh runs this script inside its own audit, through four
# optional variables:
#
#   NAYLAMP_READINDEX_ID             the id of the seed write, 1 by default
#   NAYLAMP_READINDEX_VEC            its vector, which every search here asks
#                                    for; 1,0,0 by default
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

GATE_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=common.sh
source "${GATE_DIR}/common.sh"

# The settle waits are far above DEMOTE_BOUND_MS, the time that CheckQuorum
# takes to make a leader step down, which is about three election windows.
TICK_MS=10
ELECTION_TICKS=10
DEMOTE_BOUND_MS=$(( 3 * ELECTION_TICKS * TICK_MS ))
ELECT_TIMEOUT_S=15     # poll budget for a leader to appear after a restart
SETTLE_S=5             # let a role change and its readindex line settle in the log
READ_DEADLINE=8s       # the client's own budget for one linearizable read

# An election is random, so landing the leader on node 1 can take several
# restarts. A caller that loses more by giving up can ask for more tries, and
# omnibus.sh does.
RESTART_TRIES="${NAYLAMP_READINDEX_RESTART_TRIES:-8}"

# ---- the workload ----
SEED_ID="${NAYLAMP_READINDEX_ID:-1}"
SEED_VEC="${NAYLAMP_READINDEX_VEC:-1,0,0}"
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

# The registry of verdicts, as in tls.sh and checkquorum.sh.
VERDICTS=" "
EXPECTED=""
COMPLETED=0
CHECK_FAILED=0

note() { echo "gate: $*"; }
pass() { echo "gate: PASS $*"; }
stop() { echo "gate: STOP $*" >&2; exit 1; }
fail() { echo "gate: FAIL $*" >&2; CHECK_FAILED=1; }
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
# the run completed and every expected check passed.
emit_final_verdict() {
	local id v bad=""
	for id in ${EXPECTED}; do
		v="$(verdict_of "${id}")"
		printf 'gate: verdict %s = %s\n' "${id}" "${v}" >&2
		if [ "${v}" != pass ]; then bad="${bad} ${id}"; fi
	done
	if [ "${COMPLETED}" -ne 1 ]; then
		echo "gate: NOT A SUCCESS; the run did not reach a clean completion" >&2
		return 1
	fi
	if [ -n "${bad}" ]; then
		echo "gate: NOT A SUCCESS; checks without a passing verdict:${bad}" >&2
		return 1
	fi
	echo "gate: SUCCESS; every expected check passed" >&2
	return 0
}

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
	set +e
	heal_node1
	if ! emit_final_verdict; then
		[ "${rc}" -eq 0 ] && rc=1
	fi
	exit "${rc}"
}
trap cleanup EXIT INT TERM

# leader_role prints a node's last role line, empty if none yet. It returns 2
# when the host could not be read, which is not the same as having no role line:
# the read goes through read_on so a cut stream cannot pass for a whole answer.
leader_role() {
	local out
	out="$(read_on "$1" "0 1" 'grep -E "role=" naylamp/logs/node.log 2>/dev/null | tail -1')" || return 2
	printf '%s' "${out}"
}
role_of() { leader_role "$1" | grep -oE 'role=(follower|candidate|leader)' | tail -1 | cut -d= -f2 || true; }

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

# wait_for_leader polls until some node reports leader, within the elect budget.
wait_for_leader() {
	local t=0
	while [ "${t}" -lt "${ELECT_TIMEOUT_S}" ]; do
		[ -n "$(find_leader || true)" ] && return 0
		sleep 1; t=$((t + 1))
	done
	return 1
}

# ensure_leader_1 restarts the whole cluster until node 1 leads, up to a limit.
# The election is random and node 1 wins about one in three. The client can
# still reach only that leader once its peers are cut off.
ensure_leader_1() {
	local tries=0 L rc=0
	L="$(find_leader)" || rc=$?
	while [ "${L}" != 1 ]; do
		tries=$((tries + 1))
		[ "${tries}" -le "${RESTART_TRIES}" ] || return 1
		# When a host cannot be read, the note says so. The run can still end
		# well after it, and "there is no leader" would then be a false line
		# in its record.
		if [ "${rc}" -eq 2 ]; then
			note "the leader could NOT BE NAMED: a node's role line could not be read, which is not the same as there being no leader; redrawing (attempt ${tries}) to land it on node 1"
		elif [ -z "${L}" ]; then
			note "no node reports the leader role; redrawing (attempt ${tries}) to land it on node 1"
		else
			note "leader is on node ${L}; redrawing (attempt ${tries}) to land it on node 1"
		fi
		"${GATE_DIR}/cluster.sh" stop >/dev/null 2>&1 || true
		"${GATE_DIR}/cluster.sh" start >/dev/null 2>&1 || true
		wait_for_leader || return 1
		sleep "${SETTLE_S}"
		rc=0
		L="$(find_leader)" || rc=$?
	done
	return 0
}

# client_op runs one client operation on host 1 and adds exit=<code> to its
# output. The client exits 0 only on StatusOK, and 1 on a refusal or a timeout.
client_op() {
	local group="1=${PRIV[1]}:${NODE_PORT},2=${PRIV[2]}:${NODE_PORT},3=${PRIV[3]}:${NODE_PORT}"
	run_on 1 "cd naylamp && NAYLAMP_TLS_CERT=certs/node-${CLIENT_ID}.pem NAYLAMP_TLS_KEY=certs/node-${CLIENT_ID}-key.pem NAYLAMP_TLS_CA=certs/ca.pem ./bin/naylampd client -listen ${PRIV[1]}:${CLIENT_PORT} -group '${group}' $* ; echo exit=\$?" 2>&1
}

# served says whether the output of a client operation ends in exit=0.
served() { printf '%s' "$1" | grep -q 'exit=0$'; }
# refused says whether it ends in exit=1: no result, and not a failure to start.
refused() { printf '%s' "$1" | grep -q 'exit=1$'; }

# returned says whether the answer to a search names the seed id. The client
# exits 0 on StatusOK even when the answer is empty or holds other ids, so
# served alone is not enough. The pattern is closed on both sides, so that id=41
# does not match id=410.
returned() { printf '%s' "$1" | grep -qE "(^| )id=${SEED_ID}( |$)"; }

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
	if ! ensure_leader_1; then
		stop "RI.pre: could not land leadership on node 1 within ${RESTART_TRIES} redraws; the co-located client can only reach a node-1 leader once its peers are cut, so the red cannot run"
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
		stop "RI.pre: the seed write did not commit (no exit=0); the cluster is not serving, so a read test would mean nothing"
	fi
	local base_out
	base_out="$(client_op -op search -vec "${SEED_VEC}" -k 1 -deadline "${READ_DEADLINE}")"
	printf '%s\n' "${base_out}"
	if served "${base_out}" && returned "${base_out}"; then
		pass "RI.pre: a linearizable read was served on the healthy cluster and it came back with id=${SEED_ID}; the read path is live"
	elif served "${base_out}"; then
		fail "RI.pre: the read exited 0 but did not return id=${SEED_ID}; a StatusOK over the wrong result set is not a served read, and the instrument is not ready"
	else
		fail "RI.pre: a linearizable read was not served on the healthy cluster; the instrument is not ready"
	fi
	end_check RI.pre
}

# ---- green ------------------------------------------------------------------

green() {
	note "RI.green: with the majority intact, a linearizable read is served and a new readindex line appears, so the majority round confirmed before the answer"
	begin_check
	local ri_before ri_after out
	ri_before="$(readindex_count 1)" || {
		fail "RI.green: the readindex count on node 1 could not be read before the read; a baseline nobody read is not a baseline of 0"
		end_check RI.green
		return
	}
	out="$(client_op -op search -vec "${SEED_VEC}" -k 1 -deadline "${READ_DEADLINE}")"
	printf '%s\n' "${out}"
	sleep "${SETTLE_S}"
	ri_after="$(readindex_count 1)" || {
		fail "RI.green: the readindex count on node 1 could not be read after the read; the majority round cannot be attested either way"
		end_check RI.green
		return
	}
	if served "${out}" && returned "${out}" && [ "${ri_after:-0}" -gt "${ri_before:-0}" ]; then
		pass "RI.green: the read was served with id=${SEED_ID} in the answer and node 1 logged a new readindex line (${ri_before} -> ${ri_after}); the majority read-index round confirmed and only then was the read answered"
	elif ! served "${out}"; then
		fail "RI.green: the read was not served on a healthy majority (no exit=0); either the cluster lost its leader or the read path is broken"
	elif ! returned "${out}"; then
		fail "RI.green: the read exited 0 on a healthy majority but did not return id=${SEED_ID}; the round may well have confirmed, and the answer it gated was still not the datum, so this is not a read the gate can grade"
	else
		fail "RI.green: the read was served but no new readindex line appeared (${ri_before} -> ${ri_after}); the served read is not witnessed by a confirmed majority round, so the instrument cannot attest the property"
	fi
	end_check RI.green
}

# ---- red --------------------------------------------------------------------

red() {
	note "RI.red: with node 1 cut from its majority, the read is withheld AND no new readindex line appears, so the round never confirmed"
	begin_check
	# If node 1 cannot be read, the lead may still be there.
	local L rc=0 n1rc=0
	L="$(find_leader)" || rc=$?
	if [ "${L}" != 1 ]; then
		# find_leader returns 2 when any host was not read, and the question
		# here is about node 1, so node 1 is asked.
		leader_role 1 >/dev/null || n1rc=$?
		if [ "${n1rc}" -ne 0 ]; then
			fail "RI.red: node 1 could not be read before the cut, so whether office is still on it cannot be told either way; rerun"
		else
			fail "RI.red: leadership left node 1 before the cut (leader ${L:-no node}); rerun so the client can reach the isolated leader"
		fi
		end_check RI.red
		return
	fi
	local before after ri_before ri_after out
	before="$(role_of 1)"
	"${GATE_DIR}/partition.sh" apply 1
	ri_before="$(readindex_count 1)" || {
		fail "RI.red: the readindex count on node 1 could not be read after the cut; the red would be grading a comparison with no baseline"
		heal_node1
		end_check RI.red
		return
	}
	note "RI.red: node 1 isolated from nodes 2 and 3; issuing the read while it still holds office (demote bound about ${DEMOTE_BOUND_MS}ms)"
	out="$(client_op -op search -vec "${SEED_VEC}" -k 1 -deadline "${READ_DEADLINE}")"
	printf '%s\n' "${out}"
	sleep "${SETTLE_S}"
	ri_after="$(readindex_count 1)" || {
		fail "RI.red: the readindex count on node 1 could not be read after the wait; the withholding cannot be attested either way, and 0 equals 0 is not a pass"
		heal_node1
		end_check RI.red
		return
	}
	after="$(role_of 1)"
	if refused "${out}" && [ "${ri_after:-0}" -eq "${ri_before:-0}" ]; then
		pass "RI.red: the read was withheld (exit=1) and node 1 logged NO new readindex line (${ri_before} -> ${ri_after}), so the read-index round never confirmed. Node 1 role before=${before}, after=${after}: the absence of a confirmed round is the verdict, independent of whether the node has demoted"
	elif [ "${ri_after:-0}" -gt "${ri_before:-0}" ]; then
		fail "RI.red: a readindex line appeared while node 1 was cut from its majority (${ri_before} -> ${ri_after}); a read-index round confirmed without a reachable majority, which is a linearizability regression"
	elif served "${out}"; then
		fail "RI.red: the read was SERVED while node 1 was cut from its majority (exit=0); a linearizable read was answered without a confirmable quorum, which is a linearizability regression"
	else
		fail "RI.red: the read attempt exited neither 0 nor 1; a load or argument error, not a clean refusal, inspect the output"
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
		fail "RI.negative: no leader could be named after the heal; the cluster cannot serve the read this arm expects"
		end_check RI.negative
		return
	fi
	ri_before="$(readindex_count "${lead}")" || {
		fail "RI.negative: the readindex count on node ${lead} could not be read before the read; a baseline nobody read is not a baseline of 0"
		end_check RI.negative
		return
	}
	out="$(client_op -op search -vec "${SEED_VEC}" -k 1 -deadline "${READ_DEADLINE}")"
	printf '%s\n' "${out}"
	sleep "${SETTLE_S}"
	ri_after="$(readindex_count "${lead}")" || {
		fail "RI.negative: the readindex count on node ${lead} could not be read after the read; the recovered round cannot be attested either way"
		end_check RI.negative
		return
	}
	if served "${out}" && returned "${out}" && [ "${ri_after:-0}" -gt "${ri_before:-0}" ]; then
		pass "RI.negative: the healed cluster served the read again with id=${SEED_ID} in the answer and leader node ${lead} logged a new readindex line (${ri_before} -> ${ri_after}); the withholding was the partition, not the instrument"
	else
		fail "RI.negative: the healed cluster did not serve the read with id=${SEED_ID} and a fresh readindex line (served=$(served "${out}" && echo yes || echo no), returned id=$(returned "${out}" && echo yes || echo no), ${ri_before} -> ${ri_after}); the red is not attributable to the partition alone"
	fi
	end_check RI.negative
}

# ---- main -------------------------------------------------------------------

EXPECTED="RI.pre RI.green RI.red RI.negative"
heal_node1
precondition
green
red
negative
COMPLETED=1
