#!/usr/bin/env bash
# p2.sh: checks on three hosts that every write the cluster acknowledged is
# still there, and can be found, after the hosts lose power and start again.
# It also checks that nothing was corrupted and that starting twice gives
# the same state.
#
# What it measures is the Raft log of naylampd, which is the write path a node
# runs: Storage.AppendEntries syncs an entry to disk, and the node answers the
# client after that. engine/persist has a write path of its own, which no
# command starts, and is not measured here.
#
# The record of what was acknowledged is made on this machine, from the client
# operations that exited 0, and never on a host that is cut.
#
# The cut is `echo b > /proc/sysrq-trigger` on the three hosts at once. It
# restarts them without syncing, so the page cache of the guest is lost. A write
# cache of the cloud provider below the guest is not lost with it, so nothing
# here speaks about that layer, and the output says so.
#
# NAYLAMP_P2_LOCAL=1 makes a rehearsal on this machine instead, with three nodes
# on loopback, to test the script before machines are rented. Its cut is `kill
# -9`, which leaves the page cache alone, so a write survives it whether or not
# it was synced. The verdicts that need a real cut do not run there, and the
# output names them. The usage at the end of this file has both forms.
set -euo pipefail

GATE_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

# The margin that the TLS material must have left is in cert-margen.sh, because
# three scripts look at it. If they had different numbers, there would be a
# stretch in which the preflight refuses to start and building again, which is
# the remedy, leaves the certificates as they are. A missing file is a failure:
# without the margin there is nothing to check.
if [ ! -r "${GATE_DIR}/cert-margen.sh" ]; then
	echo "gate: ${GATE_DIR}/cert-margen.sh is missing, and that is where the TLS margin lives" >&2
	exit 2
fi
. "${GATE_DIR}/cert-margen.sh"
case "${CERT_MARGEN_SEG:-}" in
	''|*[!0-9]*)
		echo "gate: CERT_MARGEN_SEG is not a number of seconds: '${CERT_MARGEN_SEG:-}'" >&2
		exit 2
		;;
esac
REPO_DIR="$(cd "${GATE_DIR}/.." && pwd)"
OUT_DIR="${GATE_DIR}/out"

# NAYLAMP_P2_REPO names the tree to use when it is not the parent of this file.
# gate/p2-guard-test.sh needs it, because its rows run copies of this file from
# a temporary folder.
#
# It is read only in a rehearsal, so a variable cannot point a run on the hosts
# at another tree, and the banner prints which tree it is.
if [ -n "${NAYLAMP_P2_REPO:-}" ] && [ "${NAYLAMP_P2_LOCAL:-}" = 1 ]; then
	REPO_DIR="$(cd "${NAYLAMP_P2_REPO}" && pwd)"
	OUT_DIR="${REPO_DIR}/gate/out"
fi

# ---- the run id, and how things are removed ----
#
# There is one folder per run, named after the run id. Whatever removes
# something writes the prefix out and adds the run id, and never uses a variable
# alone, because an empty one would leave another path. The form of the id is
# checked as soon as it is made.
RUN_ID="$(date -u '+%Y%m%dT%H%M%SZ')-$$"
case "${RUN_ID}" in
	[0-9]*Z-[0-9]*) ;;
	*) echo "gate: refusing to run: the run id ${RUN_ID} is not the shape this script deletes by" >&2; exit 2 ;;
esac

REHEARSAL="${NAYLAMP_P2_LOCAL:-}"

# ---- hosts or rehearsal ----
#
# ES_FIERRO=1 drives the three hosts over ssh, and ES_FIERRO=0 is the rehearsal
# on loopback. How long an election takes after the three start again goes to
# timings.txt as a figure, and no verdict depends on it.
ES_FIERRO=0
if [ "${REHEARSAL}" != 1 ]; then
	ES_FIERRO=1
fi

if [ "${ES_FIERRO}" -eq 1 ]; then
	# common.sh brings run_on, ask_on, read_on, copy_to, the hosts, the ids and
	# the ports. It refuses to go on without NAYLAMP_GATE_HOSTS,
	# NAYLAMP_GATE_PRIVATE or NAYLAMP_GATE_KEY.
	# shellcheck source=common.sh
	source "${GATE_DIR}/common.sh"
	# There is no single address here: each node listens on its own PRIV[n].
	HOSTADDR=""
	# The code that both forms share indexes these arrays. They are empty here
	# because nothing binds a local port.
	NODE_PORTS=()
	MUT_PORTS=()
	MUT_CLIENT_PORT=""
	# The mutant goes to a path of its own. gate/deploy.sh puts the real build
	# in naylamp/bin/naylampd, and gate/omnibus.sh compares the sha256 of that
	# file on the three hosts.
	MUT_REMOTO="naylamp/bin/naylampd-mutante"
	MUT_PORT_FIERRO=9411
	MUT_CLIENT_PORT_FIERRO=9500
	DIM=8
else
	# ---- the nodes of the rehearsal ----
	#
	# Three folders on this machine play the replicas, on loopback ports that no
	# other gate uses. common.sh is not sourced here, because it asks for the
	# addresses of the hosts.
	NODE_IDS=(1 2 3)
	CLIENT_ID=90
	HOSTADDR=127.0.0.1
	NODE_PORTS=(0 19401 19402 19403)   # index by node id; slot 0 unused
	CLIENT_PORT=19490
	# The mutant has ports of its own, so that phase_red does not wait for the
	# other nodes to stop and the two cannot be confused in lsof.
	MUT_PORTS=(0 19411 19412 19413)
	MUT_CLIENT_PORT=19500
	DIM=8
fi

# NOMBRE_CORRIDA is the name of the run, made once for the banner, the marker
# and timings.txt.
if [ "${ES_FIERRO}" -eq 1 ]; then
	NOMBRE_CORRIDA="p2-${RUN_ID}"
else
	NOMBRE_CORRIDA="p2-local-${RUN_ID}"
fi

# The name decides what `make clean` does. The Makefile goes by its form:
# p2-local-<run id> is the output of a rehearsal and is removed, and p2-<run id>
# is the output of a run on the hosts and stays unless it holds SEALED or
# UNSEALED_OK=1 is given.
if [ "${ES_FIERRO}" -eq 1 ]; then
	FLEET="${OUT_DIR}/p2-fleet-${RUN_ID}"
	OUT_LOCAL="${OUT_DIR}/p2-${RUN_ID}"
else
	FLEET="${OUT_DIR}/p2-local-fleet-${RUN_ID}"
	OUT_LOCAL="${OUT_DIR}/p2-local-${RUN_ID}"
fi
MANIFEST="${OUT_LOCAL}/manifest.txt"
BIN="${OUT_DIR}/p2-naylampd"   # one for every run, so that a rehearsal does not copy it
CERT_DIR="${OUT_DIR}/certs"

VERDICTS=" "
EXPECTED=""
COMPLETED=0
RUN_STARTED=0
CHECK_FAILED=0
EMITIDO=0
# What the seal says about the run. It is here because the seal is written in
# phase_hygiene_fierro and finished in al_salir, and neither one calls the
# other. SELLO_ESCRITO_AQUI is 1 only when this run wrote the seal.
SELLO_ESCRITO_AQUI=0
SUBCOMANDO=""
ARRANCO_A=""
PROV_HEAD=""
PROV_DIRTY=""
PROV_SHA=""
PID_EN_VUELO=""

note() { printf 'gate: %s\n' "$*" >&2; }
pass() { printf 'gate: PASS %s\n' "$*" >&2; }
fail() { CHECK_FAILED=1; printf 'gate: FAIL %s\n' "$*" >&2; }
stop() { printf 'gate: STOP %s\n' "$*" >&2; exit 1; }

record_verdict() { VERDICTS="${VERDICTS}$1=$2 "; }
# A fail wins over a none, and a none over a pass, as in gate/p1.sh. A check
# that did not run stays that way even if a later line marks it pass.
verdict_of() {
	case "${VERDICTS}" in
		*" $1=fail "*) printf fail ;;
		*" $1=none "*) printf none ;;
		*" $1=pass "*) printf pass ;;
		*) printf none ;;
	esac
}
begin_check() { CHECK_FAILED=0; }
end_check() {
	if [ "${CHECK_FAILED}" -eq 0 ]; then record_verdict "$1" pass; else record_verdict "$1" fail; fi
}
not_run() {
	local id="$1"; shift
	record_verdict "${id}" none
	printf 'gate: NOT RUN %s: %s\n' "${id}" "$*" >&2
}

emit_final_verdict() {
	EMITIDO=1
	if [ -z "${EXPECTED}" ]; then
		[ "${RUN_STARTED}" -eq 0 ] && return 0
		echo "gate: NOT A SUCCESS; the run began and ended with no verdict set, so no clause was checked and this run attests nothing" >&2
		return 1
	fi
	local id v bad=""
	for id in ${EXPECTED}; do
		v="$(verdict_of "${id}")"
		printf 'gate: verdict %s = %s\n' "${id}" "${v}" >&2
		[ "${v}" != pass ] && bad="${bad} ${id}(${v})"
	done
	EMITIDO=1
	if [ "${COMPLETED}" -eq 1 ] && [ -z "${bad}" ]; then
		# The last line of a run on the hosts says that it was one. The text of
		# the rehearsal is matched by gate/p2-guard-test.sh.
		if [ "${ES_FIERRO}" -eq 1 ]; then
			echo "gate: all IRON checks passed (${EXPECTED})"
		else
			echo "gate: all rehearsal checks passed (${EXPECTED})"
		fi
		return 0
	fi
	if [ -n "${bad}" ]; then
		echo "gate: NOT A SUCCESS; checks without a passing verdict:${bad}" >&2
	else
		echo "gate: NOT A SUCCESS; the run did not reach a clean completion" >&2
	fi
	return 1
}

# ---- times ----
#
# How long the workload, the recovery and the rest take, measured once each. The
# banner names the machine, the toolchain and the load.
T_WORKLOAD=""
T_RECOVER=""
T_OVERHEAD=""
ahora() { /usr/bin/python3 -c 'import time; print("%.3f" % time.time())'; }
delta() { /usr/bin/python3 -c "print('%.2f' % ($2 - $1))"; }

# ---- the banner ----
#
# It is printed on both streams, before any phase, and says what this run shows
# and what it does not.
banner() {
	# The text is printed and not captured. Inside `$( )` bash 3.2 counts the
	# quotes of a here-document too, so an odd number of apostrophes in the text
	# would break the script. tee sends it to both streams.
	#
	# A run on the hosts has a text of its own. Its output cannot be made again,
	# so it has to say what it was.
	if [ "${ES_FIERRO}" -eq 1 ]; then
		banner_fierro
	else
		banner_ensayo
	fi
}

banner_fierro() {
	cat <<BANNER | tee /dev/stderr
================================================================================
NAYLAMP PHASE 2 GATE, IRON. run id ${NOMBRE_CORRIDA}
THIS IS GATE EVIDENCE. This run seals its artifact and the seal is what keeps it.

WHAT THIS RUN EXERCISES: the property. Three real machines over ssh, the binaries
cross compiled for linux/arm64, a real election, a real filesystem and a real
kernel. The cut is echo b > /proc/sysrq-trigger inside the guest, which reboots
without syncing and takes the guest page cache with it.

WHAT IT DOES NOT EXERCISE, and this is a boundary and not a pending item: a cut
model different from the simulation's. The fleet's three OS disks are
caching: ReadWrite, read on 2026-09-06 with the fleet powered off, so the host
write cache survives the guest reboot. That is the choice, made on 2026-09-06 by
whoever commissions this work, and the reason is that moving the disks to caching
None would move the fleet under which the Phase 1 artifacts were sealed.

AND IT STOPPED BEING A READING ON 2026-09-07: naylamp-1 was powered on, cut with
echo b > /proc/sysrq-trigger and read back. It stopped answering 6 s after the
cut and answered again 14 s after it, the cut being the mandate plus a deliberate
three second delay. The journal DID need recovery, and the boot before it, a
normal one from deallocate, did not: that difference is what says the cut cut,
and at least 39 s of that boot's journal never reached the disk.

Two files fsynced before the cut both survived, the one whose directory was also
fsynced and the one whose was not. That is a bounded result and it is written as
one: it says the DEFER-028 gap did not materialise on ext4 in ordered data mode
under this cut. It does not say why, and this gate does not need it to.

TREE MEASURED: ${REPO_DIR}
HOSTS: ${NAYLAMP_GATE_HOSTS:-not recorded}
CARRIER: the Raft entry log inside naylampd, which is the half that makes its
directory entry durable. raft.openFreshSegment calls fsyncDir(s.dir)
(engine/raft/storage.go); persist.openActiveSegment returns without it
(engine/persist/wal.go), and fsyncDir appears zero times in that file.
That gap is DEFER-028 and this gate does NOT exercise it: persist.DB is out by
name, and no binary in this tree starts one. Outside its own package, persist is
used only for encoding helpers.
WITNESS: the manifest of acked client operations, built on THIS machine, outside
anything that gets cut. A witness inside the cut set is not a witness.
================================================================================
BANNER
}

banner_ensayo() {
	cat <<BANNER | tee /dev/stderr
================================================================================
NAYLAMP PHASE 2 GATE. run id ${NOMBRE_CORRIDA}
This is NOT gate evidence and it seals nothing.

WHAT THIS REHEARSAL EXERCISES: this script. Three directories on 127.0.0.1 play
three replicas, the binaries are native, and there is no fleet.

WHAT IT DOES NOT EXERCISE: the property. Its cut is kill -9, which takes the
process and leaves the page cache alone, so an acked write survives it whether or
not anything ever called fsync. Five verdicts are NOT RUN here by construction:
P2.pre.sysrq, P2.cut.bytes, P2.cut.envuelo, P2.red.barrier and P2.red.fires.

THE SENTENCE THE IRON ARTIFACT WILL CARRY, printed here so the rehearsal and the
run declare the same boundary: this gate exercises over a real kernel, a real
filesystem, three real machines and a real election, and it does NOT exercise a
cut model different from the simulation's. The fleet's three OS disks are
caching: ReadWrite, read on 2026-09-06 with the fleet powered off, so the host
write cache survives the guest reboot. That is the choice, not a pending item.
And it stopped being a reading on 2026-09-07: naylamp-1 was powered on, cut with
echo b > /proc/sysrq-trigger and read back. It stopped answering 6 s after the
cut and answered again 14 s after it, the cut being the mandate plus a deliberate
three second delay. The journal DID need recovery, and the boot before it, a
normal one from deallocate, did not: that difference is what says the cut cut,
and at least 39 s of that boot's journal never reached the disk.

Two files fsynced before the cut both survived, the one whose directory was also
fsynced and the one whose was not. That is a bounded result and it is written as
one: it says the DEFER-028 gap did not materialise on ext4 in ordered data mode
under this cut. It does not say why, and this gate does not need it to.

TREE MEASURED: ${REPO_DIR}
CARRIER: the Raft entry log inside naylampd, which is the half that makes its
directory entry durable. raft.openFreshSegment calls fsyncDir(s.dir)
(engine/raft/storage.go); persist.openActiveSegment returns without it
(engine/persist/wal.go), and fsyncDir appears zero times in that file.
That gap is DEFER-028 and this gate does NOT exercise it: persist.DB is out by
name, and no binary in this tree starts one. Outside its own package, persist is
used only for encoding helpers.
WITNESS: the manifest of acked client operations, built on this machine, outside
anything that gets cut.
================================================================================
BANNER
}

# vec_for gives each id the vector of its binary digits over DIM coordinates.
# The index uses cosine distance, which ignores the length of a vector, so two
# ids whose vectors point the same way would be the same point, and a search for
# one could return the other. Two different vectors of zeros and ones never do.
vec_for() {
	local id="$1" j out=""
	for j in $(seq 0 $((DIM - 1))); do
		[ -n "${out}" ] && out="${out},"
		out="${out}$(( (id >> j) & 1 ))"
	done
	printf '%s' "${out}"
}

# ---- the nodes ----

# addr_de <n>: where node n listens. In the rehearsal it is loopback with a port
# for each node, and on the hosts the private address with one port for all, as
# in gate/cluster.sh.
addr_de() {
	if [ "${ES_FIERRO}" -eq 1 ]; then
		printf '%s:%s' "${PRIV[$1]}" "${NODE_PORT}"
	else
		printf '%s:%s' "${HOSTADDR}" "${NODE_PORTS[$1]}"
	fi
}

# addr_cliente: where the client listens in the rehearsal. On the hosts the
# client runs inside host 1, because PRIV[1] is the address of that host and
# this machine cannot bind it.
addr_cliente() {
	if [ "${ES_FIERRO}" -eq 1 ]; then
		printf '%s:%s' "${PRIV[1]}" "${CLIENT_PORT}"
	else
		printf '%s:%s' "${HOSTADDR}" "${CLIENT_PORT}"
	fi
}

peers_of() {
	local n="$1" peers="" j
	for j in "${NODE_IDS[@]}"; do
		if [ "$j" != "$n" ]; then
			[ -n "$peers" ] && peers="${peers},"
			peers="${peers}${j}=$(addr_de "$j")"
		fi
	done
	printf '%s' "${peers}"
}

group_spec() {
	local g="" j
	for j in "${NODE_IDS[@]}"; do
		[ -n "$g" ] && g="${g},"
		g="${g}${j}=$(addr_de "$j")"
	done
	printf '%s' "${g}"
}

tls_env_for() {
	printf 'NAYLAMP_TLS_CERT=%s/node-%s.pem NAYLAMP_TLS_KEY=%s/node-%s-key.pem NAYLAMP_TLS_CA=%s/ca.pem' \
		"${CERT_DIR}" "$1" "${CERT_DIR}" "$1" "${CERT_DIR}"
}

