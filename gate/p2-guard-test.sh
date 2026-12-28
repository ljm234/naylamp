#!/usr/bin/env bash
# p2-guard-test.sh: the red arm of the rehearsal of gate/p2.sh.
#
# It runs guards of that script from both sides: a control that must stay green,
# and for each guard a mutation that must turn it red. Some guards have no row,
# and the total printed at the end says how many rows ran.
#
# Each row also says what the run does after the check. A failed check that
# stops the run is not the same as one that lets it go on, and the verdict alone
# does not tell them apart. Where going on is right, the row says why.
#
# The mutations never touch the source. Each row copies gate/p2.sh to a
# temporary folder, edits the copy and runs it. The rows do use this working
# tree: each one builds gate/out/p2-naylampd and makes an artifact under
# gate/out, which it removes when it ends, and gate/build.sh may renew the
# certificates of gate/out/certs. No row changes a file that git tracks.
#
# Every row runs a shorter workload, the control included, so a mutant differs
# from the control in the mutation and in nothing else. The whole rehearsal
# writes 30 puts and 3 deletes. Here it writes 3 and 1, enough for each guard to
# have something to find.
#
# Not every row runs the script. Some are refused before anything is made, and
# some only look at what is left behind. The end counts each kind, and counts one
# more failure when the kinds do not add up to the rows that ran.
set -euo pipefail
export LC_ALL=C

# The first line names the bench, which tells a saved run from a
# text that quotes its rows.
echo "BENCH: p2-guard-test"

GATE_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
P2="${GATE_DIR}/p2.sh"
REPO_DIR="$(cd "${GATE_DIR}/.." && pwd)"
[ -f "${P2}" ] || { echo "guard: cannot find ${P2}" >&2; exit 2; }

RUN_ID="$(date -u '+%Y%m%dT%H%M%SZ')-$$"
case "${RUN_ID}" in
	[0-9]*Z-[0-9]*) ;;
	*) echo "guard: refusing to run: the run id ${RUN_ID} does not have the form of the folders this script removes" >&2; exit 2 ;;
esac

# P2.hygiene looks in gate/out for artifacts of real machines with no seal, so
# one of them there turns every row of this bench red, the control too. The
# bench refuses to start and names what is in the way. It exits with 2, which
# means that the check could not be made.
if [ -d "${REPO_DIR}/gate/out" ]; then
	in_the_way=""
	for d in "${REPO_DIR}"/gate/out/p2-[0-9]*Z-[0-9]*; do
		[ -d "${d}" ] || continue
		[ -e "${d}/SEALED" ] && continue
		[ -n "$(find "${d}" -mindepth 1 -maxdepth 1 ! -name RUNNING 2>/dev/null)" ] || continue
		in_the_way="${in_the_way} $(basename "${d}")"
	done
	if [ -n "${in_the_way}" ]; then
		echo "guard: refusing to run: gate/out holds artifacts of real machines with no SEALED file:${in_the_way}" >&2
		echo "guard: P2.hygiene would find them and every row would fail, the control too." >&2
		echo "guard: seal them, remove them, or wait for the run that is making them." >&2
		exit 2
	fi
fi
SCRATCH="${TMPDIR:-/tmp}/naylamp-p2-guard-${RUN_ID}"

# ---- one bench at a time ----
#
# This script opens no port, so two copies of it start without complaint. Their
# rows do open ports: each one runs a copy of gate/p2.sh, which refuses with
# status 2 when a port is taken. The clash would be found there, one row at a
# time, at the cost of a rehearsal each, and it would read as a defect of the
# gate. So it is refused here.
#
# The lock is the one that the system keeps on an open file. It goes away with
# the process that has it, however that process ends, so there is no old lock to
# judge and no moment in which two copies both go on. bash cannot take it by
# itself and macOS has no command for it, so python3 takes it on descriptor 9,
# which this shell keeps open. The file holds the pid, for the message.
#
# A bench that ends removes the file. A second one may have opened it just
# before, and would then lock a file that has no name any more, while a third
# makes a new file and locks that. So whoever takes the lock looks whether the
# name still leads to its file, and begins again when it does not.
LOCK="${TMPDIR:-/tmp}/naylamp-p2-bench.lock"

# take_lock: 0 when this bench has the lock, 4 when another one has it, and 3
# when the file has lost its name.
take_lock() {
	/usr/bin/python3 - "${LOCK}" <<'PY'
import fcntl, os, sys
try:
    fcntl.flock(9, fcntl.LOCK_EX | fcntl.LOCK_NB)
except BlockingIOError:
    sys.exit(4)
try:
    by_name = os.stat(sys.argv[1])
except FileNotFoundError:
    sys.exit(3)
opened = os.fstat(9)
sys.exit(0 if (by_name.st_dev, by_name.st_ino) == (opened.st_dev, opened.st_ino) else 3)
PY
}
while :; do
	exec 9>>"${LOCK}"
	rc_lock=0
	take_lock || rc_lock=$?
	[ "${rc_lock}" -eq 3 ] || break
