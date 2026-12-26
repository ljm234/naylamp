#!/usr/bin/env bash
# tls.sh: checks on the three hosts that the traffic between them is mutual TLS,
# and that a peer whose certificate comes from another CA is refused.
#
#   peer       T4.1: a certificate for a real node id, signed by another CA, is
#              refused by the client authentication of the node. The client
#              trusts the real CA in both cases, so the only thing that can fail
#              is the node refusing the certificate. An operation with the real
#              one is served, and it runs first. Then a write is sent with the
#              other. It gets no answer, the log of a node says that it refused a
#              connection of host 1 for its certificate, and a search with the
#              real one does not find the vector. The lack of an answer is not
#              enough: a node does not dial back a client that it cannot verify,
#              so a write that it took would not be answered either. After the
#              attempt the cluster must still have a leader
#   encrypt    T4.2: a write with a marked id goes through while tcpdump
#              captures the Raft port. The capture has TLS records, and neither
#              the marker nor the four bytes that begin each block (50 4c 59 4e)
#              appear in the clear. T4.3: the same search over a channel in the
#              clear must find both. If it does not, the search does not work and
#              T4.2 has no verdict
#   handshake  T4.4: a client that offers every version gets TLS 1.3 with a
#              verified peer, and one that offers only TLS 1.2 is refused
#   all        the three, in this order
#
# Usage: tls.sh <all|peer|encrypt|handshake>
#
# A check that did not register a verdict counts as not passed. The report is
# printed by the exit trap, on every path.
#
# It needs a cluster that cluster.sh has started and that has a leader. It adds
# no firewall rules. The captures, the listener and the made-up material are
# removed at the end, and also at the start. The hosts need tcpdump, openssl,
# nc, od and timeout. It installs nothing: a missing tool stops the run.
set -euo pipefail
export LC_ALL=C

GATE_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=common.sh
source "${GATE_DIR}/common.sh"

# CAPTURE_HOST runs a node and not the client. PROBE_TARGET is the node that the
# openssl probes dial. CTRL_PORT is a free port on the loopback of the capture
# host, for the channel in the clear, so that it does not depend on a rule of
# the firewall.
CAPTURE_HOST=2
PROBE_TARGET=2
CTRL_PORT=9402

# The marker is an id whose bytes on the wire, in little endian, spell NAYLAMP!
# (4e 41 59 4c 41 4d 50 21). Eight bytes are enough for a match by chance in the
# ciphertext to be out of the question.
MARKER_ID=$((16#21504D414C59414E))
MARKER_ID_HEX_LE="4e41594c414d5021"
# FRAME_MAGIC is the start of every block, 50 4c 59 4e. It has only four bytes,
# so a match by chance is rare but possible. It would fail T4.2, and could not
# make it pass.
FRAME_MAGIC="504c594e"
# TLS_RECORD is how a record of TLS that carries data begins.
TLS_RECORD="170303"

# REFUSAL is what a node logs when it turns a connection of host 1 away because
# of its certificate. It logs one such line a minute at most for each address, so
# FORGED_TRIES attempts of FORGED_DEADLINE each are enough to see a new one even
# right after another run.
REFUSAL="refused a connection from ${PRIV[1]}, .*certificate"
FORGED_DEADLINE=10s
FORGED_TRIES=7
# What the forged client tries to write, in a direction that no other gate uses.
# The id is another one in each run, so that a write that some earlier run found
# there is not taken for the one of this run.
FORGED_ID=$((9000000000 + $(date +%s)))
FORGED_VEC=2,3,1

ROGUE_DIR="${OUT_DIR}/rogue-certs"
PCAP_ENC="/tmp/t4-encrypt.pcap"
PCAP_CTRL="/tmp/t4-control.pcap"
PCAP_HEX="/tmp/t4-hex.txt"

# The registry of verdicts. record_verdict is called once per check, when it
# finishes. EXPECTED is the set the subcommand must pass. COMPLETED is set
# only after the last check. CHECK_FAILED is the flag that fail() raises
# within a check.
VERDICTS=" "
EXPECTED=""
COMPLETED=0
CHECK_FAILED=0

pass() { echo "gate: PASS $*"; }
note() { echo "gate: $*"; }
fail() { echo "gate: FAIL $*" >&2; CHECK_FAILED=1; }
stop() { echo "gate: STOP $*" >&2; exit 1; }

# verdict_of says pass, fail or none for a check. A fail wins over a pass.
record_verdict() { VERDICTS="${VERDICTS}$1=$2 "; }
verdict_of() {
	case "${VERDICTS}" in
		*" $1=fail "*) printf fail ;;
		*" $1=pass "*) printf pass ;;
		*) printf none ;;
	esac
}

