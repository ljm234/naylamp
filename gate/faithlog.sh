#!/usr/bin/env bash
# faithlog.sh: checks on the three hosts that the committed log of each replica
# is a faithful record of a known workload, and that the checker catches a log
# that is not.
#
# Faithful means three things: no id appears that was never written, every id
# that was acknowledged is there, and replaying the committed commands in order
# gives the set of vectors the workload built. It does not mean that each
# operation is there once. An entry does not hold the id of the request, so a
# client that sends an operation again leaves a duplicate, and the replay
# absorbs it (see CommittedCommands in engine/naylamp/node.go).
#
# The log is a binary format, so the reader is `naylampd verify-log`. It opens a
# copy of a stopped replica as a restart would, reads the committed commands,
# compares them with a manifest, and exits 0 when the copy is faithful and 1
# when it is not. The manifest is made here from the client operations that
# exited 0, and never from the log.
#
#   green     the log of each of the three replicas is faithful to the manifest
#             (FL.green)
#   red       four changes are made to copies. An id nobody wrote, a missing
#             acknowledged id and a byte changed in a segment that is not the
#             last one must exit 1. A duplicate that changes nothing must exit
#             0 (FL.red)
#   negative  a new copy that was not touched is still faithful after that
#             (FL.negative)
#
# verify-log and the injector open the storage for writing, and opening it cuts
# a torn tail, so both work on copies. The checksums of the three originals are
# compared before and after.
#
# A byte changed in the last segment looks like a write that was cut short, and
# is dropped as a tail. So the injector rebuilds the log in segments of one
# entry and changes a byte in one that is not the last, where the replay reports
# ErrCorruptLog.
#
# There is one shard, so nothing here shows that an id is kept in the shard it
# belongs to.
#
# It needs the hosts as deploy.sh leaves them. The manifest has to be all that
# the log holds, and an id of an earlier run would read as one that nobody wrote,
# so this removes the data and the logs of the three hosts and starts the cluster
# itself. Then it writes the workload, stops the cluster to take the copies, and
# leaves it stopped.
set -euo pipefail
export LC_ALL=C

GATE_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=common.sh
source "${GATE_DIR}/common.sh"

ELECT_TIMEOUT_S=15   # poll budget for a leader to appear
WRITE_DEADLINE=20s   # the client's own budget for one committed write
PHANTOM_ID=900001    # an id far outside the workload, for the phantom defect
DIM=3                # the workload's vector dimension

# The manifest is made here from the client operations that exited 0, and sent
# to each host, where verify-log reads it.
MANIFEST_LOCAL="${OUT_DIR}/faithlog-manifest.txt"
MANIFEST_REMOTE="gate-faithlog-manifest.txt"

# The registry of verdicts, as in tls.sh.
VERDICTS=" "
EXPECTED=""
COMPLETED=0
CHECK_FAILED=0

note() { echo "gate: $*"; }
pass() { echo "gate: PASS $*"; }
stop() { echo "gate: STOP $*" >&2; exit 1; }
fail() { echo "gate: FAIL $*" >&2; CHECK_FAILED=1; }
record_verdict() { VERDICTS="${VERDICTS}$1=$2 "; }
verdict_of() {
	case "${VERDICTS}" in
		*" $1=fail "*) printf fail ;;
		*" $1=pass "*) printf pass ;;
		*) printf none ;;
	esac
}
begin_check() { CHECK_FAILED=0; }
end_check() {
	if [ "${CHECK_FAILED}" -eq 0 ]; then
		record_verdict "$1" pass
	else
		record_verdict "$1" fail
	fi
}

# emit_final_verdict prints one line per expected check and returns 0 only when
# the run completed and every expected check passed.
emit_final_verdict() {
	local id v bad=""
	for id in ${EXPECTED}; do
		v="$(verdict_of "${id}")"
		printf 'gate: verdict %s = %s\n' "${id}" "${v}" >&2
		if [ "${v}" != pass ]; then bad="${bad} ${id}"; fi
	done
	if [ "${COMPLETED}" -ne 1 ]; then
		echo "gate: NOT A SUCCESS; the run did not reach a clean completion" >&2
		return 1
	fi
	if [ -n "${bad}" ]; then
		echo "gate: NOT A SUCCESS; checks without a passing verdict:${bad}" >&2
		return 1
	fi
	echo "gate: SUCCESS; every expected check passed" >&2
	return 0
}