done
if [ "${rc_lock}" -eq 4 ]; then
	OTHER="$(sed -n 's/^pid: //p' "${LOCK}" 2>/dev/null || true)"
	echo "guard: refusing to run: another bench is already running, pid ${OTHER:-not known}" >&2
	echo "guard: the rows of two benches would use the same ports. Wait for it, or stop it by its pid." >&2
	exit 2
elif [ "${rc_lock}" -ne 0 ]; then
	echo "guard: the lock ${LOCK} could not be taken" >&2
	exit 2
fi
printf 'pid: %s\nrun: %s\nstarted: %s\n' "$$" "${RUN_ID}" "$(date -u '+%Y-%m-%dT%H:%M:%SZ')" > "${LOCK}"
release_lock() {
	rm -f -- "${LOCK}"
	exec 9>&-
}

mkdir -p "${SCRATCH}"

# In bash 3.2 a script that stops under set -e or set -u exits through an EXIT
# trap with status 0. WHOLE says whether the run reached its total.
WHOLE=0
leave() {
	if [ "${WHOLE}" -ne 1 ]; then
		echo "test: stopped before its total, so the rows above are not a result" >&2
		release_lock
		exit 1
	fi
	release_lock
}
trap leave EXIT

ROWS=0
RED_ROWS=0
WRONG=0
# Each row leaves a line in ROW_LOG, and the totals are counted from it.
# ROWS and WRONG are counted apart, by hand. A row that forgets one of
# the two shows at the end.
ROW_LOG="${SCRATCH}/bench-rows"
: > "${ROW_LOG}"
log_row() { printf '%s\n' "$1" >> "${ROW_LOG}"; }
# One counter for each kind of row.
NOT_STARTED=0
STILL_ALIVE=0
ABORTED=0
SURVIVORS=0
# CAPPED is apart from SURVIVORS: one asks whether too much is left on disk, and
# the other whether something is still running.
CAPPED=0

# shorten_workload shortens the loop in a copy, so that a row takes seconds and
# not a minute. The control is shortened too.
shorten_workload() {
	/usr/bin/python3 - "$1" <<'PY'
import sys
p = sys.argv[1]
s = open(p, encoding='utf-8').read()
a = 'for i in $(seq 1 30); do'
b = 'for i in $(seq 1 3); do'
assert s.count(a) == 1, 'the loop of the workload is not where this test looks for it'
s = s.replace(a, b)
a2 = 'for i in 3 11 19; do'
b2 = 'for i in 2; do'
assert s.count(a2) == 1, 'the loop of the deletes is not where this test looks for it'
s = s.replace(a2, b2)
open(p, 'w', encoding='utf-8').write(s)
PY
}

# prepare copies gate/p2.sh, shortens it and applies the mutation of the
# row. The mutation is an exact replacement of text, never a pattern
# that could match twice.
prepare() {
	local name="$1" copy="${SCRATCH}/$1.sh"
	cp "${P2}" "${copy}"
	# gate/p2.sh loads these five from its own folder.
	cp "${P2%/*}/cert-margin.sh" "${P2%/*}/p2-common.sh" "${P2%/*}/verdicts.sh" "${P2%/*}/seal.sh" "${P2%/*}/power-cut.sh" "${SCRATCH}/"
	shorten_workload "${copy}"
	if [ -n "${2:-}" ]; then
		if ! /usr/bin/python3 - "${copy}" "$2" "$3" <<'PY'
import sys
p, old, new = sys.argv[1], sys.argv[2], sys.argv[3]
s = open(p, encoding='utf-8').read()
n = s.count(old)
assert n == 1, 'the text of the mutation is there %d times and not once: %r' % (n, old[:60])
open(p, 'w', encoding='utf-8').write(s.replace(old, new))
PY
		then
			echo "guard: the mutation of ${name} could not be applied, so the bench stops" >&2
			exit 3
		fi
	fi
	chmod +x "${copy}"
	printf '%s' "${copy}"
}

# live_nodes: how many of the nodes that a rehearsal starts are running, the
# ones of the tree and the ones of the mutant. It goes by the folder of their
# program, at the start of the command line. So it counts neither the nodes of
# another test that runs at the same time, nor a process that only mentions
# them, such as the shell that is looking.
live_nodes() {
	ps -ww -Ao args= | FROM_TREE="${REPO_DIR}/gate/out/" FROM_MUTANT="${TMPDIR:-/tmp}/naylamp-p2-mut-" awk '
		(index($0, ENVIRON["FROM_TREE"]) == 1 || index($0, ENVIRON["FROM_MUTANT"]) == 1) && / node -id / { n++ }
		END { print n + 0 }'
}

