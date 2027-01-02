#!/usr/bin/env bash
# persist.sh: cuts the power of the three hosts while the single-node engine of
# engine/persist writes on each of them, and checks what it finds afterwards.
#
# No command starts that engine, so what runs on the hosts is the test binary of
# its package. TestPower_Write writes, deletes and makes checkpoints, and says
# every operation once it is acknowledged. TestPower_Check opens what is left.
# What was acknowledged is read on this machine, which does not lose power.
#
#   tests   the tests of the package pass on each host (PS.tests)
#   green   the three lose power at once while they write (PS.cut.green). Every
#           acknowledged operation is there (PS.acked), the state is the one that
#           those operations leave and no other (PS.exact), and opening it again
#           finds the same (PS.twice)
#   red     the same without the barrier of the log (PS.cut.red), where
#           acknowledged operations have to be gone (PS.red)
#   all     the three, with the hosts looked at first (PS.pre) and left as they
#           were (PS.hygiene). It is what runs without an argument
#
# The first three begin with PS.pre and end with PS.hygiene too. The hosts write
# apart from each other, each with operations of its own, so a run has three cuts
# in each arm. The operations of a host come from a seed. NAYLAMP_GATE_ROUND, a
# number from 1 on, gives other seeds in each round, and the seal has them.
#
# The restart takes the memory of a host and not the cache of its disk, as in
# p2.sh. So nothing here is said of a disk that loses what it had confirmed.
#
# It needs no cluster and nothing of deploy.sh. Everything goes in one folder of
# the home of each host, which is removed at the end. What the hosts say goes to
# gate/out/persist-<run id>, with a seal. As p2.sh, it needs sudo without a
# password and python3 on the hosts.
set -euo pipefail
export LC_ALL=C

GATE_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=common.sh
source "${GATE_DIR}/common.sh"
# shellcheck source=p2-common.sh
source "${GATE_DIR}/p2-common.sh"
# shellcheck source=verdicts.sh
source "${GATE_DIR}/verdicts.sh"
GATE=persist
# shellcheck source=seal.sh
source "${GATE_DIR}/seal.sh"
# shellcheck source=power-cut.sh
source "${GATE_DIR}/power-cut.sh"

REPO_DIR="$(cd "${GATE_DIR}/.." && pwd)"
RUN_ID="$(date -u '+%Y%m%dT%H%M%SZ')-$$"
REMOTE_DIR="naylamp-persist-${RUN_ID}"
OUT_LOCAL="${OUT_DIR}/persist-${RUN_ID}"
BIN="${OUT_DIR}/persist.test"
CANARY_REMOTE="${REMOTE_DIR}/canary.bin"

TESTS='^Test'     # which tests of the package PS.tests runs
# The ones that say that they are skipped: the two halves of the cut, and the
# one of a disk that loses its cache, which runs in CI.
NOT_HERE='TestPower_Write|TestPower_Check|TestDrive_EveryAcknowledgedOperationIsThere'
TESTS_TIMEOUT=60m
ACKS_MIN=300      # what each host has acknowledged when the power goes
ACKS_WAIT=180     # how long to wait for that, in seconds

ROUND="${NAYLAMP_GATE_ROUND:-1}"
case "${ROUND}" in
	''|0*|*[!0-9]*)
		echo "persist.sh: NAYLAMP_GATE_ROUND is not a number from 1 on: '${ROUND}'" >&2
		exit 2
		;;
esac
seed_of() { echo $(((ROUND - 1) * 3 + $1)); }

# What the seal says about the run.
STARTED_AT="$(date -u '+%Y-%m-%dT%H:%M:%SZ')"
SUBCOMMAND="${1:-all}"
PROV_HEAD=""
PROV_DIRTY=""
PROV_SHA=""
seal_facts() {
	echo "binary:      persist.test with sha256 ${PROV_SHA:-not known}"
	echo "seeds:       $(seed_of 1) $(seed_of 2) $(seed_of 3)"
}

HOSTS_IN_USE=0
# The ssh that run something on the hosts in the background.
SESSIONS=""

