#!/usr/bin/env bash
# common.sh: the configuration and the helpers that the gate scripts share.
# Every script that reaches the hosts loads it. build.sh does not, and neither
# does a rehearsal of p2.sh, because they work without hosts. It checks the
# environment variables the gate needs, names the one that is missing, and builds
# the tables of hosts that the other scripts index by node id.
#
# A question to a host goes through ask_on, read_on or alive_on, and never
# through run_on. A host that cannot answer is then recorded as unreadable, and
# not as clean. run_on is for actions, whose failure reports itself.
#
# shellcheck disable=SC2034  # the scripts that load this file use what it sets
set -euo pipefail

# GATE_DIR is the directory this file lives in, so the scripts work from any cwd.
GATE_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
OUT_DIR="${GATE_DIR}/out"
CERT_DIR="${OUT_DIR}/certs"
# shellcheck source=for-hosts.sh
source "${GATE_DIR}/for-hosts.sh"

# NODE_IDS are the three replica ids; CLIENT_ID is the routing client. The client
# always runs on host 1: the nodes dial it back by address, so a fixed host keeps
# that address stable, and it is wired at node launch.
NODE_IDS=(1 2 3)
CLIENT_ID=90
NODE_PORT=9401
CLIENT_PORT=9490

require_env() {
	local name="$1"
	if [ -z "${!name:-}" ]; then
		echo "gate: environment variable ${name} is required" >&2
		exit 2
	fi
}

require_env NAYLAMP_GATE_HOSTS
require_env NAYLAMP_GATE_PRIVATE
require_env NAYLAMP_GATE_KEY
: "${NAYLAMP_GATE_USER:=ubuntu}"

if [ ! -f "${NAYLAMP_GATE_KEY}" ]; then
	echo "gate: NAYLAMP_GATE_KEY ${NAYLAMP_GATE_KEY} is not a file" >&2
	exit 2
fi

# gate/common_red.sh runs the gates against a stub of ssh and a fleet that does
# not exist, with addresses from the ranges reserved for documentation (RFC
# 5737). Such an address in NAYLAMP_GATE_HOSTS is either that test or a mistake,
# so it is accepted only with NAYLAMP_RED_ARM=1. With that variable set, every
# gate says so on both streams, so that a run with a stubbed ssh is not taken
# for a real one.
case ",${NAYLAMP_GATE_HOSTS}," in
	*,192.0.2.*|*,198.51.100.*|*,203.0.113.*)
		if [ "${NAYLAMP_RED_ARM:-}" != 1 ]; then
			echo "gate: NAYLAMP_GATE_HOSTS holds an address reserved for documentation (RFC 5737), which only the tests of gate/ use; refusing to run" >&2
			exit 2
		fi
		;;
esac
if [ "${NAYLAMP_RED_ARM:-}" = 1 ]; then
	echo "gate: NAYLAMP_RED_ARM=1, so ssh may be a stub and the hosts may not exist; nothing that this run prints is evidence" >&2
	echo "gate: NAYLAMP_RED_ARM=1, so ssh may be a stub and the hosts may not exist; nothing that this run prints is evidence"
fi

# Split the comma lists into arrays indexed 1..3 by node id (index 0 unused). The
# order of both lists is ids 1,2,3.
IFS=',' read -r -a _pub <<< "${NAYLAMP_GATE_HOSTS}"
IFS=',' read -r -a _priv <<< "${NAYLAMP_GATE_PRIVATE}"
if [ "${#_pub[@]}" -ne 3 ] || [ "${#_priv[@]}" -ne 3 ]; then
	echo "gate: NAYLAMP_GATE_HOSTS and NAYLAMP_GATE_PRIVATE must each list exactly 3 comma separated addresses in id order 1,2,3" >&2
	exit 2
fi

declare -a HOSTS
declare -a PRIV
for _i in 0 1 2; do
	HOSTS[$((_i + 1))]="${_pub[$_i]}"
	PRIV[$((_i + 1))]="${_priv[$_i]}"
done

# ssh and scp with a non-interactive host key policy: a fresh instance is trusted
# on first contact and its key recorded, and BatchMode refuses any other prompt,
# so the scripts never block on one. ConnectTimeout limits only the connection.
# The two ServerAlive options end a session whose host has not answered for a
# minute: nothing closes the connection of a host that lost power, and ssh would
# wait on it for hours.
SSH_OPTS=(-o StrictHostKeyChecking=accept-new -o BatchMode=yes -o ConnectTimeout=10 -o ServerAliveInterval=10 -o ServerAliveCountMax=6 -i "${NAYLAMP_GATE_KEY}")

# run_on <node id> <command string>: run a command on that host over ssh. With
# -n, ssh does not read the input of the caller. Without it, a loop that reads a
# file and calls run_on would lose the rest of the file and end after one turn.
run_on() {
	local n="$1"
	shift
	ssh -n "${SSH_OPTS[@]}" "${NAYLAMP_GATE_USER}@${HOSTS[$n]}" "$@"
}

