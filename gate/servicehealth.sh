#!/usr/bin/env bash
# servicehealth.sh: checks on the three hosts that a leader that keeps its
# quorum but cannot answer the client gives up its place. The leader keeps its
# heartbeats and only its answers to the client are dropped, which CheckQuorum
# does not see. With the feature on, the leader steps down at its own term, a
# peer takes over, and the client is served while the rule that drops the
# answers is still there. With it off, the leader stays and the operation is
# never served. A client that hears no node for a moment, because its own link
# is down, must take the lead from nobody.
#
# The feature is turned on in two places at once. -service-health on the node
# allows the step-down, and -service-health on the client drives a load over one
# router that asks the nodes who leads when the leader does not answer, and
# tells them that it does not hear the one that they name. Either one alone does
# not recover, so the gate always turns on both, the node through cluster.sh and
# the client through its own wrapper.
#
# Only the answers of the leader to the client are dropped. The client shares
# the ip of host 1 with node 1, so a rule for the client in the other direction
# would also cut Raft to node 1. Cutting one node off from the client in both
# directions, or every node at once, is tested only in the simulation
# (engine/naylamp/servicehealth_dst_test.go).
#
# The times come from the tick, which is 10 ms on the nodes and on the client,
# and from the constants of the engine:
#
#   the client hears nothing for 25 ticks, and asks who leads       0.25 s
#   the others answer and the leader does not, for 120 more         1.2 s
#   the others are told so and tell the leader, for 20 more         0.2 s
#   one of them is elected in 15 more                               0.15 s
#   and the client learns it when it asks again, within 10 more     0.1 s
#
# The second one is so long because every client here begins when the leader is
# muted, and has to open its connections. With one that the leader has served it
# takes half of that.
#
# A real cluster adds the time of the network and of the disks, and an election
# can have to be repeated. When the client begins, against the clock of the
# leader, is what a defect here can depend on. That is why the leader is muted
# several times, each with a client that begins at a moment of its own, and why
# no round has more than a few seconds.
#
# The load is one write every 20 ms at most: five in each election timeout,
# whatever the disks could take. In every other round with the leader muted it
# is a hundred callers at once, each with a write every second and a half. They
# begin spread over that time, so while the client finds out that it hears
# nothing, the leader goes on getting writes, committing them and answering
# them.
#
# A leader can also lose the lead for something that nobody did here, when a
# disk stalls for longer than the others wait for it. Its log says for what it
# was, and a try in which that came first says nothing of this signal, so it is
# made again, and the run shows what the nodes said.
#
# Every check registers a verdict, and one that did not run counts as not
# passed. Each phase clears naylamp/data and naylamp/logs on the three hosts
# and first moves the leader to node 2 or 3, so that no line of an earlier
# phase is counted. At the end the nodes run with the feature off again, as
# cluster.sh starts them, also when the run stops before.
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
LOAD_EVERY_MS=20

BITE_S=3                # seconds of a write to the muted leader, to see that the rule works
RETAIN_S=15             # and to see that the leader stays with the feature off
NEG_LOAD_S=40           # of the load over a leader that is not muted
DEAF_LONG=(3.5)          # seconds in which the client hears no node
DEAF_TWICE=(0.4 0.2 0.2) # or in which it does not, then does, and then does not
DEAF_ROUNDS=3           # times that it is so with each of them
DEAF_LOAD_S=(12 6)      # of the load around each, which begins a second before
ROUNDS=10               # times that the leader is muted with the feature on
ROUND_S=5               # and the seconds of the load in each
MANY=100                # callers in every other one
MANY_EVERY_MS=1500      # and how often each of them writes
TRIES=3                 # times that a try can say nothing, before it is a failure
NOTHING=5               # and the same for the rounds of SH.positive, in all of them

# The load writes the same id every time. Each write is a new operation of the
# router, and committing it again changes nothing.
MARKER_ID=411
VEC=1,0,0

# rule_of <node>: the rule that this gate puts on that host. On host 1, where
# the client is, it drops all that comes to the client. On the others it is the
# one of partition.sh mute, and drops what the node answers to the client.
rule_of() {
	if [ "$1" = 1 ]; then
		printf 'INPUT -p tcp --dport %s -j DROP' "${CLIENT_PORT}"
	else
		printf 'OUTPUT -d %s -p tcp --dport %s -j DROP' "${PRIV[1]}" "${CLIENT_PORT}"
	fi
}