launch_node() {
	local n="$1" dir="${FLEET}/node${n}"
	mkdir -p "${dir}"
	NAYLAMP_TLS_CERT="${CERT_DIR}/node-${n}.pem" \
	NAYLAMP_TLS_KEY="${CERT_DIR}/node-${n}-key.pem" \
	NAYLAMP_TLS_CA="${CERT_DIR}/ca.pem" \
	nohup "${BIN}" node \
		-id "${n}" \
		-listen "${HOSTADDR}:${NODE_PORTS[$n]}" \
		-peers "$(peers_of "$n")" \
		-client "${CLIENT_ID}=${HOSTADDR}:${CLIENT_PORT}" \
		-dir "${dir}/data" \
		-dim "${DIM}" \
		</dev/null >>"${FLEET}/node${n}.log" 2>&1 &
	echo $! > "${OUT_LOCAL}/node${n}.pid"
	# Every pid this run starts is added here, and the cleanup goes by this
	# list. phase_recover starts a replica again and launch_node then
	# writes over node<N>.pid, so a process that the cut did not kill would
	# be lost there.
	echo $! >> "${OUT_LOCAL}/pids.txt"
}

node_pid() { cat "${OUT_LOCAL}/node$1.pid" 2>/dev/null || true; }
node_alive() { local p; p="$(node_pid "$1")"; [ -n "${p}" ] && kill -0 "${p}" 2>/dev/null; }

# lineas_listening counts how many times a node has said that it is listening.
# The log is appended to across starts, so what says that a node started again
# is that the count went up, and not that the line is there.
#
# It gives one number. With `grep -c ... || echo 0` a log that exists without
# the line would give two, because grep prints 0 and also exits 1, and the
# comparison of the caller would fail. Anything that is not a number becomes 0.
lineas_listening() {
	local n
	n="$(head -1 <<< "$(grep -c 'listening' "${FLEET}/node$1.log" 2>/dev/null)")"
	case "${n}" in
		''|*[!0-9]*) n=0 ;;
	esac
	printf '%s' "${n}"
}

# wait_listening waits until a node has said it more times than before and its
# pid is alive. The line says that it happened, and the pid that it belongs to a
# process that is still there.
wait_listening() {
	local n="$1" antes="${2:-0}" i
	for i in $(seq 1 100); do
		if [ "$(lineas_listening "$n")" -gt "${antes}" ] && node_alive "$n"; then
			return 0
		fi
		sleep 0.1
	done
	return 1
}

# client_op runs one client operation and adds its exit status to the output.
#
# On the hosts it runs inside host 1, because the client binds the address of
# -listen, which belongs to that host. The list of what was acknowledged is
# still written here, from the status that comes back. Only the process of the
# client is on a host that is cut.
client_op() {
	local out rc
	set +e
	if [ "${ES_FIERRO}" -eq 1 ]; then
		out="$(run_on 1 "cd naylamp && NAYLAMP_TLS_CERT=certs/node-${CLIENT_ID}.pem NAYLAMP_TLS_KEY=certs/node-${CLIENT_ID}-key.pem NAYLAMP_TLS_CA=certs/ca.pem ./bin/naylampd client -listen ${PRIV[1]}:${CLIENT_PORT} -group '$(group_spec)' -dim ${DIM} $* ; echo __RC__=\$?" 2>&1)"
		# The status is the last line, whole. Looked for anywhere in the output,
		# a text printed by the client could pass for it. Anything else leaves
		# rc at 1, so an answer that cannot be read is not a success.
		local ultima
		ultima="$(printf '%s' "${out}" | tail -1)"
		rc=1
		case "${ultima}" in
			__RC__=0) rc=0 ;;
			__RC__=[0-9]*) rc=1 ;;
			*) rc=2 ;;
		esac
		out="$(printf '%s' "${out}" | sed '$d')"
	else
		out="$(NAYLAMP_TLS_CERT="${CERT_DIR}/node-${CLIENT_ID}.pem" \
			NAYLAMP_TLS_KEY="${CERT_DIR}/node-${CLIENT_ID}-key.pem" \
			NAYLAMP_TLS_CA="${CERT_DIR}/ca.pem" \
			"${BIN}" client \
				-listen "$(addr_cliente)" \
				-group "$(group_spec)" \
				-dim "${DIM}" \
				"$@" </dev/null 2>&1)"
		rc=$?
	fi
	set -e
	printf '%s\nexit=%d\n' "${out}" "${rc}"
}
committed() { [[ ${1##*$'\n'} == 'exit=0' ]]; }

# manifest_put adds a write to the manifest only when the client exited 0, so
# the manifest holds what was acknowledged and not what was attempted.
manifest_put() {
	local id="$1" vec="$2" out
	out="$(client_op -op put -id "${id}" -vec "${vec}")"
	if committed "${out}"; then
		echo "put ${id} ${vec}" >> "${MANIFEST}"
		return 0
	fi
	printf '%s\n' "${out}" >> "${OUT_LOCAL}/client-failures.txt"
	return 1
}
manifest_del() {
	local id="$1" out
	out="$(client_op -op del -id "${id}")"
	if committed "${out}"; then
		echo "del ${id}" >> "${MANIFEST}"
		return 0
	fi
	printf '%s\n' "${out}" >> "${OUT_LOCAL}/client-failures.txt"
	return 1
}

# entry_log_bytes <node id>: the size of the Raft log of that replica.
#
#	prints the total, returns 0   every segment was read
#	prints nothing, returns 2     a segment is there and could not be read
#
# A segment that cannot be read is not left out of the total. The total
# would come out short, and the script would report that the log shrank
# across the cut.
entry_log_bytes() {
	local n="$1" t=0 f sz
	for f in "${FLEET}/node${n}/data"/raft-*.log; do
		# -e is false for a link that leads nowhere, and that segment would be
		# skipped. -L finds it, and it counts as one that cannot be read.
		if [ ! -e "${f}" ]; then
			[ -L "${f}" ] && return 2
			continue
		fi
		sz="$(stat -f%z "${f}" 2>/dev/null || stat -c%s "${f}" 2>/dev/null || true)"
		case "${sz}" in
			''|*[!0-9]*) return 2 ;;
		esac
		t=$(( t + sz ))
	done
	printf '%d' "${t}"
}

# ---- the phases ----

# The file RUNNING is the first thing written in the folder of the run. `make
# clean` looks at it and leaves the folder alone while the process it names is
# alive. After a kill -9 the process is gone, and the folder can be removed. If
# the system gives the same pid to another process, the folder stays until the
# file is removed by hand.
#
# ---- what is asked of the hosts ----
#
# Every question goes through ask_on or read_on, so a host that cannot be read
# is an answer of its own and not a clean one.

# boot_id_de <n>: the boot id of the kernel. It changes if the machine restarted
# and only then, so it does not take a daemon that died for a restart, or miss a
# machine that came back at once.
boot_id_de() {
	local v
	v="$(read_on "$1" "0" 'cat /proc/sys/kernel/random/boot_id')" || return 2
	printf '%s' "$(printf '%s' "${v}" | tr -d '[:space:]')"
}

# sysrq_de <n>: the value of /proc/sys/kernel/sysrq. With 0 nothing is allowed,
# with 1 everything is, and above 1 it is a mask in which bit 7 (128) allows
# the restart.
sysrq_de() {
	local v
	v="$(read_on "$1" "0" 'cat /proc/sys/kernel/sysrq')" || return 2
	printf '%s' "$(printf '%s' "${v}" | tr -d '[:space:]')"
}

sysrq_permite_reinicio() {
	local v="$1"
	case "${v}" in
		''|*[!0-9]*) return 1 ;;
	esac
	[ "${v}" -eq 1 ] && return 0
	[ "${v}" -eq 0 ] && return 1
	[ $(( v & 128 )) -ne 0 ]
}

# ---- the decisions, as functions ----
#
# They are functions so that gate/p2-iron-test.sh can run the real ones. A test
# that wrote the comparison again would stay green after a change here.

# mayoria_de <total>: the size of a majority, as cluster.Config.Quorum()
# computes it in engine/cluster/config.go.
mayoria_de() { printf '%s' "$(( $1 / 2 + 1 ))"; }

# corte_completo <restarted> <total>: whether the cut counts. All three have to
# restart. If one stays up, Raft repairs the others from it, and what the checks
# below would see is replication and not durability.
corte_completo() { [ "$1" -eq "$2" ]; }

# faithful_suficiente <faithful> <total>: whether enough copies verified. A
# majority is enough, because a write is acknowledged once a majority has it on
# disk, and the third replica may not have it yet.
#
# It holds for a write that was acknowledged just before the cut too. If a
# majority does not have that one, an acknowledged write was lost, which is what
# this gate looks for.
faithful_suficiente() { [ "$1" -ge "$(mayoria_de "$2")" ]; }

# identidad_confirmada <running sha> <real sha>: whether the binary that runs is
# not the real one. It compares contents, so it also sees a mutant copied over
# the usual path.
identidad_confirmada() { [ -n "$1" ] && [ "$1" != "$2" ]; }

# ventana_dentro <seconds>: whether the time between arming and cutting is
# within VENTANA_MAX.
ventana_dentro() { [ "$(/usr/bin/python3 -c "print(1 if $1 > ${VENTANA_MAX} else 0)")" = 0 ]; }

# testigo_veredicto <size> <seed> <tail>: what the size of the canary file means
# after the cut.
testigo_veredicto() {
	local d="$1" sem="$2" col="$3"
	case "${d}" in ''|*[!0-9]*) printf 'ilegible'; return ;; esac
	if [ "${d}" -lt "${sem}" ]; then printf 'bajo-semilla'
	elif [ "${d}" -eq "${sem}" ]; then printf 'seco'
	elif [ "${d}" -ge $(( sem + col )) ]; then printf 'entero'
	else printf 'parcial'
	fi
}

# ---- the canary, which shows that the cut removed something ----
#
# With a working fsync a cut loses no acknowledged write, so a good run has
# nothing to show that the power really went out. This file does. It is written
# in two steps:
#
#   testigo_siembra  makes the file with SEMILLA bytes and syncs it and its
#                    folder, so that part is there after any restart
#   testigo_arma     adds COLA bytes and syncs nothing
#
# After the cut, a size of SEMILLA means that the bytes that were not synced are
# gone. SEMILLA+COLA means that nothing was cut, or that the filesystem had
# written them by itself.
#
# ext4 does that at each commit of its journal, every 30 seconds on these hosts.
# So when more than VENTANA_MAX seconds pass between arming and cutting, the
# file proves nothing, and the verdict says so and prints the time.
TESTIGO_REMOTO="naylamp/testigo-corte.bin"
TESTIGO_SEMILLA=4096
TESTIGO_COLA=65536
VENTANA_MAX=5

testigo_siembra() {
	local n="$1"
	# Only the file and its folder are synced. A plain `sync` writes the whole
	# page cache of the host, with the Raft log in it, and would do by itself
	# what the fsync of the engine has to do.
	#
	# Syncing the folder makes the entry of the file durable. No shell command
	# does that, so python3 does it. Without python3 it says so and stops, and
	# does not fall back to `sync`.
	ask_on "${n}" "python3 -c \"
import os
d = os.path.dirname('${TESTIGO_REMOTO}') or '.'
f = os.open('${TESTIGO_REMOTO}', os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o644)
os.write(f, b'\\0' * ${TESTIGO_SEMILLA})
os.fsync(f)
os.close(f)
h = os.open(d, os.O_RDONLY)
os.fsync(h)
os.close(h)
\""
}

testigo_arma() {
	local n="$1"
	ask_on "${n}" "head -c ${TESTIGO_COLA} /dev/zero >> ${TESTIGO_REMOTO}"
}

# testigo_tamano <n>: the size of the canary as a plain number. `wc -c` puts
# spaces before it on BSD and macOS, and the comparisons need the digits alone.
testigo_tamano() {
	local n="$1" v
	v="$(read_on "${n}" "0" "wc -c < ${TESTIGO_REMOTO}")" || return 2
	v="$(printf '%s' "${v}" | tr -d '[:space:]')"
	case "${v}" in
		''|*[!0-9]*) return 2 ;;
	esac
	printf '%s' "${v}"
}

# corta_en <n>: the cut. The machine dies while it answers, so the status of ssh
# says nothing. What says that it was cut is the boot id read afterwards.
corta_en() {
	local n="$1"
	# -n makes sudo fail when it needs a password, instead of waiting for
	# one. gate/p2-iron-test.sh runs this command on this machine through its
	# stub of ssh, where sudo may ask. On the hosts it needs none, and -n
	# changes nothing.
	run_on "${n}" 'sudo -n sh -c "echo b > /proc/sysrq-trigger"' >/dev/null 2>&1 || true
}

# espera_vuelta <n> <seconds> <instant of the cut>: waits until a host answers
# ssh again, up to a limit, and returns 1 when it runs out. The loop keeps the
# limit, because macOS has no `timeout`.
#
# The time it prints counts from the cut and not from its own start. The hosts
# are waited for one after another, and the wait for the third begins when the
# first two are back.
espera_vuelta() {
	local n="$1" tope="$2" t_corte="$3" i=0
	while [ "${i}" -lt "${tope}" ]; do
		if ask_on "${n}" 'true'; then
			delta "${t_corte}" "$(ahora)"
			return 0
		fi
		sleep 1
		i=$(( i + 1 ))
	done
	delta "${t_corte}" "$(ahora)"
	return 1
}

# espera_caida <n> <seconds> <instant of the cut>: waits until a host stops
# answering ssh, up to a limit. Without it the wait for its return could end
# before the machine went down, and the boot id read then would be the old one.
# A machine that never stopped answering was not cut, so it is a failure.
espera_caida() {
	local n="$1" tope="$2" t0="$3" i=0
	while [ "${i}" -lt "${tope}" ]; do
		ask_on "${n}" 'true' || { delta "${t0}" "$(ahora)"; return 0; }
		sleep 1
		i=$(( i + 1 ))
	done
	delta "${t0}" "$(ahora)"
	return 1
}

# sha_del_binario_vivo <n> <pidfile>: the sha256 of the file that the process is
# running, read through /proc/<pid>/exe. The path does not say it: another
# binary may have been copied over it.
sha_del_binario_vivo() {
	local n="$1" pidfile="$2"
	# -n for the same reason as in the cut.
	read_on "${n}" "0" "sudo -n sha256sum /proc/\$(cat ${pidfile})/exe 2>/dev/null | cut -d' ' -f1"
}

# copia_fria_de <n>: copies the data folder of a host to this machine. It has to
# be after the restart and before the node is started again. A node that has
# started may have been repaired by the leader, and the copy would show what
# replication gave back and not what was on disk.
copia_fria_de() {
	local n="$1" destino="$2"
	# The path comes from the caller, so it is removed only if it is one of the
	# two forms this run makes, inside its own folder.
	case "${destino}" in
		"${OUT_LOCAL}/cold-node"[0-9]|"${OUT_LOCAL}/cold-mutante-node"[0-9]) ;;
		*) echo "gate: refusing to remove ${destino}: it is not one of this run's cold copies" >&2; return 2 ;;
	esac
	rm -rf -- "${destino}"
	mkdir -p "${destino}"
	scp "${SSH_OPTS[@]}" -q -r "${NAYLAMP_GATE_USER}@${HOSTS[$n]}:naylamp/data/." "${destino}/" 2>/dev/null
}

escribe_running() {
	printf 'pid: %s\nrun: %s\nstarted: %s\nscript: %s\nhost: %s\n' \
		"$$" "${NOMBRE_CORRIDA}" "$(date -u '+%Y-%m-%dT%H:%M:%SZ')" "gate/p2.sh" "$(hostname)" \
		> "${OUT_LOCAL}/RUNNING"
}

retira_running() {
	# Both names are written out, with the run id added. The marker is removed
	# only if it holds the pid of this process, and a folder with any other
	# name is refused. If the name were taken from somewhere else and did not
	# match, the marker would stay after the run and every later `make clean`
	# would report it.
	if [ "${OUT_LOCAL}" = "${OUT_DIR}/p2-local-${RUN_ID}" ]; then
		[ -f "${OUT_DIR}/p2-local-${RUN_ID}/RUNNING" ] || return 0
		grep -q "^pid: $$\$" "${OUT_DIR}/p2-local-${RUN_ID}/RUNNING" || return 0
		rm -f -- "${OUT_DIR}/p2-local-${RUN_ID}/RUNNING"
		return 0
	fi
	if [ "${OUT_LOCAL}" = "${OUT_DIR}/p2-${RUN_ID}" ]; then
		[ -f "${OUT_DIR}/p2-${RUN_ID}/RUNNING" ] || return 0
		grep -q "^pid: $$\$" "${OUT_DIR}/p2-${RUN_ID}/RUNNING" || return 0
		rm -f -- "${OUT_DIR}/p2-${RUN_ID}/RUNNING"
		return 0
	fi
	echo "gate: RUNNING marker NOT removed: the artifact is ${OUT_LOCAL} and this removal only knows p2-local-${RUN_ID} and p2-${RUN_ID}" >&2
	return 0
}

# ---- the seal ----
#
# `make clean` keeps a folder p2-<run id> that holds a file named SEALED, and
# refuses to remove one that does not have it. The output of a run on the hosts
# cannot be made again, so the script writes the seal by itself.
#
# The seal is written while the run is alive and finished in al_salir,
# when it ends. It holds the checks the run expected and the verdicts it
# gave: a complete run has as many of one as of the other, and one that
# was killed is short.
#
# One flag is enough, SELLO_ESCRITO_AQUI. No subcommand takes the run id of
# another run, so this script never works in the folder of another.
# seal_artifact is called twice in a run, in phase_hygiene_fierro and in
# al_salir, and the second call finds the seal there.
es_artefacto_de_fierro() {
	# $1 is the name of the folder. The name of a rehearsal is ruled out
	# first: a seal says that the output is worth keeping, and a rehearsal
	# must not have one.
	#
	# p2-fleet-<run id> does not pass either, because no digit follows p2-. If a
	# run on the hosts is killed, that folder is left with no seal, and `make
	# clean UNSEALED_OK=1` removes it.
	case "$1" in
		p2-local-*) return 1 ;;
		p2-[0-9]*Z-[0-9]*) return 0 ;;
		*) return 1 ;;
	esac
}