# no_survivors asks what the verdict cannot say: whether something the
# script started is still running after it ended. A run can end with the right
# red verdict and leave three nodes listening.
no_survivors() {
	local label="$1" what="$2" n
	ROWS=$((ROWS + 1))
	SURVIVORS=$((SURVIVORS + 1))
	sleep 1
	n="$(live_nodes)" || n="an unknown number of"
	if [ "${n}" = 0 ]; then
		log_row OK
		printf '%-26s %s\n' "${label}-no-survivors" "no node is left running ${what}   OK"
	else
		log_row FAILING
		printf '%-26s %s\n' "${label}-no-survivors" "FAILING: ${n} nodes are still running ${what}"
		WRONG=$((WRONG + 1))
	fi
}

# cap_of_rehearsals counts the rehearsal artifacts left under gate/out once
# every row has run. gate/p2-parts-test.sh tests the same limit on a gate/out of
# its own and calls the cleaning by hand. Here it is reached as in a real run,
# from the exit trap of gate/p2.sh, so this row fails if that call goes away.
#
# The limit is read from the script, so that there is no second copy of the
# number.
cap_of_rehearsals() {
	local cap left
	ROWS=$((ROWS + 1))
	CAPPED=$((CAPPED + 1))
	local _l
	cap=""
	exec 3<"${P2}"
	while _l=""; IFS= read -r -u 3 _l || [ -n "${_l}" ]; do
		case "${_l}" in
			KEEP_REHEARSALS=*[!0123456789]*) ;;
			KEEP_REHEARSALS=*) cap="${_l#KEEP_REHEARSALS=}"; break ;;
		esac
	done
	exec 3<&-
	if [ -z "${cap}" ]; then
		log_row FAILING
		printf '%-26s %s\n' "rehearsals-kept" "FAILING: KEEP_REHEARSALS cannot be read from ${P2}"
		WRONG=$((WRONG + 1))
		return
	fi
	left="$(find "${REPO_DIR}/gate/out/" -maxdepth 1 -name 'p2-local-[0-9]*Z-[0-9]*' | wc -l | tr -d ' ')"
	if [ "${left}" -le "${cap}" ]; then
		log_row OK
		printf '%-26s %s\n' "rehearsals-kept" "after $((STILL_ALIVE + ABORTED)) rehearsals ${left} artifacts are left, of ${cap} at most   OK"
	else
		log_row FAILING
		printf '%-26s %s\n' "rehearsals-kept" "FAILING: ${left} artifacts are left and the limit of gate/p2.sh is ${cap}"
		WRONG=$((WRONG + 1))
	fi
}

# row runs one row and scores it. want is pass or fail, and flow is what the
# run has to do after the check: stop or carry.
row() {
	local name="$1" want="$2" flow="$3" verdict="$4" copy="$5" want_rc="$6" sub="${7:-all}"
	local output rc v reached_end closing
	ROWS=$((ROWS + 1))
	set +e
	# Without descriptor 9, so that a node which outlives its row does not keep the
	# lock of this bench.
	output="$(NAYLAMP_P2_LOCAL=1 NAYLAMP_P2_REPO="${REPO_DIR}" "${copy}" "${sub}" 2>&1 9>&-)"
	rc=$?
	set -e
	printf '%s\n' "${output}" > "${SCRATCH}/${name}.log"

	v="$(printf '%s' "${output}" | grep -o "verdict ${verdict} = [a-z]*" | tail -1 | awk '{print $4}')"
	[ -z "${v}" ] && v="(no verdict)"
	# Whether the run reached its own end or was cut short. The script says it
	# in its output, also when it prints the verdicts from its exit trap.
	if [[ ${output} == *'the run stopped before its verdicts'* ]]; then
		reached_end=abort
	else
		reached_end=carry
	fi
	# A row whose verdict is red must never end with the line of success.
	if [[ ${output} == *'all rehearsal checks passed'* ]]; then closing=green; else closing=red; fi

	local good=yes
	[ "${v}" = "${want}" ] || good=no
	[ "${reached_end}" = "${flow}" ] || good=no
	case "${want_rc}" in
		nonzero) [ "${rc}" -ne 0 ] || good=no ;;
		*) [ "${rc}" = "${want_rc}" ] || good=no ;;
	esac
	[ "${want}" = fail ] && [ "${closing}" = green ] && good=no
	if [ "${good}" = no ]; then log_row FAILING; WRONG=$((WRONG + 1)); else log_row OK; fi
	[ "${v}" = fail ] && RED_ROWS=$((RED_ROWS + 1))
	if [ "${reached_end}" = abort ]; then ABORTED=$((ABORTED + 1)); else STILL_ALIVE=$((STILL_ALIVE + 1)); fi

	printf '%-26s %-21s verdict %s/%s, run %s/%s, status %s/%s, last line %s   %s\n' \
		"${name}" "${verdict}" "${want}" "${v}" "${flow}" "${reached_end}" "${want_rc}" "${rc}" "${closing}" \
		"$([ "${good}" = yes ] && echo OK || echo FAILING)"

	remove_artifact "${output}"
}