# teardown removes any of those rules, and repeats the delete until there is
# none, so that it also clears what an earlier run left. It runs at the start
# and from the exit trap.
teardown() {
	local n
	for n in "${NODE_IDS[@]}"; do
		run_on_ok "$n" "while sudo iptables -D $(rule_of "$n") 2>/dev/null; do :; done"
	done
}

# verify_unmuted says whether those rules are gone. teardown ignores the errors
# of its deletes, because a missing rule is not an error, and a delete that
# failed would not be seen before the hygiene check. It prints the nodes that
# still have the rule or that could not be read, and returns non-zero when
# there are any.
verify_unmuted() {
	local n ar bad=""
	for n in "${NODE_IDS[@]}"; do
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

# STARTED_HERE is 1 from the first time that this gate starts the nodes until it
# has started them for the last time, with the feature off.
STARTED_HERE=0

# cleanup runs on every exit path. It unmutes, starts the nodes with the feature
# off when the run did not get to do it, prints the verdicts, and makes the exit
# status non-zero when the run did not pass whole.
cleanup() {
	local rc=$?
	trap '' INT TERM   # a second signal would leave the hosts half cleaned
	set +e
	teardown
	if [ "${STARTED_HERE}" -eq 1 ]; then
		echo "gate: starting the nodes again with the feature off"
		export NAYLAMP_GATE_NODE_FLAGS=""
		"${GATE_DIR}/cluster.sh" stop >/dev/null 2>&1
		"${GATE_DIR}/cluster.sh" start >/dev/null 2>&1 || echo "gate: WARNING: not every node was started; run cluster.sh stop and cluster.sh start" >&2
	fi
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

# leader_count prints how many role=leader lines a node has logged. A peer that
# takes over raises it above the count from before the mute, so one that led
# before is not taken for the new one.
leader_count() {
	local c
	c="$(read_on "$1" "0 1" 'grep -cE "role=leader" naylamp/logs/node.log 2>/dev/null')" || return 2
	printf '%s' "${c}" | tr -dc '0-9'
}

# mute_installed asks whether the rule is there, so that no verdict is read
# after a mute that did not take: 0 it is, 1 it is not, 2 the host could
# not be read.
mute_installed() {
	ask_on "$1" "sudo iptables -C $(rule_of "$1")"
}

# runs_plain asks whether the node runs, and without -service-health. One that
# did not end when it was told to still runs as it did before.
runs_plain() {
	ask_on "$1" "words=\"\$(tr '\\0' ' ' < \"/proc/\$(cat naylamp/naylampd.pid)/cmdline\")\" && case \"\${words}\" in *naylampd*-service-health*) false ;; *naylampd*) ;; *) false ;; esac"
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

# field prints the number of a key=NNN that the client printed, or nothing when
# the key is not there. That is for the check to say, and must not end the run.
field() {
	printf '%s\n' "$2" | { grep -oE "$1=[0-9]+" || true; } | tail -1 | cut -d= -f2
}

# ---- client wrappers --------------------------------------------------------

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

# client_reach <seconds> <callers> <milliseconds>: runs the load on host 1 for
# that time, with that many callers and a write of each of them as often as
# that, through one router that lives for the whole of it and is ticked at the
# pace of the nodes. It adds exit=N to the output, which is 0 when every caller
# was served. The count is one more than fit in the time, so it is the time that
# ends the load. Node 1 is the first of the group and does not lead, so the
# first attempt reaches a healthy node that sends it on.
client_reach() {
	client_op -op put -id "${MARKER_ID}" -vec "${VEC}" -service-health -tick "${TICK_MS}ms" -deadline "${1}s" -parallel "$2" -every "${3}ms" -count "$(($1 * 1000 / $3 + 1))"
}

# client_deaf <seconds> <seconds>...: the same with one caller, for the first of
# those times. After a second, the rule of host 1 is there for the next one,
# away for the one after it, and so on. It adds deaf_pkts=N, the packets that
# the rule dropped the first time.
client_deaf() {
	local load="$1" rule what="sleep 1" there=0 count s
	shift
	rule="$(rule_of 1)"
	count="sudo iptables -L INPUT -v -n -x | awk '/DROP/ && /dpt:${CLIENT_PORT}/ {print \"deaf_pkts=\" \$1; exit}'"
	for s in "$@"; do
		there=$((1 - there))
		if [ "${there}" -eq 1 ]; then
			what="${what}; sudo iptables -I ${rule}; sleep ${s}; ${count}; sudo iptables -D ${rule}"
			count=true
		else
			what="${what}; sleep ${s}"
		fi
	done
	run_on 1 "${what}" &
	client_reach "${load}" 1 "${LOAD_EVERY_MS}"
	wait
}

# client_single runs one operation on host 1 with the feature off, with the
# leader first in the group and a deadline, and adds exit=N to the output.
client_single() {
	local L="$1" dl="$2" group
	group="$(group_leader_first "$L")"
	told_on 1 "cd naylamp && NAYLAMP_TLS_CERT=certs/node-${CLIENT_ID}.pem NAYLAMP_TLS_KEY=certs/node-${CLIENT_ID}-key.pem NAYLAMP_TLS_CA=certs/ca.pem ./bin/naylampd client -listen ${PRIV[1]}:${CLIENT_PORT} -group '${group}' -op put -id ${MARKER_ID} -vec ${VEC} -deadline ${dl}"
}

# ---- starting and moving the cluster ----

# prepare_phase starts a clean cluster with the extra flags given for the nodes,
# none or -service-health, and moves the leader to node 2 or 3. The flags reach
# the nodes through cluster.sh, which reads NAYLAMP_GATE_NODE_FLAGS. It returns
# non-zero if no leader lands off node 1.
prepare_phase() {
	local flags="$1"
	export NAYLAMP_GATE_NODE_FLAGS="${flags}"
	STARTED_HERE=1
	"${GATE_DIR}/cluster.sh" stop >/dev/null 2>&1 || true
	wipe_hosts
	"${GATE_DIR}/cluster.sh" start >/dev/null 2>&1 || true
	wait_for_leader || true # and move_leader_to starts it again
	move_leader_to 2 3 || return 1
	return 0
}

# mute_it <node> <check>: mutes that node, and ends the run when the rule is not
# there after it.
mute_it() {
	local ar=0
	"${GATE_DIR}/partition.sh" mute "$1" >/dev/null
	mute_installed "$1" || ar=$?
	case "${ar}" in
		0) ;;
		1) stop "$2: the mute rule is not present on node $1 after applying it" ;;
		*) stop "$2: node $1 could not be read after applying the mute" ;;
	esac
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
	note "SH.pre: ready, leader is node $(leader_name)"
}

