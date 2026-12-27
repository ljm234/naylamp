#!/usr/bin/env bash
# lab.sh: three hosts on one Linux machine, for the gates that cut no power.
# Each host is a network namespace with its own addresses, firewall, ssh server,
# processes and home. The gates reach them with the real ssh and cut them off
# with the real iptables, and nothing in the gates knows that they are there.
#
#   sudo ./gate/lab.sh up      makes the three hosts
#   eval "$(./gate/lab.sh env)"   sets the variables that the gates read
#   sudo ./gate/lab.sh down    removes them, with everything that runs in them
#
# The three hosts share one kernel, one disk and one clock. So a run here says
# that the gates work and that the nodes answer to a cut of the network. It says
# nothing about a loss of power or about the time a real network takes. Every
# gate prints the boot id of each host, and here the three are the same.
#
# It needs root, ip, iptables and sshd. The hosts log in as root with a key made
# here. Nothing outside this machine reaches them: their addresses are only on a
# bridge that has no other port.
set -euo pipefail
export LC_ALL=C

LAB=/var/lib/naylamp-lab
BRIDGE=naylamp0
NET=10.101.0
PRIVATE=10.102.0

name_of() { printf 'naylamp-%s' "$1"; }

need_root() {
	[ "$(id -u)" -eq 0 ] || { echo "lab: ${1} needs root: sudo ./gate/lab.sh ${1}" >&2; exit 2; }
}

print_env() {
	printf 'export NAYLAMP_GATE_HOSTS=%s.11,%s.12,%s.13\n' "${NET}" "${NET}" "${NET}"
	printf 'export NAYLAMP_GATE_PRIVATE=%s.11,%s.12,%s.13\n' "${PRIVATE}" "${PRIVATE}" "${PRIVATE}"
	printf 'export NAYLAMP_GATE_KEY=%s/key\n' "${LAB}"
	printf 'export NAYLAMP_GATE_USER=root\n'
	# The hosts are of the kind of this machine.
	case "$(uname -m)" in x86_64) echo 'export NAYLAMP_GATE_ARCH=amd64' ;; *) echo 'export NAYLAMP_GATE_ARCH=arm64' ;; esac
}

# down can be run at any time, also over a lab that was made half way.
down() {
	local i pid
	for i in 1 2 3; do
		for pid in $(ip netns pids "$(name_of "$i")" 2>/dev/null || true); do kill -9 "${pid}" 2>/dev/null || true; done
		# The kernel removes a namespace some time after its last process ends,
		# and its cable with it, so the cable is removed here.
		ip link del "nl${i}" 2>/dev/null || true
		ip netns del "$(name_of "$i")" 2>/dev/null || true
	done
	while iptables -D FORWARD -i "${BRIDGE}" -o "${BRIDGE}" -j ACCEPT 2>/dev/null; do :; done
	ip link del "${BRIDGE}" 2>/dev/null || true
	rm -rf -- "${LAB}"
}

# start_host <i>: the ssh server is the first process of the host, so when it
# ends, everything that ran there ends with it.
start_host() {
	local i="$1" ns dir
	ns="$(name_of "$i")"
	dir="${LAB}/${i}"
	mkdir -p "${dir}/home" "${dir}/tmp"
	chmod 700 "${dir}/home"
	chmod 1777 "${dir}/tmp"
	ip netns add "${ns}"
	ip link add "nl${i}" type veth peer name eth0 netns "${ns}"
	ip link set "nl${i}" master "${BRIDGE}" up
	ip -n "${ns}" link set lo up
	ip -n "${ns}" addr add "${NET}.1${i}/24" dev eth0
	ip -n "${ns}" addr add "${PRIVATE}.1${i}/24" dev eth0
	ip -n "${ns}" link set eth0 up
	# shellcheck disable=SC2016
	setsid ip netns exec "${ns}" unshare --mount --pid --fork --mount-proc bash -c '
		mount --bind "$1/home" /root && mount --bind "$1/tmp" /tmp && exec "$2" -D -e -f "$3/sshd_config"' \
		_ "${dir}" "$(command -v sshd)" "${LAB}" \
		> "${dir}/sshd.log" 2>&1 < /dev/null &
}

up() {
	local i t owner="${SUDO_USER:-root}"
	down
	mkdir -p "${LAB}" /run/sshd
	chmod 755 "${LAB}"
	ssh-keygen -q -t ed25519 -N '' -C naylamp-lab -f "${LAB}/key"
	ssh-keygen -q -t ed25519 -N '' -C naylamp-lab -f "${LAB}/host_key"
	chown "${owner}" "${LAB}/key"
	printf '%s\n' "HostKey ${LAB}/host_key" 'PermitRootLogin prohibit-password' 'PasswordAuthentication no' \
		"AuthorizedKeysFile ${LAB}/key.pub" 'UsePAM yes' 'MaxStartups 100' 'MaxSessions 100' 'PrintMotd no' \
		'PidFile none' 'Subsystem sftp internal-sftp' > "${LAB}/sshd_config"
	ip link add "${BRIDGE}" type bridge
	ip link set "${BRIDGE}" up
	ip addr add "${NET}.1/24" dev "${BRIDGE}"
	# Where the firewall of this machine also sees what crosses a bridge, and
	# docker turns that on and drops it, the hosts could not reach each other.
	iptables -I FORWARD 1 -i "${BRIDGE}" -o "${BRIDGE}" -j ACCEPT
	for i in 1 2 3; do start_host "$i"; done
	# The key of an earlier lab is of no use to the ssh of whoever runs the gates.
	for i in 1 2 3; do
		sudo -u "${owner}" -H ssh-keygen -R "${NET}.1${i}" >/dev/null 2>&1 || true
	done
	for i in 1 2 3; do
		t=0
		until ssh -n -o BatchMode=yes -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o LogLevel=ERROR -o ConnectTimeout=2 \
			-i "${LAB}/key" "root@${NET}.1${i}" true 2>/dev/null; do
			t=$((t + 1))
			[ "${t}" -lt 40 ] || { echo "lab: host ${i} does not answer:" >&2; cat "${LAB}/${i}/sshd.log" >&2; exit 1; }
			sleep 0.5
		done
		echo "lab: host ${i} answers at ${NET}.1${i}, with ${PRIVATE}.1${i} between the hosts"
	done
}

case "${1:-}" in
	up) need_root up; up ;;
	down) need_root down; down ;;
	env) print_env ;;
	*) echo "usage: lab.sh <up|env|down>" >&2; exit 2 ;;
esac
