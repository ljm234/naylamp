#!/usr/bin/env bash
# cluster.sh: starts, stops and inspects the three node cluster over ssh.
# Usage: cluster.sh <start|stop|status|start-node N|stop-node N>
#
# Each node runs naylampd with its TLS material from the environment. It listens
# on its private ip, dials its two peers, and dials the client (id 90) back on
# host 1. start-node and stop-node act on one host: they relaunch a node that
# was killed, or move the leader off host 1. A node that is already running is
# not started again, and the exit status is then 1.
#
# NAYLAMP_GATE_NODE_FLAGS, if set, is added as it is to the command line of
# naylampd on every node. The service-health gate uses it to turn
# -service-health on in the whole fleet.
#
# NAYLAMP_GATE_PROGRAM, if set, is the program of naylamp/bin that the nodes run
# in place of naylampd. Its name has to begin with naylampd, by which stop and
# start know a node. The red arm of checkquorum.sh uses it.
#
# Whether a node runs is read from /proc/<pid>/exe and not from the pid alone.
# After a restart of the host, the number in the pid file may be the one of
# another process.
set -euo pipefail
export LC_ALL=C

GATE_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=common.sh
source "${GATE_DIR}/common.sh"

PROGRAM="${NAYLAMP_GATE_PROGRAM:-naylampd}"
case "${PROGRAM}" in
	*[!a-z-]*) echo "gate: NAYLAMP_GATE_PROGRAM is '${PROGRAM}', and only small letters and hyphens are taken" >&2; exit 2 ;;
	naylampd*) ;;
	*) echo "gate: NAYLAMP_GATE_PROGRAM is '${PROGRAM}', and it has to begin with naylampd" >&2; exit 2 ;;
esac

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
	#
	# A node that runs keeps its port, so a second one would end at once. Its
	# number would be in the pid file by then, and nothing could stop the first.
	run_on "$n" "cd naylamp || exit 1; pid=\$(cat naylampd.pid 2>/dev/null); case \"\$(readlink \"/proc/\${pid}/exe\")\" in */naylampd*) echo \"gate: node ${n} is already running (pid \${pid}), so it is not started again\" >&2; exit 1 ;; esac; NAYLAMP_TLS_CERT=certs/node-${n}.pem NAYLAMP_TLS_KEY=certs/node-${n}-key.pem NAYLAMP_TLS_CA=certs/ca.pem nohup ./bin/${PROGRAM} node -id ${n} -listen ${listen} -peers ${peers} -client ${client} -dir data -tick 10ms${extra} >> logs/node.log 2>&1 < /dev/null & echo \$! > naylampd.pid; sleep 1; echo node ${n} pid \$(cat naylampd.pid)"
}

stop_node() {
	local n="$1"
	echo "gate: stopping node ${n} on ${HOSTS[$n]}"
	run_on "$n" 'if [ ! -f naylamp/naylampd.pid ]; then echo "no pidfile on this host"; exit 0; fi; pid=$(cat naylamp/naylampd.pid); case "$(readlink "/proc/${pid}/exe")" in */naylampd*) ;; *) echo "node not running (pid ${pid})"; exit 0 ;; esac; kill -TERM "${pid}" 2>/dev/null; for _ in $(seq 1 20); do kill -0 "${pid}" 2>/dev/null || break; sleep 0.5; done; if kill -0 "${pid}" 2>/dev/null; then echo "node still running (pid ${pid})"; else echo "node stopped (pid ${pid})"; fi'
}

status_node() {
	local n="$1"
	printf 'node %s (%s): ' "$n" "${HOSTS[$n]}"
	run_on "$n" 'grep "role=" naylamp/logs/node.log 2>/dev/null | tail -1 | grep . || echo "no role line yet"'
}

cmd="${1:-}"
case "$cmd" in
	start)
		rc=0
		for n in "${NODE_IDS[@]}"; do launch_node "$n" || rc=1; done
		[ "${rc}" -eq 0 ] || { echo "gate: not every node was started" >&2; exit 1; }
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