# held <check> <seconds>: the feature off, the leader muted, and a client that
# tries one write for that time. The leader has to stay, the write must not be
# served, and the rule has to count packets, which also shows that a new TCP
# connection does not get around it. No node may lose the lead for this signal,
# which is off. SH.bite does it for a moment, before the checks that use the
# rule, and SH.attribution for several times as long as the feature takes to
# recover, with no heal.
#
# What the nodes lost is counted before the leader is looked for, here and in
# the rounds below. So a lead that moves in between counts too.
held() {
	local check="$1" seconds="$2" try L lost after for_client out ex pkts
	note "${check}: feature off (the deployed default), the leader muted for ${seconds}s; it stays, and the write is not served"
	begin_check
	for ((try = 1; try <= TRIES; try++)); do
		prepare_phase "" || stop "${check}: the leader was not on node 2 or 3 after ${RESTART_TRIES} restarts"
		lost="$(lost_in_all)" || stop "${check}: the log of a node could not be read before the mute"
		L="$(find_leader || true)"
		if [ -z "$L" ] || [ "$L" = 1 ]; then
			show_roles
			note "${check}: the lead moved before the mute, so try ${try} of ${TRIES} says nothing"
			continue
		fi
		mute_it "$L" "${check}"
		note "${check}: leader is node ${L}, and it is muted; holding one write against it"
		out="$(client_single "$L" "${seconds}s")" || true # a connection that is cut says no exit
		printf '%s\n' "${out}"
		ex="$(field exit "${out}")"
		pkts="$(mute_pkts "$L")" || pkts=unread
		"${GATE_DIR}/partition.sh" unmute "$L" >/dev/null 2>&1 || true
		after="$(lost_in_all)" || after=unread
		for_client="$(lost_in_all client)" || for_client=unread
		[ "${for_client}" = 0 ] && [ "${after}" != "${lost}" ] && [ "${after}" != unread ] || break
		show_roles
		note "${check}: node ${L} lost the lead, and nothing here takes it away, so try ${try} of ${TRIES} says nothing"
	done
	if [ "${try}" -gt "${TRIES}" ]; then
		fail "${check}: the leader lost the lead by itself in each of ${TRIES} tries; these hosts are too slow for a tick of ${TICK_MS} ms"
	elif [ "${for_client}" != 0 ] && [ "${for_client}" != unread ]; then
		fail "${check}: a node lost the lead for this signal, and it is off"
		show_roles
	elif [ "${ex:-}" != 1 ] || [ "${after}" = unread ] || [ "${for_client}" = unread ] || [ "${pkts}" = unread ] || [ "${pkts:-0}" -eq 0 ] || ! alive_on "$L"; then
		fail "${check}: expected a write with exit 1, DROP packets above 0, and node ${L} running and in the lead (got exit=${ex:-none} pkts=${pkts:-0} and lost the lead ${lost} times before and ${after} after)"
		show_roles
	else
		pass "${check}: with the feature off the muted leader ${L} kept the lead for ${seconds}s, the rule dropped ${pkts} packets, and the write was not served (exit ${ex})"
	fi
	end_check "${check}"
}