seal_artifact() {
	# A rehearsal never seals. `make clean` removes its folder.
	[ "${ES_FIERRO}" -eq 1 ] || return 0
	[ "${RUN_STARTED}" -eq 1 ] || return 0
	es_artefacto_de_fierro "$(basename "${OUT_LOCAL}")" || return 0
	[ -d "${OUT_LOCAL}" ] || return 0
	# An empty folder gets no seal, because `make clean` would then keep it for
	# good. Some phases make the folder and write nothing in it.
	#
	# RUNNING does not count as content. The seal is written while the run is
	# alive, so the marker is there, and it goes away at the end. Every place
	# that asks whether a folder is empty has to leave it out: here,
	# artefactos_de_fierro_sin_sello, veredicto_del_sello and the Makefile. If
	# they did not agree, a folder with only that file could be neither sealed
	# nor removed.
	[ -n "$(ls -A "${OUT_LOCAL}" 2>/dev/null | grep -vx RUNNING)" ] || return 0
	if [ -e "${OUT_LOCAL}/SEALED" ]; then
		# The second call of a run finds the seal of the first one and ends
		# here. A seal that this run did not write is not touched.
		[ "${SELLO_ESCRITO_AQUI}" -eq 1 ] && return 0
		echo "gate: ${OUT_LOCAL}/SEALED exists and THIS run did not write it, so nothing here is touched and no seal is completed" >&2
		return 0
	fi
	{
		echo "Phase 2 iron gate artifact, sealed by gate/p2.sh."
		echo
		echo "run id:      ${RUN_ID}"
		echo "subcommand:  ${SUBCOMANDO:-unknown}"
		echo "started:     ${ARRANCO_A:-not recorded}"
		echo "sealed:      $(date -u '+%Y-%m-%dT%H:%M:%SZ')"
		echo "HEAD:        ${PROV_HEAD:-not recorded}"
		echo "uncommitted: ${PROV_DIRTY:-not recorded}"
		echo "hosts:       ${NAYLAMP_GATE_HOSTS:-not recorded}"
		echo "naylampd:    ${PROV_SHA:-not recorded}"
		echo "expected:    ${EXPECTED:-not recorded}"
		echo "verdicts:    ${VERDICTS# }"
		echo
		echo "This file is what keeps make clean from taking the directory. It is"
		echo "written on RED as well as on green, because a red run is evidence and"
		echo "this house archives the output of a red arm. The verdicts line above is"
		echo "rewritten once, when the run closes, and the closed: line is that"
		echo "moment: a seal with no closed: line was written by a run that did not"
		echo "reach its own end. Remove this file when the run stops being cited,"
		echo "which is a decision for a person and not for make clean."
	} > "${OUT_LOCAL}/SEALED" || true
	# `|| true`, so that a redirection that fails has the same effect in every
	# version of bash: whether it ends the script under set -e is not the same
	# in all of them. The check below decides.
	#
	# It asks for content and not only for the file. A full disk can leave an
	# empty SEALED, and the run would end well with a seal that says nothing.
	if [ ! -s "${OUT_LOCAL}/SEALED" ]; then
		rm -f -- "${OUT_LOCAL}/SEALED"
		echo "gate: the seal could NOT be written at ${OUT_LOCAL}/SEALED, so this run's artifact is unsealed and make clean will refuse to sweep gate/out" >&2
		return 0
	fi
	SELLO_ESCRITO_AQUI=1
	note "sealed the artifact: ${OUT_LOCAL}/SEALED"
}

# The seal is finished in al_salir. A kill -9 between the seal and the exit
# trap leaves it short, with the marker RUNNING beside it, and that can be read
# from the folder.
completa_el_sello() {
	[ "${SELLO_ESCRITO_AQUI}" -eq 1 ] || return 0
	[ -f "${OUT_LOCAL}/SEALED" ] || return 0
	# One form of name only. A rehearsal never gets here, because seal_artifact
	# returns at once and the flag stays at 0.
	case "${OUT_LOCAL}" in
		"${OUT_DIR}/p2-${RUN_ID}") ;;
		*)
			echo "gate: the seal was written but NOT completed: ${OUT_LOCAL} is not p2-${RUN_ID}" >&2
			return 0 ;;
	esac
	local esperada marca linea vistas
	# A SEALED.a-medias left by a process that died while it wrote is removed
	# first. The seal keeps `make clean` away from this folder, so nobody else
	# would remove it.
	rm -f -- "${OUT_DIR}/p2-${RUN_ID}/SEALED.a-medias"
	esperada="$(grep -m1 '^expected:' "${OUT_DIR}/p2-${RUN_ID}/SEALED" 2>/dev/null)"
	marca="$(date -u '+%Y-%m-%dT%H:%M:%SZ')"
	# The new text is written beside the seal, checked, and then moved over it
	# in one step. An edit in place that died half way would leave a seal that
	# still stops `make clean` and has lost what it said.
	#
	# It is written with a redirection. In bash 3.2 a `case` inside `$( )` is a
	# syntax error that `bash -n` does not see, and the script goes on with the
	# wrong text and status 0.
	#
	# `|| [ -n "${linea}" ]` keeps a last line that has no line feed. `read`
	# returns false on it, and the count of lines below would not show the loss,
	# because the line `closed:` makes up for it.
	vistas=0
	{
		while IFS= read -r linea || [ -n "${linea}" ]; do
			case "${linea}" in
				verdicts:*)
					vistas=$((vistas + 1))
					printf 'verdicts:    %s\n' "${VERDICTS# }"
					printf 'closed:      %s\n' "${marca}" ;;
				closed:*) ;;
				*) printf '%s\n' "${linea}" ;;
			esac
		done < "${OUT_DIR}/p2-${RUN_ID}/SEALED"
	} > "${OUT_DIR}/p2-${RUN_ID}/SEALED.a-medias" || true
	# `|| true` as in seal_artifact.
	#
	# The order of these questions matters. First, whether the new file was
	# written at all: with a folder that cannot be written the loop does not
	# run, and asking for the verdicts first would blame the seal. Then what it
	# holds, and last whether it agrees. The line `expected:` has to stay byte
	# for byte the same, because it is what two seals are compared by.
	if [ ! -s "${OUT_DIR}/p2-${RUN_ID}/SEALED.a-medias" ]; then
		rm -f -- "${OUT_DIR}/p2-${RUN_ID}/SEALED.a-medias"
		echo "gate: the seal could not be completed; it keeps the verdicts the hygiene phase wrote" >&2
		echo "gate: nothing could be written beside it, so that seal now looks like one from a run that did not reach its end, and there is no way to say otherwise from inside a directory that cannot be written" >&2
	elif [ "${vistas}" -eq 0 ]; then
		rm -f -- "${OUT_DIR}/p2-${RUN_ID}/SEALED.a-medias"
		echo "gate: the seal has no verdicts line, so it was left exactly as it was and carries no closed line" >&2
	elif [ "$(grep -m1 '^expected:' "${OUT_DIR}/p2-${RUN_ID}/SEALED.a-medias" 2>/dev/null)" = "${esperada}" ] \
		&& [ "$(grep -c '' "${OUT_DIR}/p2-${RUN_ID}/SEALED.a-medias" 2>/dev/null)" -ge "$(grep -c '' "${OUT_DIR}/p2-${RUN_ID}/SEALED" 2>/dev/null)" ]; then
		# The move is checked too. If it failed, SEALED.a-medias would stay
		# in a folder that `make clean` does not touch, and no later run
		# would remove it.
		if ! mv -f -- "${OUT_DIR}/p2-${RUN_ID}/SEALED.a-medias" "${OUT_DIR}/p2-${RUN_ID}/SEALED"; then
			rm -f -- "${OUT_DIR}/p2-${RUN_ID}/SEALED.a-medias"
			echo "gate: the seal could not be completed; the rewrite was correct but could not be moved on top of it, and the leftover beside it was removed" >&2
		fi
	else
		rm -f -- "${OUT_DIR}/p2-${RUN_ID}/SEALED.a-medias"
		echo "gate: the seal could not be completed; it keeps the verdicts the hygiene phase wrote" >&2
		echo "gate: the rewrite did not match the seal it came from, so nothing was moved on top of it" >&2
	fi
}