# leave runs on every way out. What runs on a host ends with its ssh, and what
# the run left on the hosts is removed also when it did not get to PS.hygiene.
leave() {
	local rc=$? n pid
	trap '' INT TERM   # a second signal would leave the hosts half cleaned
	set +e
	for pid in ${SESSIONS} ${CUT_PIDS}; do kill "${pid}" 2>/dev/null; done
	if [ "${HOSTS_IN_USE}" -eq 1 ]; then
		for n in "${NODE_IDS[@]}"; do remove_from "$n" >/dev/null 2>&1; done
	fi
	seal_artifact
	finish_seal
	remove_running
	if ! emit_final_verdict; then
		[ "${rc}" -eq 0 ] && rc=1
	fi
	say_end
	exit "${rc}"
}

# remove_from <n>: the folder of this run on that host. The prefix is written out
# and the run id is added, so an empty name could not leave the home as the path.
#
# A writer whose ssh has just been ended goes on until its next line, and it can
# still make a file while the folder is being removed. So the folder is removed
# again until it is gone.
remove_from() {
	local folder="naylamp-persist-${RUN_ID}"
	ask_on "$1" "for t in 1 2 3 4 5 6 7 8 9 10; do rm -rf -- ${folder}; [ ! -e ${folder} ] && break; sleep 1; done; [ ! -e ${folder} ]"
}

# on_the_three <name of the files> <command>: runs it on the three at the same
# time, with @ in the place of the number of the host. What each one says goes to
# a file, which ends in exit=<status>.
on_the_three() {
	local n
	declare -a running=()
	for n in "${NODE_IDS[@]}"; do
		start_on "$n" "cd ${REMOTE_DIR} && { exec 2>&1; ${2//@/${n}}; echo exit=\$?; }" > "${OUT_LOCAL}/$1-${n}.txt" 2>&1
		running[$n]="${STARTED}"
		SESSIONS="${running[*]}"
	done
	wait "${running[@]}" || true
	SESSIONS=""
}

# count_of <pattern> <file>: how many lines match.
count_of() { grep -cE -- "$1" "$2" || true; }

# acked_in <file>: the last operation that the writer said. A line that the cut
# left without its end is not read, because the number could be another one.
acked_in() {
	/usr/bin/python3 - "$1" <<'PY'
import re, sys
text = open(sys.argv[1], encoding='utf-8', errors='replace').read()
said = re.findall(r'^ack (\d+)$', text[:text.rfind('\n') + 1], re.M)
print(said[-1] if said else 0)
PY
}

# in_checkpoint <file>: whether the last checkpoint that began did not end.
in_checkpoint() { [ "$(count_of '^checkpoint begins' "$1")" -gt "$(count_of '^checkpoint ends' "$1")" ]; }

# number_in <file> <text before> <text after>: the number between the two texts,
# or nothing.
number_in() { sed -n "s/^.*$2 \\([0-9][0-9]*\\)$3.*\$/\\1/p" "$1" | head -n 1; }

# ---- before -----------------------------------------------------------------

pre() {
	note "PS.pre: the test binary of engine/persist, for linux/${HOSTS_ARCH}, on three hosts that allow the cut"
	begin_check
	mkdir -p "${OUT_LOCAL}"
	write_running
	PROV_HEAD="$(git -C "${REPO_DIR}" rev-parse HEAD)" || stop "PS.pre: the commit of this tree could not be read"
	PROV_DIRTY="$(git -C "${REPO_DIR}" status --porcelain | grep -c . || true)"
	[ "${PROV_DIRTY}" -eq 0 ] || stop "PS.pre: the tree has ${PROV_DIRTY} changes that are not committed, so the binary of this run would come from no commit"
	( cd "${REPO_DIR}/engine" && for_hosts go test -c -o "${BIN}" ./persist/ ) || stop "PS.pre: the test binary did not build"
	local n v there
	PROV_SHA="$(shasum -a 256 "${BIN}" | cut -d' ' -f1)"
	note "PS.pre: persist.test ${PROV_SHA}, of commit ${PROV_HEAD}"
	for n in "${NODE_IDS[@]}"; do
		v="$(sysrq_of "$n")" || stop "PS.pre: host ${n} does not answer"
		sysrq_allows_reboot "${v}" || stop "PS.pre: host ${n} has sysrq=[${v}], which does not allow the restart, so the cut would do nothing"
		ask_on "$n" 'sudo -n test -w /proc/sysrq-trigger' || stop "PS.pre: host ${n} asks for a password for sudo, or its /proc/sysrq-trigger cannot be written, so the cut would do nothing"
	done
	HOSTS_IN_USE=1
	for n in "${NODE_IDS[@]}"; do
		ask_on "$n" "mkdir -p ${REMOTE_DIR}/tmp" || stop "PS.pre: the folder of this run could not be made on host ${n}"
		copy_to "$n" "${BIN}" "${REMOTE_DIR}/persist.test" || stop "PS.pre: the test binary could not be copied to host ${n}"
		# It is synced here, while no database is being written, because the host
		# runs it again after the cut.
		there="$(read_on "$n" 0 "chmod +x ${REMOTE_DIR}/persist.test && sync && sha256sum ${REMOTE_DIR}/persist.test | cut -d' ' -f1")" || there=""
		if [ "${there}" = "${PROV_SHA}" ]; then
			pass "PS.pre: host ${n} has the same binary and allows the cut"
		else
			fail "PS.pre: the binary of host ${n} is [${there}] and not the one that was built"
		fi
	done
	end_check PS.pre
	[ "$(verdict_of PS.pre)" = pass ] || stop "PS.pre failed, and nothing else runs without it"
}

