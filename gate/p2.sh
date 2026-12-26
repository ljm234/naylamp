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
# What this script and p2-preflight.sh have to agree on is in p2-common.sh.
if [ ! -r "${GATE_DIR}/p2-common.sh" ]; then
	echo "gate: ${GATE_DIR}/p2-common.sh is missing, and the width of the vectors and the ports live there" >&2
	exit 2
fi
. "${GATE_DIR}/p2-common.sh"
case "${P2_DIM:-}" in
	''|*[!0-9]*)
		echo "gate: P2_DIM is not a number: '${P2_DIM:-}'" >&2
		exit 2
		;;
esac
DIM="${P2_DIM}"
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
	*) echo "gate: refusing to run: the run id ${RUN_ID} does not have the form of the folders this script removes" >&2; exit 2 ;;
esac

REHEARSAL="${NAYLAMP_P2_LOCAL:-}"

# ---- hosts or rehearsal ----
#
# ES_FIERRO=1 drives the three hosts over ssh, and ES_FIERRO=0 is the rehearsal
# on loopback.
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
	# gate/cluster.sh starts the nodes on the hosts, and takes their extra flags
	# from this variable. What it held before is not used.
	export NAYLAMP_GATE_NODE_FLAGS="${P2_NODE_FLAGS}"
	# How long a query, or an operation of the workload, may wait for a leader,
	# in seconds. Here each try is an ssh connection of its own.
	LIDER_MAX=30
else
	# ---- the nodes of the rehearsal ----
	#
	# Three folders on this machine play the replicas, on loopback ports that no
	# other gate uses. common.sh is not sourced here, because it asks for the
	# addresses of the hosts.
	NODE_IDS=(1 2 3)
	CLIENT_ID=90
	HOSTADDR=127.0.0.1
	NODE_PORTS=("${P2_NODE_PORTS[@]}")
	CLIENT_PORT="${P2_CLIENT_PORT}"
	MUT_PORTS=("${P2_MUT_PORTS[@]}")
	MUT_CLIENT_PORT="${P2_MUT_CLIENT_PORT}"
	LIDER_MAX=10
fi

# NOMBRE_CORRIDA is the name of the run, made once for the banner, the marker
# and timings.txt.
if [ "${ES_FIERRO}" -eq 1 ]; then
	NOMBRE_CORRIDA="p2-${RUN_ID}"
else
	NOMBRE_CORRIDA="p2-local-${RUN_ID}"
fi

# The name decides what `make clean` does. The Makefile goes by its form:
# p2-local-<run id> is the output of a rehearsal and is removed. p2-<run id> is
# the output of a run on the hosts. It is kept when it holds SEALED, and without
# that file make refuses to clean unless UNSEALED_OK=1 is given.
if [ "${ES_FIERRO}" -eq 1 ]; then
	FLEET="${OUT_DIR}/p2-fleet-${RUN_ID}"
	OUT_LOCAL="${OUT_DIR}/p2-${RUN_ID}"
else
	FLEET="${OUT_DIR}/p2-local-fleet-${RUN_ID}"
	OUT_LOCAL="${OUT_DIR}/p2-local-${RUN_ID}"
fi
MANIFEST="${OUT_LOCAL}/manifest.txt"
BIN="${OUT_DIR}/p2-naylampd"   # one for every run, so that a rehearsal does not copy it
# BIN_NODOS is what the nodes run. On the hosts it is the build for linux/arm64
# that gate/build.sh leaves, and BIN only reads the copies of their data.
if [ "${ES_FIERRO}" -eq 1 ]; then
	BIN_NODOS="${OUT_DIR}/naylampd"
else
	BIN_NODOS="${BIN}"
fi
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
# HOSTS_EN_USO is 1 once this run has begun to use the hosts and until their logs
# are in its output.
HOSTS_EN_USO=0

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
# end_check <verdict>: a check that failed gives fail. One that was already given
# as not run keeps that word, so the seal has one word for it and not two.
end_check() {
	if [ "${CHECK_FAILED}" -ne 0 ]; then
		record_verdict "$1" fail
	elif [ "$(verdict_of "$1")" != none ] || [[ "${VERDICTS}" != *" $1="* ]]; then
		record_verdict "$1" pass
	fi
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
		echo "gate: NOT A SUCCESS; the run ended before its first check" >&2
		return 1
	fi
	local id v bad=""
	for id in ${EXPECTED}; do
		v="$(verdict_of "${id}")"
		printf 'gate: verdict %s = %s\n' "${id}" "${v}" >&2
		[ "${v}" != pass ] && bad="${bad} ${id}(${v})"
	done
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
# How long the workload, the recovery and the whole run take, measured once each.
# timings.txt gets them, with the machine, the toolchain and the load.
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
	# would break the script. It is printed twice, once for each stream: tee
	# /dev/stderr would open the file behind stderr again and empty it.
	#
	# A run on the hosts has a text of its own. Its output cannot be made again,
	# so it has to say what it was.
	if [ "${ES_FIERRO}" -eq 1 ]; then
		banner_fierro
		banner_fierro >&2
	else
		banner_ensayo
		banner_ensayo >&2
	fi
}

banner_fierro() {
	cat <<BANNER
================================================================================
NAYLAMP PHASE 2 GATE, IRON. run id ${NOMBRE_CORRIDA}
THIS IS GATE EVIDENCE. The artifact of this run is sealed when it ends.

WHAT IT TESTS: that an acknowledged write survives a power cut. Three real
machines over ssh, naylampd built for linux/arm64, a real election, a real file
system and a real kernel. The cut is echo b > /proc/sysrq-trigger, which reboots
each host without syncing, so what was only in its page cache is lost.

WHAT IT DOES NOT TEST: a cut that also takes the cache of the disks. The OS disks
of the three hosts are set to caching: ReadWrite, and what they were given stays
in the machine under them while they reboot. This cut was tried by itself on one
of the hosts. Its file system needed recovery when it came back, which a normal
start does not cause, and the files that had been synced were there.

WHAT IT CUTS: the Raft log of naylampd (engine/raft/storage.go), which syncs its
folder when it opens a segment. persist.DB has a log of its own, which does not.
No command starts it, and this gate does not test it.

TREE: ${REPO_DIR}
HOSTS: ${NAYLAMP_GATE_HOSTS:-not recorded}
WITNESS: the list of acknowledged writes, kept on this machine, which is not cut.
================================================================================
BANNER
}

banner_ensayo() {
	cat <<BANNER
================================================================================
NAYLAMP PHASE 2 GATE. run id ${NOMBRE_CORRIDA}
This is NOT gate evidence, and it seals nothing.

WHAT THIS REHEARSAL TESTS: this script. Three folders on 127.0.0.1 stand for the
three hosts, and the binaries are built for this machine.

WHAT IT DOES NOT TEST: that an acknowledged write survives a power cut. Its cut is
kill -9, which ends the process and leaves the page cache alone, so a write
survives it whether or not it was synced. Five verdicts are NOT RUN for that
reason: P2.pre.sysrq, P2.cut.bytes, P2.cut.envuelo, P2.red.barrier and
P2.red.fires.

WHAT IT CUTS: the Raft log of naylampd (engine/raft/storage.go), which syncs its
folder when it opens a segment. persist.DB has a log of its own, which does not.
No command starts it, and this gate does not test it.

TREE: ${REPO_DIR}
WITNESS: the list of acknowledged writes, kept on this machine.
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
	local n="$1"
	local dir="${FLEET}/node${n}"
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
		rc="$(estado_del_cliente "${out}")"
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

# estado_del_cliente <output>: the status of a client that ran inside host 1. It
# comes back as the last line, whole. Looked for anywhere in the output, a text
# printed by the client could pass for it. An output without that line gives 2,
# so an answer that cannot be read is not a success.
estado_del_cliente() {
	case "$(printf '%s' "$1" | tail -1)" in
		__RC__=0) printf 0 ;;
		__RC__=[0-9]*) printf 1 ;;
		*) printf 2 ;;
	esac
}

# espera_consulta <k> [id]: asks for the k points nearest to the one of that id,
# or of id 1, until the cluster answers, for LIDER_MAX seconds. A search needs a
# leader, and unlike a write it leaves no entry that the manifest does not name.
# What the client said last stays in RESPUESTA, so that a failure can say why.
RESPUESTA=""
espera_consulta() {
	local fin=$(( SECONDS + LIDER_MAX )) vec
	vec="$(vec_for "${2:-1}")"
	while :; do
		RESPUESTA="$(client_op -op search -vec "${vec}" -k "$1")"
		committed "${RESPUESTA}" && return 0
		[ "${SECONDS}" -ge "${fin}" ] && return 1
		sleep 0.25
	done
}
en_una_linea() { printf '%s' "$1" | tr '\n' ' ' | cut -c1-200; }

