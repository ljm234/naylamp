#!/usr/bin/env bash
# p2-hosts-test.sh: runs the part of gate/p2.sh that needs three hosts, whole, on
# this machine.
#
# Each host is a folder. A stand-in for ssh runs the remote commands in it, with
# real nodes that listen on loopback, and plays what a machine does when its
# power goes: the processes end, what was not synced is gone, the connection
# stays open with nobody behind it, and some time later the host is back with
# another boot id. So every line of the script runs, and in its order. Only the
# machine is made up. gate/hosts-common.sh has the stand-ins and what each one
# can be told to do.
#
# It says nothing of the engine. The stand-in decides what a cut takes, which is
# the tail of the canary, the data of the mutant, what the nodes said, and what
# was copied to a host and not synced there. A real cut is what a run on the hosts
# is for.
#
# The first row is a session as it has to be, from p2-preflight.sh hot. Each of the
# others has one mistake, in a script or in a host, and asks for the
# verdict that has to see it.
#
# It works on a copy of the tracked files in a temporary folder, which it
# removes.
#
# Usage: ./gate/p2-hosts-test.sh [row]...    every row, or the ones named
# Exit:  0 when every row gives what it has to
set -uo pipefail
export LC_ALL=C

# The first line names the bench, which tells a saved run from a text that
# quotes its rows.
BENCH=p2-hosts-test
echo "BENCH: ${BENCH}"

. "$(dirname "$0")/environment.sh"
. "$(dirname "$0")/hosts-common.sh"

# ---- what only this test needs ----

# The ports that the nodes and the clients of the two fleets get here.
. "${ROOT}/gate/p2-common.sh"
busy="$(busy_ports 21401 22401 23401 21490 21411 22411 23411 21500)" || exit 2
if [ -n "${busy}" ]; then
	echo "${BENCH}: these ports are in use: ${busy}" >&2; exit 2
fi

# Everything is built once here, so that the limits of time of the rows do not
# pay for a first compile.
mkdir -p "${WORK}/native"
( cd "${TREE}" && ./gate/build.sh && go build -o "${WORK}/native/naylampd" ./engine/cmd/naylampd ) > "${WORK}/log-build" 2>&1 || {
	cat "${WORK}/log-build" >&2
	echo "${BENCH}: the tree did not build" >&2; exit 2; }
cp "${WORK}/native/naylampd" "${WORK}/native/naylampd-mutant"

# ---- what the rows use ----

# p2_hosts: new hosts.
p2_hosts() {
	new_hosts
}

# hot <log>: the hot half of the preflight, which leaves the nodes running.
hot() { with_limit 180 "$1" ./gate/p2-preflight.sh hot; }

# mutants: how many nodes of the mutant are running.
mutants() { ps -ww -Ao args= | grep -c "^${WORK}/native/naylampd-mutant " || true; }

# manifest: the path of the manifest of the run.
manifest() { ls -d "${TREE}"/gate/out/p2-[0-9]*/manifest.txt | tail -1; }

# phases <seconds> <log> <phase>...: those phases of p2.sh and not the others,
# so that a row does not run the whole gate for one verdict. A word with an = is
# a variable that is set, and one with a / is a file of state/ that is made,
# both in the place where they come.
phases() {
	local limit="$1" log="$2"
	shift 2
	with_limit "${limit}" "${log}" env NAYLAMP_P2_SOURCE_ONLY=1 P2_HOSTS_STATE="${WORK}/state" bash -c '
		set -euo pipefail
		source gate/p2.sh
		mkdir -p "${OUT_LOCAL}" "${FLEET}"
		trap on_exit EXIT
		RUN_STARTED=1; SUBCOMMAND=test; DOWN_MAX=5
		for f in "$@"; do
			case "${f}" in
				*=*) eval "${f}" ;;
				/*) : > "${P2_HOSTS_STATE}${f}" ;;
				*) "${f}" ;;
			esac
		done
		COMPLETED=1
		EXPECTED="P2.pre.fleet P2.workload.acked P2.cut.fired P2.cut.bytes P2.cut.inflight P2.recover.boots P2.recover.acked P2.recover.faithful P2.red.daemon P2.red.barrier P2.red.fires P2.hygiene"
		final_verdict
	' phases "$@"
}

# ---- the rows ----

L="${WORK}/log"

row_session() {
	p2_hosts
	hot "${L}-hot"; local r1=$?
	with_limit 600 "${L}-all" ./gate/p2.sh all; local r2=$? seal repeated leftovers=0 n f
	seal="$(ls -d "${TREE}"/gate/out/p2-[0-9]*/SEALED 2>/dev/null | tail -1)"
	[ ! -e "${seal%/SEALED}/RUNNING" ] || leftovers=1
	repeated="$(sed -n 's/^verdicts: *//p' "${seal}" | tr ' ' '\n' | sed 's/=.*//' | grep . | sort | uniq -d | tr '\n' ' ')"
	for n in 1 2 3; do
		for f in data-mutant bin/naylampd-mutant naylampd-mutant.pid logs/mutant.log canary.bin; do
			[ ! -e "${WORK}/home/${n}/naylamp/${f}" ] || leftovers=$((leftovers + 1))
		done
	done
	row session "0|0|yes||0" "${r1}|${r2}|$(says "${L}-all" 'gate: all checks passed on the hosts')|${repeated}|${leftovers}" \
		"after p2-preflight.sh hot, p2.sh all passes every check, its seal has each verdict once, and it leaves nothing on the hosts and no mark of a live run" "${L}-all"
	row says-hosts "6|yes" "$(grep -cE '^host [123]:      .*(processors|mounted with)' "${seal}")|$(says "${L}-all" 'A cut that also takes the cache of the disks.')" \
		"the seal says what each host is and what disk it has, and the output says what the cut does not show" "${seal}"
	row keeps-logs "3|3|3" "$(said_before node cut)|$(said_before node second-cut)|$(said_before mutant-node second-cut)" \
		"and the output has what the nodes said before each cut, which the cut takes" "${seal}"
}