# negative: a healthy cluster with the feature on, no mute, and a load whose
# first attempt reaches a follower. Every operation must be served, and no node
# may lose the lead for this signal. One can lose it for another reason, when a
# disk stalls for longer than the others wait for their leader. That is not what
# is asked here, and the verdict says how many times it was. A stall that leaves
# writes without an answer too makes the load be tried again.
negative() {
	note "SH.negative: healthy cluster, feature on, no mute; the signal takes the lead from no node, and every operation is served"
	prepare_phase "-service-health" || stop "SH.negative: the leader was not on node 2 or 3 after ${RESTART_TRIES} tries with the feature on"
	begin_check
	local try before out ex served attempted whole after for_client n
	for ((try = 1; try <= TRIES; try++)); do
		move_leader_to 2 3 || stop "SH.negative: the leader was not on node 2 or 3 after ${RESTART_TRIES} restarts"
		before="$(lost_in_all)" || stop "SH.negative: the log of a node could not be read before the load"
		note "SH.negative: leader is node $(find_leader || true); driving ${NEG_LOAD_S}s of load"
		out="$(client_reach "${NEG_LOAD_S}" 1 "${LOAD_EVERY_MS}")" || true # a connection that is cut says no exit
		printf '%s\n' "${out}"
		ex="$(field exit "${out}")"
		served="$(field served "${out}")"
		attempted="$(field attempted "${out}")"
		# The load ends at its deadline, so its last operation can be cut off. One
		# operation less than the number attempted is accepted, and no more.
		whole=1
		if [ "${ex:-}" != 0 ] || [ "${served:-0}" -lt 1 ] || [ "$((attempted - served))" -gt 1 ]; then whole=0; fi
		if ! after="$(lost_in_all)" || ! for_client="$(lost_in_all client)"; then
			after=unread
			break
		fi
		[ "${whole}" -eq 0 ] && [ "${for_client}" -eq 0 ] && [ "${after}" -gt "${before}" ] || break
		show_roles
		note "SH.negative: a node lost the lead while writes waited, and not for this signal, so try ${try} of ${TRIES} says nothing"
	done
	if [ "${try}" -gt "${TRIES}" ]; then
		fail "SH.negative: a node lost the lead for something else while writes waited in each of ${TRIES} tries; these hosts are too slow for a tick of ${TICK_MS} ms"
	elif [ "${whole}" -eq 0 ]; then
		fail "SH.negative: expected exit 0, and every operation served but for the last one (got exit=${ex:-none} served=${served:-none} attempted=${attempted:-none})"
	fi
	if [ "${after}" = unread ]; then
		fail "SH.negative: the log of a node could not be read, so it is not known whether the signal took the lead from it"
	elif [ "${for_client}" -ne 0 ]; then
		fail "SH.negative: a node lost the lead for this signal, and nothing was muted"
	fi
	for n in "${NODE_IDS[@]}"; do
		alive_on "$n" || fail "SH.negative: node ${n} is not running, or it could not be read"
	done
	if [ "${CHECK_FAILED}" -eq 0 ]; then
		[ "${after}" -eq "${before}" ] || show_roles
		pass "SH.negative: in ${NEG_LOAD_S}s of load every operation was served (${served}/${attempted}, the last one can be cut off), and no node lost the lead for this signal; for another reason, $((after - before)) times"
	else
		show_roles
	fi
	end_check SH.negative
}

