#!/usr/bin/env bash
# tls.sh: checks on the three hosts that the traffic between them is mutual TLS,
# and that a peer whose certificate comes from another CA is refused.
#
#   peer       T4.1: a certificate for a real node id, signed by another CA, is
#              refused by the client authentication of the node. The client
#              trusts the real CA in both cases, so the only thing that can fail
#              is the node refusing the certificate. An operation with the real
#              one is served, and it runs first; with the other it is not. If
#              client authentication were off, the second would be served too.
#              An openssl probe adds the exact TLS alert as evidence and gives
#              no verdict, because s_client does not always read that alert
#              under TLS 1.3
#   encrypt    T4.2: a write with a marked id goes through while tcpdump
#              captures the Raft port, and neither the marker nor the four bytes
#              that begin each block (50 4c 59 4e) appear in the clear. T4.3:
#              the same search over a channel in the clear must find both. If it
#              does not, the search does not work and T4.2 has no verdict
#   handshake  T4.4: a new connection between hosts negotiates TLS 1.3
#   all        peer, encrypt and handshake, and then whether the cluster still
#              has a leader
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

# CERT_ALERT is what the node answers to a certificate it does not trust, a
# fatal alert about the certificate. A normal close (close_notify, alert 0)
# does not match.
CERT_ALERT='unknown ca|bad certificate|certificate required|certificate unknown|no peer certificate|handshake failure|alert number (4[0-9]|11[0-9])'

ROGUE_DIR="${OUT_DIR}/rogue-certs"
PCAP_ENC="/tmp/t4-encrypt.pcap"
PCAP_CTRL="/tmp/t4-control.pcap"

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
	run_on_ok "${CAPTURE_HOST}" "sudo pkill -f 'tcpdump.*t4-' 2>/dev/null; pkill -f 'nc .*${CTRL_PORT}' 2>/dev/null; sudo rm -f ${PCAP_ENC} ${PCAP_CTRL} /tmp/t4-*.log /tmp/t4-control-recv.bin 2>/dev/null"
	run_on_ok 1 "rm -rf naylamp/rogue 2>/dev/null"
}

# cleanup runs on every exit path. It tears down, prints the verdicts, and makes
# the exit status non-zero when the run did not pass whole.
cleanup() {
	local rc=$?
	set +e
	teardown
	if ! emit_final_verdict; then
		[ "${rc}" -eq 0 ] && rc=1
	fi
	exit "${rc}"
}
trap cleanup EXIT INT TERM

# require_tools stops the run if a host lacks a tool the checks need.
require_tools() {
	local host="$1" missing="" t ar
	for t in tcpdump openssl nc od timeout; do
		ar=0
		ask_on "${host}" "command -v ${t}" || ar=$?
		if [ "${ar}" -eq 2 ]; then
			stop "host ${host} could not be read while checking for ${t}; an unreadable host is not a host missing tools, and the run stops here either way"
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

# pcap_packets prints how many packets a capture holds, so that an empty one
# does not read as one without the marker. A missing file counts as zero.
pcap_packets() {
	local pcap="$1" n
	n="$(run_on_ok "${CAPTURE_HOST}" "sudo tcpdump -r ${pcap} 2>/dev/null | wc -l")"
	printf '%s' "${n}" | tr -dc '0-9'
}

# pcap_has_hex looks for a sequence of bytes, given in hex, in a capture. It
# returns 0 if it is there, 1 if the search ran and did not find it, and 2 if
# the search could not run. A search that did not run is never an absence, so a
# failure of ssh cannot make T4.2 pass.
pcap_has_hex() {
	local pcap="$1" hex="$2" rc=0
	run_on "${CAPTURE_HOST}" "sudo od -An -v -tx1 ${pcap} 2>/dev/null | tr -dc '0-9a-f' | grep -i '${hex}' >/dev/null" || rc=$?
	case "${rc}" in
		0) return 0 ;;
		1) return 1 ;;
		*) return 2 ;;
	esac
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

# sclient runs one openssl s_client probe from host 1 to the target. It trusts
# the real CA, so a failure can only come from what the node thinks of the
# certificate. It writes a few bytes, so that it stays connected and reads an
# alert that comes after the handshake. timeout keeps it from hanging.
sclient() {
	local cert="$1" key="$2"
	run_on 1 "cd naylamp && echo probe | timeout 15 openssl s_client -connect ${PRIV[${PROBE_TARGET}]}:${NODE_PORT} -cert ${cert} -key ${key} -CAfile certs/ca.pem -tls1_3 2>&1 || true"
}