# said_before <node> <cut>: how many logs of the three have something in them.
said_before() { find "${TREE}"/gate/out/p2-[0-9]* -name "$1[123]-before-the-$2.log" -size +0c | wc -l | tr -d ' '; }

row_again() {
	p2_hosts
	hot "${L}-hot"
	local before after r1
	before="$(cat "${WORK}"/home/[123]/naylamp/naylampd.pid | tr '\n' ' ')"
	mkdir -p "${WORK}/home/2/naylamp/data-mutant"; echo x > "${WORK}/home/2/naylamp/data-mutant/x"
	hot "${L}-hot2"; r1=$?
	after=0; local p; for p in ${before}; do kill -0 "${p}" 2>/dev/null && after=$((after + 1)); done
	row again "0|0|no" "${r1}|${after}|$([ -e "${WORK}/home/2/naylamp/data-mutant" ] && echo yes || echo no)" \
		"p2-preflight.sh hot can be run again: it stops the nodes it finds and removes what an older session left" "${L}-hot2"
}

row_twice() {
	p2_hosts
	hot "${L}-hot"
	local before r1 r2
	before="$(cat "${WORK}/home/2/naylamp/naylampd.pid")"
	with_limit 60 "${L}-twice" ./gate/cluster.sh start; r1=$?
	r2="$(cat "${WORK}/home/2/naylamp/naylampd.pid")"
	: > "${WORK}/home/3/naylamp/logs/node.log"
	with_limit 60 "${L}-status" ./gate/cluster.sh status
	with_limit 60 "${L}-stop" ./gate/cluster.sh stop
	row twice "1|3|${before}|1|3|0" "${r1}|$(grep -c 'is already running' "${L}-twice")|${r2}|$(grep -c '^node 3 .*: no role line yet$' "${L}-status")|$(grep -c '^node stopped' "${L}-stop")|$(ps -ww -Ao args= | grep -c "^${WORK}/native/")" \
		"cluster.sh start over running nodes leaves them and their pid files alone, so stop still finds the three" "${L}-twice"
}

row_bad-hosts() {
	p2_hosts
	echo 16 > "${WORK}/home/1/proc/sys/kernel/sysrq"
	: > "${WORK}/state/2.sudo-asks"
	: > "${WORK}/state/3.no-python3"
	hot "${L}-hot"
	row bad-hosts "1|yes|yes|yes|3" "$?|$(says "${L}-hot" 'FAIL  host 1: sysrq=[16]')|$(says "${L}-hot" 'FAIL  host 2: sudo -n failed')|$(says "${L}-hot" 'FAIL  host 3: python3 is missing')|$(grep -c '^    FAIL' "${L}-hot")" \
		"p2-preflight.sh hot names a host that would not restart, one where sudo asks for a password and one without python3, and nothing else" "${L}-hot"
}

row_clock() {
	p2_hosts
	echo -7200 > "${WORK}/state/2.clock"
	echo 30 > "${WORK}/state/3.clock"
	hot "${L}-hot"
	row clock "1|1|2|1" "$?|$(grep -cE 'FAIL  host 2: its clock is -720[0-9] s from this one' "${L}-hot")|$(grep -c 'its clock is less than' "${L}-hot")|$(grep -c '^    FAIL' "${L}-hot")" \
		"p2-preflight.sh hot names a host whose clock is two hours behind, and lets one that is half a minute ahead pass" "${L}-hot"
}