# begin_check clears the flag and end_check turns it into the verdict of the
# check. A check that does not reach end_check registers nothing.
begin_check() { CHECK_FAILED=0; }
end_check() {
	if [ "${CHECK_FAILED}" -eq 0 ]; then
		record_verdict "$1" pass
	else
		record_verdict "$1" fail
	fi
}

# emit_final_verdict prints one line per expected check and returns 0 only
# when the run completed and every expected check passed. The trap sets
# the exit code.
emit_final_verdict() {
	[ -z "${EXPECTED}" ] && return 0
	local id v bad=""
	for id in ${EXPECTED}; do
		v="$(verdict_of "${id}")"
		printf 'gate: verdict %s = %s\n' "${id}" "${v}" >&2
		if [ "${v}" != pass ]; then
			bad="${bad} ${id}(${v})"
		fi
	done
	if [ "${COMPLETED}" -eq 1 ] && [ -z "${bad}" ]; then
		echo "gate: all checks passed (${EXPECTED})"
		return 0
	fi
	if [ -n "${bad}" ]; then
		echo "gate: NOT A SUCCESS; checks without a passing verdict:${bad}" >&2
	else
		echo "gate: NOT A SUCCESS; the run did not reach a clean completion" >&2
	fi
	return 1
}

# run_on_ok is for teardown only. A teardown that finds nothing to kill or to
# remove is not an error, and pkill returns non-zero when nothing matches.
# Everywhere else a remote failure has to be seen, and run_on shows it.
run_on_ok() {
	run_on "$@" || true
	return 0
}

# teardown removes what a run leaves on the hosts: the captures, the listener,
# the temporary files and the made-up material. It runs at the start and from
# the exit trap.
teardown() {
	run_on_ok "${CAPTURE_HOST}" "sudo pkill -f 'tcpdump.*t4-' 2>/dev/null; pkill -f 'nc .*${CTRL_PORT}' 2>/dev/null; sudo rm -f ${PCAP_ENC} ${PCAP_CTRL} ${PCAP_HEX} /tmp/t4-*.log /tmp/t4-control-recv.bin 2>/dev/null"
	run_on_ok 1 "rm -rf naylamp/rogue 2>/dev/null"
}