# cleanup runs on every exit path. It checks that the originals did not change,
# removes the copies from the hosts, prints the verdicts, and makes the exit
# status non-zero when the run did not pass whole.
cleanup() {
	local rc=$?
	trap '' INT TERM   # a second signal would leave the hosts half cleaned
	set +e
	guard_originals
	remove_scratch
	if ! emit_final_verdict; then
		[ "${rc}" -eq 0 ] && rc=1
	fi
	say_end
	exit "${rc}"
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

# leader_role prints a node's last role line, empty if none yet. It returns 2
# when the host could not be read, which is not the same as having no role line:
# the read goes through read_on so a cut stream cannot pass for a whole answer.
leader_role() {
	local out
	out="$(read_on "$1" "0 1" 'grep -E "role=" naylamp/logs/node.log 2>/dev/null | tail -1')" || return 2
	printf '%s' "${out}"
}

# find_leader gives one of three answers. 0: it prints the id of the node whose
# last role line says leader. 1: every host was read and none says it. 2: none
# says it, and at least one host could not be read.
find_leader() {
	local n rl unread=0
	for n in "${NODE_IDS[@]}"; do
		# leader_role returns 2 for a host that cannot be read, which is not the
		# same as a follower.
		if ! rl="$(leader_role "$n")"; then
			echo "gate: find_leader: node ${n} could not be read and is skipped" >&2
			unread=1
			continue
		fi
		case "${rl}" in *role=leader*) printf '%s' "$n"; return 0 ;; esac
	done
	# "There is no leader" and "one of the three could not be read" are
	# different answers, and the caller has to know which one it got.
	if [ "${unread}" -eq 1 ]; then
		return 2
	fi
	return 1
}

# wait_for_leader polls until some node reports leader, within the elect budget.
wait_for_leader() {
	local t=0
	while [ "${t}" -lt "${ELECT_TIMEOUT_S}" ]; do
		[ -n "$(find_leader || true)" ] && return 0
		sleep 1; t=$((t + 1))
	done
	return 1
}

# peers_of prints the id=addr list of the two peers of a node, as it was started
# with. verify-log reads only the ids.
peers_of() {
	local n="$1" peers="" j
	for j in "${NODE_IDS[@]}"; do
		if [ "$j" != "$n" ]; then
			[ -n "$peers" ] && peers="${peers},"
			peers="${peers}${j}=${PRIV[$j]}:${NODE_PORT}"
		fi
	done
	printf '%s' "${peers}"
}

# client_op runs one client operation on host 1 and adds exit=<code> to its
# output. The client exits 0 only on StatusOK.
client_op() {
	local group="1=${PRIV[1]}:${NODE_PORT},2=${PRIV[2]}:${NODE_PORT},3=${PRIV[3]}:${NODE_PORT}"
	run_on 1 "cd naylamp && NAYLAMP_TLS_CERT=certs/node-${CLIENT_ID}.pem NAYLAMP_TLS_KEY=certs/node-${CLIENT_ID}-key.pem NAYLAMP_TLS_CA=certs/ca.pem ./bin/naylampd client -listen ${PRIV[1]}:${CLIENT_PORT} -group '${group}' $* ; echo exit=\$?" 2>&1
}
committed() { printf '%s' "$1" | grep -q 'exit=0$'; }

# manifest_put and manifest_del run a client operation and add it to the
# manifest only if it was acknowledged.
manifest_put() {
	local id="$1" vec="$2" out
	out="$(client_op -op put -id "${id}" -vec "${vec}" -deadline "${WRITE_DEADLINE}")"
	printf '%s\n' "${out}"
	committed "${out}" || return 1
	echo "put ${id} ${vec}" >> "${MANIFEST_LOCAL}"
	return 0
}
manifest_del() {
	local id="$1" out
	out="$(client_op -op del -id "${id}" -deadline "${WRITE_DEADLINE}")"
	printf '%s\n' "${out}"
	committed "${out}" || return 1
	echo "del ${id}" >> "${MANIFEST_LOCAL}"
	return 0
}

# data_checksum prints a checksum of the data folder of a host, to compare it
# before and after.
data_checksum() {
	run_on "$1" 'cd naylamp && find data -type f -exec sha256sum {} \; 2>/dev/null | sort | sha256sum | cut -d" " -f1' 2>/dev/null || true
}

