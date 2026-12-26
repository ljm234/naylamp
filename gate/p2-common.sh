#!/usr/bin/env bash
# p2-common.sh: what gate/p2.sh and gate/p2-preflight.sh have to agree on. It is
# not in common.sh, because that file exits with 2 when the addresses of the
# hosts are not set, and both scripts have a part that runs without hosts. This
# one sets variables and defines functions, and runs nothing. The last two
# functions ask a host, so they need common.sh as well.
#
# shellcheck disable=SC2034  # the scripts that load this file use what it sets

# P2_DIM is the width of the vectors. On the hosts p2-preflight.sh starts the
# nodes and p2.sh writes to them, and a node refuses a vector of another width.
# With two numbers the nodes would answer and elect a leader, and take no write.
#
# P2_NODE_FLAGS is that number in the form that gate/cluster.sh takes, in
# NAYLAMP_GATE_NODE_FLAGS.
P2_DIM=8
P2_NODE_FLAGS="-dim ${P2_DIM}"

# The loopback ports of a rehearsal, by node id and with slot 0 unused, and the
# ones of its clients. The mutant has ports of its own, so that its nodes do not
# wait for the others to stop and the two cannot be confused.
P2_NODE_PORTS=(0 19401 19402 19403)
P2_CLIENT_PORT=19490
P2_MUT_PORTS=(0 19411 19412 19413)
P2_MUT_CLIENT_PORT=19500

# P2_LEFTOVERS is what a run leaves on a host besides the data and the log of
# the real nodes: what belongs to the mutant, and the canary of the cut. p2.sh
# removes it when it ends, and p2-preflight.sh before a run, for a run that did
# not end.
P2_LEFTOVERS='naylamp/data-mutant naylamp/bin/naylampd-mutant naylamp/naylampd-mutant.pid naylamp/logs/mutant.log naylamp/canary.bin'

# sysrq_allows_reboot <value>: whether that value of /proc/sys/kernel/sysrq
# allows the restart. With 0 nothing is allowed, with 1 everything is, and above
# 1 it is a mask in which bit 7 (128) allows it.
sysrq_allows_reboot() {
	local v="$1"
	case "${v}" in
		''|*[!0-9]*) return 1 ;;
	esac
	[ "${v}" -eq 1 ] && return 0
	[ "${v}" -eq 0 ] && return 1
	[ $(( v & 128 )) -ne 0 ]
}

# busy_ports <port>...: the ones that cannot be used on loopback. It tries
# to take each one, so it also sees a port of another user, which lsof does not
# show without root.
busy_ports() {
	/usr/bin/python3 - "$@" <<'PY'
import socket, sys
busy = []
for port in sys.argv[1:]:
    s = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
    s.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
    try:
        s.bind(('127.0.0.1', int(port)))
    except OSError:
        busy.append(port)
    finally:
        s.close()
print(' '.join(busy))
PY
}

# live_replicas: the pids of the nodes of a rehearsal that are running, in one
# line. It goes by the path of the program, at the start of the command line, so
# it does not find whoever names it. With -ww ps prints the line whole, and not
# cut to the width of the terminal.
live_replicas() {
	ps -ww -A -o pid= -o args= | awk '$2 ~ /\/(p2-naylampd|naylampd-mutant)$/ && $3 == "node" { printf "%s ", $1 }'
}

# alive_on <n> <pid file>: whether the naylampd of that pid file is running on
# that host. It answers as ask_on: 0 yes, 1 no, 2 the host could not be read. It
# asks for the file that the process runs, because after a restart of the host
# the number may belong to another process.
alive_on() {
	ask_on "$1" "pid=\$(cat $2 2>/dev/null); [ -n \"\${pid}\" ] && readlink \"/proc/\${pid}/exe\" | grep -q '/naylampd'"
}

# stop_on <n> <pid file>: stops it, and kills it if it is still there ten
# seconds later. Whether it is gone is asked with alive_on afterwards.
stop_on() {
	alive_on "$1" "$2" || return 0
	ask_on "$1" "pid=\$(cat $2); kill \"\${pid}\"; for i in \$(seq 20); do kill -0 \"\${pid}\" || break; sleep 0.5; done; kill -9 \"\${pid}\"; true" || true
}