# ---- the tests of the package -----------------------------------------------

# tests runs all of them, on the disk of each host. Nothing but the ones of
# NOT_HERE may be skipped.
tests() {
	note "PS.tests: the tests of engine/persist, whole, on the three hosts at the same time"
	begin_check
	on_the_three tests "TMPDIR=\$PWD/tmp ./persist.test -test.run '${TESTS}' -test.v -test.timeout ${TESTS_TIMEOUT}"
	local n out there passed skipped why
	for n in "${NODE_IDS[@]}"; do
		out="${OUT_LOCAL}/tests-${n}.txt"
		there="$(read_on "$n" 0 "./${REMOTE_DIR}/persist.test -test.list '${TESTS}' | grep -c '^Test'")" || there=unknown
		passed="$(count_of '^--- PASS: ' "${out}")"
		skipped="$(count_of "^--- SKIP: (${NOT_HERE}) " "${out}")"
		if [ "$(tail -n 1 "${out}")" = exit=0 ] && [ "$(count_of '^--- SKIP: ' "${out}")" -eq "${skipped}" ] && [ "$((passed + skipped))" = "${there}" ]; then
			pass "PS.tests: host ${n} passes ${passed} of its ${there} tests, and the other ${skipped} are not for this gate"
		else
			why="$(sed -nE "/^--- SKIP: (${NOT_HERE}) /d; /^--- (FAIL|SKIP): |^panic: /{p;q;}" "${out}")"
			fail "PS.tests: host ${n} passes ${passed} of its ${there} tests: ${why:-$(tail -n 1 "${out}")}"
		fi
	done
	end_check PS.tests
}

# ---- the cut ----------------------------------------------------------------