# remove_artifact removes the artifact folder that the row has just made.
#
# The path is built from a variable, so it is checked before anything is
# deleted: the root has to hold a go.work, and the run id has to have
# the exact form of the ones gate/p2.sh gives. Otherwise nothing is
# removed, and the row says so.
remove_artifact() {
	local rid
	rid="$(printf '%s' "$1" | grep -o 'run id p2-local-[0-9]\{8\}T[0-9]\{6\}Z-[0-9]\{1,\}' | tail -1 | sed 's/^run id p2-local-//')"
	if [ -z "${rid}" ]; then
		return 0   # the row printed no run id, so there is nothing to remove
	fi
	case "${rid}" in
		[0-9]*Z-[0-9]*) ;;
		*) echo "guard: not removing ${rid}: it does not have the form of a run id" >&2; return 0 ;;
	esac
	if [ ! -f "${REPO_DIR}/go.work" ] || [ ! -d "${REPO_DIR}/gate/out" ]; then
		echo "guard: removing nothing: ${REPO_DIR} does not look like this repository" >&2
		return 0
	fi
	rm -rf -- "${REPO_DIR}/gate/out/p2-local-${rid}"
	rm -rf -- "${REPO_DIR}/gate/out/p2-local-fleet-${rid}"
}

echo "red arm of gate/p2.sh, run ${RUN_ID}"
echo "machine: $(sysctl -n hw.model 2>/dev/null || uname -m), $(uname -sr)"
echo "toolchain: $(go version)"
echo "load at the start: $(uptime | sed 's/.*load averages*: //')"
echo "work folder: ${SCRATCH}"
echo "every row writes 3 points and deletes 1, the control too"
echo "each pair is what was expected and what was found"
echo

# ---- rows that need no fleet, and so come first ----

echo "--- rows that start no node ---"

# F0: `p2.sh all` without the hosts of the fleet has to refuse. gate/common.sh
# does it and names the variable that is missing. No phase may run.
unset NAYLAMP_GATE_HOSTS NAYLAMP_GATE_PRIVATE NAYLAMP_GATE_KEY 2>/dev/null || true
set +e
output="$(env -u NAYLAMP_GATE_HOSTS -u NAYLAMP_GATE_PRIVATE -u NAYLAMP_GATE_KEY "${P2}" all 2>&1)"; rc=$?
set -e
ROWS=$((ROWS + 1))
if [ "${rc}" -eq 2 ] && [[ ${output} == *'NAYLAMP_GATE_HOSTS is required'* ]] && ! [[ ${output} == *'gate: verdict '* ]]; then
	log_row OK; echo "F0-no-hosts                without the hosts it exits 2 and runs no phase   OK"
	NOT_STARTED=$((NOT_STARTED + 1))
else
	log_row FAILING; echo "F0-no-hosts                FAILING: status ${rc}"; WRONG=$((WRONG + 1))
fi

# F0b, the other half: with the hosts given, the run on real machines does
# start. A script that always refused would pass F0. The addresses are of
# the range kept for documentation and NAYLAMP_RED_ARM is set, so no
# machine is reached. The row only looks at the path the script takes and
# at the name of its artifact.
ROWS=$((ROWS + 1))
false_key="${SCRATCH}/key"
: > "${false_key}"; chmod 600 "${false_key}"
set +e
output="$(NAYLAMP_RED_ARM=1 \
	NAYLAMP_GATE_HOSTS=192.0.2.1,192.0.2.2,192.0.2.3 \
	NAYLAMP_GATE_PRIVATE=198.51.100.1,198.51.100.2,198.51.100.3 \
	NAYLAMP_GATE_KEY="${false_key}" \
	NAYLAMP_P2_SOURCE_ONLY=1 bash -c "source '${P2}'; echo ON_HOSTS=\${ON_HOSTS}; basename \"\${OUT_LOCAL}\"" 2>&1)"; rc=$?
set -e
if [ "${rc}" -eq 0 ] && [[ ${output} == *'ON_HOSTS=1'* ]] && [[ ${output} == 'p2-'[0123456789]* || ${output} == *$'\n''p2-'[0123456789]* ]]; then
	log_row OK; echo "F0b-hosts-given            with the hosts it takes the path for them and names p2-<run id>   OK"
	NOT_STARTED=$((NOT_STARTED + 1))