# manifest_op put <id> <vector>, or manifest_op del <id>: one operation of the
# workload, and its line in the manifest. While it has no answer it is sent
# again, for LIDER_MAX seconds. A try with no answer leaves a line that ends with
# `uncertain`: it was sent, so it may be in the log or not, and it is not one
# that the cut can lose. Without that line its id would read as one that nobody
# wrote.
manifest_op() {
	local fin=$(( SECONDS + LIDER_MAX )) out
	local -a orden=(-op "$1" -id "$2")
	[ $# -lt 3 ] || orden+=(-vec "$3")
	while :; do
		out="$(client_op "${orden[@]}")"
		if committed "${out}"; then
			echo "$*" >> "${MANIFEST}"
			return 0
		fi
		echo "$* uncertain" >> "${MANIFEST}"
		printf '%s\n' "${out}" >> "${OUT_LOCAL}/client-failures.txt"
		[ "${SECONDS}" -lt "${fin}" ] || return 1
		sleep 0.25
	done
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

# sysrq_de <n>: the value of /proc/sys/kernel/sysrq on that host.
sysrq_de() {
	local v
	v="$(read_on "$1" "0" 'cat /proc/sys/kernel/sysrq')" || return 2
	printf '%s' "$(printf '%s' "${v}" | tr -d '[:space:]')"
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

# identidad_confirmada <running sha> <mutant sha> <real sha>: whether the binary
# that runs is the mutant. That it differs from the real one would not be enough,
# because any other file differs from it too.
identidad_confirmada() { [ -n "$1" ] && [ "$1" = "$2" ] && [ "$1" != "$3" ]; }

# ventana_dentro <seconds>: whether the time between a write and the cut is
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
#   testigo_cola     adds COLA bytes and syncs nothing
#
# After the cut, a size of SEMILLA means that the bytes that were not synced are
# gone, and the power went. SEMILLA+COLA means that nothing was cut, or that the
# filesystem had written them by itself, which ext4 does about every 30 seconds
# on these hosts.
#
# So a tail that is gone is proof, however long it waited, and one that is there
# says nothing when it waited more than VENTANA_MAX seconds. A restart that is
# not a power cut changes the boot id too, and the system syncs before it. This
# file is what tells the two apart, so it is looked at on each of the three.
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

# testigo_cola: the command that adds the tail. It travels with the cut, in the
# same connection, so what passes between the two does not depend on the network.
testigo_cola() { printf 'head -c %s /dev/zero >> %s' "${TESTIGO_COLA}" "${TESTIGO_REMOTO}"; }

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

# corta_en <n> [<command>]: the cut. The host runs the command if there is one,
# says that it is about to cut, waits a moment so that the word gets out, and
# restarts without syncing. The instant when the word arrives goes to a file. The
# cut comes CORTE_ESPERA seconds after the host said it, so never later than that
# instant and CORTE_ESPERA together.
#
# Nothing closes the connection of a host that lost power. ssh ends by itself
# when ServerAlive finds no answer, and its status says nothing.
CORTE_ESPERA=0.2
corta_en() {
	local n="$1" antes="${2:-true}" palabra
	# -n makes sudo fail when it needs a password, instead of waiting for one.
	run_on "${n}" "${antes} && sudo -n sh -c 'echo cutting; sleep ${CORTE_ESPERA}; echo b > /proc/sysrq-trigger'" 2>/dev/null \
		| while IFS= read -r palabra; do
			[ "${palabra}" = cutting ] && ahora > "${OUT_LOCAL}/corte-${n}.txt"
		done || true
}

# dijo_que_cortaba <n>: whether that host got as far as the cut.
dijo_que_cortaba() { [ -s "${OUT_LOCAL}/corte-$1.txt" ]; }

# corta_los_tres [<command>]: cuts the three at the same time, and waits until
# each one has said that it is about to, or its ssh has ended without the word.
# T_CORTE is the instant of the last cut, and empty when no host said it.
#
# The ssh of each cut stays in PIDS_CORTE and is not waited for here. It ends
# some seconds after the host is gone, and that time is not part of the window.
T_CORTE=""
PIDS_CORTE=""
corta_los_tres() {
	local antes="${1:-true}" n pid faltan
	declare -a pids=()
	PIDS_CORTE=""
	for n in "${NODE_IDS[@]}"; do
		rm -f -- "${OUT_LOCAL}/corte-${n}.txt"
		corta_en "$n" "${antes}" &
		pids[$n]=$!
		PIDS_CORTE="${PIDS_CORTE} $!"
	done
	while :; do
		faltan=0
		for n in "${NODE_IDS[@]}"; do
			pid="${pids[$n]}"
			if ! dijo_que_cortaba "$n" && kill -0 "${pid}" 2>/dev/null; then
				faltan=$((faltan + 1))
			fi
		done
		[ "${faltan}" -eq 0 ] && break
		sleep 0.1
	done
	# `|| true`, because with no file at all cat fails, and set -e would end the
	# run here.
	T_CORTE="$({ cat "${OUT_LOCAL}"/corte-[0-9].txt 2>/dev/null || true; } \
		| /usr/bin/python3 -c "import sys; t = [float(x) for x in sys.stdin.read().split()]; print('%.3f' % (max(t) + ${CORTE_ESPERA}) if t else '')")"
}

# espera_reinicio <n> <boot id before> <instant of the cut>: waits until the host
# answers with another boot id, and prints the seconds since the cut. A host that
# answers with the old one has not gone down yet, and one that cannot be read is
# down or starting, so a restart too quick to be seen from here is not missed.
#
# It returns 1 when the host still has the old boot id after BAJADA_MAX seconds,
# because then it was not cut, or when VUELTA_MAX seconds pass.
BAJADA_MAX=60
VUELTA_MAX=300
espera_reinicio() {
	local n="$1" antes="$2" t_corte="$3" ini="${SECONDS}" id
	while [ $(( SECONDS - ini )) -lt "${VUELTA_MAX}" ]; do
		if id="$(boot_id_de "${n}")"; then
			if [ "${id}" != "${antes}" ]; then
				delta "${t_corte}" "$(ahora)"
				return 0
			fi
			[ $(( SECONDS - ini )) -ge "${BAJADA_MAX}" ] && break
		fi
		sleep 1
	done
	delta "${t_corte}" "$(ahora)"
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

# ---- the marker of a live run ----
#
# The file RUNNING is the first thing written in the folder of the run. `make
# clean` looks at it and leaves the folder alone while the process it names is
# alive. After a kill -9 the process is gone, and the folder can be removed. If
# the system gives the same pid to another process, the folder stays until the
# file is removed by hand.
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
		echo "gate: ${OUT_LOCAL}/SEALED exists and this run did not write it, so it is left as it is" >&2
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
		echo "console:     ${NAYLAMP_GATE_CONSOLE:-not named}"
		echo "expected:    ${EXPECTED:-not recorded}"
		echo "verdicts:    ${VERDICTS# }"
		echo
		echo "make clean keeps a folder that has this file. It is written when a run"
		echo "fails too. The verdicts line is written again when the run ends, and the"
		echo "closed line is added then, so a seal with no closed line is of a run that"
		echo "did not reach its end. Remove this file by hand when nothing cites the"
		echo "run any more."
	} > "${OUT_LOCAL}/SEALED" || true
	# `|| true`, so that a redirection that fails has the same effect in every
	# version of bash: whether it ends the script under set -e is not the same
	# in all of them. The check below decides.
	#
	# It asks for content and not only for the file. A full disk can leave an
	# empty SEALED, and the run would end well with a seal that says nothing.
	if [ ! -s "${OUT_LOCAL}/SEALED" ]; then
		rm -f -- "${OUT_LOCAL}/SEALED"
		echo "gate: the seal could not be written at ${OUT_LOCAL}/SEALED, and make clean refuses while an artifact has none" >&2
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
		echo "gate: nothing could be written beside it, so that seal now looks like one of a run that did not reach its end" >&2
	elif [ "${vistas}" -eq 0 ]; then
		rm -f -- "${OUT_DIR}/p2-${RUN_ID}/SEALED.a-medias"
		echo "gate: the seal has no verdicts line, so it was left as it was" >&2
	elif [ "$(grep -m1 '^expected:' "${OUT_DIR}/p2-${RUN_ID}/SEALED.a-medias" 2>/dev/null)" = "${esperada}" ] \
		&& [ "$(grep -c '' "${OUT_DIR}/p2-${RUN_ID}/SEALED.a-medias" 2>/dev/null)" -ge "$(grep -c '' "${OUT_DIR}/p2-${RUN_ID}/SEALED" 2>/dev/null)" ]; then
		# The move is checked too. If it failed, SEALED.a-medias would stay
		# in a folder that `make clean` does not touch, and no later run
		# would remove it.
		if ! mv -f -- "${OUT_DIR}/p2-${RUN_ID}/SEALED.a-medias" "${OUT_DIR}/p2-${RUN_ID}/SEALED"; then
			rm -f -- "${OUT_DIR}/p2-${RUN_ID}/SEALED.a-medias"
			echo "gate: the seal could not be completed; the rewrite could not be moved on top of it, and was removed" >&2
		fi
	else
		rm -f -- "${OUT_DIR}/p2-${RUN_ID}/SEALED.a-medias"
		echo "gate: the seal could not be completed; it keeps the verdicts the hygiene phase wrote" >&2
		echo "gate: the rewrite did not match the seal it came from, so it was not used" >&2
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
# A rehearsal has no seal, so only `make clean` would remove its folder, and the
# folders would pile up until somebody ran it. The last five are kept. They are
# looked at just after a failure, and they can be made again in minutes. The
# output of a run on the hosts is never removed here.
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
				echo "gate: not removing ${d}: its run is still alive" >&2
				continue ;;
			ilegible)
				echo "gate: not removing ${d}: the pid in its marker cannot be read" >&2
				continue ;;
			muerto)
				echo "gate: removing ${d}, which is one too many: it has the marker of an unfinished run" >&2 ;;
		esac
		# The path is OUT_DIR and a name of the exact form this script makes.
		# Any other name is reported and nothing is removed.
		case "${nombre}" in
			p2-local-[0-9]*Z-[0-9]*)
				rm -rf -- "${OUT_DIR}/${nombre}" && retirados=$((retirados + 1)) ;;
			*)
				echo "gate: not removing ${d}: not a rehearsal artifact of this gate" >&2 ;;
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
				rm -rf -- "${OUT_DIR}/${flota}" && retirados=$((retirados + 1)) ;;
			*)
				echo "gate: not removing ${OUT_DIR}/${flota}: not a rehearsal fleet of this gate" >&2 ;;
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
		fail "P2.hygiene: this run wrote an artifact and did not seal it"
	fi
	local sin vistos
	sin="$(artefactos_de_fierro_sin_sello)"
	vistos="${sin%% *}"
	sin="${sin#"${vistos}"}"
	if [ -n "${sin}" ]; then
		fail "P2.hygiene: p2 iron artifacts under gate/out with no SEALED file:${sin}"
	elif [ "${vistos}" -eq 0 ]; then
		note "P2.hygiene: there is no p2 iron artifact under gate/out, so there are no seals to look at"
	else
		note "P2.hygiene: all ${vistos} p2 iron artifacts under gate/out are sealed"
	fi
}