# artefactos_de_fierro_sin_sello looks for outputs of this script without a
# seal. It leaves the ones of other scripts alone, so that the verdict of this
# run does not depend on them. gate/p1.sh looks for its own.
#
# It prints how many it looked at and then the ones without a seal. The number
# lets the caller say something true when there were none: "all of them are
# sealed" over an empty folder would read as the real thing. It comes through
# the output because the caller uses a command substitution, where a variable
# would be lost.
artefactos_de_fierro_sin_sello() {
	local d b out="" vistos=0
	if [ -d "${OUT_DIR}" ]; then
		for d in "${OUT_DIR}"/*; do
			[ -d "${d}" ] || continue
			b="$(basename "${d}")"
			es_artefacto_de_fierro "${b}" || continue
			# RUNNING is left out, as in seal_artifact.
			[ -n "$(ls -A "${d}" 2>/dev/null | grep -vx RUNNING)" ] || continue
			vistos=$((vistos + 1))
			[ -e "${d}/SEALED" ] && continue
			out="${out} ${b}"
		done
	fi
	printf '%s%s' "${vistos}" "${out}"
}

# veredicto_del_sello seals first and looks afterwards, so the search includes
# the output of this run. If it could not seal itself, it fails here and not
# when somebody looks for the seal. Both forms of hygiene call it. In a
# rehearsal seal_artifact does nothing, and only the search runs.
#
# ---- how many rehearsals are kept ----
#
# A rehearsal has no seal, so nothing else would remove its folder. The last
# five are kept. They are looked at just after a failure, and they can be made
# again in minutes. The output of a run on the hosts is never removed here.
#
# ---- a run that is still alive ----
#
# marcador_de says whether the run of a folder is alive, dead, or left no
# marker. A folder whose run is alive is never removed, however old it is.
#
# It looks at the process and not only at the file, as the Makefile does. A
# marker whose process died does not protect the folder, or a run stopped with
# kill -9 would stay for good, and a message says that it is being removed. kill
# -0 also fails for a process of another user, so ps is asked as well, and only
# a pid that neither of them sees is dead.
marcador_de() {
	local d="$1" pid
	[ -f "${d}/RUNNING" ] || { printf 'sin-marcador'; return 0; }
	pid="$(head -n1 <<< "$(sed -n 's/^pid: //p' "${d}/RUNNING" 2>/dev/null)")"
	case "${pid}" in
		''|0|*[!0-9]*) printf 'ilegible'; return 0 ;;
	esac
	if kill -0 "${pid}" 2>/dev/null || ps -p "${pid}" >/dev/null 2>&1; then
		printf 'vivo'
	else
		printf 'muerto'
	fi
}

CONSERVA_ENSAYOS=5

barre_ensayos_viejos() {
	# Only in a rehearsal. A run on the hosts removes nothing here.
	#
	# It prints its zero too, so that the caller always gets a number.
	[ "${ES_FIERRO}" -eq 1 ] && { printf '0'; return 0; }
	local nombre d n=0 retirados=0 propio
	propio="$(basename "${OUT_LOCAL}")"
	# The loop goes over names and not over paths, so a space in the path does
	# not matter. The form of the names is the one this script makes.
	for nombre in $(cd "${OUT_DIR}" 2>/dev/null && ls -dt p2-local-[0-9]*Z-[0-9]* 2>/dev/null); do
		d="${OUT_DIR}/${nombre}"
		[ -d "${d}" ] || continue
		# The folder of this run is left out by its name. It may not be the
		# newest when two runs overlap.
		[ "${nombre}" = "${propio}" ] && continue
		n=$((n + 1))
		[ "${n}" -le "${CONSERVA_ENSAYOS}" ] && continue
		# A folder whose run is alive stays, and still counts among the five.
		# One whose run died is removed, and a message says so.
		case "$(marcador_de "${d}")" in
			vivo)
				echo "gate: NOT removing ${d}: its run is still alive, marker and live pid inside" >&2
				continue ;;
			ilegible)
				echo "gate: NOT removing ${d}: it carries a marker whose pid cannot be read, and that is not the same as being dead" >&2
				continue ;;
			muerto)
				echo "gate: removing ${d} under the cap: it carries the marker of an unfinished run" >&2 ;;
		esac
		# The path is OUT_DIR and a name of the exact form this script makes.
		# Any other name is reported and nothing is removed.
		case "${nombre}" in
			p2-local-[0-9]*Z-[0-9]*)
				rm -rf -- "${OUT_DIR}/${nombre}"
				retirados=$((retirados + 1)) ;;
			*)
				echo "gate: NOT removing ${d}: not a rehearsal artifact of this gate" >&2 ;;
		esac
	done
	# The folders of nodes whose run has no output any more.
	# limpia_flota removes the ones of the current run, so any other
	# comes from a run that died.
	local flota id
	for flota in $(cd "${OUT_DIR}" 2>/dev/null && ls -d p2-local-fleet-[0-9]*Z-[0-9]* 2>/dev/null); do
		[ -d "${OUT_DIR}/${flota}" ] || continue
		id="${flota#p2-local-fleet-}"
		[ -d "${OUT_DIR}/p2-local-${id}" ] && continue
		case "${flota}" in
			p2-local-fleet-[0-9]*Z-[0-9]*)
				rm -rf -- "${OUT_DIR}/${flota}"
				retirados=$((retirados + 1)) ;;
			*)
				echo "gate: NOT removing ${OUT_DIR}/${flota}: not a rehearsal fleet of this gate" >&2 ;;
		esac
	done
	printf '%s' "${retirados}"
}

veredicto_del_sello() {
	seal_artifact
	# Only when there was something to seal. A run that wrote nothing gets none.
	#
	# It looks at the file and not at the flag. With a seal that was
	# already there the flag is 0, and this would report as unsealed an
	# output that is sealed.
	if [ "${ES_FIERRO}" -eq 1 ] && [ ! -e "${OUT_LOCAL}/SEALED" ] \
		&& [ -d "${OUT_LOCAL}" ] && [ -n "$(ls -A "${OUT_LOCAL}" 2>/dev/null | grep -vx RUNNING)" ]; then
		fail "P2.hygiene: this run wrote an artifact and did not seal it, so make clean will refuse to sweep gate/out until somebody seals it by hand"
	fi
	local sin vistos
	sin="$(artefactos_de_fierro_sin_sello)"
	vistos="${sin%% *}"
	sin="${sin#"${vistos}"}"
	if [ -n "${sin}" ]; then
		fail "P2.hygiene: p2 iron artifacts under gate/out with no SEALED file, which make clean will refuse to sweep:${sin}"
	elif [ "${vistos}" -eq 0 ]; then
		note "P2.hygiene: there is no p2 iron artifact under gate/out, so this phase attests nothing about seals. A rehearsal writes p2-local-* and this is its normal answer"
	else
		note "P2.hygiene: all ${vistos} p2 iron artifacts under gate/out carry their seal, counted one by one"
	fi
}

phase_build() {
	begin_check
	mkdir -p "${OUT_DIR}" "${OUT_LOCAL}" "${FLEET}"
	escribe_running
	if [ "${ES_FIERRO}" -eq 1 ]; then
		# The hosts run linux/arm64, so their binary comes from gate/build.sh,
		# which has the flags and the rule for renewing the certificates.
		note "iron: cross compiling through gate/build.sh, linux/arm64 static"
		( cd "${REPO_DIR}" && ./gate/build.sh ) >>"${OUT_LOCAL}/build.log" 2>&1 || stop "gate/build.sh failed"
		[ -f "${OUT_DIR}/naylampd" ] || stop "gate/build.sh left no linux/arm64 naylampd in gate/out"
		# BIN is the native build, which this machine uses to drive the hosts.
		# What the hosts run is the cross compiled naylampd, and P2.pre.identity
		# compares its digest.
		( cd "${REPO_DIR}" && go build -o "${BIN}" ./engine/cmd/naylampd ) || stop "the native driver did not build"
		note "cross compiled naylampd $(stat -f%z "${OUT_DIR}/naylampd" 2>/dev/null || stat -c%s "${OUT_DIR}/naylampd") bytes, sha256 $(shasum -a 256 "${OUT_DIR}/naylampd" | cut -c1-16)"
	else
		note "rehearsal: building naylampd NATIVE; the iron path cross compiles linux/arm64 through gate/build.sh"
		( cd "${REPO_DIR}" && go build -o "${BIN}" ./engine/cmd/naylampd ) || stop "naylampd did not build"
	fi
	note "built naylampd $(stat -f%z "${BIN}" 2>/dev/null || stat -c%s "${BIN}") bytes, sha256 $(shasum -a 256 "${BIN}" | cut -c1-16)"

	# The certificates. gate/build.sh has the rule for renewing them, so
	# this calls it. With expired ones the TLS handshake breaks and no
	# leader appears.
	local stale=0 id
	for id in "${NODE_IDS[@]}" "${CLIENT_ID}"; do
		# The key is checked too. With valid certificates and no
		# node-<id>-key.pem the handshake breaks in the same way.
		if [ ! -f "${CERT_DIR}/node-${id}.pem" ] || [ ! -f "${CERT_DIR}/node-${id}-key.pem" ] || \
		   ! openssl x509 -in "${CERT_DIR}/node-${id}.pem" -noout -checkend "${CERT_MARGEN_SEG}" >/dev/null 2>&1; then
			stale=1
		fi
	done
	if [ ! -f "${CERT_DIR}/ca.pem" ] || ! openssl x509 -in "${CERT_DIR}/ca.pem" -noout -checkend "${CERT_MARGEN_SEG}" >/dev/null 2>&1; then
		stale=1
	fi
	if [ "${stale}" -eq 1 ]; then
		note "certificates missing or within ${CERT_MARGEN_SEG}s of expiry: re-minting through gate/build.sh"
		( cd "${REPO_DIR}" && ./gate/build.sh ) >>"${OUT_LOCAL}/build.log" 2>&1 || stop "gate/build.sh failed while minting certificates"
	else
		note "certificates present and not expiring within ${CERT_MARGEN_SEG}s: reused"
	fi
	# P2.build is a verdict of its own, so that `p2.sh build` has one to give.
	local id
	[ -x "${BIN}" ] || fail "P2.build: ${BIN} is missing or not executable"
	for id in "${NODE_IDS[@]}" "${CLIENT_ID}"; do
		[ -f "${CERT_DIR}/node-${id}.pem" ] || fail "P2.build: no certificate for id ${id}"
		[ -f "${CERT_DIR}/node-${id}-key.pem" ] || fail "P2.build: no private key for id ${id}"
		openssl x509 -in "${CERT_DIR}/node-${id}.pem" -noout -checkend "${CERT_MARGEN_SEG}" >/dev/null 2>&1 \
			|| fail "P2.build: the certificate for id ${id} is expired or expires within ${CERT_MARGEN_SEG}s"
	done
	[ -f "${CERT_DIR}/ca.pem" ] || fail "P2.build: no CA certificate"
	[ "${CHECK_FAILED}" -eq 0 ] && pass "P2.build: naylampd built and the TLS material for ${#NODE_IDS[@]} nodes plus the client is present and not expiring within ${CERT_MARGEN_SEG}s"
	end_check P2.build
}

phase_pre() {
	if [ "${ES_FIERRO}" -eq 1 ]; then
		phase_pre_fierro
		return
	fi
	begin_check
	local n
	for n in "${NODE_IDS[@]}"; do
		launch_node "${n}"
	done
	for n in "${NODE_IDS[@]}"; do
		if wait_listening "${n}" 0; then
			note "node ${n} listening on ${HOSTADDR}:${NODE_PORTS[$n]}, pid $(node_pid "$n")"
		else
			fail "P2.pre.fleet: node ${n} never reported listening"
		fi
	done
	# A leader has to be there before anything is written. The probe is a
	# search, because a write would leave an entry in the log that the manifest
	# does not name.
	local out i ok=0
	for i in $(seq 1 40); do
		out="$(client_op -op search -vec "$(vec_for 1)" -k 1)"
		if committed "${out}"; then ok=1; break; fi
		sleep 0.25
	done
	if [ "${ok}" -eq 1 ]; then
		[ "${CHECK_FAILED}" -eq 0 ] && pass "P2.pre.fleet: the three replicas reported listening and a query was served, so a leader exists and nothing was written to prove it"
	else
		fail "P2.pre.fleet: no query was served in ten seconds, so no leader formed"
	fi
	end_check P2.pre.fleet

	# Every replica has to be running the file that this run built. launch_node
	# calls it by its full path, and `ps -o args=` prints the command as it was
	# called, so another binary shows. A second run could have built the shared
	# file in gate/out again.
	begin_check
	local n args vistos=0
	for n in "${NODE_IDS[@]}"; do
		node_alive "$n" || { fail "P2.pre.identity: node ${n} is not running, so its binary cannot be read"; continue; }
		args="$(ps -p "$(node_pid "$n")" -o args= 2>/dev/null || true)"
		case "${args}" in
			"${BIN} node"*) vistos=$((vistos + 1)) ;;
			"") fail "P2.pre.identity: node ${n} did not answer with its command line" ;;
			*) fail "P2.pre.identity: node ${n} is executing [${args%% *}] and this run built [${BIN}]" ;;
		esac
	done
	if [ "${vistos}" -ne "${#NODE_IDS[@]}" ]; then
		fail "P2.pre.identity: ${vistos} of ${#NODE_IDS[@]} replicas confirmed against the binary this run built"
	fi
	[ "${CHECK_FAILED}" -eq 0 ] && pass "P2.pre.identity: the ${vistos} replicas are executing ${BIN}, sha256 $(shasum -a 256 "${BIN}" | cut -c1-16) (on iron this compares three uploads by digest)"
	end_check P2.pre.identity

	not_run P2.pre.sysrq "there is no /proc/sys/kernel/sysrq on this machine and no sysrq-b to permit; the iron path reads the value on all three hosts and fails loudly if the reboot bit is off"
}

# ---- phase_pre on the hosts ----
#
# It starts nothing: gate/p2-preflight.sh leaves the nodes running. It asks
# three things: whether every host answers, whether every one runs the binary of
# this run, and whether every one allows the restart by sysrq.
phase_pre_fierro() {
	local n out i ok=0 sha_local sha_remoto vistos=0 v permiten=0
	begin_check
	for n in "${NODE_IDS[@]}"; do
		case "$(ask_on "$n" 'true'; echo $?)" in
			0) note "node ${n} at ${HOSTS[$n]} answers" ;;
			1) fail "P2.pre.fleet: node ${n} answered NO to a probe that cannot answer NO, which means the channel is lying" ;;
			*) fail "P2.pre.fleet: node ${n} at ${HOSTS[$n]} could not be read" ;;
		esac
	done
	# A search, as in the rehearsal, because it needs a leader and
	# leaves no entry.
	for i in $(seq 1 40); do
		out="$(client_op -op search -vec "$(vec_for 1)" -k 1)"
		if committed "${out}"; then ok=1; break; fi
		sleep 0.25
	done
	if [ "${ok}" -eq 1 ]; then
		[ "${CHECK_FAILED}" -eq 0 ] && pass "P2.pre.fleet: the three hosts answer and a query was served, so a leader exists and nothing was written to prove it"
	else
		fail "P2.pre.fleet: no query was served in ten seconds, so no leader formed"
	fi
	end_check P2.pre.fleet

	# By content. This compares the digest of naylamp/bin/naylampd, where
	# gate/deploy.sh puts it, with the local build.
	begin_check
	sha_local="$(shasum -a 256 "${OUT_DIR}/naylampd" 2>/dev/null | cut -d' ' -f1)"
	if [ -z "${sha_local}" ]; then
		fail "P2.pre.identity: there is no cross compiled naylampd in gate/out to compare against"
	else
		for n in "${NODE_IDS[@]}"; do
			sha_remoto="$(read_on "$n" "0" 'sha256sum naylamp/bin/naylampd | cut -d" " -f1')" || {
				fail "P2.pre.identity: node ${n} binary digest could not be read"
				continue
			}
			if [ "${sha_remoto}" = "${sha_local}" ]; then
				vistos=$((vistos + 1))
			else
				fail "P2.pre.identity: node ${n} carries ${sha_remoto:0:16} and this run cross compiled ${sha_local:0:16}"
			fi
		done
		if [ "${vistos}" -ne "${#NODE_IDS[@]}" ]; then
			fail "P2.pre.identity: ${vistos} of ${#NODE_IDS[@]} hosts carry the binary this run built"
		fi
	fi
	[ "${CHECK_FAILED}" -eq 0 ] && pass "P2.pre.identity: the ${vistos} hosts carry ${sha_local:0:16}, byte identical to the cross compiled build"
	end_check P2.pre.identity

	# Without this permission the cut would do nothing and the checks below
	# would pass over hosts that never lost power. 0 allows nothing, 1 allows
	# everything, and above 1 it is a mask whose bit 128 is the restart.
	begin_check
	for n in "${NODE_IDS[@]}"; do
		v="$(sysrq_de "$n")" || { fail "P2.pre.sysrq: node ${n} /proc/sys/kernel/sysrq could not be read, and an unreadable answer is not a permission"; continue; }
		if sysrq_permite_reinicio "${v}"; then
			permiten=$((permiten + 1))
			note "node ${n} sysrq=${v}, the reboot bit is on"
		else
			fail "P2.pre.sysrq: node ${n} sysrq=${v}, which does not permit the reboot key, so the cut would be a no-op"
		fi
	done
	if [ "${permiten}" -ne "${#NODE_IDS[@]}" ]; then
		fail "P2.pre.sysrq: ${permiten} of ${#NODE_IDS[@]} hosts permit the reboot key, and the cut needs the three"
	fi
	[ "${CHECK_FAILED}" -eq 0 ] && pass "P2.pre.sysrq: the ${permiten} hosts permit the reboot key"
	end_check P2.pre.sysrq
}

phase_provenance() {
	begin_check
	local head dirty
	# Either read can come back empty, and the check below then fails and says
	# so. Under set -e the run would end here with no verdict.
	head="$(cd "${REPO_DIR}" && git rev-parse HEAD 2>/dev/null || true)"
	dirty="$(cd "${REPO_DIR}" && git status --porcelain 2>/dev/null | wc -l | tr -d ' ' || true)"
	# They are kept for the seal, which is written two phases later. Reading
	# them back from provenance.txt would trust a file that may be half written.
	# In the subcommands that skip this phase they stay empty, and the seal says
	# "not recorded".
	PROV_HEAD="${head}"
	PROV_DIRTY="${dirty}"
	note "HEAD ${head}"
	note "uncommitted entries: ${dirty}"
	note "toolchain $(go version)"
	note "run id ${NOMBRE_CORRIDA}"
	# The digest is computed once, for the output and for the seal, so that both
	# say the same. `|| true`, because under pipefail and set -e a shasum that
	# fails would end the run with no verdict.
	PROV_SHA="$(shasum -a 256 "${BIN}" 2>/dev/null | cut -d' ' -f1 || true)"
	{
		echo "run: ${NOMBRE_CORRIDA}"
		echo "head: ${head}"
		echo "uncommitted: ${dirty}"
		echo "toolchain: $(go version)"
		echo "repo: ${REPO_DIR}"
		echo "naylampd sha256: ${PROV_SHA}"
		echo "machine: $(uname -sr) $(sysctl -n hw.model 2>/dev/null || echo unknown)"
		echo "load at start: $(uptime | sed 's/.*load averages*: //')"
	} > "${OUT_LOCAL}/provenance.txt"
	# A rehearsal may run with changes that are not committed. It records how
	# many there are and does not refuse. What it asks is that git gives a
	# commit and that the file was written.
	if [ -z "${head}" ]; then
		fail "P2.provenance: ${REPO_DIR} did not answer with a head, so nothing anchors this run"
	fi
	if [ ! -s "${OUT_LOCAL}/provenance.txt" ]; then
		fail "P2.provenance: provenance.txt is missing or empty, so the run recorded nothing"
	fi
	[ "${CHECK_FAILED}" -eq 0 ] && pass "P2.provenance: head ${head:0:12}, ${dirty} uncommitted entries, toolchain and binary digest written to provenance.txt"
	end_check P2.provenance
}

phase_workload() {
	begin_check
	local t0 t1 i n_ok=0 n_try=0
	: > "${MANIFEST}"
	t0="$(ahora)"
	for i in $(seq 1 30); do
		n_try=$((n_try + 1))
		if manifest_put "${i}" "$(vec_for "${i}")"; then n_ok=$((n_ok + 1)); fi
	done
	for i in 3 11 19; do
		n_try=$((n_try + 1))
		if manifest_del "${i}"; then n_ok=$((n_ok + 1)); fi
	done
	t1="$(ahora)"
	T_WORKLOAD="$(delta "${t0}" "${t1}")"
	local lines
	lines="$(wc -l < "${MANIFEST}" | tr -d ' ')"
	note "workload: ${n_ok} of ${n_try} operations acked, manifest holds ${lines} lines, ${T_WORKLOAD}s"
	# The manifest must have lines, and as many as operations that exited 0.
	# An empty one, or one that lost a line, would make every later check
	# easier to pass.
	if [ "${lines}" -eq 0 ]; then
		fail "P2.workload.acked: the manifest is empty, so every later check would be vacuous"
	elif [ "${lines}" -ne "${n_ok}" ]; then
		fail "P2.workload.acked: ${n_ok} operations exited 0 and the manifest holds ${lines} lines"
	elif [ "${n_ok}" -ne "${n_try}" ]; then
		fail "P2.workload.acked: ${n_try} operations attempted and only ${n_ok} acked"
	else
		pass "P2.workload.acked: ${n_ok} of ${n_try} acked and the manifest holds exactly those ${lines}"
	fi
	end_check P2.workload.acked
}

# ---- phase_cut ----
#
# On the hosts it cuts the three. With one left up, Raft would repair the other
# two from it, and the checks after the cut would pass even if the engine synced
# nothing. For the same reason the mutant would not lose anything. P2.cut.fired
# asks for the three to have restarted, by their boot id.
phase_cut() {
	if [ "${ES_FIERRO}" -eq 1 ]; then
		phase_cut_fierro
		return
	fi
	begin_check
	local n before after cut_any=0 rc_b rc_a ilegibles=0
	declare -a PID_BEFORE=() BYTES_BEFORE=()
	for n in "${NODE_IDS[@]}"; do
		PID_BEFORE[$n]="$(node_pid "$n")"
		# A log that cannot be read is remembered here and counted once,
		# below. Counting it in both loops would give more unreadable logs
		# than replicas.
		BYTES_BEFORE[$n]="$(entry_log_bytes "$n")" && rc_b=0 || rc_b=$?
		[ "${rc_b}" -ne 0 ] && BYTES_BEFORE[$n]="ilegible"
	done
	note "cutting nodes 1 and 2 with kill -9; the iron path cuts the THREE with echo b > /proc/sysrq-trigger"
	for n in 1 2; do
		kill -9 "${PID_BEFORE[$n]}" 2>/dev/null || true
	done
	sleep 1
	for n in 1 2; do
		if node_alive "$n"; then
			fail "P2.cut.fired: node ${n} is still alive after the cut"
		else
			note "node ${n} pid ${PID_BEFORE[$n]} is gone"
		fi
	done
	[ "${CHECK_FAILED}" -eq 0 ] && pass "P2.cut.fired: the two cut replicas are gone"
	end_check P2.cut.fired

	for n in 1 2; do
		after="$(entry_log_bytes "$n")" && rc_a=0 || rc_a=$?
		before="${BYTES_BEFORE[$n]}"
		if [ "${rc_a}" -ne 0 ] || [ "${before}" = "ilegible" ]; then
			note "node ${n} entry log: ILEGIBLE on at least one side, so this replica contributes nothing"
			ilegibles=$((ilegibles + 1))
			continue
		fi
		note "node ${n} entry log: ${before} bytes before the cut, ${after} after"
		[ "${after}" -lt "${before}" ] && cut_any=$((cut_any + 1))
	done
	not_run P2.cut.bytes "kill -9 does not evict the page cache, so nothing on disk can be lost here and a green would attest nothing; measured this run, bytes lost across the cut: ${cut_any} of 2 replicas, ${ilegibles} unreadable readings. The iron path does not measure the log at all here: it measures a third canary written unsynced inside a bounded window, which is the only reading that separates a dry cut from a healthy barrier"
	not_run P2.cut.envuelo "nothing is written while the nodes are cut here; the writer that does it runs on the hosts"
}

# phase_cut_fierro prepares the canary, arms it, cuts the three hosts and checks
# by the boot id that they went down. It does not read the Raft log to know
# whether the cut removed something, because with a working fsync no
# acknowledged write is lost. The canary says it.
#
# ---- writes at the moment of the cut ----
#
# What is checked is that an acknowledged write is on disk. If the workload
# ended before the cut, the system would have time to write everything by
# itself, and the check would pass with or without an fsync. So a client goes on
# writing until the hosts go down, and the mutant loses the writes that were
# acknowledged just before.

# The ids of those writes. vec_for uses only the lowest eight bits of an id, and
# P2.recover.acked searches by vector, so two ids that share those bits would be
# the same point. The range is above the 30 ids of the workload and below 256,
# and comprueba_rango_en_vuelo checks it before anything is written.
ID_EN_VUELO_DESDE=100
# The writer stops after so many ids, or after so many failures in a row. The
# second is what ends it when the hosts go down.
EN_VUELO_MAX=120
EN_VUELO_FALLOS_SEGUIDOS=3
# How long to wait for the first acknowledgement, in quarters of a second.
# Twelve are three seconds, which leaves room inside the five of VENTANA_MAX.
EN_VUELO_ESPERA_MAX=12

# veredicto_en_vuelo is a function so that gate/p2-iron-test.sh can call it
# without hosts.
veredicto_en_vuelo() {
	# It opens its own check, and begin_check clears the flag of failures. So it
	# is called after `end_check P2.cut.fired`, and never inside that check,
	# where it would erase what had already failed.
	begin_check
	local acks_en_vuelo
	acks_en_vuelo="$(grep -c '^ack ' "${OUT_LOCAL}/en-vuelo.txt" 2>/dev/null || true)"
	[ -n "${acks_en_vuelo}" ] || acks_en_vuelo=0
	if [ "${acks_en_vuelo}" -gt 0 ]; then
		pass "P2.cut.envuelo: ${acks_en_vuelo} write(s) were acknowledged in flight and the power went while the writer was still going, so the ack half of the property was exercised"
		end_check P2.cut.envuelo
	else
		not_run P2.cut.envuelo "not one write was acknowledged in flight before the cut, so the ack half was never exercised: whatever the workload's acks did below is a fact about a thirty second journal timer and not about a barrier"
	fi
}

# pliega_en_vuelo_sin_ack adds to the manifest, as uncertain, every id that was
# sent and has no confirmed line. It can run twice. The writer calls it when it
# ends and the exit trap calls it too, so that no id that was committed is
# missing from the manifest.
pliega_en_vuelo_sin_ack() {
	local enviados="${OUT_LOCAL}/en-vuelo-enviados.txt"
	[ -f "${enviados}" ] || return 0
	local id vec
	while read -r id vec; do
		[ -n "${id}" ] || continue
		grep -q "^put ${id} ${vec} confirmed\$" "${MANIFEST}" 2>/dev/null && continue
		grep -q "^put ${id} ${vec} uncertain\$" "${MANIFEST}" 2>/dev/null && continue
		echo "put ${id} ${vec} uncertain" >> "${MANIFEST}"
	done < "${enviados}"
}

# escritor_en_vuelo writes to the cluster without stopping until the connection
# dies, which is what the cut does. It runs on this machine.
#
# Each operation leaves one line in the manifest:
#
#   exit 0   confirmed. It was acknowledged, so it has to be in the log
#            after the cut
#   another  uncertain. It was sent and no answer came back, so it may be in
#            the log or not. Without this line, its id would read as one
#            nobody wrote
#
# Never both, because the value of an id with an uncertain line is not checked.
# The line is written after the operation. The loop runs here and survives the
# cut, so it always gets to write it.
#
# comprueba_rango_en_vuelo checks that no vector of this range is one of the
# workload or the zero vector, before anything is written. The range could stop
# being good if DIM, the limit or the ids of the workload changed.
comprueba_rango_en_vuelo() {
	local id v choques=0 cero=0
	local -a carga=()
	local c
	for c in $(seq 1 30); do carga+=("$(vec_for "${c}")"); done
	id="${ID_EN_VUELO_DESDE}"
	while [ "${id}" -lt $(( ID_EN_VUELO_DESDE + EN_VUELO_MAX )) ]; do
		v="$(vec_for "${id}")"
		case "${v}" in
			*[1-9]*) ;;
			*) cero=$(( cero + 1 )) ;;
		esac
		for c in "${carga[@]}"; do
			[ "${v}" = "${c}" ] && choques=$(( choques + 1 ))
		done
		id=$(( id + 1 ))
	done
	printf '%s %s' "${choques}" "${cero}"
}

escritor_en_vuelo() {
	local id="${ID_EN_VUELO_DESDE}" tope=$(( ID_EN_VUELO_DESDE + EN_VUELO_MAX ))
	local out vec seguidos=0 choques
	# The range is checked before anything is written.
	choques="$(comprueba_rango_en_vuelo)"
	if [ "${choques}" != "0 0" ]; then
		echo "gate: refusing to write in flight: the id range ${ID_EN_VUELO_DESDE}..$(( ID_EN_VUELO_DESDE + EN_VUELO_MAX - 1 )) gives [${choques}] collisions and zero vectors against the workload's, and a search by vector would then answer with the wrong id" >&2
		: > "${OUT_LOCAL}/en-vuelo.txt"
		return 0
	fi
	: > "${OUT_LOCAL}/en-vuelo.txt"
	# Each id is noted before it is sent, in a file apart from the manifest. If
	# the run is stopped between the answer and its line, the id is still known,
	# and pliega_en_vuelo_sin_ack adds it as uncertain.
	: > "${OUT_LOCAL}/en-vuelo-enviados.txt"
	while [ "${id}" -lt "${tope}" ]; do
		vec="$(vec_for "${id}")"
		printf '%s %s\n' "${id}" "${vec}" >> "${OUT_LOCAL}/en-vuelo-enviados.txt"
		out="$(client_op -op put -id "${id}" -vec "${vec}")"
		if committed "${out}"; then
			echo "put ${id} ${vec} confirmed" >> "${MANIFEST}"
			printf 'ack %s %s\n' "${id}" "$(date -u '+%Y-%m-%dT%H:%M:%SZ')" >> "${OUT_LOCAL}/en-vuelo.txt"
			seguidos=0
		else
			printf 'sin-ack %s %s\n' "${id}" "$(date -u '+%Y-%m-%dT%H:%M:%SZ')" >> "${OUT_LOCAL}/en-vuelo.txt"
			seguidos=$(( seguidos + 1 ))
			[ "${seguidos}" -ge "${EN_VUELO_FALLOS_SEGUIDOS}" ] && break
		fi
		id=$(( id + 1 ))
	done
	pliega_en_vuelo_sin_ack
	# The last acknowledgement before the cut goes to a file of the run.
	# Every write up to that line has to survive, and nothing is asked of the
	# ones after it.
	{
		echo "the in-flight manifest closes at the LAST ack received before the cut"
		echo "last ack:        $(grep '^ack ' "${OUT_LOCAL}/en-vuelo.txt" | tail -1)"
		echo "first sin-ack:   $(head -1 <<< "$(grep '^sin-ack ' "${OUT_LOCAL}/en-vuelo.txt")")"
		echo "acks:            $(grep -c '^ack ' "${OUT_LOCAL}/en-vuelo.txt" || true)"
		echo "no acks:         $(grep -c '^sin-ack ' "${OUT_LOCAL}/en-vuelo.txt" || true)"
	} > "${OUT_LOCAL}/en-vuelo-frontera.txt"
}

phase_cut_fierro() {
	local n antes despues rc t_arma t_corte ventana v id_antes id_despues linea_frontera
	declare -a BOOT_ANTES=() TESTIGO_ANTES=()

	# --- the boot ids before, which say later whether each host restarted ---
	begin_check
	for n in "${NODE_IDS[@]}"; do
		id_antes="$(boot_id_de "$n")" || { fail "P2.cut.fired: node ${n} boot id could not be read BEFORE the cut, so nothing after it can be compared"; continue; }
		BOOT_ANTES[$n]="${id_antes}"
		note "node ${n} boot id before: ${id_antes}"
	done

	# --- prepare the canary and check that it is on disk ---
	for n in "${NODE_IDS[@]}"; do
		if ! testigo_siembra "$n"; then
			fail "P2.cut.fired: node ${n} would not seed its canary, so this run has no witness of the cut"
			continue
		fi
		antes="$(testigo_tamano "$n")" || { fail "P2.cut.fired: node ${n} canary size unreadable after seeding"; continue; }
		if [ "${antes}" != "${TESTIGO_SEMILLA}" ]; then
			fail "P2.cut.fired: node ${n} canary seeded at ${antes} bytes and ${TESTIGO_SEMILLA} were asked for"
		fi
		TESTIGO_ANTES[$n]="${antes}"
	done
	if [ "${CHECK_FAILED}" -ne 0 ]; then
		end_check P2.cut.fired
		# Here the writer has not started, so its verdict says that, and not
		# that nothing was acknowledged.
		not_run P2.cut.envuelo "the phase left before the canaries were in place, so the in-flight writer never started and there was nothing to acknowledge"
		not_run P2.cut.bytes "the canary was not in place, so the cut has no witness and this verdict is not a reading"
		return
	fi

	# --- arm, cut, and measure the time between them ---
	#
	# Whether each canary was armed is kept per node. One that was not armed has
	# the same size as one that lost its tail.
	#
	# The writer starts before arming, and the three hosts are armed at the same
	# time. The time that counts goes from arming to the cut and has to stay
	# under VENTANA_MAX. By the time the three are armed the writer already has
	# an answer, so the wait below takes nothing.
	#
	# The clock is read before arming and not after, because the file that was
	# armed first is the one that waited longest.
	note "starting the in-flight writer against host 1; the manifest closes at the last ack received before the cut"
	escritor_en_vuelo &
	PID_EN_VUELO=$!

	t_arma="$(ahora)"
	declare -a TESTIGO_ARMADO=()
	local armados=0 pids_arma="" rc_arma
	for n in "${NODE_IDS[@]}"; do
		# testigo_arma runs as the condition of the `if`, where set -e does not
		# end the subshell when it fails. Written before a `;`, a host that did
		# not arm would leave no status and would end the whole run.
		#
		# Each echo has its own redirection, so the file of the status gets one
		# digit and nothing that testigo_arma prints.
		( if testigo_arma "$n"; then echo 0 > "${OUT_LOCAL}/arma-rc-${n}"; else echo 1 > "${OUT_LOCAL}/arma-rc-${n}"; fi ) &
		pids_arma="${pids_arma} $!"
	done
	wait ${pids_arma}
	for n in "${NODE_IDS[@]}"; do
		rc_arma="$(cat "${OUT_LOCAL}/arma-rc-${n}" 2>/dev/null || echo 1)"
		if [ "${rc_arma}" = 0 ]; then
			TESTIGO_ARMADO[$n]=1
			armados=$((armados + 1))
		else
			TESTIGO_ARMADO[$n]=0
			fail "P2.cut.fired: node ${n} would not arm its canary, so nothing it says about the cut is evidence"
		fi
	done
	if [ "${armados}" -eq 0 ]; then
		# The writer is already running here, so it is stopped, and what it had
		# sent goes to the manifest.
		kill "${PID_EN_VUELO}" 2>/dev/null || true
		wait "${PID_EN_VUELO}" 2>/dev/null || true
		pliega_en_vuelo_sin_ack
		PID_EN_VUELO=""
		end_check P2.cut.fired
		not_run P2.cut.envuelo "no canary was armed, so the phase returns without cutting; the in-flight writer was stopped and what it had sent was folded into the manifest as uncertain, and with no cut there is no ack half to judge"
		not_run P2.cut.bytes "no canary was armed on any host, so there is nothing whose loss could be read"
		return
	fi
	# The three cuts go at the same time. Each one is a new ssh connection, and
	# one after another they could use up VENTANA_MAX.
	#
	# The writer runs in the background and on this machine, so the cut falls
	# while it writes. It ends by itself when the connection dies.
	#
	# Before the cut this waits for one acknowledged write, up to a limit. The
	# first one takes an ssh connection, the start of the client and a TLS
	# handshake, and a cut that came sooner would find none. If none comes, the
	# cut goes on and P2.cut.envuelo says that there was none.
	local espera_ack=0
	while [ "${espera_ack}" -lt "${EN_VUELO_ESPERA_MAX}" ]; do
		grep -q '^ack ' "${OUT_LOCAL}/en-vuelo.txt" 2>/dev/null && break
		kill -0 "${PID_EN_VUELO}" 2>/dev/null || break
		sleep 0.25
		espera_ack=$(( espera_ack + 1 ))
	done
	if grep -q '^ack ' "${OUT_LOCAL}/en-vuelo.txt" 2>/dev/null; then
		note "the in-flight writer has at least one acknowledged write; cutting now, so its age at the cut is as close to zero as this gate can put it"
	else
		note "the in-flight writer has NOT acknowledged anything within $(( EN_VUELO_ESPERA_MAX / 4 )) s; cutting anyway, and P2.cut.envuelo will say the ack half was not exercised"
	fi
	note "cutting the THREE with echo b > /proc/sysrq-trigger, fired in parallel"
	local pids_corte=""
	for n in "${NODE_IDS[@]}"; do
		corta_en "$n" &
		pids_corte="${pids_corte} $!"
	done
	# Only the cuts are waited for. A `wait` without arguments would also
	# wait for the writer, and the time measured below would be wrong by
	# half a minute.
	# shellcheck disable=SC2086
	wait ${pids_corte}
	t_corte="$(ahora)"
	ventana="$(delta "${t_arma}" "${t_corte}")"
	note "window between arming the canary and firing the cut: ${ventana} s (bound ${VENTANA_MAX} s, root is mounted commit=30)"

	# --- they go down and they come back, each within a limit ---
	for n in "${NODE_IDS[@]}"; do
		v="$(espera_caida "$n" 60 "${t_corte}")" && note "node ${n} stopped answering ssh ${v} s after the cut" \
			|| fail "P2.cut.fired: node ${n} never stopped answering ssh within 60 s of the cut, so it was not cut and every reading below about it is about a live machine"
	done
	for n in "${NODE_IDS[@]}"; do
		v="$(espera_vuelta "$n" 300 "${t_corte}")" && note "node ${n} answered ssh again ${v} s after the cut" \
			|| fail "P2.cut.fired: node ${n} did not answer ssh within 300 s of the cut (${v} s elapsed)"
	done

	# --- the boot id changed on the three ---
	#
	# The writer has ended by now, after its three failures in a row, and its
	# file is read before deciding what had to survive.
	wait "${PID_EN_VUELO}" 2>/dev/null || true
	PID_EN_VUELO=""
	pliega_en_vuelo_sin_ack
	if [ -s "${OUT_LOCAL}/en-vuelo-frontera.txt" ]; then
		while IFS= read -r linea_frontera; do
			note "in flight: ${linea_frontera}"
		done < "${OUT_LOCAL}/en-vuelo-frontera.txt"
	else
		fail "P2.cut.fired: the in-flight writer left no boundary file, so this run cannot say which acks it had received when the power went"
	fi

	# P2.cut.envuelo: whether any write was acknowledged while the writer ran.
	# With none, the run says only what the workload says, and those writes had
	# time to reach the disk without an fsync. That is not a failure of the
	# engine, so the verdict is none and not fail.
	local vueltas=0
	for n in "${NODE_IDS[@]}"; do
		id_despues="$(boot_id_de "$n")" || { fail "P2.cut.fired: node ${n} boot id could not be read after the cut"; continue; }
		if [ "${id_despues}" = "${BOOT_ANTES[$n]}" ]; then
			fail "P2.cut.fired: node ${n} kept boot id ${id_despues}, so it never rebooted and its data never lost power"
		else
			vueltas=$((vueltas + 1))
			note "node ${n} boot id after: ${id_despues}, changed"
		fi
	done
	if ! corte_completo "${vueltas}" "${#NODE_IDS[@]}"; then
		fail "P2.cut.fired: ${vueltas} of ${#NODE_IDS[@]} replicas rebooted, and this gate requires the three; a survivor makes every green below attest replication and not durability"
	fi
	[ "${CHECK_FAILED}" -eq 0 ] && pass "P2.cut.fired: the THREE rebooted, by boot id, ${vueltas} of ${#NODE_IDS[@]}"
	end_check P2.cut.fired

	# After the end_check of P2.cut.fired, because it opens a check of its own.
	veredicto_en_vuelo

	# --- P2.cut.bytes: what the canary says ---
	begin_check
	local secos=0 enteros=0 ilegibles=0 bajo_semilla=0
	for n in "${NODE_IDS[@]}"; do
		# A host whose canary was not armed says nothing about the cut, and
		# counts as unreadable.
		if [ "${TESTIGO_ARMADO[$n]}" -ne 1 ]; then
			note "node ${n} canary was never armed, so it says nothing about the cut"
			ilegibles=$((ilegibles + 1))
			continue
		fi
		despues="$(testigo_tamano "$n")" && rc=0 || rc=$?
		if [ "${rc}" -ne 0 ]; then
			note "node ${n} canary: ILEGIBLE after the cut"
			ilegibles=$((ilegibles + 1))
			continue
		fi
		note "node ${n} canary: ${TESTIGO_ANTES[$n]} bytes synced, $(( TESTIGO_SEMILLA + TESTIGO_COLA )) expected if nothing was cut, ${despues} found"
		case "$(testigo_veredicto "${despues}" "${TESTIGO_SEMILLA}" "${TESTIGO_COLA}")" in
			bajo-semilla)
				# Smaller than the part that was synced: the cut took bytes that
				# had been fsynced, below the filesystem. It is a failure and
				# never counts as a good cut.
				bajo_semilla=$((bajo_semilla + 1))
				fail "P2.cut.bytes: node ${n} came back BELOW its synced seed, ${despues} of ${TESTIGO_SEMILLA}, so the cut took bytes that had crossed fsync; that is not a dry cut, it is a broken barrier under the filesystem"
				;;
			seco)    secos=$((secos + 1)) ;;
			entero)  enteros=$((enteros + 1)) ;;
			parcial) secos=$((secos + 1)); note "node ${n} canary came back PARTIAL at ${despues} bytes, which is still a dry cut" ;;
			*)       ilegibles=$((ilegibles + 1)) ;;
		esac
	done
	# The time goes first. After too long, the canary proves nothing.
	if ! ventana_dentro "${ventana}"; then
		not_run P2.cut.bytes "the canary was armed ${ventana} s before the cut and the bound is ${VENTANA_MAX} s; with the root at commit=30 the tail may have reached the platter on its own, so this reading is not evidence either way"
	elif [ "${ilegibles}" -ne 0 ]; then
		not_run P2.cut.bytes "${ilegibles} of ${#NODE_IDS[@]} canaries could not be read after the cut, and an unreadable canary is not a clean bill"
	elif [ "${bajo_semilla}" -ne 0 ]; then
		end_check P2.cut.bytes
		return
	elif [ "${secos}" -eq 0 ]; then
		not_run P2.cut.bytes "the ${enteros} readable canaries came back WHOLE, so nothing on them lost power: the machines rebooted but their unsynced tail survived, and no green below attests durability"
	else
		pass "P2.cut.bytes: ${secos} of ${#NODE_IDS[@]} canaries lost their unsynced tail, so the cut was dry on those hosts; window ${ventana} s of ${VENTANA_MAX} s"
	fi
	end_check P2.cut.bytes
}

phase_recover() {
	local t0 t1
	t0="$(ahora)"
	if [ "${ES_FIERRO}" -eq 1 ]; then
		phase_recover_arranque_fierro
	else
		phase_recover_arranque_local
	fi
	phase_recover_lecturas "${t0}"
}

# The data folders are copied first, with the nodes stopped. After the cut
# nothing runs on the hosts, so each folder holds what was on disk. Once a
# node starts, opening the storage cuts a torn tail (Storage.replaySegment)
# and Raft brings back from the leader whatever is missing, and neither can be
# told afterwards.
phase_recover_arranque_fierro() {
	local n v listo=0 t0 rc_l
	declare -a ANTES_LISTEN_FIERRO=()
	begin_check
	# How many times each one had said that it listens, before starting it. What
	# shows that it started is that the number grew.
	for n in "${NODE_IDS[@]}"; do
		ANTES_LISTEN_FIERRO[$n]="$(lineas_listening_en "$n")" && rc_l=0 || rc_l=$?
		if [ "${rc_l}" -ne 0 ]; then
			ANTES_LISTEN_FIERRO[$n]=""
			fail "P2.recover.boots: node ${n} listening count could not be read before the relaunch, so no growth can be asserted"
		fi
	done
	for n in "${NODE_IDS[@]}"; do
		if copia_fria_de "$n" "${OUT_LOCAL}/cold-node${n}"; then
			note "node ${n} cold copy taken with the motor stopped, $(find "${OUT_LOCAL}/cold-node${n}" -type f 2>/dev/null | wc -l | tr -d ' ') files"
		else
			fail "P2.recover.boots: node ${n} cold copy could not be taken, and taking it later would audit a healed log"
		fi
	done
	# gate/cluster.sh starts the nodes, with the same command as always.
	for n in "${NODE_IDS[@]}"; do
		if "${GATE_DIR}/cluster.sh" start-node "$n" >>"${OUT_LOCAL}/relaunch.log" 2>&1; then
			note "node ${n} relaunched through gate/cluster.sh start-node"
		else
			fail "P2.recover.boots: node ${n} did not relaunch; see relaunch.log"
		fi
	done
	t0="$(ahora)"
	for n in "${NODE_IDS[@]}"; do
		if [ -z "${ANTES_LISTEN_FIERRO[$n]}" ]; then
			fail "P2.recover.boots: node ${n} has no baseline count, so its return cannot be asserted"
			continue
		fi
		v="$(espera_vuelta_listening "$n" 120 "${ANTES_LISTEN_FIERRO[$n]}" "${t0}")" \
			&& { listo=$((listo + 1)); note "node ${n} announced listening again ${v} s after the relaunch, count above ${ANTES_LISTEN_FIERRO[$n]}"; } \
			|| fail "P2.recover.boots: node ${n} never announced listening ABOVE its earlier count of ${ANTES_LISTEN_FIERRO[$n]} within 120 s (${v} s elapsed)"
	done
	[ "${CHECK_FAILED}" -eq 0 ] && pass "P2.recover.boots: the ${listo} replicas started from their own directories, and their cold copies were taken before any of them did"
	end_check P2.recover.boots
}

# lineas_listening_en <n>: how many times that host has said that it listens.
# The log is appended to across starts, so the line alone does not say that the
# node started again. A host that cannot be read is not a zero.
lineas_listening_en() {
	local n="$1" v
	v="$(read_on "${n}" "0 1" 'grep -c listening naylamp/logs/node.log 2>/dev/null')" || return 2
	v="$(printf '%s' "${v}" | tr -d '[:space:]')"
	case "${v}" in
		'') v=0 ;;
		*[!0-9]*) return 2 ;;
	esac
	printf '%s' "${v}"
}

# espera_vuelta_listening <n> <seconds> <previous count> <starting instant>:
# waits until that host says it listens more times than before and its pid file
# names a live process, up to a limit. The time it prints counts from the
# starting instant, which is the same for the three.
espera_vuelta_listening() {
	local n="$1" tope="$2" antes="$3" t0="$4" i=0 ahora_n
	while [ "${i}" -lt "${tope}" ]; do
		ahora_n="$(lineas_listening_en "${n}")" && 		[ "${ahora_n}" -gt "${antes}" ] && 		ask_on "${n}" 'pid=$(cat naylamp/naylampd.pid 2>/dev/null); [ -n "${pid}" ] && kill -0 "${pid}"' && {
			delta "${t0}" "$(ahora)"
			return 0
		}
		sleep 1
		i=$(( i + 1 ))
	done
	delta "${t0}" "$(ahora)"
	return 1
}

phase_recover_arranque_local() {
	begin_check
	local n
	declare -a ANTES_LISTEN=()
	for n in 1 2; do
		ANTES_LISTEN[$n]="$(lineas_listening "$n")"
	done
	for n in 1 2; do
		launch_node "${n}"
	done
	for n in 1 2; do
		if wait_listening "${n}" "${ANTES_LISTEN[$n]}"; then
			note "node ${n} came back, pid $(node_pid "$n")"
		else
			fail "P2.recover.boots: node ${n} did not come back"
		fi
	done
	[ "${CHECK_FAILED}" -eq 0 ] && pass "P2.recover.boots: the cut replicas started from their own directories"
	end_check P2.recover.boots
}

phase_recover_lecturas() {
	local t0="$1" t1 n rc
	begin_check
	local out i ok=0
	for i in $(seq 1 40); do
		out="$(client_op -op search -vec "$(vec_for 1)" -k 3)"
		if committed "${out}"; then ok=1; break; fi
		sleep 0.25
	done
	if [ "${ok}" -eq 1 ]; then
		pass "P2.recover.elects: a query was served after the cut, so a leader exists again"
	else
		fail "P2.recover.elects: no query was served in ten seconds after the cut"
	fi
	end_check P2.recover.elects

	# Every acknowledged id has to be there and be found by a search. The first
	# that is missing fails the check. The list comes from the manifest and not
	# from what the cluster says about itself.
	begin_check
	local id vivos=0 ausentes=0
	# The ids that were written and not deleted later, in the order of
	# the manifest.
	/usr/bin/python3 - "${MANIFEST}" > "${OUT_LOCAL}/live-ids.txt" <<'PY'
import sys
# An uncertain line does not count. Those writes were sent and not acknowledged,
# many of them when the hosts were already down, and they may be missing. A line
# with no mark is a confirmed one, as in verifylog.go.
CONFIRMADO, INCIERTO = 'confirmed', 'uncertain'
vivos = []
for renglon in open(sys.argv[1], encoding='utf-8'):
    p = renglon.split()
    if not p:
        continue
    estado = CONFIRMADO
    if p[-1] in (CONFIRMADO, INCIERTO):
        estado, p = p[-1], p[:-1]
    if not p:
        continue
    if estado == INCIERTO:
        continue
    if p[0] == 'put' and p[1] not in vivos:
        vivos.append(p[1])
    elif p[0] == 'del' and p[1] in vivos:
        vivos.remove(p[1])
print('\n'.join(vivos))
PY
	while read -r id; do
		[ -z "${id}" ] && continue
		out="$(client_op -op search -vec "$(vec_for "${id}")" -k 1)"
		if committed "${out}" && grep -q "^id=${id} " <<< "${out}"; then
			vivos=$((vivos + 1))
		else
			ausentes=$((ausentes + 1))
			fail "P2.recover.acked: acked id ${id} did not come back; the query answered: $(printf '%s' "${out}" | tr '\n' '|')"
			break
		fi
	done < "${OUT_LOCAL}/live-ids.txt"
	if [ "${ausentes}" -eq 0 ] && [ "${vivos}" -gt 0 ]; then
		pass "P2.recover.acked: all ${vivos} live acked ids came back and are searchable"
	elif [ "${vivos}" -eq 0 ] && [ "${ausentes}" -eq 0 ]; then
		fail "P2.recover.acked: the live set was empty, so this check saw nothing"
	fi
	end_check P2.recover.acked

	# verify-log and state-hash open the folder for writing, so they work on
	# copies. On the hosts the copies were taken before the nodes started, in
	# phase_recover_fierro, and this only reads them.
	#
	# A majority has to verify, and not the three. Raft acknowledges a write
	# once a majority has it, so one replica may not have the last one. The
	# mutant loses it on the three, so it does not reach a majority.
	begin_check
	local copia fieles=0 mayoria
	mayoria="$(mayoria_de "${#NODE_IDS[@]}")"
	for n in "${NODE_IDS[@]}"; do
		copia="${OUT_LOCAL}/cold-node${n}"
		if [ "${ES_FIERRO}" -eq 0 ]; then
			rm -rf -- "${OUT_LOCAL}/cold-node${n}"
			cp -R "${FLEET}/node${n}/data" "${copia}"
		fi
		if [ ! -d "${copia}" ]; then
			fail "P2.recover.faithful: node ${n} has no cold copy at $(basename "${copia}"), so it cannot be verified"
			continue
		fi
		set +e
		"${BIN}" verify-log -id "${n}" -peers "$(peers_of "$n")" -dir "${copia}" -manifest "${MANIFEST}" -dim "${DIM}" -durable \
			> "${OUT_LOCAL}/verify-node${n}.txt" 2>&1
		rc=$?
		set -e
		if [ "${rc}" -eq 0 ]; then
			fieles=$((fieles + 1))
			note "node ${n} committed log verifies faithful against the manifest"
		else
			note "node ${n} did not verify faithful (exit ${rc}); see verify-node${n}.txt"
		fi
	done
	# With an empty manifest and empty copies verify-log finds nothing wrong,
	# and the check would pass over nothing. The manifest is empty when no
	# operation of the client exited 0.
	if [ ! -s "${MANIFEST}" ]; then
		fail "P2.recover.faithful: the acked manifest is EMPTY, so verifying against it proves nothing and a green here would be a green over nothing"
	elif faithful_suficiente "${fieles}" "${#NODE_IDS[@]}"; then
		pass "P2.recover.faithful: ${fieles} of ${#NODE_IDS[@]} cold copies verify faithful against a manifest of $(grep -vc ' uncertain$' "${MANIFEST}") acknowledged operations plus $(grep -c ' uncertain$' "${MANIFEST}" || true) sent without an answer, and a majority is ${mayoria}"
	else
		fail "P2.recover.faithful: only ${fieles} of ${#NODE_IDS[@]} cold copies verify faithful and a majority is ${mayoria}; see verify-node<n>.txt"
	fi
	end_check P2.recover.faithful

	begin_check
	local h1 h2 r1 r2
	copia="${OUT_LOCAL}/cold-node1"
	if [ ! -d "${copia}" ]; then
		fail "P2.recover.idem: there is no cold copy of node 1, so there is nothing to recover twice"
		end_check P2.recover.idem
		t1="$(ahora)"
		T_RECOVER="$(delta "${t0}" "${t1}")"
		return
	fi
	# The exit status counts. Two equal error messages would otherwise read as
	# two equal digests.
	set +e
	h1="$("${BIN}" state-hash -id 1 -peers "$(peers_of 1)" -dir "${copia}" -dim "${DIM}" 2>/dev/null | tail -1)"; r1=$?
	h2="$("${BIN}" state-hash -id 1 -peers "$(peers_of 1)" -dir "${copia}" -dim "${DIM}" 2>/dev/null | tail -1)"; r2=$?
	set -e
	if [ "${r1}" -ne 0 ] || [ "${r2}" -ne 0 ]; then
		fail "P2.recover.idem: state-hash exited ${r1} and ${r2}, so there is no digest to compare"
	elif [ -n "${h1}" ] && [ "${h1}" = "${h2}" ]; then
		pass "P2.recover.idem: two recoveries from the same directory give the same digest, ${h1}"
	else
		fail "P2.recover.idem: two recoveries gave [${h1}] and [${h2}]"
	fi
	end_check P2.recover.idem
	t1="$(ahora)"
	T_RECOVER="$(delta "${t0}" "${t1}")"
	note "recovery and its verification took ${T_RECOVER}s"
}

# ---- the mutant ----
#
# An engine without its fsync has to lose an acknowledged write under the same
# cut. If it did not, the checks above would not notice a missing fsync either.
#
#   P2.red.mutation  the mutation applies, the mutant builds, and its binary is
#                    not the real one
#   P2.red.bites     with the mutation the durability tests of the tree fail,
#                    and without it the same tests pass
#   P2.red.daemon    three replicas of the mutant elect a leader and
#                    acknowledge a write, so that the run on the hosts does not
#                    stop before its cut
#   P2.red.barrier   after a real cut the mutant has lost an acknowledged write.
#                    It does not run in a rehearsal, because kill -9 leaves the
#                    page cache alone
#   P2.red.fires     the cut of the mutant took place. It needs the hosts too
#
# The mutation goes on a copy of the tracked files as they are now, and not of
# HEAD, so what it changes is what this run measures. The copy is outside the
# repository, and hygiene removes it.
MUT_ROOT="${TMPDIR:-/tmp}/naylamp-p2-mut-${RUN_ID}"
# The build of the mutant for the hosts.
MUT_LINUX="${MUT_ROOT}/naylampd-mutante-linux-arm64"
MUT_MARCA="${MUT_ROOT}/.naylamp-p2-mut"

mut_peers_of() {
	local n="$1" peers="" j
	for j in "${NODE_IDS[@]}"; do
		if [ "$j" != "$n" ]; then
			[ -n "$peers" ] && peers="${peers},"
			peers="${peers}${j}=${HOSTADDR}:${MUT_PORTS[$j]}"
		fi
	done
	printf '%s' "${peers}"
}

phase_red() {
	begin_check
	local mutante="${MUT_ROOT}/naylampd-mutante"
	mkdir -p "${MUT_ROOT}/arbol"
	# The mark holds the pid, so that barre_mutantes_huerfanos can tell the tree
	# of a live run from one that was left behind.
	printf 'pid: %s\nrun: %s\nscript: gate/p2.sh\n' "$$" "${NOMBRE_CORRIDA}" > "${MUT_MARCA}"
	# Only the files that git tracks, as they are now, so gate/out and
	# .git stay out.
	( cd "${REPO_DIR}" && git ls-files -z | xargs -0 tar cf - ) | ( cd "${MUT_ROOT}/arbol" && tar xf - ) \
		|| fail "P2.red.mutation: could not copy the tracked tree"
	# The command is the condition of the `if`, because under set -e a failure
	# would end the script before its status could be read.
	if ! /usr/bin/python3 - "${MUT_ROOT}/arbol/engine/raft/storage.go" <<'MUTPY'
import sys
p = sys.argv[1]
s = open(p, encoding='utf-8').read()
a = """	if err := s.active.Sync(); err != nil {
		return fmt.Errorf("raft: fsync entries: %w", err)
	}
	s.lastIndex = entries[len(entries)-1].Index"""
b = """	// red arm mutation: the AppendEntries barrier removed.
	s.lastIndex = entries[len(entries)-1].Index"""
if s.count(a) != 1:
    sys.exit("the barrier is not where this arm expects it: %d occurrences" % s.count(a))
open(p, 'w', encoding='utf-8').write(s.replace(a, b))
MUTPY
	then
		fail "P2.red.mutation: the barrier is not where this arm expects it in engine/raft/storage.go"
	fi
	( cd "${MUT_ROOT}/arbol" && go build -o "${mutante}" ./engine/cmd/naylampd ) >>"${OUT_LOCAL}/red-build.log" 2>&1 \
		|| fail "P2.red.mutation: the mutant did not build"
	# The hosts run linux/arm64, so the mutant is built for them as well. The
	# native one is needed here, for P2.red.bites and for the local daemon.
	if [ "${ES_FIERRO}" -eq 1 ]; then
		( cd "${MUT_ROOT}/arbol" && GOOS=linux GOARCH=arm64 CGO_ENABLED=0 go build -o "${MUT_LINUX}" ./engine/cmd/naylampd ) >>"${OUT_LOCAL}/red-build.log" 2>&1 \
			|| fail "P2.red.mutation: the mutant did not cross compile for linux/arm64, so nothing could be shipped"
		if [ -f "${MUT_LINUX}" ] && ! grep -q 'ELF.*ARM aarch64' <<< "$(file "${MUT_LINUX}" 2>/dev/null)"; then
			fail "P2.red.mutation: the cross compiled mutant is not an aarch64 ELF: $(file "${MUT_LINUX}" 2>/dev/null | cut -c1-90)"
		fi
	fi
	if [ -f "${mutante}" ] && cmp -s "${BIN}" "${mutante}"; then
		fail "P2.red.mutation: the mutant binary is byte identical to the sane one, so the mutation never reached the compiler"
	fi
	[ "${CHECK_FAILED}" -eq 0 ] && pass "P2.red.mutation: barrier removed, mutant built, sha256 $(shasum -a 256 "${mutante}" | cut -c1-16) against the sane $(shasum -a 256 "${BIN}" | cut -c1-16)"
	end_check P2.red.mutation

	# Both trees are tested. A test that fails on the mutant and on the real
	# tree is a broken test, and not a mutation that was caught.
	begin_check
	local rc_mut_raft rc_san_raft rc_mut_clu rc_san_clu
	set +e
	( cd "${MUT_ROOT}/arbol/engine" && go test -count=1 -run 'TestDropUnsynced_AppendedEntriesSurvivePowerLoss' ./raft/ ) \
		>"${OUT_LOCAL}/red-mut-raft.log" 2>&1; rc_mut_raft=$?
	( cd "${MUT_ROOT}/arbol/engine" && go test -count=1 -run 'TestQuorumPowerLoss_AcknowledgedWriteSurvives' ./naylamp/ ) \
		>"${OUT_LOCAL}/red-mut-cluster.log" 2>&1; rc_mut_clu=$?
	( cd "${REPO_DIR}/engine" && go test -count=1 -run 'TestDropUnsynced_AppendedEntriesSurvivePowerLoss' ./raft/ ) \
		>"${OUT_LOCAL}/red-sane-raft.log" 2>&1; rc_san_raft=$?
	( cd "${REPO_DIR}/engine" && go test -count=1 -run 'TestQuorumPowerLoss_AcknowledgedWriteSurvives' ./naylamp/ ) \
		>"${OUT_LOCAL}/red-sane-cluster.log" 2>&1; rc_san_clu=$?
	set -e
	# The exit status is not enough, because `go test` also fails when the
	# package does not compile. A failure has to show `--- FAIL:` with the name
	# of the test, and a pass has to show `ok`. A log that says that the build
	# failed, or that there was nothing to run, is neither.
	local T_RAFT='TestDropUnsynced_AppendedEntriesSurvivePowerLoss'
	local T_CLU='TestQuorumPowerLoss_AcknowledgedWriteSurvives'
	grep -q "build failed\|no tests to run\|cannot find package" "${OUT_LOCAL}/red-mut-raft.log" \
		&& fail "P2.red.bites: the mutant tree did not even build for engine/raft, so nothing was measured"
	grep -q "build failed\|no tests to run\|cannot find package" "${OUT_LOCAL}/red-mut-cluster.log" \
		&& fail "P2.red.bites: the mutant tree did not even build for engine/naylamp, so nothing was measured"
	grep -q -- "--- FAIL: ${T_RAFT}" "${OUT_LOCAL}/red-mut-raft.log" \
		|| fail "P2.red.bites: ${T_RAFT} did not print its own FAIL line under the mutation"
	grep -q -- "--- FAIL: ${T_CLU}" "${OUT_LOCAL}/red-mut-cluster.log" \
		|| fail "P2.red.bites: ${T_CLU} did not print its own FAIL line under the mutation"
	grep -qE '^ok[[:space:]]' "${OUT_LOCAL}/red-sane-raft.log" \
		|| fail "P2.red.bites: engine/raft is not clean on the SANE tree, so its red on the mutant proves nothing"
	grep -qE '^ok[[:space:]]' "${OUT_LOCAL}/red-sane-cluster.log" \
		|| fail "P2.red.bites: engine/naylamp is not clean on the SANE tree"
	[ "${rc_mut_raft}" -eq 0 ] && fail "P2.red.bites: engine/raft exited 0 under the mutation"
	[ "${rc_mut_clu}" -eq 0 ] && fail "P2.red.bites: engine/naylamp exited 0 under the mutation"
	[ "${rc_san_raft}" -ne 0 ] && fail "P2.red.bites: engine/raft exited non zero on the SANE tree"
	[ "${rc_san_clu}" -ne 0 ] && fail "P2.red.bites: engine/naylamp exited non zero on the SANE tree"
	[ "${CHECK_FAILED}" -eq 0 ] && pass "P2.red.bites: ${T_RAFT} and ${T_CLU} each printed their own FAIL line under the mutation, and both packages print ok on the sane tree"
	end_check P2.red.bites

	# The mutant has to run as a daemon, form a cluster and acknowledge a write.
	# In a rehearsal that is tested here, on loopback. On the hosts
	# phase_red_fierro does it, and this part is skipped, because there are no
	# local ports or address.
	if [ "${ES_FIERRO}" -eq 1 ]; then
		phase_red_fierro "${mutante}"
		return
	fi
	begin_check
	local n out i ok=0 mgroup=""
	for n in "${NODE_IDS[@]}"; do
		mkdir -p "${MUT_ROOT}/flota/node${n}"
		NAYLAMP_TLS_CERT="${CERT_DIR}/node-${n}.pem" \
		NAYLAMP_TLS_KEY="${CERT_DIR}/node-${n}-key.pem" \
		NAYLAMP_TLS_CA="${CERT_DIR}/ca.pem" \
		nohup "${mutante}" node -id "${n}" -listen "${HOSTADDR}:${MUT_PORTS[$n]}" \
			-peers "$(mut_peers_of "$n")" -client "${CLIENT_ID}=${HOSTADDR}:${MUT_CLIENT_PORT}" \
			-dir "${MUT_ROOT}/flota/node${n}/data" -dim "${DIM}" \
			</dev/null >>"${MUT_ROOT}/flota/node${n}.log" 2>&1 &
		echo $! >> "${OUT_LOCAL}/pids-mut.txt"
		[ -n "${mgroup}" ] && mgroup="${mgroup},"
		mgroup="${mgroup}${n}=${HOSTADDR}:${MUT_PORTS[$n]}"
	done
	for i in $(seq 1 40); do
		set +e
		out="$(NAYLAMP_TLS_CERT="${CERT_DIR}/node-${CLIENT_ID}.pem" \
			NAYLAMP_TLS_KEY="${CERT_DIR}/node-${CLIENT_ID}-key.pem" \
			NAYLAMP_TLS_CA="${CERT_DIR}/ca.pem" \
			"${mutante}" client -listen "${HOSTADDR}:${MUT_CLIENT_PORT}" -group "${mgroup}" \
			-dim "${DIM}" -op put -id 7 -vec "$(vec_for 7)" </dev/null 2>&1)"
		[ $? -eq 0 ] && ok=1
		set -e
		[ "${ok}" -eq 1 ] && break
		sleep 0.25
	done
	if [ "${ok}" -eq 1 ]; then
		pass "P2.red.daemon: three replicas on the MUTANT binary formed a cluster, elected a leader and acked a write, so on iron this arm reaches its cut"
	else
		fail "P2.red.daemon: the mutant fleet never acked a write, so on iron this arm would die before its cut with the fleet powered on"
	fi
	end_check P2.red.daemon

	not_run P2.red.barrier "the cut, and the oracle that would read it. Four things WERE measured above and are named so this line is not read as a promise: the mutation applies, the mutant builds and differs, both defenders print their own FAIL line under it, and three replicas on it form a cluster. What was NOT measured is anything about loss: this rehearsal never cut the mutant, never read anything back from it and never compared it with the sane build. Its single put id=7 enters no manifest. The iron path below does cut it"
	not_run P2.red.fires "the mutant's own cut guard, which on iron is the identity of the binary that was executing when the power went; nothing on loopback can stand in for that"
}

# ---- phase_hygiene on the hosts ----
#
# It asks the hosts, because the pid files of the rehearsal do not exist here.
# The mutant leaves its binary, its data and the canary on each one, and the
# real nodes are stopped to run it.
#
# What is removed there is written out, path by path. They are fixed names that
# this script chose.
phase_hygiene_fierro() {
	begin_check
	local n vivos=0 rc_a
	# 1. the mutant daemons, stopped by their pid file, and then asked again
	for n in "${NODE_IDS[@]}"; do
		ask_on "$n" 'if [ -f naylamp/naylampd-mutante.pid ]; then pid=$(cat naylamp/naylampd-mutante.pid); kill -TERM "$pid" 2>/dev/null || true; sleep 1; kill -9 "$pid" 2>/dev/null || true; fi; true' >/dev/null 2>&1 || true
	done
	# The status is read with `echo $?` inside the substitution. ask_on
	# answers 1 for a no, which is the normal answer here because the daemons
	# were just stopped, and as a command of its own that would end the script
	# under set -e.
	for n in "${NODE_IDS[@]}"; do
		rc_a="$(ask_on "$n" 'pid=$(cat naylamp/naylampd-mutante.pid 2>/dev/null); [ -n "${pid}" ] && kill -0 "${pid}"'; echo $?)"
		case "${rc_a}" in
			0) vivos=$((vivos + 1)); fail "P2.hygiene: node ${n} still has a mutant daemon alive" ;;
			1) ;;
			*) fail "P2.hygiene: node ${n} could not be asked whether its mutant daemon is alive, and an unreadable answer is not a clean host" ;;
		esac
	done
	# 2. what this run left on the three hosts, removed path by path
	for n in "${NODE_IDS[@]}"; do
		ask_on "$n" 'rm -rf -- naylamp/data-mutante; rm -f -- naylamp/bin/naylampd-mutante naylamp/naylampd-mutante.pid naylamp/testigo-corte.bin' >/dev/null 2>&1 || true
	done
	for n in "${NODE_IDS[@]}"; do
		if ask_on "$n" 'test -e naylamp/data-mutante -o -e naylamp/bin/naylampd-mutante -o -e naylamp/testigo-corte.bin'; then
			fail "P2.hygiene: node ${n} still carries something this run put there"
		fi
	done
	# 3. the real nodes are started again, or this phase says that
	# they stay down
	for n in "${NODE_IDS[@]}"; do
		"${GATE_DIR}/cluster.sh" start-node "$n" >>"${OUT_LOCAL}/hygiene.log" 2>&1 || true
	done
	local levantados=0
	for n in "${NODE_IDS[@]}"; do
		if ask_on "$n" 'pid=$(cat naylamp/naylampd.pid 2>/dev/null); [ -n "${pid}" ] && kill -0 "${pid}"'; then
			levantados=$((levantados + 1))
		fi
	done
	if [ "${levantados}" -ne "${#NODE_IDS[@]}" ]; then
		fail "P2.hygiene: the sane fleet is at ${levantados} of ${#NODE_IDS[@]} after this run stopped it for the red arm, so this session leaves the fleet DOWN"
	fi
	# 4. this machine, as in the rehearsal
	rm -rf -- "${OUT_DIR}/p2-fleet-${RUN_ID}"
	# 5. the seal. Steps 1 to 3 speak about the hosts, and this one says that
	# the output of this run will survive a `make clean`
	veredicto_del_sello
	[ "${CHECK_FAILED}" -eq 0 ] && pass "P2.hygiene: the three hosts carry nothing this run put there, no mutant daemon is alive, the sane fleet is back up on ${levantados} of ${#NODE_IDS[@]}, and this run's artifact carries its seal"
	end_check P2.hygiene
}

# ---- the mutant on the hosts ----
#
# It copies the mutant to the three hosts, runs it, and asks two things:
# whether the binary that lost power was the mutant, and whether the
# acknowledged write was lost.
#
# Which binary runs is read by content, with `sha256sum /proc/<pid>/exe`, and it
# has to differ from the real build on the three.
#
# The time between the acknowledgement and the cut has to stay under
# VENTANA_MAX. ext4 writes by itself every 30 seconds on these hosts, so after
# that a write that survived says nothing about the missing fsync. The verdicts
# are then none, with the time printed, and never pass.
phase_red_fierro() {
	local mutante="$1" n sha_sano sha_vivo distintos=0 ilegibles=0
	local pids_corte_rojo=""
	local t_ack t_corte ventana out ok=0 mgroup="" vueltas=0 perdidas=0 v

	sha_sano="$(shasum -a 256 "${BIN}" | cut -d' ' -f1)"

	# --- copy it beside the real one, which gate/omnibus.sh compares ---
	begin_check
	for n in "${NODE_IDS[@]}"; do
		# The one for Linux. A native binary would not run there, and the pid
		# file would hide it until the digest came back empty.
		if [ ! -f "${MUT_LINUX}" ]; then
			fail "P2.red.barrier: there is no linux/arm64 mutant to ship"
			break
		fi
		if scp "${SSH_OPTS[@]}" -q "${MUT_LINUX}" "${NAYLAMP_GATE_USER}@${HOSTS[$n]}:${MUT_REMOTO}" 2>/dev/null \
			&& ask_on "$n" "chmod +x ${MUT_REMOTO}" \
			&& ask_on "$n" "head -c 4 ${MUT_REMOTO} | od -An -c | grep -q 'E   L   F'"; then
			note "mutant shipped to node ${n} as ${MUT_REMOTO}, and it is an ELF there"
		else
			fail "P2.red.barrier: the mutant did not reach node ${n} as a runnable ELF"
		fi
	done
	if [ "${CHECK_FAILED}" -ne 0 ]; then
		end_check P2.red.barrier
		not_run P2.red.fires "the mutant never reached the three hosts, so there was nothing whose identity to read"
		return
	fi

	# --- stop the real nodes and start the mutant, on a port of its own ---
	for n in "${NODE_IDS[@]}"; do
		"${GATE_DIR}/cluster.sh" stop-node "$n" >>"${OUT_LOCAL}/red-iron.log" 2>&1 || true
	done
	for n in "${NODE_IDS[@]}"; do
		[ -n "${mgroup}" ] && mgroup="${mgroup},"
		mgroup="${mgroup}${n}=${PRIV[$n]}:${MUT_PORT_FIERRO}"
	done
	for n in "${NODE_IDS[@]}"; do
		local peers="" j
		for j in "${NODE_IDS[@]}"; do
			if [ "$j" != "$n" ]; then
				[ -n "${peers}" ] && peers="${peers},"
				peers="${peers}${j}=${PRIV[$j]}:${MUT_PORT_FIERRO}"
			fi
		done
		run_on "$n" "cd naylamp || exit 1; mkdir -p data-mutante logs; NAYLAMP_TLS_CERT=certs/node-${n}.pem NAYLAMP_TLS_KEY=certs/node-${n}-key.pem NAYLAMP_TLS_CA=certs/ca.pem nohup ./bin/naylampd-mutante node -id ${n} -listen ${PRIV[$n]}:${MUT_PORT_FIERRO} -peers ${peers} -client ${CLIENT_ID}=${PRIV[1]}:${MUT_CLIENT_PORT_FIERRO} -dir data-mutante -tick 10ms >> logs/mutante.log 2>&1 < /dev/null & echo \$! > naylampd-mutante.pid; sleep 1" \
			>>"${OUT_LOCAL}/red-iron.log" 2>&1 || fail "P2.red.barrier: the mutant would not start on node ${n}"
	done

	# --- which binary runs, by content, on the three ---
	for n in "${NODE_IDS[@]}"; do
		sha_vivo="$(sha_del_binario_vivo "$n" 'naylamp/naylampd-mutante.pid')" || {
			note "node ${n}: /proc/<pid>/exe could not be read"
			ilegibles=$((ilegibles + 1))
			continue
		}
		if [ -z "${sha_vivo}" ]; then
			note "node ${n}: /proc/<pid>/exe answered empty"
			ilegibles=$((ilegibles + 1))
		elif ! identidad_confirmada "${sha_vivo}" "${sha_sano}"; then
			fail "P2.red.barrier: node ${n} is EXECUTING the sane build (${sha_vivo:0:16}), so this arm would measure the wrong binary"
		else
			distintos=$((distintos + 1))
			note "node ${n} is executing ${sha_vivo:0:16}, which differs from the sane ${sha_sano:0:16}"
		fi
	done
	if [ "${ilegibles}" -ne 0 ] || [ "${distintos}" -ne "${#NODE_IDS[@]}" ]; then
		fail "P2.red.barrier: identity confirmed by content on ${distintos} of ${#NODE_IDS[@]} hosts, ${ilegibles} unreadable; this arm requires the three"
		end_check P2.red.barrier
		not_run P2.red.fires "the mutant's identity was not confirmed on the three, so a cut here would measure something unnamed"
		return
	fi

	# --- one acknowledged write, then the cut, with the time measured ---
	for v in $(seq 1 40); do
		set +e
		# The client runs on host 1, as in client_op. -listen takes the
		# address of that host, and the binary and the certificates are the
		# ones that are there.
		out="$(run_on 1 "cd naylamp && NAYLAMP_TLS_CERT=certs/node-${CLIENT_ID}.pem NAYLAMP_TLS_KEY=certs/node-${CLIENT_ID}-key.pem NAYLAMP_TLS_CA=certs/ca.pem ./bin/naylampd client -listen ${PRIV[1]}:${MUT_CLIENT_PORT_FIERRO} -group '${mgroup}' -dim ${DIM} -op put -id 7 -vec '$(vec_for 7)' ; echo __RC__=\$?" 2>&1)"
		# The status is the last line, whole, as in client_op.
		case "$(printf '%s' "${out}" | tail -1)" in
			__RC__=0) ok=1 ;;
		esac
		set -e
		[ "${ok}" -eq 1 ] && break
		sleep 0.25
	done
	if [ "${ok}" -ne 1 ]; then
		fail "P2.red.barrier: the mutant fleet never acked a write, so there is nothing whose survival to measure"
		end_check P2.red.barrier
		not_run P2.red.fires "no acked write on the mutant fleet"
		return
	fi
	# The boot ids before this second cut, so that P2.red.fires can say that the
	# machines lost power.
	declare -a BOOT_ROJO=()
	for n in "${NODE_IDS[@]}"; do
		BOOT_ROJO[$n]="$(boot_id_de "$n")" || fail "P2.red.barrier: node ${n} boot id could not be read before the cut"
	done
	t_ack="$(ahora)"
	note "the mutant fleet acked id=7; cutting the THREE now, in parallel"
	for n in "${NODE_IDS[@]}"; do
		corta_en "$n" &
		pids_corte_rojo="${pids_corte_rojo} $!"
	done
	# Only the cuts are waited for, as in phase_cut_fierro.
	# shellcheck disable=SC2086
	wait ${pids_corte_rojo}
	t_corte="$(ahora)"
	ventana="$(delta "${t_ack}" "${t_corte}")"
	note "window between the mutant ack and the cut: ${ventana} s (bound ${VENTANA_MAX} s, root is mounted commit=30)"

	local caidas=0
	for n in "${NODE_IDS[@]}"; do
		v="$(espera_caida "$n" 60 "${t_corte}")" && { caidas=$((caidas + 1)); note "node ${n} stopped answering ssh ${v} s after the cut"; } \
			|| fail "P2.red.barrier: node ${n} never stopped answering ssh within 60 s of the cut, so it was not cut"
	done
	for n in "${NODE_IDS[@]}"; do
		v="$(espera_vuelta "$n" 300 "${t_corte}")" && { vueltas=$((vueltas + 1)); note "node ${n} answered ssh again ${v} s after the cut"; } \
			|| note "node ${n} did not answer ssh within 300 s (${v} s elapsed)"
	done

	# --- whether the write was lost ---
	#
	# The data folder of the mutant is copied with the node stopped, and
	# verified against a manifest that holds the one write that was
	# acknowledged, as in the checks above.
	#
	# Looking only at whether a segment is empty would not do. The mutation
	# removes the fsync of the entries and not the one of the folder, so a log
	# can hold other bytes and lack this write. And a host that cannot be read,
	# which is likely just after a restart, is not one that lost it.
	local ilegibles_perdida=0
	printf 'put 7 %s\n' "$(vec_for 7)" > "${OUT_LOCAL}/manifest-mutante.txt"
	for n in "${NODE_IDS[@]}"; do
		local copia_m="${OUT_LOCAL}/cold-mutante-node${n}"
		rm -rf -- "${copia_m}"
		mkdir -p "${copia_m}"
		if ! scp "${SSH_OPTS[@]}" -q -r "${NAYLAMP_GATE_USER}@${HOSTS[$n]}:naylamp/data-mutante/." "${copia_m}/" 2>/dev/null; then
			note "node ${n} mutant data directory could not be brought down, so it says nothing"
			ilegibles_perdida=$((ilegibles_perdida + 1))
			continue
		fi
		set +e
		"${BIN}" verify-log -id "${n}" -peers "$(peers_of "$n")" -dir "${copia_m}" -manifest "${OUT_LOCAL}/manifest-mutante.txt" -dim "${DIM}" -durable \
			> "${OUT_LOCAL}/verify-mutante-node${n}.txt" 2>&1
		rc=$?
		set -e
		if [ "${rc}" -eq 0 ]; then
			note "node ${n} mutant log still holds the acked write, so the missing barrier cost it nothing here"
		else
			perdidas=$((perdidas + 1))
			note "node ${n} mutant log does NOT hold the acked write: $(grep -m1 'NOT FAITHFUL\|missing from' "${OUT_LOCAL}/verify-mutante-node${n}.txt" 2>/dev/null | cut -c1-110)"
		fi
	done

	if ! ventana_dentro "${ventana}"; then
		not_run P2.red.barrier "the cut came ${ventana} s after the mutant ack and the bound is ${VENTANA_MAX} s; with the root at commit=30 the journal may have saved what the missing barrier did not, so a surviving write here says nothing about the barrier"
		end_check P2.red.barrier
		not_run P2.red.fires "the window above was spent, so the identity reading stands and the loss reading does not"
		return
	fi
	if [ "${ilegibles_perdida}" -ne 0 ]; then
		not_run P2.red.barrier "${ilegibles_perdida} of ${#NODE_IDS[@]} mutant directories could not be read after the cut, and a host nobody could read is not a host that lost a write"
	elif [ "${vueltas}" -ne "${#NODE_IDS[@]}" ]; then
		fail "P2.red.barrier: ${vueltas} of ${#NODE_IDS[@]} hosts came back, and this arm requires the three"
	elif [ "${perdidas}" -eq 0 ]; then
		fail "P2.red.barrier: the barrierless mutant did NOT lose its acked write on any host, so the sane fleet's green attests nothing"
	else
		pass "P2.red.barrier: the barrierless mutant lost its acked write on ${perdidas} of ${#NODE_IDS[@]} hosts, verified by verify-log against a one line manifest; window ${ventana} s of ${VENTANA_MAX} s"
	fi
	end_check P2.red.barrier

	# P2.red.fires: the binary that lost power was the mutant. Its content
	# was read before the cut, and here the boot id says that the three
	# hosts restarted.
	begin_check
	local reinicios=0 id_r
	for n in "${NODE_IDS[@]}"; do
		id_r="$(boot_id_de "$n")" || { fail "P2.red.fires: node ${n} boot id could not be read after the cut"; continue; }
		if [ "${id_r}" = "${BOOT_ROJO[$n]}" ]; then
			fail "P2.red.fires: node ${n} kept boot id ${id_r}, so it never rebooted and its mutant never lost power"
		else
			reinicios=$((reinicios + 1))
		fi
	done
	if [ "${distintos}" -eq "${#NODE_IDS[@]}" ] && [ "${reinicios}" -eq "${#NODE_IDS[@]}" ]; then
		pass "P2.red.fires: the binary that lost power was the mutant on ${distintos} of ${#NODE_IDS[@]} hosts, read by sha256 of /proc/<pid>/exe and not by path, and the ${reinicios} boot ids changed"
	else
		fail "P2.red.fires: identity by content held on ${distintos} of ${#NODE_IDS[@]} hosts and ${reinicios} of ${#NODE_IDS[@]} rebooted; this arm requires the three on both"
	fi
	end_check P2.red.fires
}

# barre_mutantes_huerfanos removes the mutant trees of runs that are gone and
# keeps the ones of live runs.
#
# It goes by the process and not by the date. Each tree has a mark with the
# pid. kill -0 also fails for a process of another user, so ps is asked as
# well. A mark without a pid is reported and its tree stays, because nothing
# says whose it is.
barre_mutantes_huerfanos() {
	local base="${TMPDIR:-/tmp}" d marca pid retirados=0 dudosos=0
	for d in "${base}"/naylamp-p2-mut-*; do
		[ -d "${d}" ] || continue
		[ "${d}" = "${MUT_ROOT}" ] && continue
		marca="${d}/.naylamp-p2-mut"
		if [ ! -f "${marca}" ]; then
			continue
		fi
		pid="$(sed -n 's/^pid: \([0-9][0-9]*\)$/\1/p' "${marca}" 2>/dev/null)"; pid="$(head -1 <<< "${pid}")"
		if [ -z "${pid}" ]; then
			dudosos=$((dudosos + 1))
			note "mutant tree ${d##*/} carries no pid in its marker, so it is LEFT ALONE: nothing here can tell whether its run is alive"
			continue
		fi
		if kill -0 "${pid}" 2>/dev/null || ps -p "${pid}" >/dev/null 2>&1; then
			note "mutant tree ${d##*/} belongs to pid ${pid}, which is alive: left alone"
			continue
		fi
		case "${d}" in
			"${base}"/naylamp-p2-mut-*) rm -rf -- "${d}"; retirados=$((retirados + 1)) ;;
			*) note "refusing to remove ${d}: it is not a mutant tree of this script" ;;
		esac
	done
	[ "${retirados}" -ne 0 ] && note "swept ${retirados} orphaned mutant trees whose run is gone"
	[ "${dudosos}" -ne 0 ] && note "${dudosos} mutant trees left alone for carrying no pid; they predate the marker that has one"
	return 0
}