else
	log_row FAILING; echo "F0b-hosts-given            FAILING: status ${rc} [$(printf '%s' "${output}" | tr '\n' '|' | cut -c1-90)]"; WRONG=$((WRONG + 1))
fi

set +e
output="$(NAYLAMP_P2_LOCAL=1 "${P2}" 2>&1)"; rc=$?
set -e
ROWS=$((ROWS + 1))
if [ "${rc}" -eq 2 ] && [[ ${output} == *'usage:'* ]] && ! [[ ${output} == *'gate: verdict '* ]]; then
	log_row OK; echo "F1-no-subcommand           it exits 2 and prints the usage   OK"
	NOT_STARTED=$((NOT_STARTED + 1))
else
	log_row FAILING; echo "F1-no-subcommand           FAILING: status ${rc}"; WRONG=$((WRONG + 1))
fi

# A subcommand that the usage does not list has to be refused in the same way
# and leave nothing behind, no folder under gate/out either.
before="$(ls -d "${REPO_DIR}"/gate/out/p2-local-* 2>/dev/null | wc -l | tr -d ' ' || true)"
set +e
output="$(NAYLAMP_P2_LOCAL=1 "${P2}" hygiene 2>&1)"; rc=$?
set -e
ROWS=$((ROWS + 1))
after="$(ls -d "${REPO_DIR}"/gate/out/p2-local-* 2>/dev/null | wc -l | tr -d ' ' || true)"
if [ "${rc}" -eq 2 ] && [ "${after}" = "${before}" ] && [[ ${output} == *'usage:'* ]] && ! [[ ${output} == *'gate: verdict '* ]]; then
	log_row OK; echo "F1b-unknown-subcommand     it exits 2, prints the usage and leaves nothing in gate/out   OK"
	NOT_STARTED=$((NOT_STARTED + 1))
else
	log_row FAILING; echo "F1b-unknown-subcommand     FAILING: status ${rc}, ${before} folders in gate/out before and ${after} after"; WRONG=$((WRONG + 1))
fi

copy="$(prepare run-id \
	'	[0-9]*Z-[0-9]*) ;;' \
	'	never-matches) ;;')"
set +e
output="$(NAYLAMP_P2_LOCAL=1 NAYLAMP_P2_REPO="${REPO_DIR}" "${copy}" all 2>&1)"; rc=$?
set -e
ROWS=$((ROWS + 1))
if [ "${rc}" -eq 2 ] && [[ ${output} == *'does not have the form of the folders this script removes'* ]] && ! [[ ${output} == *'gate: verdict '* ]]; then
	log_row OK; echo "F2-run-id                  a run id of another form: it exits 2 before it makes anything   OK"
	NOT_STARTED=$((NOT_STARTED + 1))
else
	log_row FAILING; echo "F2-run-id                  FAILING: status ${rc}"; WRONG=$((WRONG + 1))
fi

# F3: a node that outlives its run is counted. Two processes take the command
# lines of a node of each kind, with the paths that gate/p2.sh gives them, and a
# third one the line of a node of gate/p2-hosts-test.sh, which is not of a
# rehearsal.
ROWS=$((ROWS + 1))
paths="$(NAYLAMP_P2_LOCAL=1 NAYLAMP_P2_SOURCE_ONLY=1 bash -c 'source "$1"; printf "%s\n" "${BIN}" "${MUTANT}"' paths "${P2}")"
paths="${paths}
${TMPDIR:-/tmp}/naylamp-hosts.other/native/naylampd-mutant"
imitated=""
while IFS= read -r path; do
	# Without descriptor 9, or it would keep the lock of a bench that was killed.
	bash -c 'exec -a "$1 node -id 1" sleep 60' imitator "${path}" 9>&- &
	imitated="${imitated} $!"
done <<< "${paths}"
sleep 1
with_them="$(live_nodes)" || with_them="an unknown number"
# shellcheck disable=SC2086
kill ${imitated} 2>/dev/null || true
# shellcheck disable=SC2086
wait ${imitated} 2>/dev/null || true
without_them="$(live_nodes)" || without_them="an unknown number"
if [ "${with_them}" = 2 ] && [ "${without_them}" = 0 ]; then
	log_row OK; echo "F3-survivors-seen          a node of the tree and one of the mutant are counted, and one of another test is not   OK"
	NOT_STARTED=$((NOT_STARTED + 1))
else
	log_row FAILING; echo "F3-survivors-seen          FAILING: it counts ${with_them} with them and ${without_them} without them, and it has to count 2 and 0"; WRONG=$((WRONG + 1))
fi

echo
echo "--- rows that run a rehearsal ---"

copy="$(prepare control)"
row control pass carry P2.workload.acked "${copy}" 0