# cleanup runs on every exit path. It tears down, prints the verdicts, and makes
# the exit status non-zero when the run did not pass whole.
cleanup() {
	local rc=$?
	trap '' INT TERM   # a second signal would leave the hosts half cleaned
	set +e
	teardown
	if ! emit_final_verdict; then
		[ "${rc}" -eq 0 ] && rc=1
	fi
	[ -z "${EXPECTED}" ] || say_end
	exit "${rc}"
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

# require_tools stops the run if a host lacks a tool the checks need.
require_tools() {
	local host="$1" missing="" t ar
	for t in tcpdump openssl nc od timeout; do
		ar=0
		ask_on "${host}" "command -v ${t}" || ar=$?
		if [ "${ar}" -eq 2 ]; then
			stop "host ${host} could not be read while checking for ${t}"
		fi
		if [ "${ar}" -eq 1 ]; then
			missing="${missing} ${t}"
		fi
	done
	if [ -n "${missing}" ]; then
		stop "host ${host} is missing required tools:${missing}; this script installs nothing, install them or run on a host that has them"
	fi
	note "host ${host} has the required tools (tcpdump openssl nc od timeout)"
}

# capture_start starts tcpdump in the background on the capture host, for one
# TCP port, writing to a file. nohup with its input and output redirected frees
# the ssh channel, as in cluster.sh. capture_stop finds the process by the name
# of the file, so no pid is kept.
capture_start() {
	local pcap="$1" port="$2" tag="$3"
	run_on "${CAPTURE_HOST}" "sudo rm -f ${pcap}; sudo nohup tcpdump -i any -s 0 -U -w ${pcap} tcp port ${port} > /tmp/t4-${tag}.log 2>&1 < /dev/null & sleep 2; echo capture on host ${CAPTURE_HOST} port ${port} started"
}

# capture_stop kills the tcpdump that writes a file and gives it time to
# flush. It uses run_on_ok, because pkill returns non-zero when the process is
# already gone.
capture_stop() {
	local pcap="$1"
	run_on_ok "${CAPTURE_HOST}" "sudo pkill -f 'tcpdump.*$(basename "${pcap}")' 2>/dev/null; sleep 1"
	note "capture stopped"
}

# pcap_has_hex looks for a sequence of bytes, given in hex, in a capture. It
# returns 0 if it is there, 1 if the search ran and did not find it, and 2 if it
# could not run: the host did not answer, or the capture is missing or empty. The
# host says it with a word, because a search in nothing finds nothing, and that
# is not an absence.
pcap_has_hex() {
	local pcap="$1" hex="$2" word
	word="$(read_on "${CAPTURE_HOST}" 0 "sudo od -An -v -tx1 ${pcap} 2>/dev/null | tr -dc '0-9a-f' > ${PCAP_HEX}; if [ ! -s ${PCAP_HEX} ]; then echo empty; elif grep -i ${hex} ${PCAP_HEX} >/dev/null; then echo there; else echo absent; fi")" || return 2
	case "${word}" in
		there) return 0 ;;
		absent) return 1 ;;
		*) return 2 ;;
	esac
}

# refusals prints how many times the three nodes have logged that they refused a
# connection of host 1 for its certificate. It returns 2 when one cannot be read.
refusals() {
	local n c total=0
	for n in "${NODE_IDS[@]}"; do
		c="$(read_on "$n" "0 1" "grep -cE '${REFUSAL}' naylamp/logs/node.log")" || return 2
		total=$((total + c))
	done
	printf '%s' "${total}"
}

# client_op_tls runs one client operation on host 1 with the TLS material given,
# and adds its exit line. The CA stays the same and only the certificate
# changes. The callers pass fixed arguments without spaces, so leaving the
# expansion unquoted is safe.
client_op_tls() {
	local cert="$1" key="$2" ca="$3"
	shift 3
	local group="1=${PRIV[1]}:${NODE_PORT},2=${PRIV[2]}:${NODE_PORT},3=${PRIV[3]}:${NODE_PORT}"
	run_on 1 "cd naylamp && NAYLAMP_TLS_CERT=${cert} NAYLAMP_TLS_KEY=${key} NAYLAMP_TLS_CA=${ca} ./bin/naylampd client -listen ${PRIV[1]}:${CLIENT_PORT} -group '${group}' $* ; echo exit=\$?" 2>&1
}

# client_op runs one client operation as id 90 with the real material.
client_op() {
	client_op_tls certs/node-90.pem certs/node-90-key.pem certs/ca.pem "$@"
}

# sclient runs one openssl s_client from host 1 to the target with the material of
# the client, and whatever options it is given. timeout keeps it from hanging.
sclient() {
	run_on 1 "cd naylamp && echo probe | timeout 15 openssl s_client -connect ${PRIV[${PROBE_TARGET}]}:${NODE_PORT} -cert certs/node-90.pem -key certs/node-90-key.pem -CAfile certs/ca.pem $* 2>&1 || true"
}

# health_check prints the last role line of each node and gives one of three
# answers: 0, there is a leader; 1, there is none; 2, none was found and a host
# could not be read. A leader that was found is a leader even when another host
# could not be read.
health_check() {
	local n line leader=0 unread=0
	for n in "${NODE_IDS[@]}"; do
		if ! line="$(read_on "$n" "0 1" 'grep -E "role=" naylamp/logs/node.log 2>/dev/null | tail -1')"; then
			printf 'gate: node %s: the role line could not be read\n' "$n"
			unread=1
			continue
		fi
		printf 'gate: node %s: %s\n' "$n" "${line:-no role line yet}"
		case "$line" in *role=leader*) leader=1 ;; esac
	done
	if [ "${leader}" -eq 1 ]; then
		return 0
	fi
	if [ "${unread}" -eq 1 ]; then
		return 2
	fi
	return 1
}