# deaf: the feature on, a leader that is not muted, and a client that hears no
# node for a while, DEAF_ROUNDS times for a long one and DEAF_ROUNDS times for
# two short ones. When the rule is gone, the connections of the nodes are not
# back at the same time, because TCP sends again what was lost after a wait that
# doubles each time: in Linux after about 0.2, 0.6, 1.5 and 3.2 seconds. The
# transport closes a connection after 5. So with DEAF_LONG between the last two,
# the one of the leader, which was the first to lose something, is back more
# than a second after the others. With DEAF_TWICE the rule is there again when
# that one tries for the second time, and the others work in between. The signal
# must not take the lead from it, and the client has to be served again.
deaf() {
	local long="for ${DEAF_LONG[0]}s" twice="for ${DEAF_TWICE[0]}s and ${DEAF_TWICE[2]}s, ${DEAF_TWICE[1]}s apart"
	note "SH.deaf: feature on, no mute, and a client that hears no node ${long} in ${DEAF_ROUNDS} rounds, and ${twice} in as many; the signal takes the lead from no node, and the client is served again"
	prepare_phase "-service-health" || stop "SH.deaf: the leader was not on node 2 or 3 after ${RESTART_TRIES} restarts with the feature on"
	begin_check
	local round at before after out ex served pkts
	local -a times
	for ((round = 1; round <= 2 * DEAF_ROUNDS; round++)); do
		at="SH.deaf, round ${round}"
		times=("${DEAF_LOAD_S[0]}" "${DEAF_LONG[@]}")
		[ "$((round % 2))" -eq 1 ] || times=("${DEAF_LOAD_S[1]}" "${DEAF_TWICE[@]}")
		before="$(lost_in_all client)" || stop "${at}: the log of a node could not be read before the load"
		out="$(client_deaf "${times[@]}")"
		printf '%s\n' "${out}"
		ex="$(field exit "${out}")"
		served="$(field served "${out}")"
		pkts="$(field deaf_pkts "${out}")"
		if ! after="$(lost_in_all client)"; then
			fail "${at}: the log of a node could not be read after the load, so it is not known whether the signal took the lead from it"
		elif [ "${after}" -ne "${before}" ]; then
			fail "${at}: a node lost the lead for this signal, and it was the client that heard nobody"
		fi
		[ "${pkts:-0}" -gt 0 ] || fail "${at}: the rule dropped no packet"
		# In the second before the rule there is time for half of these.
		if [ "${ex:-}" != 0 ] || [ "${served:-0}" -le "$((2 * 1000 / LOAD_EVERY_MS))" ]; then
			fail "${at}: the client was not served again (exit ${ex:-none} served=${served:-none})"
		fi
		if [ "${CHECK_FAILED}" -ne 0 ]; then
			show_roles
			break
		fi
	done
	if [ "${CHECK_FAILED}" -eq 0 ]; then
		pass "SH.deaf: the client heard no node ${long} in ${DEAF_ROUNDS} rounds, and ${twice} in as many; no node lost the lead for this signal, and the client was served again"
	fi
	end_check SH.deaf
}