# arm <green|red> <always|never>: the three write with or without the barrier,
# lose power at once and come back, and then each one is asked what it holds. A
# host that was not cut is not asked, and its line of the table stays empty.
declare -a ACKED=()
arm() {
	local name="$1" how="$2" n secs size kept began
	declare -a before=() writer=()
	ACKED=()
	note "PS.cut.${name}: the three write with fsync ${how}, from the seeds $(seed_of 1), $(seed_of 2) and $(seed_of 3), and lose power at the same time"
	begin_check
	for n in "${NODE_IDS[@]}"; do
		before[$n]="$(boot_id_of "$n")" || stop "PS.cut.${name}: the boot id of host ${n} could not be read"
		canary_plant "$n" || stop "PS.cut.${name}: the file that shows the cut could not be made on host ${n}"
	done
	for n in "${NODE_IDS[@]}"; do
		start_on "$n" "cd ${REMOTE_DIR} && NAYLAMP_POWER_DIR=${how} NAYLAMP_POWER_SEED=$(seed_of "$n") NAYLAMP_POWER_FSYNC=${how} exec ./persist.test -test.run '^TestPower_Write\$' -test.v -test.timeout 15m" \
			> "${OUT_LOCAL}/${name}-write-${n}.txt" 2>&1
		writer[$n]="${STARTED}"
		SESSIONS="${writer[*]}"
	done
	began="${SECONDS}"
	for n in "${NODE_IDS[@]}"; do
		until [ "$(count_of '^ack ' "${OUT_LOCAL}/${name}-write-${n}.txt")" -ge "${ACKS_MIN}" ]; do
			kill -0 "${writer[$n]}" 2>/dev/null || stop "PS.cut.${name}: the writer of host ${n} ended: $(tail -n 2 "${OUT_LOCAL}/${name}-write-${n}.txt" | tr '\n' ' ')"
			[ $((SECONDS - began)) -lt "${ACKS_WAIT}" ] || stop "PS.cut.${name}: host ${n} acknowledged fewer than ${ACKS_MIN} operations in ${ACKS_WAIT} s"
			sleep 0.2
		done
	done

	cut_all_three "$(canary_ready)" "$(canary_grow)"
	[ -n "${T_CUT}" ] || stop "PS.cut.${name}: no host said that it was cutting"
	for n in "${NODE_IDS[@]}"; do
		if ! secs="$(wait_for_restart "$n" "${before[$n]}" "${T_CUT}")"; then
			fail "PS.cut.${name}: host ${n} did not restart, or did not come back, in ${secs} s"
			continue
		fi
		size="$(canary_size "$n")" || size=""
		kept="$(canary_verdict "${size}" "${CANARY_SEED}" "${CANARY_TAIL}")"
		case "${kept}" in
			dry|partial) ;;
			*) fail "PS.cut.${name}: host ${n} restarted, and what was not synced says that its power did not go (${kept}, [${size}] bytes)"; continue ;;
		esac
		ACKED[$n]="$(acked_in "${OUT_LOCAL}/${name}-write-${n}.txt")"
		pass "PS.cut.${name}: host ${n} lost power and was back in ${secs} s; it had acknowledged ${ACKED[$n]} operations$(in_checkpoint "${OUT_LOCAL}/${name}-write-${n}.txt" && echo ", and was in the middle of a checkpoint")"
	done
	# The connection of a host that lost power does not end by itself until ssh
	# notices, and the writer of one that did not would go on.
	for n in "${NODE_IDS[@]}"; do kill "${writer[$n]}" 2>/dev/null || true; done
	SESSIONS=""
	end_check "PS.cut.${name}"

	for n in "${NODE_IDS[@]}"; do
		[ -n "${ACKED[$n]:-}" ] || continue
		run_on "$n" "cd ${REMOTE_DIR} && { exec 2>&1; NAYLAMP_POWER_DIR=${how} NAYLAMP_POWER_SEED=$(seed_of "$n") NAYLAMP_POWER_ACKED=${ACKED[$n]} ./persist.test -test.run '^TestPower_Check\$' -test.v -test.timeout 15m; echo exit=\$?; }" \
			> "${OUT_LOCAL}/${name}-check-${n}.txt" 2>&1 || true
	done
}

# held_by <file> <acked>: how many operations the host holds, if the check opened
# the database, found the state of that many operations, and was asked about that
# number of acknowledged ones.
held_by() { number_in "$1" 'power: it holds the first' " operations, and $2 were acknowledged"; }

# said_by <file>: what a check that does not end well says.
said_by() { grep -m 1 'power: ' "$1" | sed 's/^[[:space:]]*//' || tail -n 2 "$1" | tr '\n' ' '; }

green() {
	arm green always
	local id n out held
	for id in PS.exact PS.acked PS.twice; do
		begin_check
		for n in "${NODE_IDS[@]}"; do
			if [ -z "${ACKED[$n]:-}" ]; then
				not_run "${id}" "host ${n} was not cut or did not come back"
				continue
			fi
			out="${OUT_LOCAL}/green-check-${n}.txt"
			held="$(held_by "${out}" "${ACKED[$n]}")"
			case "${id}:${held:-none}" in
				*:none) fail "${id}: host ${n} was asked what it holds, and the check says: $(said_by "${out}")" ;;
				PS.exact:*) pass "PS.exact: host ${n} has the state that its first ${held} operations leave, in the store and in the index" ;;
				PS.acked:*)
					if [ "${held}" -ge "${ACKED[$n]}" ]; then
						pass "PS.acked: host ${n} had acknowledged ${ACKED[$n]} operations and holds ${held}"
					else
						fail "PS.acked: host ${n} had acknowledged ${ACKED[$n]} operations and holds ${held}"
					fi ;;
				PS.twice:*)
					if [ "$(number_in "${out}" 'power: opened a second time it holds the same' ' operations')" = "${held}" ]; then
						pass "PS.twice: host ${n} opens a second time with the same ${held} operations"
					else
						fail "PS.twice: host ${n} does not hold the same when it is opened again: $(said_by "${out}")"
					fi ;;
			esac
		done
		end_check "${id}"
	done
}