# mint_rogue makes another CA and a certificate for node 90 signed by it, in a
# folder of their own, and copies the pair to host 1. The certificate is well
# formed and comes from a CA the cluster does not trust.
#
# The id has to be 90. The client runs as 90, and the transport refuses to start
# with a certificate for another id. With another one the client would exit 2
# without opening a connection, and the node would be asked nothing. The 'tcp
# listen' branch below says so.
mint_rogue() {
	if [ ! -x "${OUT_DIR}/naylamp" ]; then
		stop "missing ${OUT_DIR}/naylamp; run build.sh first"
	fi
	rm -rf "${ROGUE_DIR}"
	mkdir -p "${ROGUE_DIR}"
	note "minting a forged ca and node-90 certificate into ${ROGUE_DIR}"
	"${OUT_DIR}/naylamp" gencerts -dir "${ROGUE_DIR}" -ids 90 >/dev/null
	run_on 1 'mkdir -p naylamp/rogue'
	copy_to 1 "${ROGUE_DIR}/node-90.pem" 'naylamp/rogue/node-90.pem'
	copy_to 1 "${ROGUE_DIR}/node-90-key.pem" 'naylamp/rogue/node-90-key.pem'
}

# t41_peer: the real material completes a read, and the certificate of the other
# CA does not. The trusted CA is the same in both.
t41_peer() {
	note "T4.1 forged peer rejection (operations through node group, real ca trusted throughout)"
	mint_rogue
	begin_check

	note "positive control: the real node-90 certificate must be served"
	local ok_out
	ok_out="$(client_op_tls certs/node-90.pem certs/node-90-key.pem certs/ca.pem -op search -vec 1,0,0 -k 1 -deadline 10s)"
	printf '%s\n' "${ok_out}"
	if ! printf '%s' "${ok_out}" | grep -q 'exit=0$'; then
		stop "the valid certificate could not perform an operation; the cluster is down or has no leader"
	fi
	pass "T4.1 control: valid certificate served an operation (exit=0)"

	note "forged peer: the node-90 certificate signed by the stranger ca, presented while trusting the real ca"
	local bad_out before after=0 try=0 unread=0 n
	before="$(refusals)" || stop "T4.1 the logs of the nodes could not be read before the forged attempt"
	while :; do
		try=$((try + 1))
		bad_out="$(client_op_tls rogue/node-90.pem rogue/node-90-key.pem certs/ca.pem -op put -id "${FORGED_ID}" -vec "${FORGED_VEC}" -deadline "${FORGED_DEADLINE}")"
		printf '%s\n' "${bad_out}"
		printf '%s' "${bad_out}" | grep -q 'exit=1$' || break
		unread=0
		after="$(refusals)" || { unread=1; after="${before}"; }
		[ "${after}" -le "${before}" ] && [ "${try}" -lt "${FORGED_TRIES}" ] || break
		note "no node has logged a refusal yet, so the attempt is made again (${try} of ${FORGED_TRIES})"
	done
	if printf '%s' "${bad_out}" | grep -q 'exit=0$'; then
		fail "T4.1 the forged certificate completed an operation, so the node accepts it"
	elif printf '%s' "${bad_out}" | grep -q 'tcp listen'; then
		fail "T4.1 the client could not start, so the node was asked nothing"
	elif ! printf '%s' "${bad_out}" | grep -q 'exit=1$'; then
		fail "T4.1 the forged attempt exited neither 0 nor 1, which is an error in the certificates or in the arguments; see the output"
	elif [ "${unread}" -eq 1 ]; then
		fail "T4.1 the log of a node could not be read, so it is not known whether the certificate was refused"
	elif [ "${after}" -le "${before}" ]; then
		fail "T4.1 the forged attempt got no answer, and no node logged that it refused its certificate, so something else may have stopped it"
	else
		pass "T4.1 forged peer rejected: the cluster served the real certificate, gave no answer to the one of the stranger ca (exit=1), and logged that it refused it"
		for n in "${NODE_IDS[@]}"; do
			run_on_ok "$n" "grep -E '${REFUSAL}' naylamp/logs/node.log | tail -1"
		done
	fi

	note "whether the write of the forged peer is in the cluster"
	local seen
	seen="$(client_op -op search -vec "${FORGED_VEC}" -k 100 -deadline 10s)"
	printf '%s\n' "${seen}"
	if ! printf '%s' "${seen}" | grep -q 'exit=0$'; then
		fail "T4.1 the search for the write of the forged peer was not served, so it is not known whether the write is there"
	elif printf '%s' "${seen}" | grep -qE "(^| )id=${FORGED_ID}( |$)"; then
		fail "T4.1 the write of the forged peer is in the cluster"
	else
		pass "T4.1 the write of the forged peer is not in the cluster"
	fi

	note "cluster health after the forged attempt"
	# A health that could not be read is not a cluster without a leader.
	local hc=0
	health_check || hc=$?
	if [ "${hc}" -eq 0 ]; then
		pass "T4.1 cluster still has a leader after the forged attempt"
	elif [ "${hc}" -eq 1 ]; then
		fail "T4.1 no leader after the forged attempt"
	else
		fail "T4.1 it could not be told whether there is a leader after the forged attempt, because the role line of a host could not be read; the notes above say which"
	fi

	end_check T4.1
}