# ---- the phases ----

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
		# BIN is the native build, which reads the copies of the data here. What
		# the hosts run, for the nodes and for the client, is the cross compiled
		# naylampd, and P2.pre.identity compares its digest.
		( cd "${REPO_DIR}" && go build -o "${BIN}" ./engine/cmd/naylampd ) || stop "the native naylampd, which reads the copies of the data, did not build"
		note "cross compiled naylampd $(stat -f%z "${OUT_DIR}/naylampd" 2>/dev/null || stat -c%s "${OUT_DIR}/naylampd") bytes, sha256 $(shasum -a 256 "${OUT_DIR}/naylampd" | cut -c1-16)"
	else
		note "rehearsal: building naylampd for this machine; an iron run builds it for linux/arm64 with gate/build.sh"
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
		note "certificates missing or within ${CERT_MARGEN_SEG}s of expiry: making new ones with gate/build.sh"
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
	# A leader has to be there before anything is written.
	if espera_consulta 1; then
		[ "${CHECK_FAILED}" -eq 0 ] && pass "P2.pre.fleet: the three replicas reported listening and a query was served, so there is a leader"
	else
		fail "P2.pre.fleet: no query was served in ${LIDER_MAX} seconds; the client said last: $(en_una_linea "${RESPUESTA}")"
	fi
	end_check P2.pre.fleet

	# Every replica has to be running the file that this run built. launch_node
	# calls it by its full path, and `ps -ww -o args=` prints the command as it
	# was called and whole, so another binary shows. A second run could have built
	# the shared file in gate/out again.
	begin_check
	local n args vistos=0
	for n in "${NODE_IDS[@]}"; do
		node_alive "$n" || { fail "P2.pre.identity: node ${n} is not running, so its binary cannot be read"; continue; }
		args="$(ps -ww -p "$(node_pid "$n")" -o args= 2>/dev/null || true)"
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

	not_run P2.pre.sysrq "a rehearsal does not use sysrq; an iron run reads the value on the three hosts and fails if the bit of the reboot is off"
}

# ---- phase_pre on the hosts ----
#
# It starts nothing: gate/p2-preflight.sh leaves the nodes running. It asks
# three things: whether every host answers, whether every one runs the binary of
# this run, and whether every one allows the restart by sysrq.
phase_pre_fierro() {
	local n sha_local sha_remoto vistos=0 v permiten=0
	HOSTS_EN_USO=1
	begin_check
	for n in "${NODE_IDS[@]}"; do
		case "$(ask_on "$n" 'true'; echo $?)" in
			0) note "node ${n} at ${HOSTS[$n]} answers" ;;
			1) fail "P2.pre.fleet: node ${n} answered no to a question that is always yes, so its answers cannot be trusted" ;;
			*) fail "P2.pre.fleet: node ${n} at ${HOSTS[$n]} could not be read" ;;
		esac
	done
	if espera_consulta 1; then
		[ "${CHECK_FAILED}" -eq 0 ] && pass "P2.pre.fleet: the three hosts answer and a query was served, so there is a leader and the nodes take vectors of ${DIM} coordinates"
	else
		fail "P2.pre.fleet: no query was served in ${LIDER_MAX} seconds; the client said last: $(en_una_linea "${RESPUESTA}")"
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
		v="$(sysrq_de "$n")" || { fail "P2.pre.sysrq: node ${n} /proc/sys/kernel/sysrq could not be read"; continue; }
		if sysrq_permite_reinicio "${v}"; then
			permiten=$((permiten + 1))
			note "node ${n} sysrq=${v}, the reboot bit is on"
		else
			fail "P2.pre.sysrq: node ${n} sysrq=${v}, which does not permit the reboot key, so the cut would do nothing"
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
	# They are kept for the seal, which is written when the run ends. Reading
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
	#
	# It is the one of what the nodes run, which on the hosts is not BIN.
	PROV_SHA="$(shasum -a 256 "${BIN_NODOS}" 2>/dev/null | cut -d' ' -f1 || true)"
	{
		echo "run: ${NOMBRE_CORRIDA}"
		echo "head: ${head}"
		echo "uncommitted: ${dirty}"
		echo "toolchain: $(go version)"
		echo "repo: ${REPO_DIR}"
		echo "naylampd sha256: ${PROV_SHA}"
		echo "reader sha256: $(shasum -a 256 "${BIN}" 2>/dev/null | cut -d' ' -f1 || true)"
		echo "machine: $(uname -sr) $(sysctl -n hw.model 2>/dev/null || echo unknown)"
		echo "load at start: $(uptime | sed 's/.*load averages*: //')"
	} > "${OUT_LOCAL}/provenance.txt"
	# A rehearsal may run with changes that are not committed. It records how
	# many there are and does not refuse. What it asks is that git gives a
	# commit and that the file was written.
	if [ -z "${head}" ]; then
		fail "P2.provenance: ${REPO_DIR} has no HEAD that can be read"
	fi
	if [ ! -s "${OUT_LOCAL}/provenance.txt" ]; then
		fail "P2.provenance: provenance.txt is missing or empty"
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
		manifest_op put "${i}" "$(vec_for "${i}")" || break
		n_ok=$((n_ok + 1))
	done
	for i in 3 11 19; do
		# After one that got no answer nothing more is sent.
		[ "${n_ok}" -eq "${n_try}" ] || break
		n_try=$((n_try + 1))
		manifest_op del "${i}" || break
		n_ok=$((n_ok + 1))
	done
	t1="$(ahora)"
	T_WORKLOAD="$(delta "${t0}" "${t1}")"
	local lines repetidas
	lines="$(grep -vc ' uncertain$' "${MANIFEST}" || true)"
	repetidas="$(grep -c ' uncertain$' "${MANIFEST}" || true)"
	note "workload: ${n_ok} of ${n_try} operations acked, manifest holds ${lines} lines, ${T_WORKLOAD}s, ${repetidas} tries with no answer"
	# The manifest must have a line for each operation that exited 0. An empty
	# one, or one that lost a line, would make every later check easier to pass.
	if [ "${lines}" -eq 0 ]; then
		fail "P2.workload.acked: the manifest has no acknowledged operation, so there is nothing to check later"
	elif [ "${lines}" -ne "${n_ok}" ]; then
		fail "P2.workload.acked: ${n_ok} operations exited 0 and the manifest holds ${lines} lines"
	elif [ "${n_ok}" -ne "${n_try}" ]; then
		fail "P2.workload.acked: ${n_ok} operations were acked, and the next one got no answer in ${LIDER_MAX} seconds"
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
	note "cutting nodes 1 and 2 with kill -9; an iron run cuts the three hosts with echo b > /proc/sysrq-trigger"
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
			note "node ${n} entry log: it could not be read before or after the cut, so this replica does not count"
			ilegibles=$((ilegibles + 1))
			continue
		fi
		note "node ${n} entry log: ${before} bytes before the cut, ${after} after"
		[ "${after}" -lt "${before}" ] && cut_any=$((cut_any + 1))
	done
	not_run P2.cut.bytes "kill -9 leaves the page cache alone, so nothing on disk can be lost here. In this run ${cut_any} of 2 replicas lost bytes and ${ilegibles} could not be read. An iron run looks at a canary instead, a file with a tail that was not synced"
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
# The name of its files in the output of the run. The red arm has a writer too.
EN_VUELO=en-vuelo
# How long to wait for the first acknowledgement, in seconds. The canary is not
# armed yet, so this is not part of the window.
EN_VUELO_ESPERA_MAX=30