# mut_barre <signal or empty>: goes through the pids of the mutant of this run,
# counts the ones that are alive and are ours, and signals them if a signal is
# given. It prints the count. Whether a process is ours is read from its command
# line, and whether it is alive is asked of ps too, because kill -0 fails for a
# process of another user.
mut_barre() {
	local senal="$1" p args vivos=0
	[ -f "${OUT_LOCAL}/pids-mut.txt" ] || { printf '0'; return 0; }
	while read -r p; do
		[ -z "${p}" ] && continue
		case "${p}" in ''|*[!0-9]*) continue ;; esac
		kill -0 "${p}" 2>/dev/null || ps -p "${p}" >/dev/null 2>&1 || continue
		args="$(ps -p "${p}" -o args= 2>/dev/null || true)"
		case "${args}" in
			"${MUT_ROOT}/naylampd-mutante node"*)
				vivos=$((vivos + 1))
				[ -n "${senal}" ] && ${senal} "${p}" 2>/dev/null || true
				;;
		esac
	done < "${OUT_LOCAL}/pids-mut.txt"
	printf '%s' "${vivos}"
}

phase_hygiene() {
	if [ "${ES_FIERRO}" -eq 1 ]; then
		phase_hygiene_fierro
		return
	fi
	begin_check
	local n
	for n in "${NODE_IDS[@]}"; do
		if node_alive "$n"; then
			kill "$(node_pid "$n")" 2>/dev/null || true
		fi
	done
	sleep 1
	for n in "${NODE_IDS[@]}"; do
		if node_alive "$n"; then
			kill -9 "$(node_pid "$n")" 2>/dev/null || true
		fi
	done
	sleep 0.5
	for n in "${NODE_IDS[@]}"; do
		node_alive "$n" && fail "P2.hygiene: node ${n} is still running"
	done
	# The daemons of the mutant are stopped here and then looked for, because
	# the exit trap that also stops them runs after this verdict. Each pid is
	# compared with its command line, so a number that now belongs to another
	# process is left alone.
	mut_barre "kill" >/dev/null
	sleep 1
	mut_barre "kill -9" >/dev/null
	sleep 0.5
	local mut_vivos
	mut_vivos="$(mut_barre "")"
	if [ "${mut_vivos}" -ne 0 ]; then
		fail "P2.hygiene: ${mut_vivos} mutant daemons are still running after this phase tried to stop them"
	fi
	# The prefix is written out and the run id added, and never a
	# variable alone.
	if [ "${ES_FIERRO}" -eq 1 ]; then
		rm -rf -- "${OUT_DIR}/p2-fleet-${RUN_ID}"
	else
		rm -rf -- "${OUT_DIR}/p2-local-fleet-${RUN_ID}"
	fi
	# The tree of the mutant. Its path comes from a variable, so it is removed
	# only if the mark of this run is inside.
	barre_mutantes_huerfanos
	if [ -n "${MUT_ROOT}" ] && [ -f "${MUT_MARCA}" ]; then
		rm -rf -- "${MUT_ROOT}"
		[ -d "${MUT_ROOT}" ] && fail "P2.hygiene: the mutant tree survived its own removal"
	elif [ -d "${MUT_ROOT}" ]; then
		fail "P2.hygiene: ${MUT_ROOT} exists and does not carry this run's marker, so it is not removed"
	fi
	if [ -d "${FLEET}" ]; then
		fail "P2.hygiene: the fleet directory survived its own removal"
	fi
	# The search for outputs without a seal runs in a rehearsal too.
	# seal_artifact does nothing there.
	veredicto_del_sello
	# fail keeps the flag that decides, whatever part of the phase called it.
	[ "${CHECK_FAILED}" -eq 0 ] && pass "P2.hygiene: no node left running, the fleet directory is gone, and no p2 iron artifact is left unsealed"
	end_check P2.hygiene
}