# The manifest stops getting the acknowledged writes. The oracle would be empty
# and every later check would pass with nothing to look at.
copy="$(prepare silent-manifest \
	'			echo "$*" >> "${MANIFEST}"' \
	'			: # mutation: the write is acknowledged and is not in the manifest')"
row silent-manifest fail carry P2.workload.acked "${copy}" 1

# An acknowledged id that does not come back: an id nobody wrote is added to
# the list of live ones.
copy="$(prepare id-that-is-lost \
	"	done < \"\${OUT_LOCAL}/live-ids.txt\"" \
	"	done < <(cat \"\${OUT_LOCAL}/live-ids.txt\"; echo 424242)")"
row id-that-is-lost fail carry P2.recover.acked "${copy}" 1

# The manifest names a write that the run never made. verify-log must not accept
# it.
copy="$(prepare phantom-in-the-manifest \
	'	local t0 t1 i n_ok=0 n_try=0' \
	'	local t0 t1 i n_ok=0 n_try=0
	trap "echo \"put 777777 1,0,0,0,0,0,0,0\" >> \"${MANIFEST}\"" RETURN')"
row phantom-in-the-manifest fail carry P2.recover.faithful "${copy}" 1

# Hygiene stops killing. The mutation takes out both passes, the plain kill and
# the `kill -9` that follows it: either one alone still stops the nodes, and the
# verdict would be pass.
copy="$(prepare hygiene-that-kills-nothing \
	'	for n in "${NODE_IDS[@]}"; do
		if node_alive "$n"; then
			kill "$(node_pid "$n")" 2>/dev/null || true
		fi
	done
	sleep 1
	for n in "${NODE_IDS[@]}"; do
		if node_alive "$n"; then
			kill -9 "$(node_pid "$n")" 2>/dev/null || true
		fi
	done' \
	'	: # mutation: nothing is killed')"
row hygiene-that-kills-nothing fail carry P2.hygiene "${copy}" 1

# The check for artifacts with no seal, which P2.hygiene makes on this machine. The
# mutation leaves the folder of another run without one while the check looks,
# and the check has to name it.
#
# The rehearsal itself never writes a seal. The rows about writing it are in
# gate/seal-test.sh and gate/p2-parts-test.sh.
#
# The run goes on after this verdict. An artifact with no seal is
# read at the end and sealed or removed by hand; to stop would lose
# the phases that are left.
copy="$(prepare artifact-without-seal \
	'	verdict_of_the_seal P2.hygiene
	# fail keeps the flag' \
	'	mkdir -p "${OUT_DIR}/p2-20200101T000000Z-1"
	echo "what another run wrote" > "${OUT_DIR}/p2-20200101T000000Z-1/run.txt"
	verdict_of_the_seal P2.hygiene
	rm -rf -- "${OUT_DIR}/p2-20200101T000000Z-1"
	# fail keeps the flag')"
row artifact-without-seal fail carry P2.hygiene "${copy}" 1

# One replica runs another binary. The mutation has a node run a copy with
# another name, and the check of identity has to see it.
copy="$(prepare another-binary \
	'	local dir="${FLEET}/node${n}"' \
	'	local dir="${FLEET}/node${n}"
	if [ "${n}" = 3 ]; then cp "${BIN}" "${OUT_LOCAL}/another-naylampd"; local BIN="${OUT_LOCAL}/another-naylampd"; fi')"
row another-binary fail carry P2.pre.identity "${copy}" 1

# Where the binary comes from. The mutation hides the tree from the check.
copy="$(prepare no-tree \
	'	head="$(cd "${REPO_DIR}" && git rev-parse HEAD 2>/dev/null || true)"' \
	'	head=""')"
row no-tree fail carry P2.provenance "${copy}" 1

# The one row where the run has to stop. The mutation calls a command that does
# not exist in the middle of a phase. The script has to say that it was cut
# short, still print its verdicts, and not exit with 0.
copy="$(prepare stop-in-the-middle \
	'	t0="$(now)"
	for i in $(seq 1 3); do' \
	'	t0="$(no-such-command)"
	for i in $(seq 1 3); do')"
row stop-in-the-middle none abort P2.workload.acked "${copy}" nonzero

# P2.build: the binary is not where the phase looks for it.
copy="$(prepare build-with-no-binary \
	'[ -x "${BIN}" ] || fail "P2.build:' \
	'[ -x "${BIN}.missing" ] || fail "P2.build:')"
row build-with-no-binary fail carry P2.build "${copy}" 1 build

# P2.pre.fleet: one replica cannot listen, because the address is not of this
# machine.
copy="$(prepare node-that-cannot-listen \
	'-listen "${HOSTADDR}:${NODE_PORTS[$n]}"' \
	'-listen "203.0.113.9:${NODE_PORTS[$n]}"')"