# positive: the feature on, and ROUNDS times a leader that is muted, over the
# same cluster, with one caller and with many in turns. Every round has to end
# well.
positive() {
	note "SH.positive: feature on, and the leader muted ${ROUNDS} times, with one caller and with ${MANY} in turns; each time it steps down and a peer serves them all"
	prepare_phase "-service-health" || stop "SH.positive: the leader was not on node 2 or 3 after ${RESTART_TRIES} restarts with the feature on"
	begin_check
	local round=1 nothing=0 rc waits="" load
	while [ "${round}" -le "${ROUNDS}" ]; do
		move_leader_to 2 3 || stop "SH.positive: the leader was not on node 2 or 3 after ${RESTART_TRIES} restarts, before round ${round}"
		load=(1 "${LOAD_EVERY_MS}")
		[ "$((round % 2))" -eq 1 ] || load=("${MANY}" "${MANY_EVERY_MS}")
		rc=0
		one_round "SH.positive, round ${round}" "${load[@]}" || rc=$?
		case "${rc}" in
			0)
				round=$((round + 1))
				waits="${waits} ${WAITED_MS}"
				;;
			2)
				nothing=$((nothing + 1))
				[ "${nothing}" -lt "${NOTHING}" ] || fail "SH.positive: the leader lost the lead by itself in ${nothing} rounds; these hosts are too slow for a tick of ${TICK_MS} ms"
				;;
		esac
		if [ "${CHECK_FAILED}" -ne 0 ]; then
			show_roles
			break
		fi
	done
	if [ "${CHECK_FAILED}" -eq 0 ]; then
		pass "SH.positive: in each of ${ROUNDS} rounds, with one caller and with ${MANY} in turns, the muted leader left for this signal, another node took the lead, and every caller was served with the rule still in place; the first answer came after${waits} ms"
	fi
	end_check SH.positive
}

# one_round <name> <callers> <milliseconds>: mutes the leader and has that many
# callers write for ROUND_S seconds, each of them as often as that. The leader
# has to lose the lead because the client does not hear it, another node has to
# take it and keep it, and every caller has to be served, with the rule there
# until the last write. It leaves in WAITED_MS when the first answer came. It
# returns 1 when something of this failed, and 2 when the round says nothing,
# because some leader lost the lead for another reason.
WAITED_MS=""
one_round() {
	local at="$1" L n newl="" ex out lost signals signal lost_after signals_after signal_after pkts left lc ar=0
	local -a lead_base
	lost="$(lost_in_all)" || stop "${at}: the log of a node could not be read before the load"
	signals="$(lost_in_all client)" || stop "${at}: the log of a node could not be read before the load"
	L="$(find_leader || true)"
	{ [ -n "$L" ] && [ "$L" != 1 ]; } || { note "${at}: the lead moved before the mute, so this round says nothing"; return 2; }
	signal="$(lost_count "$L" client)" || stop "${at}: the log of node ${L} could not be read before the load"
	for n in "${NODE_IDS[@]}"; do
		lead_base[n]="$(leader_count "$n")" || stop "${at}: the log of node ${n} could not be read before the load"
	done
	mute_it "$L" "${at}"

	out="$(client_reach "${ROUND_S}" "$2" "$3")"
	printf '%s\n' "${out}"
	ex="$(field exit "${out}")"
	WAITED_MS="$(field after_ms "${out}")"
	mute_installed "$L" || ar=$?
	pkts="$(mute_pkts "$L")" || pkts=unread
	"${GATE_DIR}/partition.sh" unmute "$L" >/dev/null 2>&1 || true
	if lost_after="$(lost_in_all)" && signals_after="$(lost_in_all client)" && signal_after="$(lost_count "$L" client)"; then
		if [ "$((signals_after - signals))" -ne "$((signal_after - signal))" ]; then
			fail "${at}: a node that was not muted lost the lead for this signal"
		elif [ "${signal_after}" -eq "${signal}" ] && [ "${lost_after}" -eq "${lost}" ]; then
			fail "${at}: the log of node ${L} has no new line with lost=client, so the muted leader did not step down"
		elif [ "$((lost_after - lost))" -ne 1 ] || [ "${signal_after}" -eq "${signal}" ]; then
			show_roles
			note "${at}: the lead was lost for something else too, $((lost_after - lost)) times in all, so this round says nothing"
			return 2
		fi
	else
		fail "${at}: the log of a node could not be read after the load, so it is not known which of them stepped down"
	fi
	left="$(field left_out "${out}")"
	[ "${ex:-}" = 0 ] || fail "${at}: callers that were not served in ${ROUND_S}s: ${left:-unknown} of $2 (exit ${ex:-none})"
	for n in "${NODE_IDS[@]}"; do
		[ "$n" != "$L" ] || continue
		if ! lc="$(leader_count "$n")"; then
			fail "${at}: the log of node ${n} could not be read after the load, so it is not known whether it took the lead"
		elif [ "${lc}" -gt "${lead_base[n]}" ]; then
			newl="$n"
		fi
	done
	[ -n "${newl}" ] || fail "${at}: no node other than ${L} took the lead"
	[ "${ar}" -eq 0 ] || fail "${at}: the rule was not on node ${L} after the load, or it could not be read"
	{ [ "${pkts}" != unread ] && [ "${pkts:-0}" -gt 0 ]; } || fail "${at}: the rule on node ${L} dropped no packet, or its counter could not be read (${pkts:-0})"
	[ "${CHECK_FAILED}" -eq 0 ] || return 1
	note "${at}: node ${L} lost the lead and node ${newl} took it; callers: $2, the first of them served after ${WAITED_MS} ms; packets dropped: ${pkts}"
}

