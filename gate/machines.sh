#!/usr/bin/env bash
# machines.sh: three virtual machines on one Linux machine, for the gates that
# cut the power. Each has its own kernel, memory, disk and clock. When a gate
# restarts one with sysrq, what was only in its memory is gone, as it is when
# any machine loses its power. Their kernels write nothing by the clock, so what
# no program has synced goes with it, however long it has been there. The gates
# reach them over ssh, like any other three hosts.
#
#   sudo ./gate/machines.sh up      makes the three machines and starts them
#   eval "$(./gate/machines.sh env)"   sets the variables that the gates read
#   sudo ./gate/machines.sh down    stops them and removes all that up made
#
# What they share is the computer: its processor, its disk and the time that it
# has for each. So a run here says what is left after a loss of power, and says
# nothing about how long a network between three places takes.
#
# It needs root, KVM (/dev/kvm), qemu, mmdebstrap and e2fsprogs. The system of
# the machines is Ubuntu 24.04, from the packages that its archive has that
# day; up leaves a list of them with their versions. Nothing outside this
# machine reaches them, and they reach nothing outside it.
#
# NAYLAMP_MACHINES_ACCEL=tcg runs them without KVM, some ten times slower. It
# is for looking at this script on a machine that has none. A gate has its own
# limits of time, and may not meet them there.
set -euo pipefail
export LC_ALL=C

BASE=/var/lib/naylamp-machines
BRIDGE=naylampvm
NET=10.103.0
PRIVATE=10.104.0
CPUS="${NAYLAMP_MACHINES_CPUS:-2}"
MEMORY="${NAYLAMP_MACHINES_MB:-3584}"
ACCEL="${NAYLAMP_MACHINES_ACCEL:-kvm}"

say() { echo "machines: $*"; }
stop() { echo "machines: $*" >&2; exit 1; }
need_root() {
	[ "$(id -u)" -eq 0 ] || { echo "machines: ${1} needs root: sudo ./gate/machines.sh ${1}" >&2; exit 2; }
}

print_env() {
	printf 'export NAYLAMP_GATE_HOSTS=%s.11,%s.12,%s.13\n' "${NET}" "${NET}" "${NET}"
	printf 'export NAYLAMP_GATE_PRIVATE=%s.11,%s.12,%s.13\n' "${PRIVATE}" "${PRIVATE}" "${PRIVATE}"
	printf 'export NAYLAMP_GATE_KEY=%s/key\n' "${BASE}"
	printf 'export NAYLAMP_GATE_USER=ubuntu\n'
	printf 'export NAYLAMP_GATE_ARCH=%s\n' "${ARCH}"
}

# What differs between the two kinds of machine that this runs on.
case "$(uname -m)" in
	x86_64)
		ARCH=amd64 QEMU=qemu-system-x86_64 TTY=ttyS0
		MACHINE=q35
		MIRROR=http://archive.ubuntu.com/ubuntu
		SECURITY=http://security.ubuntu.com/ubuntu ;;
	aarch64)
		ARCH=arm64 QEMU=qemu-system-aarch64 TTY=ttyAMA0
		MACHINE=virt,gic-version=max
		MIRROR=http://ports.ubuntu.com/ubuntu-ports
		SECURITY=${MIRROR} ;;
	*) stop "this is a $(uname -m), and the machines are made for x86_64 and aarch64" ;;
esac
case "${ACCEL}" in
	kvm) CPU=host ;;
	*) CPU=max ;;
esac

# down can be run at any time, also over machines that were made half way.
down() {
	local i pid tries
	for i in 1 2 3; do
		pid="$(cat "${BASE}/${i}.pid" 2>/dev/null || true)"
		case "$(readlink "/proc/${pid:-none}/exe" 2>/dev/null || true)" in
			*/qemu-system-*)
				kill -9 "${pid}" 2>/dev/null || true
				tries=0
				while [ -e "/proc/${pid}/exe" ] && [ "${tries}" -lt 100 ]; do sleep 0.1; tries=$((tries + 1)); done ;;
		esac
		ip link del "nlvm${i}" 2>/dev/null || true
	done
	while iptables -D FORWARD -i "${BRIDGE}" -o "${BRIDGE}" -j ACCEPT 2>/dev/null; do :; done
	ip link del "${BRIDGE}" 2>/dev/null || true
	rm -rf -- "${BASE}"
}