row node-that-cannot-listen fail carry P2.pre.fleet "${copy}" 1 pre

# P2.recover.boots: the replicas that were cut are not started again.
copy="$(prepare nodes-not-restarted \
	'	for n in 1 2; do
		launch_node "${n}"
	done' \
	'	for n in 1 2; do
		: # mutation: the replica is not started
	done')"
row nodes-not-restarted fail carry P2.recover.boots "${copy}" 1

# P2.recover.elects: the query that shows there is a leader is no longer valid.
copy="$(prepare query-that-is-not-valid \
	'	if wait_for_query 3; then' \
	'	if wait_for_query 0; then')"
row query-that-is-not-valid fail carry P2.recover.elects "${copy}" 1

# P2.recover.idem: the second reading is made on another replica, so the two
# digests do not have to match.
copy="$(prepare digest-of-another-copy \
	'h2="$("${BIN}" state-hash -id 1 -peers "$(peers_of 1)" -dir "${copy}"' \
	'h2="$("${BIN}" state-hash -id 2 -peers "$(peers_of 2)" -dir "${OUT_LOCAL}/cold-node2"')"
row digest-of-another-copy fail carry P2.recover.idem "${copy}" 1

# The rows of phase_red use the subcommand `red`, which runs that phase alone and
# takes some twenty seconds.
#
# P2.red.mutation: the mutant does not build.
copy="$(prepare mutant-that-does-not-build \
	'b = """	// red arm mutation: the AppendEntries barrier removed.' \
	'b = """	this is not Go')"
row mutant-that-does-not-build fail carry P2.red.mutation "${copy}" 1 red