# limpia_flota stops whatever is still running. It is called on every exit,
# because only `all` reaches phase_hygiene. It touches only the pids of this run
# and does not call exit, so the status of the script stays.
limpia_flota() {
	local p args
	# Every pid this run started, and not only the last one of each node. Each
	# one is compared with its command line, so a number that now belongs to
	# another process is left alone.
	local lista
	for lista in "${OUT_LOCAL}/pids.txt" "${OUT_LOCAL}/pids-mut.txt"; do
		[ -f "${lista}" ] || continue
		while read -r p; do
			[ -z "${p}" ] && continue
			kill -0 "${p}" 2>/dev/null || continue
			args="$(ps -p "${p}" -o args= 2>/dev/null || true)"
			case "${args}" in
				"${BIN} node"*|"${MUT_ROOT}/naylampd-mutante node"*) kill -9 "${p}" 2>/dev/null || true ;;
			esac
		done < "${lista}"
	done
	# The logs of the nodes go to the output before their folder is removed.
	# They are what a run that failed leaves.
	for n in "${NODE_IDS[@]}"; do
		[ -f "${FLEET}/node${n}.log" ] && cp "${FLEET}/node${n}.log" "${OUT_LOCAL}/node${n}.log" 2>/dev/null || true
	done
	if [ "${ES_FIERRO}" -eq 1 ]; then
		rm -rf -- "${OUT_DIR}/p2-fleet-${RUN_ID}"
	else
		rm -rf -- "${OUT_DIR}/p2-local-fleet-${RUN_ID}"
	fi
}

