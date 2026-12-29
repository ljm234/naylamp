#!/usr/bin/env bash
# deploy.sh: push the naylampd binary and each host's certificate material to the
# three hosts. Every node gets ca.pem and its own node-<id> pair; host 1 also
# gets the client id 90 pair, because the client runs there. It can be run again
# at any time. A node that is running goes on with the binary it was started
# with, until cluster.sh starts it again.
set -euo pipefail
export LC_ALL=C

GATE_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=common.sh
source "${GATE_DIR}/common.sh"

if [ ! -f "${OUT_DIR}/naylampd" ] || [ ! -f "${OUT_DIR}/naylamp-linux" ] || [ ! -f "${CERT_DIR}/ca.pem" ]; then
	echo "gate: run build.sh first (missing ${OUT_DIR}/naylampd, ${OUT_DIR}/naylamp-linux, or ${CERT_DIR}/ca.pem)" >&2
	exit 2
fi

# put_program <node id> <local file> <name>: copies a program beside the one that
# has that name, and then gives it the name. Linux does not let a program that is
# running be written over, and scp says only "Failure" about it. A copy that was
# cut short does not take the name either.
put_program() {
	local n="$1" src="$2" dst="naylamp/bin/$3"
	copy_to "$n" "${src}" "${dst}.new"
	run_on "$n" "chmod +x ${dst}.new && mv -f ${dst}.new ${dst}"
}

for n in "${NODE_IDS[@]}"; do
	echo "gate: preparing host ${n} (${HOSTS[$n]})"
	machine="$(run_on "$n" 'uname -m')"
	case "${machine}/${HOSTS_ARCH}" in
		aarch64/arm64|arm64/arm64|x86_64/amd64) ;;
		*) echo "gate: host ${n} is ${machine}, and the programs are built for ${HOSTS_ARCH}. NAYLAMP_GATE_ARCH says for which" >&2; exit 2 ;;
	esac
	run_on "$n" 'mkdir -p naylamp/bin naylamp/certs naylamp/data naylamp/logs'
	put_program "$n" "${OUT_DIR}/naylampd" naylampd
	# The demo binary carries the faultlog injector that the log-fidelity
	# gate uses. It goes to every host, so that the gate can inject a fault
	# on any of them.
	put_program "$n" "${OUT_DIR}/naylamp-linux" naylamp
	copy_to "$n" "${CERT_DIR}/ca.pem" 'naylamp/certs/ca.pem'
	copy_to "$n" "${CERT_DIR}/node-${n}.pem" "naylamp/certs/node-${n}.pem"
	copy_to "$n" "${CERT_DIR}/node-${n}-key.pem" "naylamp/certs/node-${n}-key.pem"
done

echo "gate: copying client (id ${CLIENT_ID}) material to host 1"
copy_to 1 "${CERT_DIR}/node-${CLIENT_ID}.pem" "naylamp/certs/node-${CLIENT_ID}.pem"
copy_to 1 "${CERT_DIR}/node-${CLIENT_ID}-key.pem" "naylamp/certs/node-${CLIENT_ID}-key.pem"

# What was copied is only in the memory of the host, and Linux can take half a
# minute to write it. A gate that cuts the power before that would find empty
# certificates, and no node would start again. These files and their folders are
# synced by name, because a plain `sync` would also write the log of a node that
# is running, and that is for its own fsync to do.
for n in "${NODE_IDS[@]}"; do
	run_on "$n" 'sync naylamp/bin/* naylamp/certs/* naylamp/bin naylamp/certs naylamp .'
done

echo "gate: deploy complete"