# make_system: the folder with the system, the same for the three. It is made
# from the packages of the archive, whose signatures mmdebstrap checks.
make_system() {
	local root="${BASE}/system" i
	mmdebstrap --quiet --variant=minbase --aptopt='APT::Install-Recommends "false"' \
		--keyring=/usr/share/keyrings/ubuntu-archive-keyring.gpg \
		--include=linux-image-virtual,systemd-sysv,udev,openssh-server,sudo,python3-minimal,iptables,iproute2,procps,tcpdump,netcat-openbsd,openssl \
		noble "${root}" \
		"deb ${MIRROR} noble main universe" \
		"deb ${MIRROR} noble-updates main universe" \
		"deb ${SECURITY} noble-security main universe"
	chroot "${root}" useradd --create-home --shell /bin/bash ubuntu
	echo 'ubuntu ALL=(ALL) NOPASSWD:ALL' > "${root}/etc/sudoers.d/90-ubuntu"
	chmod 440 "${root}/etc/sudoers.d/90-ubuntu"
	install -d -m 700 "${root}/home/ubuntu/.ssh"
	install -m 600 "${BASE}/key.pub" "${root}/home/ubuntu/.ssh/authorized_keys"
	chroot "${root}" chown -R ubuntu:ubuntu /home/ubuntu/.ssh
	# Left to itself, ext4 writes the names of new files by the clock, and writes a
	# whole file when it is renamed over another. A day between commits and
	# noauto_da_alloc leave both to whoever syncs.
	echo '/dev/vda / ext4 discard,commit=86400,noauto_da_alloc,errors=remount-ro 0 1' > "${root}/etc/fstab"
	# Each machine knows its addresses by the one of its network card, so the
	# three disks begin the same.
	for i in 1 2 3; do
		printf '%s\n' '[Match]' "MACAddress=$(card "${i}")" '[Network]' "Address=${NET}.1${i}/24" "Address=${PRIVATE}.1${i}/24" \
			'LinkLocalAddressing=no' 'IPv6AcceptRA=no' > "${root}/etc/systemd/network/${i}.network"
	done
	systemctl --quiet --root="${root}" enable systemd-networkd.service ssh.service
	systemctl --quiet --root="${root}" disable ssh.socket
	# Nothing in the machine should wake up by itself and use the disk.
	systemctl --quiet --root="${root}" mask apt-daily.timer apt-daily-upgrade.timer dpkg-db-backup.timer e2scrub_all.timer fstrim.timer motd-news.timer \
		systemd-tmpfiles-clean.timer systemd-networkd-wait-online.service
	# There is no server of names, and sudo looks for the one of its own machine.
	{
		printf '127.0.0.1 localhost\n::1 localhost\n'
		for i in 1 2 3; do echo "${PRIVATE}.1${i} naylamp-${i}"; done
	} > "${root}/etc/hosts"
	: > "${root}/etc/machine-id"
	# The gates print it with what each host is.
	echo 'LOCATION="the same computer as the other two"' > "${root}/etc/machine-info"
	# What the machines are made of, for the record of a run.
	chroot "${root}" dpkg-query -W -f '${Package} ${Version} ${Architecture}\n' > "${BASE}/packages.txt"
}

card() { printf '52:54:00:6e:6c:0%s' "$1"; }

