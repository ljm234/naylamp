#!/usr/bin/env bash
# persist-test.sh: whole runs of gate/persist.sh on three hosts that are folders
# of this machine, and what it says when a host or the engine has a mistake.
#
# The hosts and the cut are the ones of gate/hosts-common.sh. The test binary is
# the real one, built for this machine. A process that is killed leaves in the
# files all that it wrote, so what a cut takes is taken here: the log files of
# the red arm lose what they had, and the ones of the green arm keep it, except
# in the rows that say otherwise.
#
# The sweep of the compaction, which takes minutes, is left out of the copy. Only
# the row whole runs all the others, because they sync the disk at every write,
# and on a Mac that takes minutes too.
#
# Usage: gate/persist-test.sh [row]...
set -uo pipefail
export LC_ALL=C
BENCH=persist-test
# shellcheck source=hosts-common.sh
source "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/hosts-common.sh"

{ git_here rm -q engine/persist/compaction_sweep_test.go && git_here commit -q -m 'without the long sweep'; } || exit 2

# go builds for this machine whatever it is asked for.
REAL_GO="$(command -v go)"
cat > "${WORK}/bin/go" <<GO
#!/bin/sh
unset GOOS GOARCH
exec "${REAL_GO}" "\$@"
GO
chmod +x "${WORK}/bin/go"

L="${WORK}/log"
GREEN="PS.cut.green PS.exact PS.acked PS.twice"
left_on_hosts() { find "${WORK}"/home/[123] -maxdepth 1 -name 'naylamp-persist-*' | wc -l | tr -d ' '; }

row_whole() {
	new_hosts
	with_limit 1500 "${L}-whole" ./gate/persist.sh; local rc=$?
	row whole "0|pass|pass|pass|pass|pass|pass|pass|pass|pass|0" \
		"${rc}|$(verdict "${L}-whole" PS.pre PS.tests PS.cut.green PS.exact PS.acked PS.twice PS.cut.red PS.red PS.hygiene)|$(left_on_hosts)" \
		"every check passes, and nothing is left on the hosts" "${L}-whole"
	local folder
	folder="$(ls -d "${TREE}"/gate/out/persist-[0-9]*)"
	row sealed "9|yes|no|hold" \
		"$(sed -n 's/^verdicts: *//p' "${folder}/SEALED" | tr ' ' '\n' | grep -c '=pass$')|$(grep -q '^closed:' "${folder}/SEALED" && echo yes || echo no)|$([ -e "${folder}/RUNNING" ] && echo yes || echo no)|$(cd "${folder}" && grep -E '^[0-9a-f]{64}  ' SEALED | shasum -a 256 -c >/dev/null 2>&1 && echo hold)" \
		"what the hosts said is sealed, with each verdict once and the sum of every file" "${folder}/SEALED"
	row says-hosts "6|yes" "$(grep -cE '^host [123]:      .*(processors|mounted with)' "${folder}/SEALED")|$(says "${L}-whole" '    A cut that also takes the cache of the disks.')" \
		"the seal says what each host is and what disk it has, and the output says what the cut does not show" "${folder}/SEALED"
}

# mistake <file> <text> <new text>: as change, in a commit of its own, because the
# gate refuses a tree with changes that are not committed. undo takes it out.
mistake() { change "$@" && git_here commit -q -a -m 'a mistake'; }
undo() { git_here reset -q --hard HEAD~1; }

# one_arm <row> <arm> <verdicts wanted> <what it shows> <checks>... LEFT is how
# many hosts keep the folder of the run.
LEFT=0
one_arm() {
	local name="$1" arm="$2" want="$3" shows="$4"
	shift 4
	with_limit 300 "${L}-${name}" ./gate/persist.sh "${arm}"; local rc=$?
	row "${name}" "${want}|${LEFT}" "${rc}|$(verdict "${L}-${name}" "$@")|$(left_on_hosts)" "${shows}" "${L}-${name}"
}

row_not-cut() {
	new_hosts; : > "${WORK}/state/2.not-cut"
	mistake power-cut.sh 'DOWN_MAX=60' 'DOWN_MAX=4'
	one_arm not-cut green "1|fail|none|none|none" "a host that does not lose power, and then nothing is said of what it holds" ${GREEN}
	row not-cut-writer 0 "$(grep -c 'nothing stopped the writes' "${TREE}"/gate/out/persist-[0-9]*/green-write-2.txt)" \
		"and its writer is ended before its folder goes" "${L}-not-cut"
	undo
}

row_clean-restart() {
	new_hosts; : > "${WORK}/state/3.clean-restart"
	one_arm clean-restart green "1|fail|none|none|none" "a host that restarts with everything synced did not lose power" ${GREEN}
}

