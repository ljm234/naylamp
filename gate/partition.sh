#!/usr/bin/env bash
# partition.sh: isolates a node from its two peers with iptables, and heals it;
# or mutes only the answers of a node to the client, and unmutes it.
# Usage: partition.sh <apply|heal|status|mute|unmute> N
#
# apply makes the node drop what comes from its two peers, and each of them drop
# what comes from it, so nothing passes in either direction. The rules go at
# position 1 of INPUT and are not appended, so that they come before any rule the
# host already has, such as an ACCEPT for established connections. heal deletes
# the same rules with -D. The hosts need sudo without a password, which the ubuntu
# user of an EC2 image has.
#
# None of them is in OUTPUT, because the kernel gives the sender an error for a
# packet that is dropped there. TCP then tries again with the next write, and the
# links are back as soon as the rule is gone. A network that is away gives no
# error, and TCP waits longer each time.
#
# mute adds one OUTPUT rule that drops only the answers of the node to the
# client. The rule names the port of the client as well as its ip, because the
# client shares host 1 with node 1, and a rule by ip alone would also cut Raft
# to node 1. The muted node keeps its heartbeats and stays leader, and only its
# answers to the client are lost, so the client sees a target that is silent and
# not one that is down. unmute deletes that rule, and can be run more than once.
set -euo pipefail
export LC_ALL=C

GATE_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=common.sh
source "${GATE_DIR}/common.sh"

cmd="${1:-}"
n="${2:?gate: partition.sh needs an action and a node id, e.g. partition.sh apply 2}"

show_rules() {
	local x
	for x in "${NODE_IDS[@]}"; do
		echo "node ${x}:"
		run_on "$x" 'sudo iptables -L INPUT -n --line-numbers'
	done
}

apply_rules() {
	local x
	for x in "${NODE_IDS[@]}"; do
		if [ "$x" != "$n" ]; then
			echo "gate: dropping traffic between node ${n} and node ${x} (${PRIV[$x]})"
			run_on "$n" "sudo iptables -I INPUT 1 -s ${PRIV[$x]} -j DROP"
			run_on "$x" "sudo iptables -I INPUT 1 -s ${PRIV[$n]} -j DROP"
		fi
	done
}

heal_rules() {
	local x
	for x in "${NODE_IDS[@]}"; do
		if [ "$x" != "$n" ]; then
			echo "gate: restoring traffic between node ${n} and node ${x} (${PRIV[$x]})"
			run_on "$n" "sudo iptables -D INPUT -s ${PRIV[$x]} -j DROP"
			run_on "$x" "sudo iptables -D INPUT -s ${PRIV[$n]} -j DROP"
		fi
	done
}

# mute_rules drops only this node's replies to the client, and refuses node 1,
# which is co-located with the client and cannot have its ack path isolated by a
# rule aimed at the client ip.
mute_rules() {
	if [ "$n" = 1 ]; then
		echo "gate: refusing to mute node 1: it is co-located with the client on host 1, so a rule toward the client ip would also hit node 1 itself; only nodes 2 and 3 can have their ack path to the client muted" >&2
		exit 2
	fi
	echo "gate: muting node ${n} ack path to the client at ${PRIV[1]}:${CLIENT_PORT} (Raft heartbeats on ${NODE_PORT} preserved)"
	run_on "$n" "sudo iptables -I OUTPUT 1 -d ${PRIV[1]} -p tcp --dport ${CLIENT_PORT} -j DROP"
}

# unmute_rules deletes that one rule; the trailing tolerance makes it idempotent,
# so a teardown that runs when no rule is present is not an error.
unmute_rules() {
	echo "gate: unmuting node ${n} ack path to the client at ${PRIV[1]}:${CLIENT_PORT}"
	run_on "$n" "sudo iptables -D OUTPUT -d ${PRIV[1]} -p tcp --dport ${CLIENT_PORT} -j DROP 2>/dev/null || true"
}

# show_mute prints the client-ack drop rule if present, so mute and unmute can be
# verified the same way apply prints its rules.
show_mute() {
	run_on "$n" "sudo iptables -L OUTPUT -n --line-numbers | grep -E 'dpt:${CLIENT_PORT}' || echo '(no client-ack mute rule on node ${n})'"
}

case "$cmd" in
	apply)
		apply_rules
		echo "gate: the INPUT chain of each host after apply:"
		show_rules
		;;
	heal)
		heal_rules
		echo "gate: the INPUT chain of each host after heal:"
		show_rules
		;;
	status)
		echo "gate: the INPUT chain of each host:"
		show_rules
		;;
	mute)
		mute_rules
		echo "gate: OUTPUT chain on node ${n} after mute:"
		show_mute
		;;
	unmute)
		unmute_rules
		echo "gate: OUTPUT chain on node ${n} after unmute:"
		show_mute
		;;
	*)
		echo "usage: partition.sh <apply|heal|status|mute|unmute> N" >&2
		exit 2
		;;
esac