start_machine() {
	local i="$1" kernel
	kernel="$(echo "${BASE}"/system/boot/vmlinuz-*)"
	ip tuntap add dev "nlvm${i}" mode tap
	ip link set "nlvm${i}" master "${BRIDGE}" up
	# The kernel finds its disk without an initial file system, because the
	# drivers of both are part of it. A restart of the machine is a restart of
	# the same qemu, which begins again from here with an empty memory.
	#
	# By itself Linux writes what has waited for half a minute. So a file that
	# nobody synced would be there after a cut or not, by how fast the computer
	# is. With dirty_writeback_centisecs at zero that does not happen. Two other
	# things still can: Linux writes when a tenth of the memory waits, which the
	# gates do not come near, and ext4 can write the names of other new files when
	# one is synced, so such a file comes back empty.
	"${QEMU}" -name "naylamp-${i}" -nodefaults -no-user-config -display none \
		-machine "${MACHINE},accel=${ACCEL}" -cpu "${CPU}" -smp "${CPUS}" -m "${MEMORY}" \
		-kernel "${kernel}" \
		-append "root=/dev/vda rw console=${TTY} net.ifnames=0 quiet sysctl.vm.dirty_writeback_centisecs=0 systemd.hostname=naylamp-${i} systemd.machine_id=$(printf '%032d' "${i}")" \
		-drive "if=none,id=disk,file=${BASE}/${i}.img,format=raw,cache=writeback" -device virtio-blk-pci,drive=disk \
		-netdev "tap,id=net,ifname=nlvm${i},script=no,downscript=no" -device "virtio-net-pci,netdev=net,mac=$(card "${i}"),romfile=" \
		-device virtio-rng-pci -serial "file:${BASE}/${i}.console" \
		-pidfile "${BASE}/${i}.pid" -daemonize
}

answers() {
	ssh -n -o BatchMode=yes -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o LogLevel=ERROR -o ConnectTimeout=2 \
		-i "${BASE}/key" "ubuntu@${NET}.1$1" "$2" 2>/dev/null
}

up() {
	local i owner="${SUDO_USER:-root}" tool began
	for tool in "${QEMU}" mmdebstrap mke2fs systemctl ip iptables ssh ssh-keygen; do
		command -v "${tool}" >/dev/null || stop "${tool} is not on this machine"
	done
	[ "${ACCEL}" != kvm ] || [ -w /dev/kvm ] || stop "there is no /dev/kvm that can be used here, so the machines would take ten times longer"
	down
	mkdir -p "${BASE}"
	chmod 755 "${BASE}"
	ssh-keygen -q -t ed25519 -N '' -C naylamp-machines -f "${BASE}/key"

	say "making the system of the machines, from the archive of Ubuntu"
	make_system
	say "it has $(wc -l < "${BASE}/packages.txt" | tr -d ' ') packages, listed in ${BASE}/packages.txt, which has sha256 $(sha256sum < "${BASE}/packages.txt" | cut -d' ' -f1)"
	truncate -s 8G "${BASE}/1.img"
	mke2fs -q -t ext4 -d "${BASE}/system" "${BASE}/1.img"
	for i in 2 3; do cp --sparse=always "${BASE}/1.img" "${BASE}/${i}.img"; done

	ip link add "${BRIDGE}" type bridge
	ip link set "${BRIDGE}" up
	ip addr add "${NET}.1/24" dev "${BRIDGE}"
	# Where the firewall of this machine also sees what crosses a bridge, and
	# docker turns that on and drops it, the machines could not reach each
	# other.
	iptables -I FORWARD 1 -i "${BRIDGE}" -o "${BRIDGE}" -j ACCEPT
	for i in 1 2 3; do start_machine "$i"; done
	chown "${owner}" "${BASE}/key"
	# The keys of machines made before are of no use to the ssh of whoever runs
	# the gates.
	for i in 1 2 3; do
		sudo -u "${owner}" -H ssh-keygen -R "${NET}.1${i}" >/dev/null 2>&1 || true
	done
	for i in 1 2 3; do
		began="${SECONDS}"
		until answers "${i}" true; do
			[ $((SECONDS - began)) -lt "${NAYLAMP_MACHINES_WAIT:-120}" ] || { tail -n 40 "${BASE}/${i}.console" >&2; stop "machine ${i} does not answer; above is the end of its console"; }
			sleep 1
		done
		say "machine ${i} answers at ${NET}.1${i}, with ${PRIVATE}.1${i} between the machines: $(answers "${i}" 'uname -srm')"
	done
}

case "${1:-}" in
	up) need_root up; up ;;
	down) need_root down; down ;;
	env) print_env ;;
	*) echo "usage: machines.sh <up|env|down>" >&2; exit 2 ;;
esac