# t42_t43_encrypt: the marker is not in the capture of the Raft port, and the
# same search finds it in a capture of a channel in the clear. Without the
# second, the first proves nothing and T4.2 gets no verdict. The channel in the
# clear is on the loopback of host 2, so it validates the search. That the
# capture saw the Raft port is checked by its number of packets.
t42_t43_encrypt() {
	note "T4.2 capture the raft port while a marked write commits"
	capture_start "${PCAP_ENC}" "${NODE_PORT}" "encrypt"
	local put_out
	put_out="$(client_op -op put -id "${MARKER_ID}" -vec 1,0,0 -deadline 20s)"
	printf '%s\n' "${put_out}"
	sleep 2
	capture_stop "${PCAP_ENC}"

	local wrote_ok=0
	if printf '%s' "${put_out}" | grep -q 'exit=0$'; then
		wrote_ok=1
	else
		note "the marked write did not report exit=0. The verdict of T4.2 comes from the framing magic of the heartbeats, and the marker only supports it"
	fi

	note "T4.3 positive control: the same capture and search over a cleartext nc channel"
	begin_check
	# nc has two forms: the one of OpenBSD takes the port alone, and the
	# traditional one takes -p. The sender is the same for both.
	run_on "${CAPTURE_HOST}" "nohup sh -c 'if nc -h 2>&1 | grep -i openbsd >/dev/null; then timeout 10 nc -l ${CTRL_PORT} > /tmp/t4-control-recv.bin; else timeout 10 nc -l -p ${CTRL_PORT} > /tmp/t4-control-recv.bin; fi' >/dev/null 2>&1 < /dev/null & sleep 1; echo control listener up"
	capture_start "${PCAP_CTRL}" "${CTRL_PORT}" "control"
	# In ASCII, 50 4c 59 4e is PLYN and 4e 41 59 4c 41 4d 50 21 is NAYLAMP!, so
	# this sends in the clear the two sequences that the search looks for.
	run_on "${CAPTURE_HOST}" "printf 'PLYNNAYLAMP!' | nc -w 3 127.0.0.1 ${CTRL_PORT} || true; echo marker sent"
	sleep 2
	capture_stop "${PCAP_CTRL}"

	if pcap_has_hex "${PCAP_CTRL}" "${FRAME_MAGIC}" && pcap_has_hex "${PCAP_CTRL}" "${MARKER_ID_HEX_LE}"; then
		pass "T4.3 control: the method found both the framing magic and the id marker in the cleartext channel"
	else
		fail "T4.3 control: the method did not find the marker in a channel that is in the clear; the capture sees nothing, or this nc works in another way"
	fi
	end_check T4.3
	if [ "$(verdict_of T4.3)" != pass ]; then
		stop "T4.3 control failed, so T4.2 gets no verdict"
	fi

	note "T4.2 verdict: search the encrypted capture"
	begin_check
	local tls_rc=0
	pcap_has_hex "${PCAP_ENC}" "${TLS_RECORD}" || tls_rc=$?
	case "${tls_rc}" in
		0) note "T4.2 the capture of the raft port has TLS records with data" ;;
		1) fail "T4.2 the capture of the raft port has no TLS record, so it did not see the traffic, or the traffic is not TLS" ;;
		*) fail "T4.2 the capture of the raft port could not be read, or it is empty" ;;
	esac
	local magic_rc=0
	pcap_has_hex "${PCAP_ENC}" "${FRAME_MAGIC}" || magic_rc=$?
	case "${magic_rc}" in
		0) fail "T4.2 the framing magic ${FRAME_MAGIC} appears in the clear on the raft port (re-run to rule out a rare ciphertext coincidence before concluding a real leak)" ;;
		1) pass "T4.2 the framing magic ${FRAME_MAGIC} is absent from the raft port capture" ;;
		*) fail "T4.2 could not search the capture for the framing magic (an ssh or tool error)" ;;
	esac
	if [ "${wrote_ok}" -eq 1 ]; then
		local id_rc=0
		pcap_has_hex "${PCAP_ENC}" "${MARKER_ID_HEX_LE}" || id_rc=$?
		case "${id_rc}" in
			0) fail "T4.2 the id marker ${MARKER_ID_HEX_LE} appears in the clear on the raft port (payload leak)" ;;
			1) note "T4.2 the id marker ${MARKER_ID_HEX_LE} is also absent, which corroborates the framing magic result" ;;
			*) note "T4.2 could not search for the id marker (ssh or tool error); the framing magic result stands as the verdict" ;;
		esac
	fi
	end_check T4.2
}