# veredicto_en_vuelo is a function so that gate/p2-iron-test.sh can call it
# without hosts.
veredicto_en_vuelo() {
	# It opens its own check, and begin_check clears the flag of failures. So it
	# is called after `end_check P2.cut.fired`, and never inside that check,
	# where it would erase what had already failed.
	begin_check
	#
	# A write with no answer has to be there too. It is what shows that the
	# writer was still sending when the power went.
	local acks_en_vuelo sin_ack
	acks_en_vuelo="$(grep -c '^ack ' "${OUT_LOCAL}/${EN_VUELO}.txt" 2>/dev/null || true)"
	sin_ack="$(grep -c '^sin-ack ' "${OUT_LOCAL}/${EN_VUELO}.txt" 2>/dev/null || true)"
	if [ "${acks_en_vuelo:-0}" -gt 0 ] && [ "${sin_ack:-0}" -gt 0 ]; then
		pass "P2.cut.envuelo: ${acks_en_vuelo} write(s) were acknowledged in flight, the last one $(antes_del_corte) s before the last cut, and the next one got no answer because the power went"
		end_check P2.cut.envuelo
	elif [ "${acks_en_vuelo:-0}" -gt 0 ]; then
		not_run P2.cut.envuelo "the writer ended before the cut, so its ${acks_en_vuelo} acknowledged writes may have been written by the file system on its own by then"
	else
		not_run P2.cut.envuelo "no write was acknowledged just before the cut. The ones of the workload are older, and the file system may have written them on its own by then"
	fi
}

# pliega_en_vuelo_sin_ack adds to the manifest, as uncertain, every id that was
# sent and has no confirmed line. It can run twice. The writer calls it when it
# ends and the exit trap calls it too, so that no id that was committed is
# missing from the manifest.
pliega_en_vuelo_sin_ack() {
	local enviados="${OUT_LOCAL}/${EN_VUELO}-enviados.txt"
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
		echo "gate: refusing to write in flight: the id range ${ID_EN_VUELO_DESDE}..$(( ID_EN_VUELO_DESDE + EN_VUELO_MAX - 1 )) gives [${choques}] vectors that repeat one of the workload and zero vectors, and a search would answer with the wrong id" >&2
		: > "${OUT_LOCAL}/${EN_VUELO}.txt"
		return 0
	fi
	: > "${OUT_LOCAL}/${EN_VUELO}.txt"
	# Each id is noted before it is sent, in a file apart from the manifest. If
	# the run is stopped between the answer and its line, the id is still known,
	# and pliega_en_vuelo_sin_ack adds it as uncertain.
	: > "${OUT_LOCAL}/${EN_VUELO}-enviados.txt"
	while [ "${id}" -lt "${tope}" ]; do
		vec="$(vec_for "${id}")"
		printf '%s %s\n' "${id}" "${vec}" >> "${OUT_LOCAL}/${EN_VUELO}-enviados.txt"
		out="$(client_op -op put -id "${id}" -vec "${vec}")"
		if committed "${out}"; then
			echo "put ${id} ${vec} confirmed" >> "${MANIFEST}"
			printf 'ack %s %s %s\n' "${id}" "$(date -u '+%Y-%m-%dT%H:%M:%SZ')" "$(ahora)" >> "${OUT_LOCAL}/${EN_VUELO}.txt"
			seguidos=0
		else
			printf 'sin-ack %s %s\n' "${id}" "$(date -u '+%Y-%m-%dT%H:%M:%SZ')" >> "${OUT_LOCAL}/${EN_VUELO}.txt"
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
		echo "the writes at the moment of the cut, up to the last ack that arrived"
		echo "last ack:        $(grep '^ack ' "${OUT_LOCAL}/${EN_VUELO}.txt" | tail -1)"
		echo "first unacked:   $(head -1 <<< "$(grep '^sin-ack ' "${OUT_LOCAL}/${EN_VUELO}.txt")")"
		echo "acks:            $(grep -c '^ack ' "${OUT_LOCAL}/${EN_VUELO}.txt" || true)"
		echo "no acks:         $(grep -c '^sin-ack ' "${OUT_LOCAL}/${EN_VUELO}.txt" || true)"
	} > "${OUT_LOCAL}/${EN_VUELO}-frontera.txt"
}

# empieza_a_escribir starts the writer in the background and waits for its first
# acknowledged write, up to EN_VUELO_ESPERA_MAX seconds. It returns 1 when none
# came. The first one takes the start of the client and a TLS handshake, and a cut
# that came sooner would find none.
empieza_a_escribir() {
	escritor_en_vuelo &
	PID_EN_VUELO=$!
	local fin=$(( SECONDS + EN_VUELO_ESPERA_MAX ))
	while [ "${SECONDS}" -lt "${fin}" ]; do
		grep -q '^ack ' "${OUT_LOCAL}/${EN_VUELO}.txt" 2>/dev/null && return 0
		kill -0 "${PID_EN_VUELO}" 2>/dev/null || break
		sleep 0.25
	done
	grep -q '^ack ' "${OUT_LOCAL}/${EN_VUELO}.txt" 2>/dev/null
}