# start_on <node id> <command string>: the same in the background, with the pid
# of the ssh in STARTED. `run_on ... &` gives the pid of a shell around the ssh,
# and when that shell is ended the ssh stays, and so does what it runs on the
# host.
STARTED=""
start_on() {
	local n="$1"
	shift
	ssh -n "${SSH_OPTS[@]}" "${NAYLAMP_GATE_USER}@${HOSTS[$n]}" "$@" &
	# shellcheck disable=SC2034  # persist.sh reads it
	STARTED=$!
}

# ask_on <node id> <probe>: asks a yes or no question on that host and gives one
# of three answers. The probe runs with both streams dropped, and the remote
# shell prints which branch it took as a word:
#
#	return 0  yes: the probe exited 0
#	return 1  no: the probe exited with another status
#	return 2  the host could not be read
#
# The answer travels as a word because an exit status cannot carry three cases.
# ssh returns 255 when the connection fails, and run_on passes that on as if it
# were the status of the probe, so a host that is down would read as a host that
# answered no. Anything that is not one of the two words returns 2, and the
# caller has to treat it as a failure. The probe goes into the remote condition
# as it is, so it has to be a fixed text written by the caller and never built
# from data: a stray brace would close the group early, and the answer could
# come out as a yes.
ask_on() {
	local n="$1" probe="$2"
	local out
	out="$(run_on "${n}" "if { ${probe}; } >/dev/null 2>&1; then echo __ASK_ON_YES__; else echo __ASK_ON_NO__; fi" 2>/dev/null || true)"
	case "${out}" in
		__ASK_ON_YES__) return 0 ;;
		__ASK_ON_NO__)  return 1 ;;
		*)              return 2 ;;
	esac
}

# read_on <node id> <ok statuses> <command>: reads a value from that host and
# accepts it only if it arrived whole. The remote shell adds a last line with
# the exit status of the command. If ssh is cut in the middle that line is
# missing, so a truncated answer does not pass for a complete one. It prints the
# output of the command without that line, and:
#
#	return 0  the answer is whole and the status is one of the listed ones. A
#	          read with grep lists "0 1", because no match is a valid empty
#	          answer
#	return 2  the host could not be read, the answer was cut, or the command
#	          ended with another status
read_on() {
	local n="$1" okrc="$2"
	shift 2
	local out rc payload
	out="$(run_on "${n}" "$*; __read_on_rc=\$?; echo __READ_ON_EOF__\${__read_on_rc}" 2>/dev/null || true)"
	rc="${out##*__READ_ON_EOF__}"
	if [ "${rc}" = "${out}" ]; then
		return 2
	fi
	case " ${okrc} " in
		*" ${rc} "*) ;;
		*) return 2 ;;
	esac
	payload="${out%__READ_ON_EOF__*}"
	if [ -n "${payload}" ]; then
		printf '%s\n' "${payload%$'\n'}"
	fi
	return 0
}

# told_on <node id> <command>: runs it on that host and prints all that it says,
# and then a line exit=<status>. Its two outputs are joined there, because ssh
# brings them apart and that line could arrive before the end of the other one.
told_on() {
	run_on "$1" "exec 2>&1; $2; echo exit=\$?" 2>&1
}

# alive_on <node id> [pid file]: whether the naylampd of that pid file, which is
# the one of cluster.sh unless another is given, is running on that host. Returns
# 0 alive, 1 dead, 2 unreadable. It asks for the file that the process runs,
# because after a restart of the host the number may belong to another process.
alive_on() {
	ask_on "$1" "pid=\$(cat ${2:-naylamp/naylampd.pid} 2>/dev/null); [ -n \"\${pid}\" ] && readlink \"/proc/\${pid}/exe\" | grep -q '/naylampd'"
}

# stop_on <node id> <pid file>: stops it, and kills it if it is still there ten
# seconds later. Whether it is gone is asked with alive_on afterwards.
stop_on() {
	alive_on "$1" "$2" || return 0
	ask_on "$1" "pid=\$(cat $2); kill \"\${pid}\"; for i in \$(seq 20); do kill -0 \"\${pid}\" || break; sleep 0.5; done; kill -9 \"\${pid}\"; true" || true
}

# What say_run asks a host, which answers with four lines: its boot id, its system,
# its disk, and what runs there. A host that lacks one of the commands says that
# the answer is unknown.
#
# The sum of the packages names the version of a system better than its number,
# which stays the same for months. It is the sha256 of the list that dpkg-query
# prints with that format.
read -r -d '' ASK_WHAT_IT_IS <<'ASK' || true
cat /proc/sys/kernel/random/boot_id 2>/dev/null || echo unknown