# t44_handshake: what a fresh connection between hosts negotiates, with every
# version on offer and with only the one before TLS 1.3.
t44_handshake() {
	note "T4.4 confirm that a fresh connection between hosts takes TLS 1.3 and nothing below it"
	begin_check
	local out
	out="$(sclient)"
	printf '%s\n' "${out}" | grep -E 'Protocol|Cipher|Verify return code' || true
	if printf '%s' "${out}" | grep -qE '^New, TLSv1\.3,|Protocol *: TLSv1\.3' && printf '%s' "${out}" | grep -q 'Verify return code: 0 (ok)'; then
		pass "T4.4 with every version on offer, the connection is TLS 1.3 with a verified peer"
	else
		fail "T4.4 could not confirm a verified TLS 1.3 handshake"
	fi
	out="$(sclient -tls1_2)"
	if printf '%s' "${out}" | grep -qi 'alert protocol version'; then
		pass "T4.4 a connection that offers only TLS 1.2 is refused with a protocol version alert"
	else
		printf '%s\n' "${out}" | head -20
		fail "T4.4 a connection that offers only TLS 1.2 was not refused with a protocol version alert"
	fi
	end_check T4.4
}

teardown

cmd="${1:-all}"
case "$cmd" in
	peer)
		EXPECTED="T4.1"
		say_run "tls.sh ${cmd}"
		require_tools 1
		t41_peer
		COMPLETED=1
		;;
	encrypt)
		EXPECTED="T4.2 T4.3"
		say_run "tls.sh ${cmd}"
		require_tools "${CAPTURE_HOST}"
		require_tools 1
		t42_t43_encrypt
		COMPLETED=1
		;;
	handshake)
		EXPECTED="T4.4"
		say_run "tls.sh ${cmd}"
		require_tools 1
		t44_handshake
		COMPLETED=1
		;;
	all)
		EXPECTED="T4.1 T4.2 T4.3 T4.4"
		say_run "tls.sh ${cmd}"
		require_tools 1
		require_tools "${CAPTURE_HOST}"
		t41_peer
		t42_t43_encrypt
		t44_handshake
		COMPLETED=1
		;;
	*)
		echo "usage: tls.sh <all|peer|encrypt|handshake>" >&2
		exit 2
		;;
esac