# termina_de_escribir [<signal>]: waits until the writer ends, after its three
# failures in a row, or stops it first when there was no cut to end it. What it had
# sent goes to the manifest.
termina_de_escribir() {
	[ $# -gt 0 ] && kill "$1" "${PID_EN_VUELO}" 2>/dev/null || true
	wait "${PID_EN_VUELO}" 2>/dev/null || true
	PID_EN_VUELO=""
	pliega_en_vuelo_sin_ack
}

# antes_del_corte: how many seconds before the last cut the last write was
# acknowledged.
antes_del_corte() { delta "$(grep '^ack ' "${OUT_LOCAL}/${EN_VUELO}.txt" | tail -1 | cut -d' ' -f4)" "${T_CORTE}"; }

phase_cut_fierro() {
	local n antes despues rc t_arma ventana v id_antes linea_frontera
	declare -a BOOT_ANTES=() TESTIGO_ANTES=()

	# --- the boot ids before, which say later whether each host restarted ---
	begin_check
	for n in "${NODE_IDS[@]}"; do
		id_antes="$(boot_id_de "$n")" || { fail "P2.cut.fired: node ${n} boot id could not be read before the cut"; continue; }
		BOOT_ANTES[$n]="${id_antes}"
		note "node ${n} boot id before: ${id_antes}"
	done

	# --- prepare the canary and check that it is on disk ---
	for n in "${NODE_IDS[@]}"; do
		if ! testigo_siembra "$n"; then
			fail "P2.cut.fired: node ${n} could not make its canary"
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
		not_run P2.cut.envuelo "the canaries were not in place, so the writer did not start"
		not_run P2.cut.bytes "the canaries were not in place"
		return
	fi

	# --- the writer ---
	#
	# It runs in the background and on this machine, so the cut falls while it
	# writes. If no write is acknowledged the cut goes on, and P2.cut.envuelo
	# says so.
	note "starting the in-flight writer against host 1"
	if empieza_a_escribir; then
		note "the in-flight writer has at least one acknowledged write; cutting now"
	else
		note "the in-flight writer got no acknowledgement within ${EN_VUELO_ESPERA_MAX} s; cutting anyway"
	fi

	# --- arm and cut ---
	#
	# Each host adds the tail to its canary and cuts itself. The clock is read
	# before the connections are opened, so the window that is printed is longer
	# than the real one and never shorter.
	note "arming the canaries and cutting the three hosts with echo b > /proc/sysrq-trigger, at the same time"
	t_arma="$(ahora)"
	corta_los_tres "$(testigo_cola)"
	if [ -z "${T_CORTE}" ]; then
		termina_de_escribir -TERM
		fail "P2.cut.fired: no host armed its canary and got as far as the cut"
		end_check P2.cut.fired
		not_run P2.cut.envuelo "no host was cut, and the writer was stopped"
		not_run P2.cut.bytes "no host was cut"
		return
	fi
	ventana="$(delta "${t_arma}" "${T_CORTE}")"
	note "window between arming the canaries and the last cut: ${ventana} s (bound ${VENTANA_MAX} s, root is mounted commit=30)"

	# --- they come back, each within a limit and with another boot id ---
	local vueltas=0
	for n in "${NODE_IDS[@]}"; do
		if ! dijo_que_cortaba "$n"; then
			fail "P2.cut.fired: node ${n} did not arm its canary or did not get as far as the cut"
			continue
		fi
		if v="$(espera_reinicio "$n" "${BOOT_ANTES[$n]}" "${T_CORTE}")"; then
			vueltas=$((vueltas + 1))
			note "node ${n} answered with another boot id ${v} s after the cut"
		else
			fail "P2.cut.fired: node ${n} did not answer with another boot id, ${v} s after the cut"
		fi
	done
	# shellcheck disable=SC2086
	wait ${PIDS_CORTE} 2>/dev/null || true

	termina_de_escribir
	if [ -s "${OUT_LOCAL}/${EN_VUELO}-frontera.txt" ]; then
		while IFS= read -r linea_frontera; do
			note "in flight: ${linea_frontera}"
		done < "${OUT_LOCAL}/${EN_VUELO}-frontera.txt"
	else
		fail "P2.cut.fired: the in-flight writer did not write its summary, so it is not known which acks had arrived"
	fi

	if ! corte_completo "${vueltas}" "${#NODE_IDS[@]}"; then
		fail "P2.cut.fired: ${vueltas} of ${#NODE_IDS[@]} replicas rebooted, and the three have to. With one still up, the others could take the data from it"
	fi
	[ "${CHECK_FAILED}" -eq 0 ] && pass "P2.cut.fired: the ${vueltas} hosts rebooted, by their boot ids"
	end_check P2.cut.fired

	# After the end_check of P2.cut.fired, because it opens a check of its own.
	veredicto_en_vuelo

	# --- P2.cut.bytes: what the canary says ---
	begin_check
	local secos=0 enteros=0 ilegibles=0 bajo_semilla=0
	for n in "${NODE_IDS[@]}"; do
		# A host that was not cut has nothing to say about the cut, and counts
		# as unreadable.
		if ! dijo_que_cortaba "$n"; then
			note "node ${n} was not cut, so its canary says nothing"
			ilegibles=$((ilegibles + 1))
			continue
		fi
		despues="$(testigo_tamano "$n")" && rc=0 || rc=$?
		if [ "${rc}" -ne 0 ]; then
			note "node ${n} canary: it could not be read after the cut"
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
				fail "P2.cut.bytes: node ${n} came back with ${despues} of the ${TESTIGO_SEMILLA} bytes that were synced, so the cut lost bytes that fsync had confirmed"
				;;
			seco)    secos=$((secos + 1)) ;;
			entero)  enteros=$((enteros + 1)) ;;
			parcial) secos=$((secos + 1)); note "node ${n} canary came back with ${despues} bytes, a part of its tail, so it lost power" ;;
			*)       ilegibles=$((ilegibles + 1)) ;;
		esac
	done
	if [ "${bajo_semilla}" -ne 0 ]; then
		:   # the failure is already said, one line per host
	elif [ "${ilegibles}" -ne 0 ]; then
		not_run P2.cut.bytes "${ilegibles} of ${#NODE_IDS[@]} canaries could not be read after the cut"
	elif [ "${secos}" -eq "${#NODE_IDS[@]}" ]; then
		pass "P2.cut.bytes: the ${secos} canaries lost the tail that was not synced, so the three hosts lost power; window ${ventana} s"
	elif ventana_dentro "${ventana}"; then
		not_run P2.cut.bytes "${enteros} of ${#NODE_IDS[@]} canaries came back whole, so those hosts restarted and lost nothing that was not synced"
	else
		not_run P2.cut.bytes "${enteros} of ${#NODE_IDS[@]} canaries came back whole, ${ventana} s after they were armed; the bound is ${VENTANA_MAX} s, and with commit=30 the file system may have written the tail on its own"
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
	declare -a ANTES_LISTEN_FIERRO=() ARRANCADO=()
	begin_check
	# How many times each one had said that it listens, before starting it. What
	# shows that it started is that the number grew.
	for n in "${NODE_IDS[@]}"; do
		ANTES_LISTEN_FIERRO[$n]="$(lineas_listening_en "$n")" && rc_l=0 || rc_l=$?
		if [ "${rc_l}" -ne 0 ]; then
			ANTES_LISTEN_FIERRO[$n]=""
			fail "P2.recover.boots: node ${n} count of listening lines could not be read before the relaunch"
		fi
	done
	for n in "${NODE_IDS[@]}"; do
		# A node that the cut did not stop is still writing, and a copy of its
		# folder would say nothing about what a cut leaves on disk.
		rc_l=0; vivo_en "$n" naylamp/naylampd.pid || rc_l=$?
		if [ "${rc_l}" -ne 1 ]; then
			fail "P2.recover.boots: node ${n} is still running or could not be asked, so no copy of its folder was taken"
		elif copia_fria_de "$n" "${OUT_LOCAL}/cold-node${n}"; then
			note "node ${n} cold copy taken with the node stopped, $(find "${OUT_LOCAL}/cold-node${n}" -type f 2>/dev/null | wc -l | tr -d ' ') files"
		else
			fail "P2.recover.boots: node ${n} cold copy could not be taken, and a later one would hold what the node gets back from the others"
		fi
	done
	# gate/cluster.sh starts the nodes, with the same command as always.
	for n in "${NODE_IDS[@]}"; do
		if "${GATE_DIR}/cluster.sh" start-node "$n" >>"${OUT_LOCAL}/relaunch.log" 2>&1; then
			note "node ${n} relaunched through gate/cluster.sh start-node"
			ARRANCADO[$n]=1
		else
			fail "P2.recover.boots: node ${n} did not relaunch; see relaunch.log"
		fi
	done
	t0="$(ahora)"
	for n in "${NODE_IDS[@]}"; do
		# One that did not start has failed already, and is not waited for.
		[ "${ARRANCADO[$n]:-0}" -eq 1 ] || continue
		if [ -z "${ANTES_LISTEN_FIERRO[$n]}" ]; then
			fail "P2.recover.boots: node ${n} has no count from before, so it is not known whether it came back"
			continue
		fi
		v="$(espera_vuelta_listening "$n" 120 "${ANTES_LISTEN_FIERRO[$n]}" "${t0}")" \
			&& { listo=$((listo + 1)); note "node ${n} announced listening again ${v} s after the relaunch, count above ${ANTES_LISTEN_FIERRO[$n]}"; } \
			|| fail "P2.recover.boots: node ${n} never announced listening above its earlier count of ${ANTES_LISTEN_FIERRO[$n]} within 120 s (${v} s elapsed)"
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
		if ahora_n="$(lineas_listening_en "${n}")" && [ "${ahora_n}" -gt "${antes}" ] && alive_on "${n}"; then
			delta "${t0}" "$(ahora)"
			return 0
		fi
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

# verifica <n> <copy> <output>: whether the log in that copy holds every
# acknowledged write of the manifest and nothing that nobody wrote. It returns
# the status of verify-log. The engine and the mutant are judged by it alike.
#
# With -durable it looks at what the copy has on disk, and not at what its hard
# state calls committed. A replica that is cut just after an acknowledgement has
# the entry on disk and does not know yet that it is committed, so without the
# flag a correct one would read as one that lost it.
verifica() {
	"${BIN}" verify-log -id "$1" -peers "$(peers_of "$1")" -dir "$2" -manifest "${MANIFEST}" -dim "${DIM}" -durable > "$3" 2>&1
}