# hygiene: the rules are gone from the three hosts, which ran one binary to the
# end, and the nodes run with the feature off again. Their logs stay.
hygiene() {
	note "SH.hygiene: rules removed from the three hosts, one binary across the fleet, and the nodes started with the feature off"
	begin_check
	teardown
	local n ar clean=1 leftover="" was="${FIRST_DIGEST}"
	record_binary_digests
	export NAYLAMP_GATE_NODE_FLAGS=""
	"${GATE_DIR}/cluster.sh" stop >/dev/null 2>&1 || true
	"${GATE_DIR}/cluster.sh" start >/dev/null 2>&1 || true
	STARTED_HERE=0
	wait_for_leader || fail "SH.hygiene: no leader within ${ELECT_TIMEOUT_S}s of starting the nodes with the feature off"
	for n in "${NODE_IDS[@]}"; do
		runs_plain "$n" || fail "SH.hygiene: node ${n} does not run with the feature off, or it could not be read"
	done
	for n in "${NODE_IDS[@]}"; do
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
	if [ "${clean}" -ne 1 ] || [ "${SAME_BINARY}" != 1 ] || [ -z "${was}" ] || [ "${FIRST_DIGEST}" != "${was}" ]; then
		fail "SH.hygiene: a rule remained on node(s)${leftover:- none}, or the fleet was not homogeneous (same_binary=${SAME_BINARY} digest=${was:-none} at the start and ${FIRST_DIGEST:-none} at the end); a node marked unreadable could not be read"
	elif [ "${CHECK_FAILED}" -eq 0 ]; then
		pass "SH.hygiene: no rule of this gate remains on any host, all three ran the same naylampd to the end (sha256 ${was}), and they run with the feature off again"
	fi
	end_check SH.hygiene
}

# ---- main ----

teardown
left="$(verify_unmuted || true)"
if [ -n "${left}" ]; then
	stop "servicehealth: the hosts are not free of the rules of this gate at the start:${left}. Check them and run 'servicehealth.sh heal'"
fi

cmd="${1:-all}"
case "$cmd" in
	all)
		note "times: a tick of ${TICK_MS} ms, a write every ${LOAD_EVERY_MS} ms at most, ${NEG_LOAD_S}s of load with nobody muted, $((2 * DEAF_ROUNDS)) in which the client hears nobody for a while, ${RETAIN_S}s with the leader muted and the feature off, and ${ROUNDS} rounds of ${ROUND_S}s with it on, in turns with one caller and with ${MANY}, each of these with a write every ${MANY_EVERY_MS} ms"
		EXPECTED="SH.bite SH.negative SH.deaf SH.attribution SH.positive SH.hygiene"
		say_run "servicehealth.sh all"
		pre
		held SH.bite "${BITE_S}"
		negative
		deaf
		held SH.attribution "${RETAIN_S}"
		positive
		hygiene
		COMPLETED=1
		;;
	heal)
		note "removed any rule of this gate that was left on the hosts; the start check confirmed them clean"
		;;
	*)
		echo "usage: servicehealth.sh <all|heal>" >&2
		exit 2
		;;
esac