system="$(. /etc/os-release 2>/dev/null && echo "${PRETTY_NAME}")"
packages="$(dpkg-query -W -f '${Package} ${Version} ${Architecture}\n' 2>/dev/null)"
[ -z "${packages}" ] || system="${system} with $(printf '%s\n' "${packages}" | grep -c .) packages (sha256 $(printf '%s\n' "${packages}" | sha256sum | cut -c1-16))"
box="$(systemd-detect-virt --container 2>/dev/null)"
vm="$(systemd-detect-virt --vm 2>/dev/null)"
case "${box:-unknown}/${vm}" in
	unknown/*) kind="a machine of unknown kind" ;;
	none/none) kind="a machine that is not virtual" ;;
	none/*) kind="a virtual machine (${vm})" ;;
	*) kind="a container (${box})" ;;
esac
where="$(. /etc/machine-info 2>/dev/null && echo "${LOCATION}")"
memory="$(awk '/^MemTotal/ { print int($2 / 1024) }' /proc/meminfo 2>/dev/null)"
echo "${system:-unknown system}, $(uname -srm), ${kind}${where:+ in ${where}}, $(getconf _NPROCESSORS_ONLN) processors, ${memory:-unknown} MB of memory"

set -- $(df -PT . 2>/dev/null | awk 'NR == 2')
number="$(awk -v at="${7:-}" '$5 == at { n = $3 } END { print n }' /proc/self/mountinfo 2>/dev/null)"
device="$(readlink -f "/sys/dev/block/${number:-none}" 2>/dev/null)"
[ -d "${device}" ] || device="$(readlink -f "/sys/class/block/${1##*/}" 2>/dev/null)"
[ ! -e "${device}/partition" ] || device="${device%/*}"
cache="$(cat "${device}/queue/write_cache" 2>/dev/null)"
options="$(awk -v at="${7:-}" '$2 == at { o = $4 } END { print o }' /proc/mounts 2>/dev/null)"
case "$(cat /proc/sys/vm/dirty_writeback_centisecs 2>/dev/null)" in
	0) writes="and its kernel writes nothing by the clock" ;;
	[1-9]*) writes="and its kernel writes by itself what has waited $(( $(cat /proc/sys/vm/dirty_expire_centisecs) / 100 )) s" ;;
	*) writes="and what its kernel writes by itself is unknown" ;;
esac
echo "its home is ${2:-unknown} on ${1:-an unknown device}, whose cache is ${cache:-unknown}, mounted with ${options:-unknown options}, ${writes}"

if [ -x naylamp/bin/naylampd ]; then
	runs="$(./naylamp/bin/naylampd version 2>/dev/null || echo "its naylampd does not say its commit")"
else
	runs="with no naylampd yet"
fi
echo "up $(cut -d. -f1 /proc/uptime 2>/dev/null) s, ${runs}"
ASK

# say_run <gate> [no-hosts]: prints what the record of a run has to name: the
# gate, the time, the commit of these scripts, and what each host is and runs. It
# decides nothing, and what cannot be read is said to be unknown. With no-hosts it
# asks them nothing. HOSTS_ARE keeps what the seal says of them.
#
# Two hosts with one boot id are one machine. The run says so, because then
# nothing that went between them crossed a network.
HOSTS_ARE=""
say_run() {
	local n out boot boots=" " one="" line
	echo "gate: $1 begins at $(date -u '+%Y-%m-%d %H:%M:%S') UTC"
	echo "gate: the scripts are of commit $(tree_commit)"
	HOSTS_ARE=""
	[ "${2:-}" != no-hosts ] || return 0
	for n in "${NODE_IDS[@]}"; do
		if ! out="$(read_on "$n" 0 "${ASK_WHAT_IT_IS}")"; then
			echo "gate: host ${n}: unknown, it could not be read"
			HOSTS_ARE="${HOSTS_ARE}host ${n}:      unknown, it could not be read"$'\n'
			continue
		fi
		boot="$(sed -n 1p <<< "${out}")"
		for line in 2 3; do
			echo "gate: host ${n}: $(sed -n "${line}p" <<< "${out}")"
			HOSTS_ARE="${HOSTS_ARE}host ${n}:      $(sed -n "${line}p" <<< "${out}")"$'\n'
		done
		echo "gate: host ${n}: boot ${boot}, $(sed -n 4p <<< "${out}")"
		case "${boots}" in *" ${boot} "*) [ "${boot}" = unknown ] || one=1 ;; esac
		boots="${boots}${boot} "
	done
	[ -z "${one}" ] || echo "gate: two of the hosts have the same boot id, so they are one machine, and what goes between them crosses no network"
}

# say_end: the time at which a run ended, for the exit trap.
say_end() { echo "gate: ended at $(date -u '+%Y-%m-%d %H:%M:%S') UTC, after ${SECONDS} s"; }

# tree_commit prints the commit of this tree, and whether it has changes on top.
tree_commit() {
	local sha
	sha="$(git -C "${GATE_DIR}/.." rev-parse HEAD 2>/dev/null)" || { printf 'unknown, because this is not a repository'; return 0; }
	printf '%s' "${sha}"
	[ -z "$(git -C "${GATE_DIR}/.." status --porcelain 2>/dev/null)" ] || printf ' with changes that are not committed'
}

# copy_to <node id> <local src> <remote dst relative to home>: scp a file up.
copy_to() {
	local n="$1" src="$2" dst="$3"
	scp "${SSH_OPTS[@]}" "${src}" "${NAYLAMP_GATE_USER}@${HOSTS[$n]}:${dst}"
}