phase_recover_lecturas() {
	local t0="$1" t1 n rc
	begin_check
	if espera_consulta 3; then
		pass "P2.recover.elects: a query was served after the cut, so there is a leader again"
	else
		fail "P2.recover.elects: no query was served in ${LIDER_MAX} seconds after the cut; the client said last: $(en_una_linea "${RESPUESTA}")"
	fi
	end_check P2.recover.elects

	# Every acknowledged id has to be there and be found by a search. The first
	# that is missing fails the check. The list comes from the manifest and not
	# from what the cluster says about itself. A search with no answer says
	# nothing about its id, so it is asked again.
	begin_check
	local id total vivos=0 ausentes=0
	# The ids that were written and not deleted later, in the order of
	# the manifest. A write with no answer does not count. An id with a delete that
	# had none is left out, because nobody knows whether it is there.
	/usr/bin/python3 - "${MANIFEST}" > "${OUT_LOCAL}/live-ids.txt" <<'PY'
import sys
# A line with no mark is a confirmed one, as in verifylog.go.
CONFIRMADO, INCIERTO = 'confirmed', 'uncertain'
vivos, dudosos = [], set()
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
        if p[0] == 'del':
            dudosos.add(p[1])
    elif p[0] == 'put' and p[1] not in vivos:
        vivos.append(p[1])
    elif p[0] == 'del' and p[1] in vivos:
        vivos.remove(p[1])
print('\n'.join(v for v in vivos if v not in dudosos))
PY
	while read -r id; do
		[ -z "${id}" ] && continue
		if espera_consulta 1 "${id}" && grep -q "^id=${id} " <<< "${RESPUESTA}"; then
			vivos=$((vivos + 1))
		else
			ausentes=$((ausentes + 1))
			fail "P2.recover.acked: acked id ${id} did not come back; the query answered: $(printf '%s' "${RESPUESTA}" | tr '\n' '|')"
			break
		fi
	done < "${OUT_LOCAL}/live-ids.txt"
	# As many as the list has. A loop that ended early would find none missing.
	total="$(grep -c . "${OUT_LOCAL}/live-ids.txt" || true)"
	if [ "${total}" -eq 0 ]; then
		fail "P2.recover.acked: there was no id to look for"
	elif [ "${ausentes}" -eq 0 ] && [ "${vivos}" -ne "${total}" ]; then
		fail "P2.recover.acked: the list has ${total} ids and only ${vivos} were looked for"
	elif [ "${ausentes}" -eq 0 ]; then
		pass "P2.recover.acked: the ${total} live acked ids came back and are searchable"
	fi
	end_check P2.recover.acked

	# verify-log and state-hash open the folder for writing, so they work on
	# copies. On the hosts the copies were taken before the nodes started, in
	# phase_recover_arranque_fierro, and this only reads them.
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
		# P2.recover.idem needs the copy of node 1 as the cut left it, and
		# verify-log is about to open this one.
		if [ "${n}" -eq 1 ]; then
			rm -rf -- "${OUT_LOCAL}/idem-node1"
			cp -R "${copia}" "${OUT_LOCAL}/idem-node1"
		fi
		verifica "${n}" "${copia}" "${OUT_LOCAL}/verify-node${n}.txt" && rc=0 || rc=$?
		if [ "${rc}" -eq 0 ]; then
			fieles=$((fieles + 1))
			note "node ${n}: the log that its copy has on disk verifies faithful against the manifest"
		else
			note "node ${n} did not verify faithful (exit ${rc}); see verify-node${n}.txt"
		fi
	done
	# With an empty manifest and empty copies verify-log finds nothing wrong,
	# and the check would pass over nothing. The manifest is empty when no
	# operation of the client exited 0.
	if [ ! -s "${MANIFEST}" ]; then
		fail "P2.recover.faithful: the manifest is empty, so there is nothing to verify"
	elif faithful_suficiente "${fieles}" "${#NODE_IDS[@]}"; then
		pass "P2.recover.faithful: ${fieles} of ${#NODE_IDS[@]} cold copies verify faithful against a manifest of $(grep -vc ' uncertain$' "${MANIFEST}") acknowledged operations plus $(grep -c ' uncertain$' "${MANIFEST}" || true) sent without an answer, and a majority is ${mayoria}"
	else
		fail "P2.recover.faithful: only ${fieles} of ${#NODE_IDS[@]} cold copies verify faithful and a majority is ${mayoria}; see verify-node<n>.txt"
	fi
	end_check P2.recover.faithful

	# The first recovery starts from what the cut left, and the second from what
	# the first one made of it. If a tail was cut short, only the first one has it.
	begin_check
	local h1 h2 r1 r2
	copia="${OUT_LOCAL}/idem-node1"
	if [ ! -d "${copia}" ]; then
		fail "P2.recover.idem: there is no cold copy of node 1"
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
		pass "P2.recover.idem: a recovery of what the cut left and a second one over it give the same digest, ${h1}"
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
#                    acknowledge a write. In a rehearsal it says that the arm on
#                    the hosts would get as far as its cut
#   P2.red.barrier   after a real cut the mutant has lost an acknowledged write.
#                    It does not run in a rehearsal, because kill -9 leaves the
#                    page cache alone
#   P2.red.fires     the three hosts lost power while they ran the mutant. It
#                    needs the hosts too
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

# MUTANTE is the build of the mutant for this machine.
MUTANTE="${MUT_ROOT}/naylampd-mutante"

phase_red() {
	phase_red_mutation
	phase_red_bites
	# The mutant has to run as a daemon, form a cluster and acknowledge a write.
	# On the hosts it is then cut, and in a rehearsal it runs on loopback.
	if [ "${ES_FIERRO}" -eq 1 ]; then
		phase_red_fierro
	else
		phase_red_local
	fi
}

phase_red_mutation() {
	begin_check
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
	( cd "${MUT_ROOT}/arbol" && go build -o "${MUTANTE}" ./engine/cmd/naylampd ) >>"${OUT_LOCAL}/red-build.log" 2>&1 \
		|| fail "P2.red.mutation: the mutant did not build"
	# The hosts run linux/arm64, so the mutant is built for them as well. The
	# native one is compared with the real build below, and is the daemon of a
	# rehearsal.
	if [ "${ES_FIERRO}" -eq 1 ]; then
		( cd "${MUT_ROOT}/arbol" && GOOS=linux GOARCH=arm64 CGO_ENABLED=0 go build -o "${MUT_LINUX}" ./engine/cmd/naylampd ) >>"${OUT_LOCAL}/red-build.log" 2>&1 \
			|| fail "P2.red.mutation: the mutant did not cross compile for linux/arm64"
		if [ -f "${MUT_LINUX}" ] && ! grep -q 'ELF.*ARM aarch64' <<< "$(file "${MUT_LINUX}" 2>/dev/null)"; then
			fail "P2.red.mutation: the cross compiled mutant is not an aarch64 ELF: $(file "${MUT_LINUX}" 2>/dev/null | cut -c1-90)"
		fi
	fi
	if [ -f "${MUTANTE}" ] && cmp -s "${BIN}" "${MUTANTE}"; then
		fail "P2.red.mutation: the mutant binary is the same as the sane one, so the mutation changed nothing"
	fi
	[ "${CHECK_FAILED}" -eq 0 ] && pass "P2.red.mutation: barrier removed, mutant built, sha256 $(shasum -a 256 "${MUTANTE}" | cut -c1-16) against the sane $(shasum -a 256 "${BIN}" | cut -c1-16)"
	end_check P2.red.mutation
}

# Both trees are tested. A test that fails on the mutant and on the real tree is
# a broken test, and not a mutation that was caught.
phase_red_bites() {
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
		&& fail "P2.red.bites: the mutant tree did not build for engine/raft"
	grep -q "build failed\|no tests to run\|cannot find package" "${OUT_LOCAL}/red-mut-cluster.log" \
		&& fail "P2.red.bites: the mutant tree did not build for engine/naylamp"
	grep -q -- "--- FAIL: ${T_RAFT}" "${OUT_LOCAL}/red-mut-raft.log" \
		|| fail "P2.red.bites: ${T_RAFT} did not print its own FAIL line under the mutation"
	grep -q -- "--- FAIL: ${T_CLU}" "${OUT_LOCAL}/red-mut-cluster.log" \
		|| fail "P2.red.bites: ${T_CLU} did not print its own FAIL line under the mutation"
	grep -qE '^ok[[:space:]]' "${OUT_LOCAL}/red-sane-raft.log" \
		|| fail "P2.red.bites: engine/raft fails on the sane tree too"
	grep -qE '^ok[[:space:]]' "${OUT_LOCAL}/red-sane-cluster.log" \
		|| fail "P2.red.bites: engine/naylamp fails on the sane tree too"
	[ "${rc_mut_raft}" -eq 0 ] && fail "P2.red.bites: engine/raft exited 0 under the mutation"
	[ "${rc_mut_clu}" -eq 0 ] && fail "P2.red.bites: engine/naylamp exited 0 under the mutation"
	[ "${rc_san_raft}" -ne 0 ] && fail "P2.red.bites: engine/raft exited non zero on the sane tree"
	[ "${rc_san_clu}" -ne 0 ] && fail "P2.red.bites: engine/naylamp exited non zero on the sane tree"
	[ "${CHECK_FAILED}" -eq 0 ] && pass "P2.red.bites: ${T_RAFT} and ${T_CLU} each printed their own FAIL line under the mutation, and both packages print ok on the sane tree"
	end_check P2.red.bites
}

phase_red_local() {
	begin_check
	local n out i ok=0 mgroup=""
	for n in "${NODE_IDS[@]}"; do
		mkdir -p "${MUT_ROOT}/flota/node${n}"
		NAYLAMP_TLS_CERT="${CERT_DIR}/node-${n}.pem" \
		NAYLAMP_TLS_KEY="${CERT_DIR}/node-${n}-key.pem" \
		NAYLAMP_TLS_CA="${CERT_DIR}/ca.pem" \
		nohup "${MUTANTE}" node -id "${n}" -listen "${HOSTADDR}:${MUT_PORTS[$n]}" \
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
			"${MUTANTE}" client -listen "${HOSTADDR}:${MUT_CLIENT_PORT}" -group "${mgroup}" \
			-dim "${DIM}" -op put -id 7 -vec "$(vec_for 7)" </dev/null 2>&1)"
		[ $? -eq 0 ] && ok=1
		set -e
		[ "${ok}" -eq 1 ] && break
		sleep 0.25
	done
	if [ "${ok}" -eq 1 ]; then
		pass "P2.red.daemon: three replicas of the mutant formed a cluster, elected a leader and acked a write"
	else
		fail "P2.red.daemon: the mutant fleet never acked a write"
	fi
	end_check P2.red.daemon

	not_run P2.red.barrier "a rehearsal does not cut the mutant, so it cannot say what the mutant loses. An iron run does"
	not_run P2.red.fires "a rehearsal does not cut the mutant. An iron run checks that the binary that lost power was the mutant"
}