row_not-back() {
	new_hosts; : > "${WORK}/state/1.not-back"
	mistake power-cut.sh 'BACK_MAX=300' 'BACK_MAX=6'
	LEFT=1
	one_arm not-back green "1|fail|none|none|none|fail" "a host that does not come back, which keeps the folder of the run" ${GREEN} PS.hygiene
	LEFT=0
	undo
}

row_lost() {
	new_hosts; : > "${WORK}/state/2.loses-synced"
	one_arm lost green "1|pass|pass|fail|pass" "a disk that loses what was synced: acknowledged operations are gone, and what is left is still a state of the engine" ${GREEN}
}

row_damaged() {
	new_hosts; : > "${WORK}/state/2.damages"
	one_arm damaged green "1|pass|fail|fail|fail" "a snapshot with a byte changed is not taken for a state" ${GREEN}
}

row_round() {
	new_hosts
	with_limit 300 "${L}-round" env NAYLAMP_GATE_ROUND=4 ./gate/persist.sh green; local rc=$?
	row round "0|pass|pass|pass|pass|10 11 12" "${rc}|$(verdict "${L}-round" ${GREEN})|$(sed -n 's/^seeds: *//p' "${TREE}"/gate/out/persist-[0-9]*/SEALED)" \
		"in another round the hosts write operations of other seeds, and the seal has them" "${L}-round"
	with_limit 60 "${L}-no-round" env NAYLAMP_GATE_ROUND=first ./gate/persist.sh green; rc=$?
	row no-round "2|yes" "${rc}|$(says "${L}-no-round" "NAYLAMP_GATE_ROUND is not a number from 1 on: 'first'")" \
		"a round that is not a number is refused" "${L}-no-round"
}

row_red() {
	new_hosts
	one_arm red red "0|pass|pass" "the red arm loses acknowledged operations, and passes" PS.cut.red PS.red
}

row_red-keeps() {
	local n
	new_hosts; for n in 1 2 3; do : > "${WORK}/state/${n}.mutant-keeps"; done
	one_arm red-keeps red "1|pass|fail" "a red arm where nothing is lost fails" PS.cut.red PS.red
}

row_test-fails() {
	new_hosts; echo 'NAYLAMP_POWER_DIR=.' > "${WORK}/state/3.variable"
	mistake persist.sh "TESTS='^Test'" "TESTS='^TestPower_'"
	one_arm test-fails tests "1|fail|pass" "one test of the package fails on one host" PS.tests PS.hygiene
	row test-fails-where "yes|yes|yes" "$(says "${L}-test-fails" 'PASS PS.tests: host 1')|$(says "${L}-test-fails" 'PASS PS.tests: host 2')|$(says "${L}-test-fails" ' tests: --- FAIL: TestPower_Write ')" \
		"and the gate says which" "${L}-test-fails"
	undo
}

row_test-skipped() {
	new_hosts
	change persist.sh "TESTS='^Test'" "TESTS='^TestPower_'"
	mistake persist.sh 'TestPower_Check|' ''
	one_arm test-skipped tests "1|fail|pass" "a test that is skipped and should not be" PS.tests PS.hygiene
	row test-skipped-which yes "$(says "${L}-test-skipped" ' tests: --- SKIP: TestPower_Check ')" "and the gate says which" "${L}-test-skipped"
	undo
}

row_test-missing() {
	new_hosts
	mistake persist.sh "-test.run '\${TESTS}'" "-test.run '^TestWAL'"
	one_arm test-missing tests "1|fail|pass" "a run where not every test of the package ran" PS.tests PS.hygiene
	undo
}

row_password() {
	new_hosts; : > "${WORK}/state/1.sudo-asks"
	one_arm password green "1|none|none|none|none" "a host where sudo asks for a password is found before anything is written" ${GREEN}
}

row_uncommitted() {
	new_hosts
	change persist.sh 'ACKS_MIN=300' 'ACKS_MIN=1'
	one_arm uncommitted green "1|none|none|none|none" "a tree with changes that are not committed is refused" ${GREEN}
	restore
}

row_writer() {
	new_hosts
	mistake persist.sh 'NAYLAMP_POWER_FSYNC=${how} exec' 'NAYLAMP_POWER_FSYNC=often exec'
	one_arm writer green "1|none|none|none|none" "a writer that does not start ends the run at once" ${GREEN}
	undo
}

# The line that the cut left without its end could be another number.
row_cut-line() {
	new_hosts
	printf 'ack 8\nack 9\nack 1' > "${WORK}/lines"
	local got
	got="$( cd "${TREE}" && eval "$(sed -n '/^acked_in() {$/,/^}$/p' gate/persist.sh)" && acked_in "${WORK}/lines")"
	row cut-line 9 "${got}" "a line that was cut short is not read" "${WORK}/lines"
}

run_rows "whole not-cut clean-restart not-back lost damaged round red red-keeps test-fails test-skipped test-missing password uncommitted writer cut-line" "$@"