# A mutation that changes nothing: it adds a comment and leaves the barrier
# where it was. The binary changes and the tests of the tree stay green, and
# P2.red.bites has to see it. Without that check the phase would certify a
# mutation that never arrived.
copy="$(prepare mutation-with-no-effect \
	'b = """	// red arm mutation: the AppendEntries barrier removed.
	s.lastIndex = entries[len(entries)-1].Index"""' \
	'b = """	// red arm mutation: this one deliberately does not remove anything.
	if err := s.active.Sync(); err != nil {
		return fmt.Errorf("raft: fsync entries: %w", err)
	}
	s.lastIndex = entries[len(entries)-1].Index"""')"
row mutation-with-no-effect fail carry P2.red.bites "${copy}" 1 red

# A mutant that does not form a cluster. Its data folder cannot be written, so
# the nodes stop as they start.
copy="$(prepare mutant-that-does-not-start \
	'-dir "${MUT_ROOT}/fleet/node${n}/data" -dim' \
	'-dir "/dev/null/cannot-write-here" -dim')"
row mutant-that-does-not-start fail carry P2.red.daemon "${copy}" 1 red

copy="$(prepare cut-that-misses-one \
	'	for n in 1 2; do
		kill -9 "${PID_BEFORE[$n]}" 2>/dev/null || true
	done' \
	'	for n in 2; do
		kill -9 "${PID_BEFORE[$n]}" 2>/dev/null || true
	done')"
row cut-that-misses-one fail carry P2.cut.fired "${copy}" 1
no_survivors F9 "after a cut that left a replica alive"

# A hygiene that does not kill leaves three nodes running, and only the cleaning
# at the exit can stop them. It needs their pids, which are kept outside the
# folder that hygiene removes. This row checks that it finds them.
no_survivors F8 "after every row"

# F10 runs the count of cap_of_rehearsals by itself, on a gate/out that holds
# nothing and on one that holds three artifacts. In a fresh clone the row of the
# limit counts no artifact at all, so it says little about the count.
#
# The count uses find and not a glob: find returns 0 when no name matches, and
# fails with a message when gate/out cannot be read. The slash at the end makes
# it follow a link, and fail when the link leads nowhere.
#
# The line is taken from the function with declare -f, so this row runs the same
# text and not a copy. It runs in a subshell with the options of the bench, and
# its status is read with errexit off, so a count that fails is a failed row and
# not the end of the bench.
#
# STEPS counts it apart: it is one step of another row and runs no rehearsal.
STEPS=0
ROWS=$((ROWS + 1))
STEPS=$((STEPS + 1))
count_dir="${SCRATCH}/F10-count"
mkdir -p "${count_dir}/empty/gate/out"
for i in 1 2 3; do
	mkdir -p "${count_dir}/three/gate/out/p2-local-20260101T00000${i}Z-${i}"
done
set +e
count_line="$(declare -f cap_of_rehearsals | sed -n 's/^[[:space:]]*\(left="\$(.*)"\);*$/\1/p')"
found="$(printf '%s\n' "${count_line}" | grep -c '^left=')"
# The two counts run only when exactly one such line was found.
got_empty=""; rc_empty=""; got_three=""; rc_three=""
if [ "${found}" = 1 ]; then
	got_empty="$(set -euo pipefail; REPO_DIR="${count_dir}/empty"; eval "${count_line}"; printf '%s' "${left}")"
	rc_empty=$?
	got_three="$(set -euo pipefail; REPO_DIR="${count_dir}/three"; eval "${count_line}"; printf '%s' "${left}")"
	rc_three=$?
fi
set -e
if [ "${found}" = 1 ] && [ "${rc_empty}" -eq 0 ] && [ "${got_empty}" = 0 ] && [ "${rc_three}" -eq 0 ] && [ "${got_three}" = 3 ]; then
	log_row OK
	printf '%-26s %s\n' "F10-count" "it counts 0 in an empty gate/out and 3 in one with three artifacts   OK"
elif [ "${found}" = 1 ]; then
	log_row FAILING
	printf '%-26s %s\n' "F10-count" "FAILING: empty: status ${rc_empty}, count [${got_empty}]; with three: status ${rc_three}, count [${got_three}]"
	WRONG=$((WRONG + 1))
else
	log_row FAILING
	printf '%-26s %s\n' "F10-count" "FAILING: the line that counts was found ${found} times and not once"
	WRONG=$((WRONG + 1))
fi
# Both folders go with the row. SCRATCH keeps the logs of the rows,
# and these are not logs.
rm -rf -- "${SCRATCH}/F10-count"
cap_of_rehearsals

echo
# The kinds of row are added up before the total is printed, so that the total
# already counts the failure if they do not match.
if [ "$((NOT_STARTED + STILL_ALIVE + ABORTED + SURVIVORS + CAPPED + STEPS))" -ne "${ROWS}" ]; then
	echo "guard: the kinds of row do not add up to the rows that ran" >&2
	log_row FAILING
	WRONG=$((WRONG + 1))
fi

# Both totals come from ROW_LOG and are compared with ROWS and WRONG.
n_rows=$(grep -c . "${ROW_LOG}" || true)
n_failing=$(grep -c '^FAILING$' "${ROW_LOG}" || true)
echo "RESULT: ${n_rows} rows, ${n_failing} failing"
# The run is complete once its total is printed. What fails after this line is a
# failure and not an interrupted run.
WHOLE=1
if [ "${n_rows}" -eq 0 ]; then
	echo "test: no row ran, so nothing was tested" >&2
	exit 1
fi
if [ "${n_rows}" -ne "${ROWS}" ]; then
	echo "test: the log has ${n_rows} rows and the counter ${ROWS}" >&2
	exit 1
fi
if [ "${n_failing}" -ne "${WRONG}" ]; then
	echo "test: the log has ${n_failing} failures and the counter ${WRONG}" >&2
	exit 1
fi
echo "red verdicts: ${RED_ROWS}"
echo "${NOT_STARTED} rows start no node, $((STILL_ALIVE + ABORTED)) run a rehearsal and ${ABORTED} of those is cut short,"
echo "${SURVIVORS} look for nodes left running, ${CAPPED} counts the artifacts that are kept and ${STEPS} runs that count by itself"
echo "the output of each row is in ${SCRATCH}"

# ---- old folders are removed ----
#
# The bench keeps its folder after every run, because the logs are all that is
# left of a failed row. The KEEP most recent ones stay and the rest go, each
# by the exact name this script gives them.
#
# Five cover a day of work. The logs of a failed row are read that day or the
# next.
KEEP=5
sweep_old_benches() {
	local base="${TMPDIR:-/tmp}" d n=0 removed=0
	# The list is ordered by date, the most recent first, and the first
	# KEEP are skipped. The folder of this run is the most recent,
	# so it is never removed.
	# shellcheck disable=SC2045  # these names are a word and a number
	for d in $(ls -dt "${base}"/naylamp-p2-guard-[0-9]* 2>/dev/null); do
		n=$((n + 1))
		[ "${n}" -le "${KEEP}" ] && continue
		case "${d}" in
			"${base}"/naylamp-p2-guard-[0-9]*)
				rm -rf -- "${d}" && removed=$((removed + 1))
				;;
			*)
				echo "guard: not removing ${d}: this script did not make it" >&2
				;;
		esac
	done
	printf '%s' "${removed}"
}
REMOVED="$(sweep_old_benches)"
LEFT="$(ls -d "${TMPDIR:-/tmp}"/naylamp-p2-guard-[0-9]* 2>/dev/null | wc -l | tr -d ' ')"
echo "work folders of old runs removed: ${REMOVED}; ${LEFT} are left, of ${KEEP} at most"

[ "${WRONG}" -eq 0 ] || exit 1
exit 0
