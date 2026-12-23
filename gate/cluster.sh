#!/usr/bin/env bash
# cluster.sh: starts, stops and inspects the three node cluster over ssh.
# Usage: cluster.sh <start|stop|status|start-node N|stop-node N>
#
# Each node runs naylampd with its TLS material from the environment. It listens
# on its private ip, dials its two peers, and dials the client (id 90) back on
# host 1. start-node and stop-node act on one host: they relaunch a node that
# was killed, or move the leader off host 1.
#
# NAYLAMP_GATE_NODE_FLAGS, if set, is added as it is to the command line of
# naylampd on every node. The service-health gate uses it to turn
# -service-health on in the whole fleet.
set -euo pipefail

GATE_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=common.sh
source "${GATE_DIR}/common.sh"

launch_node() {
	local n="$1" peers="" j listen client extra
	for j in "${NODE_IDS[@]}"; do
		if [ "$j" != "$n" ]; then
			[ -n "$peers" ] && peers="${peers},"
			peers="${peers}${j}=${PRIV[$j]}:${NODE_PORT}"
		fi
	done
	listen="${PRIV[$n]}:${NODE_PORT}"
	client="${CLIENT_ID}=${PRIV[1]}:${CLIENT_PORT}"
	# The extra flags take a leading space only when there are some, so that an
	# empty variable adds nothing to the command line.
	extra="${NAYLAMP_GATE_NODE_FLAGS:-}"
	[ -n "${extra}" ] && extra=" ${extra}"
	echo "gate: starting node ${n} on ${HOSTS[$n]} (listen ${listen}, peers ${peers}, client ${client})${extra:+, extra flags${extra}}"
	# nohup detaches the node. Its input comes from /dev/null and its output
	# goes to the log, which frees the ssh channel so that this returns. The pid
	# is recorded for kill and stop.
	#
	# The log is appended to and never truncated. The failure scenarios relaunch
	# nodes, and the log is the only record of which node was leader at which
	# term. A gate that reads the whole file to collect the terms clears the log
	# and the data directory together, so that both cover the same run. Nothing
	# here bounds the growth of the log: the gates that wipe the data clear it,
	# or the operator does.
	run_on "$n" "cd naylamp || exit 1; NAYLAMP_TLS_CERT=certs/node-${n}.pem NAYLAMP_TLS_KEY=certs/node-${n}-key.pem NAYLAMP_TLS_CA=certs/ca.pem nohup ./bin/naylampd node -id ${n} -listen ${listen} -peers ${peers} -client ${client} -dir data -tick 10ms${extra} >> logs/node.log 2>&1 < /dev/null & echo \$! > naylampd.pid; sleep 1; echo node ${n} pid \$(cat naylampd.pid)"
}

stop_node() {
	local n="$1"
	echo "gate: stopping node ${n} on ${HOSTS[$n]}"
	run_on "$n" 'if [ -f naylamp/naylampd.pid ]; then pid=$(cat naylamp/naylampd.pid); kill -TERM "$pid" 2>/dev/null || true; for _ in $(seq 1 20); do kill -0 "$pid" 2>/dev/null || break; sleep 0.5; done; if kill -0 "$pid" 2>/dev/null; then echo "node still running (pid $pid)"; else echo "node stopped (pid $pid)"; fi; else echo "no pidfile on this host"; fi'
}

status_node() {
	local n="$1"
	printf 'node %s (%s): ' "$n" "${HOSTS[$n]}"
	run_on "$n" 'grep -E "role=" naylamp/logs/node.log 2>/dev/null | tail -1 || echo "no role line yet"'
}

cmd="${1:-}"
case "$cmd" in
	start)
		for n in "${NODE_IDS[@]}"; do launch_node "$n"; done
		echo "gate: all nodes launched; run cluster.sh status until a leader appears"
		;;
	stop)
		for n in "${NODE_IDS[@]}"; do stop_node "$n"; done
		;;
	status)
		for n in "${NODE_IDS[@]}"; do status_node "$n"; done
		;;
	start-node)
		launch_node "${2:?gate: start-node needs a node id}"
		;;
	stop-node)
		stop_node "${2:?gate: stop-node needs a node id}"
		;;
	*)
		echo "usage: cluster.sh <start|stop|status|start-node N|stop-node N>" >&2
		exit 2
		;;
esac