# verify_copy runs verify-log on a host over a copy, and its output ends in
# exit=<code>. It needs no TLS material.
verify_copy() {
	local n="$1" dir="$2"
	run_on "$n" "cd naylamp && ./bin/naylampd verify-log -dir '${dir}' -id ${n} -peers '$(peers_of "$n")' -dim ${DIM} -manifest '${MANIFEST_REMOTE}' ; echo exit=\$?" 2>&1
}
faithful() { printf '%s' "$1" | grep -q 'exit=0$'; }
notfaithful() { printf '%s' "$1" | grep -q 'exit=1$'; }

# ORIG_CK holds the checksum of the data of each host, taken after the stop.
declare -a ORIG_CK

# guard_originals takes the checksums of the originals again and fails the
# run if one changed. It runs from the exit trap, so it also covers a run
# that ends early.
#
# checked is a count and not a flag, because the verdict is about the three
# hosts. With no checksum taken there is nothing to compare, and FL.guard stays
# without a verdict. With some of them it fails. Only the three give a pass.
guard_originals() {
	local n now changed=0 checked=0 want="${#NODE_IDS[@]}"
	for n in "${NODE_IDS[@]}"; do
		[ -n "${ORIG_CK[$n]:-}" ] || continue
		checked=$((checked + 1))
		now="$(data_checksum "$n")"
		if [ "${now}" != "${ORIG_CK[$n]}" ]; then
			echo "gate: FAIL guard: node ${n} original data changed during the run (before=${ORIG_CK[$n]} after=${now}); a tool touched the original, not a copy" >&2
			changed=1
		fi
	done
	[ "${checked}" -eq 0 ] && return 0
	if [ "${checked}" -ne "${want}" ]; then
		record_verdict FL.guard fail
		echo "gate: FAIL guard: only ${checked} of ${want} original data directories had a checksum captured, so it is not known whether the others are untouched" >&2
	elif [ "${changed}" -eq 0 ]; then
		record_verdict FL.guard pass
		echo "gate: guard: all ${want} original data directories are byte-identical before and after, one by one; every tool touched only copies" >&2
	else
		record_verdict FL.guard fail
	fi
}

# remove_scratch removes the copies from the hosts and leaves the originals.
remove_scratch() {
	local n
	for n in "${NODE_IDS[@]}"; do
		run_on "$n" "cd naylamp && rm -rf data.verify data.negative data.red.src data.red.phantom data.red.missing data.red.corrupt data.red.dup '${MANIFEST_REMOTE}'" >/dev/null 2>&1 || true
	done
}

# ---- precondition -----------------------------------------------------------

precondition() {
	note "FL.pre: an empty cluster of three, a known workload of put, del and put-then-del written and acked, the manifest built from the exit-0 operations"
	begin_check
	local n
	"${GATE_DIR}/cluster.sh" stop >/dev/null 2>&1 || true
	for n in "${NODE_IDS[@]}"; do
		run_on "$n" 'cd naylamp && rm -rf data logs && mkdir -p data logs' \
			|| stop "FL.pre: the data of node ${n} could not be removed, and the log would hold ids of an earlier run"
	done
	"${GATE_DIR}/cluster.sh" start || stop "FL.pre: a node did not start; its logs/node.log says why"
	wait_for_leader || stop "FL.pre: no leader within ${ELECT_TIMEOUT_S}s; the logs/node.log of each host says which node it cannot reach"
	note "FL.pre: leader is node $(find_leader)"
	: > "${MANIFEST_LOCAL}"
	# A small workload for every verdict: two ids that stay, one that is written
	# and deleted, and a last write. Each operation ends before the next one
	# starts, so every committed copy of the last write is at the end of the log,
	# and dropping them is what makes id 5 missing.
	manifest_put 1 1,0,0 || fail "FL.pre: put id=1 did not commit"
	manifest_put 2 0,1,0 || fail "FL.pre: put id=2 did not commit"
	manifest_put 3 0,0,1 || fail "FL.pre: put id=3 did not commit"
	manifest_del 2       || fail "FL.pre: del id=2 did not commit"
	manifest_put 5 1,1,1 || fail "FL.pre: put id=5 did not commit"
	note "FL.pre: manifest is"
	cat "${MANIFEST_LOCAL}"
	if [ "${CHECK_FAILED}" -eq 0 ]; then
		pass "FL.pre: the workload committed and the manifest holds ids 1,2,3 written, 2 deleted, 5 written"
	fi
	end_check FL.pre
}

# ---- stop and copy ----------------------------------------------------------