# al_salir is the only way out. It prints the verdicts even when a phase stopped
# the run, says that it stopped, and never ends with 0 then. Otherwise a run
# that died half way would leave a log full of passes and no last line.
al_salir() {
	local rc=$?
	# set -e is off in the trap. A command that failed here would skip the rest,
	# with the verdicts and the marker.
	set +e
	limpia_flota
	# The seal, for the runs that did not reach phase_hygiene_fierro, so that
	# they keep what they wrote. That phase seals first, while the run can
	# still check it.
	#
	# The order matters:
	#
	#   - the writer is stopped first. An abort can leave it running, and it
	#     would add lines to the manifest after the seal
	#   - the ids that were sent and not acknowledged go to the manifest, which
	#     is part of the output
	#   - limpia_flota has already copied the logs, so a run that wrote nothing
	#     else has something to seal
	#   - the marker goes last. Without it and without a seal, a `make clean`
	#     could remove the folder
	if [ -n "${PID_EN_VUELO:-}" ]; then
		kill "${PID_EN_VUELO}" 2>/dev/null || true
		wait "${PID_EN_VUELO}" 2>/dev/null || true
	fi
	pliega_en_vuelo_sin_ack 2>/dev/null || true
	seal_artifact
	completa_el_sello
	retira_running
	# Old rehearsals are removed at the very end, after the seal and the marker.
	# On the hosts this does nothing.
	local retirados_ensayo
	retirados_ensayo="$(barre_ensayos_viejos)"
	if [ "${retirados_ensayo:-0}" -ne 0 ]; then
		note "rehearsal artifacts retired by the ceiling: ${retirados_ensayo}; the ceiling is ${CONSERVA_ENSAYOS} plus this run's own"
	fi
	if [ "${RUN_STARTED}" -eq 1 ] && [ "${EMITIDO}" -eq 0 ]; then
		echo "gate: the run ABORTED before reaching its verdict block, so nothing above is a result" >&2
		emit_final_verdict || true
		[ "${rc}" -eq 0 ] && rc=1
	fi
	exit "${rc}"
}