# ---- phase_hygiene on the hosts ----
#
# It asks the hosts, because the pid files of the rehearsal do not exist here.
# The mutant leaves its binary, its data and its log on each one, the canary is
# there too, and the real nodes are stopped to run the mutant.
#
# What is removed there is the list of p2-common.sh, path by path.
phase_hygiene_fierro() {
	begin_check
	local n rc levantados=0
	trae_los_registros
	# 1. the mutant, stopped where it is still running, and asked for again
	for n in "${NODE_IDS[@]}"; do
		para_en "$n" naylamp/naylampd-mutante.pid
		rc=0; vivo_en "$n" naylamp/naylampd-mutante.pid || rc=$?
		case "${rc}" in
			0) fail "P2.hygiene: node ${n} still has a mutant daemon alive" ;;
			1) ;;
			*) fail "P2.hygiene: node ${n} could not be asked whether its mutant daemon is alive" ;;
		esac
	done
	# 2. what this run left on the three hosts, removed and then looked for
	for n in "${NODE_IDS[@]}"; do
		ask_on "$n" "rm -rf -- ${P2_RESTOS}" || true
		rc=0; ask_on "$n" "ls -d -- ${P2_RESTOS} 2>/dev/null | grep -q ." || rc=$?
		case "${rc}" in
			0) fail "P2.hygiene: node ${n} still has something that this run put there" ;;
			1) ;;
			*) fail "P2.hygiene: node ${n} could not be asked what is left there" ;;
		esac
	done
	# 3. the real nodes, started again. They count when they answer a query, and
	# not only when their processes are there.
	for n in "${NODE_IDS[@]}"; do
		"${GATE_DIR}/cluster.sh" start-node "$n" >>"${OUT_LOCAL}/hygiene.log" 2>&1 || true
	done
	for n in "${NODE_IDS[@]}"; do
		if alive_on "$n"; then
			levantados=$((levantados + 1))
		fi
	done
	if [ "${levantados}" -ne "${#NODE_IDS[@]}" ]; then
		fail "P2.hygiene: ${levantados} of ${#NODE_IDS[@]} real nodes are up after this run stopped them for the mutant"
	elif ! espera_consulta 1; then
		fail "P2.hygiene: the real nodes are up and served no query in ${LIDER_MAX} seconds; the client said last: $(en_una_linea "${RESPUESTA}")"
	fi
	# 4. this machine, as in the rehearsal
	rm -rf -- "${OUT_DIR}/p2-fleet-${RUN_ID}"
	retira_arbol_mutante
	# 5. the seal. Steps 1 to 3 speak about the hosts, and this one says that
	# the output of this run will survive a `make clean`
	veredicto_del_sello
	[ "${CHECK_FAILED}" -eq 0 ] && pass "P2.hygiene: nothing that this run put on the three hosts is left there, no mutant daemon is alive, the ${levantados} real nodes are back and answer, and this run's artifact is sealed"
	end_check P2.hygiene
}

# ---- the mutant on the hosts ----
#
# arranca_el_mutante copies the mutant to the three hosts, stops the real nodes,
# runs it in their place and waits for its leader. Whatever fails here is a
# failure of P2.red.daemon. It leaves in BOOT_ROJO the boot ids before the cut.
#
# Which binary runs is read by content, with `sha256sum /proc/<pid>/exe`, and it
# has to be the mutant that this run built for linux/arm64.
declare -a BOOT_ROJO=()
arranca_el_mutante() {
	local n sha_mutante sha_real sha_vivo

	# It goes beside the real one, which gate/omnibus.sh compares.
	for n in "${NODE_IDS[@]}"; do
		if scp "${SSH_OPTS[@]}" -q "${MUT_LINUX}" "${NAYLAMP_GATE_USER}@${HOSTS[$n]}:${MUT_REMOTO}" 2>/dev/null \
			&& ask_on "$n" "chmod +x ${MUT_REMOTO}"; then
			note "mutant copied to node ${n} as ${MUT_REMOTO}"
		else
			fail "P2.red.daemon: the mutant could not be copied to node ${n}"
		fi
	done
	[ "${CHECK_FAILED}" -eq 0 ] || return 0

	for n in "${NODE_IDS[@]}"; do
		"${GATE_DIR}/cluster.sh" stop-node "$n" >>"${OUT_LOCAL}/red-iron.log" 2>&1 || true
	done
	for n in "${NODE_IDS[@]}"; do
		run_on "$n" "cd naylamp || exit 1; mkdir -p data-mutante logs; NAYLAMP_TLS_CERT=certs/node-${n}.pem NAYLAMP_TLS_KEY=certs/node-${n}-key.pem NAYLAMP_TLS_CA=certs/ca.pem nohup ./bin/naylampd-mutante node -id ${n} -listen $(addr_de "$n") -peers $(peers_of "$n") -client ${CLIENT_ID}=$(addr_cliente) -dir data-mutante -dim ${DIM} -tick 10ms >> logs/mutante.log 2>&1 < /dev/null & echo \$! > naylampd-mutante.pid; sleep 1" \
			>>"${OUT_LOCAL}/red-iron.log" 2>&1 || fail "P2.red.daemon: the mutant would not start on node ${n}"
	done

	sha_mutante="$(shasum -a 256 "${MUT_LINUX}" | cut -d' ' -f1)"
	sha_real="$(shasum -a 256 "${BIN_NODOS}" | cut -d' ' -f1)"
	for n in "${NODE_IDS[@]}"; do
		sha_vivo="$(sha_del_binario_vivo "$n" 'naylamp/naylampd-mutante.pid')" || sha_vivo=""
		if identidad_confirmada "${sha_vivo}" "${sha_mutante}" "${sha_real}"; then
			note "node ${n} is running the mutant, ${sha_vivo:0:16}. The real build is ${sha_real:0:16}"
		else
			fail "P2.red.daemon: node ${n} is running [${sha_vivo:0:16}], and the mutant is ${sha_mutante:0:16}"
		fi
	done
	[ "${CHECK_FAILED}" -eq 0 ] || return 0

	if ! espera_consulta 1; then
		fail "P2.red.daemon: the mutant served no query in ${LIDER_MAX} seconds; the client said last: $(en_una_linea "${RESPUESTA}")"
		return 0
	fi
	for n in "${NODE_IDS[@]}"; do
		BOOT_ROJO[$n]="$(boot_id_de "$n")" || fail "P2.red.daemon: node ${n} boot id could not be read before the cut"
	done
}