red() {
	arm red never
	local n out held gone lost=0 asked=0
	note "PS.red: without the barrier, acknowledged operations have to be gone, and the check has to say so"
	begin_check
	for n in "${NODE_IDS[@]}"; do
		[ -n "${ACKED[$n]:-}" ] || continue
		asked=$((asked + 1))
		out="${OUT_LOCAL}/red-check-${n}.txt"
		held="$(held_by "${out}" "${ACKED[$n]}")"
		gone="$(number_in "${out}" 'power:' ' acknowledged operations are gone')"
		if [ -n "${held}" ] && [ -n "${gone}" ] && [ "$((held + gone))" -eq "${ACKED[$n]}" ] && [ "$(tail -n 1 "${out}")" = exit=1 ]; then
			note "PS.red: host ${n} had acknowledged ${ACKED[$n]} operations and holds ${held}, so ${gone} are gone, and the check fails"
			lost=$((lost + 1))
		else
			note "PS.red: host ${n} had acknowledged ${ACKED[$n]} operations, and the check says: $(said_by "${out}")"
		fi
	done
	if [ "${asked}" -eq 0 ]; then
		not_run PS.red "no host was cut and came back"
		return 0
	fi
	if [ "${lost}" -gt 0 ]; then
		pass "PS.red: ${lost} of ${asked} hosts lost acknowledged operations without the barrier"
	else
		fail "PS.red: no host lost an acknowledged operation without the barrier, so the green arm says nothing"
	fi
	end_check PS.red
}

# ---- after ------------------------------------------------------------------

hygiene() {
	note "PS.hygiene: nothing of this run stays on the hosts, and what they said is sealed here"
	begin_check
	local n left
	for n in "${NODE_IDS[@]}"; do
		remove_from "$n" || true
		left="$(read_on "$n" "0 1" "ls -d naylamp-persist-${RUN_ID} 2>/dev/null | grep -c .")" || left=unknown
		if [ "${left}" = 0 ]; then
			pass "PS.hygiene: host ${n} has nothing of this run"
		else
			fail "PS.hygiene: host ${n} still has the folder of this run, or could not be asked"
		fi
	done
	HOSTS_IN_USE=0
	verdict_of_the_seal PS.hygiene
	end_check PS.hygiene
}

# ---- main -------------------------------------------------------------------

GREEN="PS.cut.green PS.acked PS.exact PS.twice"
case "${1:-all}" in
	all)   EXPECTED="PS.pre PS.tests ${GREEN} PS.cut.red PS.red PS.hygiene" ;;
	tests) EXPECTED="PS.pre PS.tests PS.hygiene" ;;
	green) EXPECTED="PS.pre ${GREEN} PS.hygiene" ;;
	red)   EXPECTED="PS.pre PS.cut.red PS.red PS.hygiene" ;;
	*) echo "usage: persist.sh [all|tests|green|red]" >&2; exit 2 ;;
esac
trap leave EXIT
trap 'exit 130' INT
trap 'exit 143' TERM
RUN_STARTED=1
say_run "persist.sh ${1:-all}"
echo "gate: what this run cuts:"
cat <<'WHAT'
    What the single-node engine of engine/persist writes. No command starts that
    engine yet, so the program that writes on the hosts is the test binary of its
    package. The log of naylampd, which a cluster has, is cut by gate/p2.sh.
WHAT
echo "gate: what this run does not test:"
say_limits | sed 's/^/    /'
pre
case "${1:-all}" in all|tests) tests ;; esac
case "${1:-all}" in all|green) green ;; esac
case "${1:-all}" in all|red) red ;; esac
hygiene
COMPLETED=1