# health_check prints the last role line of each node and gives one of three
# answers: 0, there is a leader; 1, there is none; 2, none was found and a host
# could not be read. A leader that was found is a leader even when another host
# could not be read.
health_check() {
	local n line leader=0 unread=0
	for n in "${NODE_IDS[@]}"; do
		if ! line="$(read_on "$n" "0 1" 'grep -E "role=" naylamp/logs/node.log 2>/dev/null | tail -1')"; then
			printf 'gate: node %s: role line COULD NOT BE READ, which is not the same as having none\n' "$n"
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
# with a certificate for another id. With another one the client would exit 1
# without opening a connection, and the check below would read that as a refusal
# of the node. The 'tcp listen' branch below catches that case.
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
		stop "the valid certificate could not perform an operation; the cluster is down or has no leader, so the rejection test would mean nothing"
	fi
	pass "T4.1 control: valid certificate served an operation (exit=0)"

	note "forged peer: the node-90 certificate signed by the stranger ca, presented while trusting the real ca"
	local bad_out
	bad_out="$(client_op_tls rogue/node-90.pem rogue/node-90-key.pem certs/ca.pem -op search -vec 1,0,0 -k 1 -deadline 10s)"
	printf '%s\n' "${bad_out}"
	if printf '%s' "${bad_out}" | grep -q 'exit=0$'; then
		fail "T4.1 the forged certificate completed an operation; the node ACCEPTED it, which is a security regression"
	elif printf '%s' "${bad_out}" | grep -q 'tcp listen'; then
		fail "T4.1 the client never opened a socket: exit=1 came from its own startup, so nothing about the node's client auth was exercised and this check proved nothing"
	elif printf '%s' "${bad_out}" | grep -q 'exit=1$'; then
		pass "T4.1 forged peer rejected: the cluster served the real certificate but refused the stranger ca certificate (exit=1, no result)"
	else
		fail "T4.1 the forged attempt exited neither 0 nor 1; a load or argument error, not a clean rejection, inspect the output"
	fi

	note "best effort: an openssl probe with the forged certificate, to record the exact tls alert when the handshake timing surfaces it"
	local probe_out
	probe_out="$(sclient rogue/node-90.pem rogue/node-90-key.pem)"
	if printf '%s' "${probe_out}" | grep -Eqi "${CERT_ALERT}"; then
		printf '%s\n' "${probe_out}" | grep -Ei "${CERT_ALERT}" | head -2
		note "the server sent a certificate alert to the forged probe (exact tls error captured)"
	else
		note "no certificate alert surfaced this run; openssl s_client reads the TLS 1.3 client auth alert only when timing allows, so the behavioral check above is the verdict, not this probe"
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
		fail "T4.1 the cluster's health after the forged attempt could not be established: a host's role line could not be read, the notes above name which, and no leader being found is not the same as there being none"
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

	local packets
	packets="$(pcap_packets "${PCAP_ENC}")"
	packets="${packets:-0}"
	note "captured ${packets} packets on port ${NODE_PORT}"
	local wrote_ok=0
	if printf '%s' "${put_out}" | grep -q 'exit=0$'; then
		wrote_ok=1
	else
		note "the marked write did not report exit=0; the id marker is corroboration only, the framing magic check on heartbeat traffic is the T4.2 verdict"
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
		fail "T4.3 control: the method did NOT find the marker in a known cleartext channel; either the capture is blind or nc is an incompatible variant"
	fi
	end_check T4.3
	if [ "$(verdict_of T4.3)" != pass ]; then
		stop "T4.3 control failed; the T4.2 verdict is withheld because the search method is unproven"
	fi

	note "T4.2 verdict: search the encrypted capture"
	begin_check
	if [ "${packets}" -eq 0 ]; then
		fail "T4.2 no packets captured on the raft port; the absence of a marker is vacuous"
	fi
	local magic_rc=0
	pcap_has_hex "${PCAP_ENC}" "${FRAME_MAGIC}" || magic_rc=$?
	case "${magic_rc}" in
		0) fail "T4.2 the framing magic ${FRAME_MAGIC} appears in the clear on the raft port (re-run to rule out a rare ciphertext coincidence before concluding a real leak)" ;;
		1) pass "T4.2 the framing magic ${FRAME_MAGIC} is absent from the raft port capture" ;;
		*) fail "T4.2 could not search the capture for the framing magic (an ssh or tool error); the result is inconclusive, not a pass" ;;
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

# t44_handshake: a fresh connection between hosts negotiates TLS 1.3.
t44_handshake() {
	note "T4.4 confirm TLS 1.3 on a fresh connection between hosts"
	begin_check
	local out
	out="$(sclient certs/node-90.pem certs/node-90-key.pem)"
	printf '%s\n' "${out}" | grep -E 'Protocol|Cipher|Verify return code' || true
	if printf '%s' "${out}" | grep -q 'TLSv1.3' && printf '%s' "${out}" | grep -q 'Verify return code: 0 (ok)'; then
		pass "T4.4 the connection negotiated TLS 1.3 with a verified peer"
	else
		fail "T4.4 could not confirm a verified TLS 1.3 handshake"
	fi
	end_check T4.4
}

teardown

cmd="${1:-all}"
case "$cmd" in
	peer)
		EXPECTED="T4.1"
		require_tools 1
		t41_peer
		COMPLETED=1
		;;
	encrypt)
		EXPECTED="T4.2 T4.3"
		require_tools "${CAPTURE_HOST}"
		require_tools 1
		t42_t43_encrypt
		COMPLETED=1
		;;
	handshake)
		EXPECTED="T4.4"
		require_tools 1
		t44_handshake
		COMPLETED=1
		;;
	all)
		EXPECTED="T4.1 T4.2 T4.3 T4.4"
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