# phase_red_fierro does to the mutant what phase_cut_fierro does to the engine: it
# cuts the three hosts while a writer writes, and looks for the acknowledged
# writes afterwards.
#
# The mutant has to fail the check that the engine passes. So P2.red.barrier asks
# P2.recover.faithful's question of the copies of the mutant, and passes when
# the answer is no: a majority of them lost an acknowledged write. If only one
# had, an engine with that mistake would pass this gate.
#
# A write that is gone is proof, however long it waited. When they are all there,
# it matters when the last one was acknowledged: ext4 writes by itself about
# every 30 seconds on these hosts, so after VENTANA_MAX it says nothing about the
# missing fsync. The writer goes on until the cut so that the last one is recent.
phase_red_fierro() {
	local n v rc ventana copia_m reinicios=0 fieles=0 perdidas=0 ilegibles=0
	# Inside this function the client and the lists of peers use the ports of the
	# mutant, and the writer has a manifest and files of its own.
	local NODE_PORT="${MUT_PORT_FIERRO}" CLIENT_PORT="${MUT_CLIENT_PORT_FIERRO}"
	local MANIFEST="${OUT_LOCAL}/manifest-mutante.txt" EN_VUELO=en-vuelo-mutante
	HOSTS_EN_USO=1
	: > "${MANIFEST}"
	begin_check
	arranca_el_mutante
	if [ "${CHECK_FAILED}" -eq 0 ] && ! empieza_a_escribir; then
		termina_de_escribir -TERM
		fail "P2.red.daemon: the mutant acknowledged no write within ${EN_VUELO_ESPERA_MAX} s"
	fi
	if [ "${CHECK_FAILED}" -ne 0 ]; then
		end_check P2.red.daemon
		not_run P2.red.barrier "the mutant did not get as far as an acknowledged write on the three hosts"
		not_run P2.red.fires "the mutant did not get as far as an acknowledged write on the three hosts"
		return
	fi
	corta_los_tres
	pass "P2.red.daemon: the mutant ran on the three hosts, by the sha256 of /proc/<pid>/exe, elected a leader and acknowledged a write"
	end_check P2.red.daemon

	# --- P2.red.fires: the three hosts lost power while they ran it ---
	begin_check
	for n in "${NODE_IDS[@]}"; do
		if ! dijo_que_cortaba "$n"; then
			fail "P2.red.fires: node ${n} did not get as far as the cut"
			continue
		fi
		if v="$(espera_reinicio "$n" "${BOOT_ROJO[$n]}" "${T_CORTE}")"; then
			reinicios=$((reinicios + 1))
			note "node ${n} answered with another boot id ${v} s after the cut"
		else
			fail "P2.red.fires: node ${n} did not answer with another boot id, ${v} s after the cut"
		fi
	done
	# shellcheck disable=SC2086
	wait ${PIDS_CORTE} 2>/dev/null || true
	if [ -n "${T_CORTE}" ]; then termina_de_escribir; else termina_de_escribir -TERM; fi
	[ "${CHECK_FAILED}" -eq 0 ] && pass "P2.red.fires: the ${reinicios} hosts were running the mutant, and the ${reinicios} restarted, by their boot ids"
	end_check P2.red.fires

	# --- P2.red.barrier: an acknowledged write is gone ---
	#
	# The data folder of the mutant is copied with the node stopped, and verified
	# against its manifest, as phase_recover does with the engine. Whether a
	# segment is empty would not say it: the mutation removes the fsync of the
	# entries and not the one of the folder, so a log can hold other bytes and
	# lack an acknowledged write.
	#
	# The mutation leaves the fsync of the hard state too. So the log can come
	# back shorter than the commit that the hard state remembers, and Raft then
	# refuses to open it. That is the same loss, seen earlier. A copy that fails
	# for another reason, or that could not be made, is not one that lost it.
	begin_check
	if [ "${reinicios}" -ne "${#NODE_IDS[@]}" ]; then
		not_run P2.red.barrier "${reinicios} of ${#NODE_IDS[@]} hosts restarted, and the three are needed"
		return
	fi
	ventana="$(antes_del_corte)"
	note "the mutant acknowledged $(grep -c '^ack ' "${OUT_LOCAL}/${EN_VUELO}.txt") write(s), the last one ${ventana} s before the last cut (bound ${VENTANA_MAX} s, root is mounted commit=30)"
	for n in "${NODE_IDS[@]}"; do
		copia_m="${OUT_LOCAL}/cold-mutante-node${n}"
		rm -rf -- "${copia_m}"
		mkdir -p "${copia_m}"
		if ! scp "${SSH_OPTS[@]}" -q -r "${NAYLAMP_GATE_USER}@${HOSTS[$n]}:naylamp/data-mutante/." "${copia_m}/" 2>/dev/null; then
			note "node ${n} mutant data folder could not be copied"
			ilegibles=$((ilegibles + 1))
			continue
		fi
		verifica "${n}" "${copia_m}" "${OUT_LOCAL}/verify-mutante-node${n}.txt" && rc=0 || rc=$?
		if [ "${rc}" -eq 0 ]; then
			fieles=$((fieles + 1))
			note "node ${n} mutant log still holds every acknowledged write"
		elif grep -q -e 'is in the workload but missing from the committed record' -e 'restored commit exceeds restored log' "${OUT_LOCAL}/verify-mutante-node${n}.txt"; then
			perdidas=$((perdidas + 1))
			note "node ${n} mutant lost an acknowledged write: $(grep -m1 -e 'missing from the committed record' -e 'exceeds restored log' "${OUT_LOCAL}/verify-mutante-node${n}.txt" | sed -e 's/^verify: //' -e 's/.*reason=//' | cut -c1-120)"
		else
			ilegibles=$((ilegibles + 1))
			note "node ${n} mutant log did not verify for another reason; see verify-mutante-node${n}.txt"
		fi
	done
	if [ "${ilegibles}" -ne 0 ]; then
		not_run P2.red.barrier "${ilegibles} of ${#NODE_IDS[@]} copies of the mutant could not be made or did not verify for another reason"
	elif ! faithful_suficiente "${fieles}" "${#NODE_IDS[@]}"; then
		pass "P2.red.barrier: without the fsync barrier an acknowledged write was lost on ${perdidas} of ${#NODE_IDS[@]} hosts, as verify-log says, so P2.recover.faithful would have failed"
	elif ventana_dentro "${ventana}"; then
		fail "P2.red.barrier: every acknowledged write of the mutant is still on ${fieles} of ${#NODE_IDS[@]} hosts, and the last one came ${ventana} s before the cut, so this gate cannot see a missing barrier"
	else
		not_run P2.red.barrier "every acknowledged write of the mutant is still on ${fieles} of ${#NODE_IDS[@]} hosts, and the last one came ${ventana} s before the cut; the bound is ${VENTANA_MAX} s, and with commit=30 the file system may have written it on its own"
	fi
	end_check P2.red.barrier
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
			note "mutant tree ${d##*/} has no pid in its marker, so it is left alone"
			continue
		fi
		if kill -0 "${pid}" 2>/dev/null || ps -p "${pid}" >/dev/null 2>&1; then
			note "mutant tree ${d##*/} belongs to pid ${pid}, which is alive, so it is left alone"
			continue
		fi
		case "${d}" in
			# One that cannot be removed, such as the tree of another user, does not
			# end the run. rm says why.
			"${base}"/naylamp-p2-mut-*) rm -rf -- "${d}" && retirados=$((retirados + 1)) ;;
			*) note "refusing to remove ${d}: it is not a mutant tree of this script" ;;
		esac
	done
	[ "${retirados}" -ne 0 ] && note "swept ${retirados} orphaned mutant trees whose run is gone"
	[ "${dudosos}" -ne 0 ] && note "${dudosos} mutant trees left alone, with no pid in their marker"
	return 0
}

# retira_arbol_mutante removes the tree where this run built the mutant. Its path
# comes from a variable, so it is removed only if the mark of this run is inside.
retira_arbol_mutante() {
	barre_mutantes_huerfanos
	if [ -n "${MUT_ROOT}" ] && [ -f "${MUT_MARCA}" ]; then
		rm -rf -- "${MUT_ROOT}"
		[ -d "${MUT_ROOT}" ] && fail "P2.hygiene: the mutant tree survived its own removal"
	elif [ -d "${MUT_ROOT}" ]; then
		fail "P2.hygiene: ${MUT_ROOT} exists and does not have the marker of this run, so it is not removed"
	fi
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
		args="$(ps -ww -p "${p}" -o args= 2>/dev/null || true)"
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
	retira_arbol_mutante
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

# trae_los_registros copies the logs of the nodes from the hosts to the output of
# this run: who led and when, and what each node said when it started. Without
# them the output of a run that failed would not say why. It is called before the
# log of the mutant is removed, and on every exit for the runs that did not get
# that far.
trae_los_registros() {
	[ "${ES_FIERRO}" -eq 1 ] && [ "${HOSTS_EN_USO}" -eq 1 ] || return 0
	HOSTS_EN_USO=0
	local n
	for n in "${NODE_IDS[@]}"; do
		scp "${SSH_OPTS[@]}" -q "${NAYLAMP_GATE_USER}@${HOSTS[$n]}:naylamp/logs/node.log" "${OUT_LOCAL}/node${n}.log" 2>/dev/null \
			|| note "the log of node ${n} could not be copied"
		scp "${SSH_OPTS[@]}" -q "${NAYLAMP_GATE_USER}@${HOSTS[$n]}:naylamp/logs/mutante.log" "${OUT_LOCAL}/mutante-node${n}.log" 2>/dev/null || true
	done
	return 0
}

# limpia_flota stops whatever is still running. It is called on every exit,
# because only `all` and `red` reach phase_hygiene, and only when nothing stops
# them before. It touches only the pids of this run and does not call exit, so
# the status of the script stays.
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
			args="$(ps -ww -p "${p}" -o args= 2>/dev/null || true)"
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
	# A second signal, such as another Ctrl-C, would end the script here and leave
	# nodes running, or an output with no seal.
	trap '' INT TERM
	# set -e is off in the trap. A command that failed here would skip the rest,
	# with the verdicts and the marker.
	set +e
	limpia_flota
	trae_los_registros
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
		note "old rehearsal artifacts removed: ${retirados_ensayo}; ${CONSERVA_ENSAYOS} are kept, besides the one of this run"
	fi
	if [ "${RUN_STARTED}" -eq 1 ] && [ "${EMITIDO}" -eq 0 ]; then
		echo "gate: the run stopped before its verdicts, so nothing above is a result" >&2
		emit_final_verdict || true
		[ "${rc}" -eq 0 ] && rc=1
	fi
	exit "${rc}"
}

usage() {
	cat >&2 <<'USAGE'
usage: NAYLAMP_P2_LOCAL=1 p2.sh <all|build|pre|provenance|red>    rehearsal
       p2.sh <all|build|pre|provenance|red>                       iron run

  all         every phase
  build       builds naylampd and makes the certificates if they are needed
  pre         build, and then checks the three nodes. A rehearsal starts them
  provenance  build, and then records the commit, the toolchain and the binary
  red         build, and then the mutant without the fsync barrier

A rehearsal runs three nodes on this machine. An iron run needs the three
variables of gate/common.sh and the hosts as gate/p2-preflight.sh hot leaves them,
and it cuts the three with echo b > /proc/sysrq-trigger.
USAGE
	exit 2
}

main() {
	local sub="${1:-}"
	[ -z "${sub}" ] && usage
	# The ports are looked at before anything is made. The rehearsal uses eight
	# fixed ports, so two at the same time would clash, and the one that lost
	# would show failed checks that look like a defect of the engine. A run on
	# the hosts uses no port of this machine.
	local ocupados=""
	if [ "${ES_FIERRO}" -eq 0 ]; then
		ocupados="$(puertos_ocupados "${NODE_PORTS[@]:1}" "${CLIENT_PORT}" "${MUT_PORTS[@]:1}" "${MUT_CLIENT_PORT}")"
	fi
	if [ -n "${ocupados}" ]; then
		echo "gate: refusing to run: these loopback ports are already in use: ${ocupados}" >&2
		echo "gate: another rehearsal is probably still running" >&2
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
		echo "note: the load is empty when the subcommand does not run phase_provenance"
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