usage() {
	cat >&2 <<'USAGE'
usage: NAYLAMP_P2_LOCAL=1 p2.sh <all|build|pre|provenance|red>    (rehearsal, loopback)
       p2.sh <all|build|pre|provenance|red>                       (IRON, three hosts over ssh)

Five subcommands and not one more. An earlier version of this line advertised
nine, five of which fell through to this message: the phases exist as functions
but only these five are wired, because the rest need the fleet a previous phase
left running and there is no state between invocations. Advertising them cost a
directory under gate/out per attempt, since the artifact was created before the
subcommand was validated.

Without NAYLAMP_P2_LOCAL=1 this script takes the IRON path: it sources
gate/common.sh, which refuses on its own unless NAYLAMP_GATE_HOSTS,
NAYLAMP_GATE_PRIVATE and NAYLAMP_GATE_KEY are all set, and it expects the fleet
already up, which is what gate/p2-preflight.sh hot leaves behind. It cuts the
THREE hosts with echo b > /proc/sysrq-trigger. There is no default subcommand: a
bare invocation is a usage error.
USAGE
	exit 2
}

main() {
	local sub="${1:-}"
	[ -z "${sub}" ] && usage
	# The ports are looked at before anything is made. The rehearsal uses eight
	# fixed ports, so two at the same time would clash, and the one that lost
	# would show failed checks that look like a defect of the engine.
	local puerto ocupados=""
	# On the hosts these arrays are empty, and the loop has nothing to do.
	for puerto in ${NODE_PORTS[@]+"${NODE_PORTS[@]}"} "${CLIENT_PORT}" ${MUT_PORTS[@]+"${MUT_PORTS[@]}"} ${MUT_CLIENT_PORT:+"${MUT_CLIENT_PORT}"}; do
		[ "${puerto}" = 0 ] && continue
		if lsof -nP -iTCP:"${puerto}" -sTCP:LISTEN >/dev/null 2>&1; then
			ocupados="${ocupados} ${puerto}"
		fi
	done
	if [ -n "${ocupados}" ]; then
		echo "gate: refusing to run: these loopback ports are already listening:${ocupados}" >&2
		echo "gate: another rehearsal is probably still up. Two runs share these eight ports and the" >&2
		echo "gate: second one would report the property red when what collided was a socket." >&2
		exit 2
	fi

	# The subcommand is checked before anything is made, so a wrong one leaves
	# no folder behind.
	case "${sub}" in
		all|build|pre|provenance|red) ;;
		*) usage ;;
	esac
	local t_start t_end
	t_start="$(ahora)"
	mkdir -p "${OUT_LOCAL}" "${FLEET}"
	trap al_salir EXIT
	trap 'exit 130' INT
	trap 'exit 143' TERM
	banner
	# What the seal says about the call. The time is the one of the
	# start, in UTC.
	SUBCOMANDO="${sub}"
	ARRANCO_A="$(date -u '+%Y-%m-%dT%H:%M:%SZ')"
	RUN_STARTED=1
	case "${sub}" in
		all)
			# A run on the hosts has verdicts that a rehearsal cannot give: the
			# permission for sysrq, the canary, the writes at the moment of the
			# cut, and what the mutant lost.
			if [ "${ES_FIERRO}" -eq 1 ]; then
				EXPECTED="P2.build P2.pre.fleet P2.pre.identity P2.pre.sysrq P2.provenance P2.workload.acked P2.cut.fired P2.cut.bytes P2.cut.envuelo P2.recover.boots P2.recover.elects P2.recover.acked P2.recover.faithful P2.recover.idem P2.red.mutation P2.red.bites P2.red.daemon P2.red.barrier P2.red.fires P2.hygiene"
			else
				EXPECTED="P2.build P2.pre.fleet P2.pre.identity P2.provenance P2.workload.acked P2.cut.fired P2.recover.boots P2.recover.elects P2.recover.acked P2.recover.faithful P2.recover.idem P2.red.mutation P2.red.bites P2.red.daemon P2.hygiene"
			fi
			phase_build
			phase_pre
			phase_provenance
			phase_workload
			phase_cut
			phase_recover
			phase_red
			phase_hygiene
			COMPLETED=1
			;;
		build) EXPECTED="P2.build"; phase_build; COMPLETED=1 ;;
		pre)
			# P2.pre.sysrq is only for the hosts. A verdict that is not in
			# EXPECTED would not be looked at.
			EXPECTED="P2.build P2.pre.fleet P2.pre.identity"
			[ "${ES_FIERRO}" -eq 1 ] && EXPECTED="${EXPECTED} P2.pre.sysrq"
			phase_build; phase_pre; COMPLETED=1 ;;
		provenance) EXPECTED="P2.build P2.provenance"; phase_build; phase_provenance; COMPLETED=1 ;;
		red)
			EXPECTED="P2.build P2.red.mutation P2.red.bites P2.red.daemon"
			[ "${ES_FIERRO}" -eq 1 ] && EXPECTED="${EXPECTED} P2.red.barrier P2.red.fires"
			EXPECTED="${EXPECTED} P2.hygiene"
			phase_build; phase_red; phase_hygiene; COMPLETED=1 ;;
	esac
	t_end="$(ahora)"
	T_OVERHEAD="$(delta "${t_start}" "${t_end}")"
	{
		echo "run: ${NOMBRE_CORRIDA}"
		echo "workload_s: ${T_WORKLOAD:-not measured in this subcommand}"
		echo "recover_and_verify_s: ${T_RECOVER:-not measured in this subcommand}"
		echo "whole_run_s: ${T_OVERHEAD}"
		echo "machine: $(sysctl -n hw.model 2>/dev/null || uname -m), $(uname -sr)"
		echo "toolchain: $(go version)"
		echo "load at start: $(grep '^load at start: ' "${OUT_LOCAL}/provenance.txt" 2>/dev/null | sed 's/^load at start: //' || true)"
		echo "note: an empty load field means this subcommand did not run phase_provenance"
	} > "${OUT_LOCAL}/timings.txt"
	note "timings written to $(basename "${OUT_LOCAL}")/timings.txt"
	emit_final_verdict
}

# NAYLAMP_P2_SOURCE_ONLY=1 defines the functions and runs nothing.
# gate/p2-iron-test.sh uses it to test the ones for the hosts without hosts.
if [ "${NAYLAMP_P2_SOURCE_ONLY:-}" = 1 ]; then
	return 0 2>/dev/null || exit 0
fi

main "$@"