row_width() {
	p2_hosts
	change cluster.sh '-tick 10ms${extra} >>' '-tick 10ms >>'
	hot "${L}-hot"
	phases 120 "${L}-width" phase_build phase_pre
	row width "fail|yes" "$(verdict "${L}-width" P2.pre.fleet)|$(says "${L}-width" 'invalid-argument')" \
		"nodes of another width are seen before anything is written, with what the client said" "${L}-width"
	restore
}

row_no-answer() {
	p2_hosts
	hot "${L}-hot"
	printf '%s\n' '-op put -id 14 ' '-op del -id 3 ' '-op search -vec 1,0,1,0,0,0,0,0 ' > "${WORK}/state/1.drops"
	phases 240 "${L}-no-answer" phase_build phase_pre phase_workload phase_cut phase_recover
	row no-answer "pass|pass|pass|2|" "$(verdict "${L}-no-answer" P2.workload.acked P2.recover.acked P2.recover.faithful)|$(grep -cE '^(put 14|del 3) .*uncertain$' "$(manifest)")|$(cat "${WORK}/state/1.drops")" \
		"a write, a delete and a search that get no answer are sent again, and the manifest says it" "${L}-no-answer"
}

row_never() {
	p2_hosts
	hot "${L}-hot"
	printf '%s\n' '-op put -id 14 ' > "${WORK}/state/1.drops"
	phases 240 "${L}-never" phase_build phase_pre LEADER_MAX=0 phase_workload LEADER_MAX=30 phase_cut phase_recover
	row never "fail|pass|pass" "$(verdict "${L}-never" P2.workload.acked P2.recover.acked P2.recover.faithful)" \
		"a write that ran and never got its answer fails the workload, and does not read as one that was lost or that nobody made" "${L}-never"
}

row_input() {
	p2_hosts
	change common.sh '	ssh -n "${SSH_OPTS[@]}" "${NAYLAMP_GATE_USER}@${HOSTS[$n]}" "$@"
}' '	ssh "${SSH_OPTS[@]}" "${NAYLAMP_GATE_USER}@${HOSTS[$n]}" "$@"
}'
	hot "${L}-hot"
	phases 240 "${L}-input" phase_build phase_pre phase_workload phase_cut phase_recover
	row input "fail|yes" "$(verdict "${L}-input" P2.recover.acked)|$(says "${L}-input" 'and only 1 were looked for')" \
		"a check that asks for only some of the acknowledged writes fails" "${L}-input"
	restore
}

row_no-end() {
	p2_hosts
	change common.sh ' -o ServerAliveInterval=10 -o ServerAliveCountMax=6' ''
	hot "${L}-hot"
	phases 60 "${L}-no-end" phase_build phase_pre phase_cut
	row no-end "124|yes" "$?|$(ls "${TREE}"/gate/out/p2-[0-9]*/RUNNING >/dev/null 2>&1 && echo yes || echo no)" \
		"without the ServerAlive options the run waits for a host that is gone, as with a real one, and what is killed then keeps the mark of a live run" "${L}-no-end"
	restore
}

row_no-start() {
	p2_hosts
	hot "${L}-hot"
	change cluster.sh 'NAYLAMP_TLS_KEY=certs/node-${n}-key.pem' 'NAYLAMP_TLS_KEY=certs/none.pem'
	phases 240 "${L}-no-start" phase_build phase_pre phase_cut LEADER_MAX=5 phase_recover
	row no-start "fail|pass|3" "$(verdict "${L}-no-start" P2.recover.boots P2.recover.faithful)|$(grep -c 'node [123] did not come back.*certs/none.pem' "${L}-no-start")" \
		"a node that does not start after the cut is not waited for, and the gate says how its log ends" "${L}-no-start"
	restore
}

row_copies-lost() {
	p2_hosts
	change deploy.sh "	run_on \"\$n\" 'sync naylamp/bin/* naylamp/certs/* naylamp/bin naylamp/certs naylamp .'" '	:'
	hot "${L}-hot"
	phases 240 "${L}-copies" phase_build phase_pre phase_cut LEADER_MAX=5 phase_recover
	row copies-lost "fail|pass|3" "$(verdict "${L}-copies" P2.recover.boots P2.recover.faithful)|$(grep -c 'node [123] did not come back.*failed to find any PEM data' "${L}-copies")" \
		"without the sync of deploy.sh the certificates are empty after the cut, and no node starts again" "${L}-copies"
	restore
}