stop_and_copy() {
	note "stopping the cluster for a cold copy; a stopped node has no torn tail, so the copy is integral"
	"${GATE_DIR}/cluster.sh" stop || true
	local n
	for n in "${NODE_IDS[@]}"; do
		ORIG_CK[$n]="$(data_checksum "$n")"
		note "node ${n} original data checksum ${ORIG_CK[$n]}"
		copy_to "$n" "${MANIFEST_LOCAL}" "naylamp/${MANIFEST_REMOTE}"
	done
}

# ---- green ------------------------------------------------------------------

green() {
	note "FL.green: a cold copy of each of the three replicas verifies faithful against the workload manifest"
	begin_check
	local n out
	for n in "${NODE_IDS[@]}"; do
		run_on "$n" 'cd naylamp && rm -rf data.verify && cp -r data data.verify'
		out="$(verify_copy "$n" data.verify)"
		printf '%s\n' "${out}"
		if faithful "${out}"; then
			pass "FL.green: node ${n} committed log is faithful (exit=0)"
		else
			fail "FL.green: node ${n} committed log did not verify faithful"
		fi
	done
	end_check FL.green
}

# ---- red --------------------------------------------------------------------

red() {
	note "FL.red: four changes made to copies on node 1. Three are defects and have to be found; the fourth is a write that was repeated, which is allowed"
	begin_check
	# One copy feeds the injector and each change goes to a folder of its own,
	# so the injector never writes to what it reads.
	run_on 1 'cd naylamp && rm -rf data.red.src data.red.phantom data.red.missing data.red.corrupt data.red.dup && cp -r data data.red.src'

	local out
	# phantom: an id that the workload never wrote.
	run_on 1 "cd naylamp && ./bin/naylamp faultlog -mode phantom -src data.red.src -out data.red.phantom -phantom-id ${PHANTOM_ID}" 2>&1 || fail "FL.red: phantom injection failed"
	out="$(verify_copy 1 data.red.phantom)"
	printf '%s\n' "${out}"
	if notfaithful "${out}"; then pass "FL.red: the phantom id was caught (exit=1)"; else fail "FL.red: an id that nobody wrote was not caught"; fi

	# missing: an acknowledged id that is not there.
	run_on 1 'cd naylamp && ./bin/naylamp faultlog -mode missing -src data.red.src -out data.red.missing' 2>&1 || fail "FL.red: missing injection failed"
	out="$(verify_copy 1 data.red.missing)"
	printf '%s\n' "${out}"
	if notfaithful "${out}"; then pass "FL.red: the dropped acked id was caught (exit=1)"; else fail "FL.red: a missing id that was acknowledged was not caught"; fi

	# corrupt: a byte changed in a segment that is not the last one.
	run_on 1 'cd naylamp && ./bin/naylamp faultlog -mode corrupt -src data.red.src -out data.red.corrupt' 2>&1 || fail "FL.red: corrupt injection failed"
	out="$(verify_copy 1 data.red.corrupt)"
	printf '%s\n' "${out}"
	if notfaithful "${out}"; then pass "FL.red: the corrupt non-final segment was caught at open (exit=1)"; else fail "FL.red: a corrupt log segment was not caught"; fi

	# dup: a duplicate that changes nothing has to be accepted.
	run_on 1 'cd naylamp && ./bin/naylamp faultlog -mode dup -src data.red.src -out data.red.dup' 2>&1 || fail "FL.red: dup injection failed"
	out="$(verify_copy 1 data.red.dup)"
	printf '%s\n' "${out}"
	if faithful "${out}"; then pass "FL.red: the repeated write is still faithful (exit=0)"; else fail "FL.red: a repeated write was reported as a defect, and a client may repeat one"; fi
	end_check FL.red
}

# ---- negative control -------------------------------------------------------

negative() {
	note "FL.negative: a fresh untouched copy of node 1 still verifies faithful, so what failed above were the changes"
	begin_check
	run_on 1 'cd naylamp && rm -rf data.negative && cp -r data data.negative'
	local out
	out="$(verify_copy 1 data.negative)"
	printf '%s\n' "${out}"
	if faithful "${out}"; then
		pass "FL.negative: the untouched copy is still faithful (exit=0)"
	else
		fail "FL.negative: an untouched copy did not verify faithful, so the failures above say nothing"
	fi
	end_check FL.negative
}

# ---- main -------------------------------------------------------------------

EXPECTED="FL.pre FL.green FL.red FL.negative FL.guard"
say_run faithlog.sh
precondition
stop_and_copy
green
red
negative
COMPLETED=1