row_clean-restart() {
	p2_hosts
	hot "${L}-hot"
	phases 120 "${L}-clean" phase_build phase_pre /3.clean-restart phase_cut
	row clean-restart "pass|none" "$(verdict "${L}-clean" P2.cut.fired P2.cut.bytes)" \
		"a host that restarted without losing power has another boot id and keeps its canary, and P2.cut.bytes has no verdict" "${L}-clean"
}

row_not-cut() {
	p2_hosts
	hot "${L}-hot"
	phases 120 "${L}-not-cut" phase_build phase_pre /2.not-cut phase_cut
	row not-cut "fail|none" "$(verdict "${L}-not-cut" P2.cut.fired P2.cut.bytes)" \
		"a host that did not restart fails the cut" "${L}-not-cut"
}

row_not-armed() {
	p2_hosts
	hot "${L}-hot"
	phases 120 "${L}-not-armed" phase_build phase_pre /2.cannot-arm phase_cut
	row not-armed "fail|none|yes" "$(verdict "${L}-not-armed" P2.cut.fired P2.cut.bytes)|$(says "${L}-not-armed" 'node 2 did not arm its canary')" \
		"a host that cannot arm its canary is not cut, and fails the cut" "${L}-not-armed"
}

row_none-armed() {
	p2_hosts
	hot "${L}-hot"
	phases 120 "${L}-none-armed" phase_build phase_pre phase_workload /1.cannot-arm /2.cannot-arm /3.cannot-arm phase_cut phase_recover
	row none-armed "1|fail|none|none|fail" "$?|$(verdict "${L}-none-armed" P2.cut.fired P2.cut.bytes P2.cut.inflight P2.recover.faithful)" \
		"when none of them is cut the run goes on, and the data of nodes that never stopped does not pass for what a cut left" "${L}-none-armed"
}

row_not-back() {
	p2_hosts
	hot "${L}-hot"
	phases 60 "${L}-not-back" phase_build phase_pre BACK_MAX=6 /1.not-back phase_cut
	row not-back "1|fail|none" "$?|$(verdict "${L}-not-back" P2.cut.fired P2.cut.bytes)" \
		"a host that does not come back ends the wait when its time runs out" "${L}-not-back"
}

row_mutant-keeps() {
	p2_hosts
	hot "${L}-hot"
	# The host that loses its data goes first. A write is acknowledged when two
	# hosts have it, so after that the other two have every one.
	phases 240 "${L}-keeps" phase_build phase_pre phase_red_mutation /1.mutant-keeps /2.mutant-keeps /1.late /2.late phase_red_hosts
	row mutant-keeps "pass|pass|fail" "$(verdict "${L}-keeps" P2.red.daemon P2.red.fires P2.red.barrier)" \
		"a mutant that loses its write on one host of three would pass P2.recover.faithful, so P2.red.barrier fails" "${L}-keeps"
}

row_not-the-mutant() {
	p2_hosts
	hot "${L}-hot"
	phases 240 "${L}-not-mut" phase_build phase_pre phase_red_mutation /2.runs-the-real phase_red_hosts
	row not-the-mutant "fail|none|none" "$(verdict "${L}-not-mut" P2.red.daemon P2.red.barrier P2.red.fires)" \
		"a host that runs the real build in place of the mutant is seen, and nothing is cut" "${L}-not-mut"
	local left; left="$(mutants)"
	hot "${L}-hot2"
	row mutant-found "3|0|0" "${left}|$?|$(mutants)" \
		"p2-preflight.sh hot stops the mutants that such a run leaves" "${L}-hot2"
}

row_mutant-left() {
	p2_hosts
	hot "${L}-hot"
	phases 240 "${L}-left" phase_build phase_pre phase_red_mutation /2.runs-the-real phase_red_hosts phase_hygiene
	row mutant-left "fail|pass|0" "$(verdict "${L}-left" P2.red.daemon P2.hygiene)|$(mutants)" \
		"and P2.hygiene stops them when the run gets that far" "${L}-left"
}

row_unreadable() {
	p2_hosts
	hot "${L}-hot"
	phases 120 "${L}-unread" phase_build phase_pre /3.silent phase_hygiene
	row unreadable "fail|yes" "$(verdict "${L}-unread" P2.hygiene)|$(says "${L}-unread" 'node 3 could not be asked what is left there')" \
		"a host that does not answer is not a clean host" "${L}-unread"
}

run_rows "session again twice bad-hosts clock width no-answer never input no-end no-start copies-lost clean-restart not-cut not-armed none-armed not-back mutant-keeps not-the-mutant mutant-left unreadable" "$@"
