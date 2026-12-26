#!/usr/bin/env bash
# clean-guard-test.sh: tests the guard of `make clean`, and the lock that keeps
# two runs of gate/p2-guard-test.sh apart.
#
# `make clean` deletes what is under gate/out, where the runs on real machines
# leave their artifacts. The guard in the Makefile refuses to start while one of
# them has no SEALED file, keeps the ones that have it, and refuses while a run
# is alive. gate/p1.sh and gate/p2.sh check that whoever writes an artifact
# seals it. This script checks that the recipe that deletes respects the seal.
#
# It builds a gate/out of its own in a temporary folder, with a copy of the
# Makefile of the tree, and runs `make clean` there, never in the tree.
#
# Rows that must pass, which are what the guard promises:
#   1    with an artifact that has no seal, it refuses and deletes nothing
#   2    with UNSEALED_OK=1, the sealed artifact survives whole
#   3    what has to go, goes: a clean that deleted nothing would pass 1 and 2
#   3b   the certificates and the *.log files of the first level need no seal: a
#        fleet whose certificates change cannot elect a leader, and the logs are
#        consoles that other records name
#   4    an empty artifact folder with no seal does not stop it
#   5    neither does a rehearsal, p1-local-* or p2-local-*, and it is deleted
#   5b   a p2-<run id> with no seal stops it by itself, with no p1 folder around
#   5c   so does a p3-<run id>, of a phase this tree does not have: the guard
#        asks for the shape of the name, not for a list of phases
#   9    a folder whose RUNNING file names a live process stops it
#   9b   the same with a p1-local-*, which row 5 lets go when it has no RUNNING
#   9c   gate/p1.sh does write that file and does remove it
#   9d   a folder that holds only the RUNNING of a dead process is deleted
#   10   a folder whose process is dead does not stop it; it is named and goes
#   12   UNSEALED_OK=1 does not let it delete a live run
#
# Red rows, one for each part of the guard, on a Makefile without that part:
#   6    without the refusal, the artifact with no seal goes and clean exits 0
#   7    without the condition that keeps them, the sealed artifact goes
#   8    with a guard that looks at p1-* alone, a p2-<run id> goes
#   11   without the refusal for RUNNING, the folder of a live run goes
#
# Rows 13 to 13h are about the lock of gate/p2-guard-test.sh.
#
# Usage: ./gate/clean-guard-test.sh    (from any folder)
# Exit:  0 if every row holds

set -euo pipefail
export LC_ALL=C

# The first line names the bench, which tells a saved run from a
# text that quotes its rows.
echo "BENCH: clean-guard-test"

. "$(dirname "$0")/environment.sh"

HERE=$(cd "$(dirname "$0")" && pwd)
REPO_ROOT=$(cd "${HERE}/.." && pwd)
MAKEFILE_REAL="${REPO_ROOT}/Makefile"
[ -f "${MAKEFILE_REAL}" ] || { echo "test: cannot find ${MAKEFILE_REAL}" >&2; exit 2; }

WORK=$(mktemp -d "${TMPDIR:-/tmp}/clean-guard-test.XXXXXX")
# Each row leaves a line in ROW_LOG, and the total at the end is counted from
# it.
#
# In bash 3.2 a script that stops under set -e or set -u exits through an EXIT
# trap with status 0, so WHOLE says whether the run reached its total.
ROW_LOG="${WORK}/bench-rows"
: > "${ROW_LOG}"
log_row() { printf '%s\n' "$1" >> "${ROW_LOG}"; }
WHOLE=0
leave() {
	if [ "${WHOLE}" -ne 1 ]; then
		echo "test: stopped before its total, so the rows above are not a result" >&2
		rm -rf -- "$WORK" 2>/dev/null || true
		exit 1
	fi
	rm -rf -- "$WORK" 2>/dev/null || true
}
trap leave EXIT

cp "${MAKEFILE_REAL}" "${WORK}/Makefile"

# This script runs a recipe that deletes, so it first checks that it
# stands in its own folder. A cd that fails would leave `make clean`
# pointing at the repository.
cd "${WORK}"
if [ "$(pwd -P)" != "$(cd "${WORK}" && pwd -P)" ] || [ "$(pwd -P)" = "${REPO_ROOT}" ]; then
	echo "test: refusing to run: this is not the folder of the test" >&2
	exit 1
fi
[ ! -d "${WORK}/engine" ] || { echo "test: refusing to run: the folder of the test looks like the repository" >&2; exit 1; }

set_up() {
	rm -rf gate scale_result.txt
	mkdir -p gate/out/certs
	printf 'a certificate to keep\n' > gate/out/certs/ca.pem
	printf 'the console of the run\n' > gate/out/console.log
	mkdir -p gate/out/p1-sealed
	printf 'what a sealed run wrote\n' > gate/out/p1-sealed/data.txt
	printf 'the table of the recall cites it\n' > gate/out/p1-sealed/SEALED
	mkdir -p gate/out/p1-no-seal
	printf 'what a run with no seal wrote\n' > gate/out/p1-no-seal/data.txt
	mkdir -p gate/out/p1-local-rehearsal
	printf 'a rehearsal\n' > gate/out/p1-local-rehearsal/data.txt
	mkdir -p gate/out/p2-no-seal
	printf 'what a run of Phase 2 with no seal wrote\n' > gate/out/p2-no-seal/data.txt
	mkdir -p gate/out/p2-local-rehearsal
	printf 'a rehearsal of Phase 2\n' > gate/out/p2-local-rehearsal/data.txt
	mkdir -p gate/out/p1-empty
	printf 'a loose file\n' > gate/out/loose.log.txt
	printf 'x\n' > scale_result.txt
}
there_is()   { [ -e "$1" ] && echo yes || echo no; }
count_in()  { ls "$1" 2>/dev/null | wc -l | tr -d ' '; }

failing=0
row_fails() { echo "$1" >&2; failing=$((failing + 1)); }

# ---- 1. it refuses, and deletes nothing ----
set_up
rc=0
make clean >/dev/null 2>&1 || rc=$?
if [ "${rc}" -eq 0 ]; then
	log_row FAILING; row_fails "1 refuses:  FAILING, make clean exited 0 with an unsealed artifact there"
elif [ "$(count_in gate/out/p1-sealed)" -eq 2 ] && [ "$(count_in gate/out/p1-no-seal)" -eq 1 ] \
	&& [ "$(count_in gate/out/p2-no-seal)" -eq 1 ] \
	&& [ "$(there_is gate/out/loose.log.txt)" = yes ] && [ "$(there_is scale_result.txt)" = yes ]; then
	log_row OK; echo "1 refuses:  OK, it exits ${rc} and deletes nothing, not even what it would clean"
else
	log_row FAILING; row_fails "1 refuses:  FAILING, it refused and still deleted something"
fi

# ---- 2. with UNSEALED_OK=1, the sealed artifact survives ----
set_up
make clean UNSEALED_OK=1 >/dev/null 2>&1 || row_fails "2 keeps:    FAILING, make clean UNSEALED_OK=1 did not end well"
if [ "$(count_in gate/out/p1-sealed)" -eq 2 ]; then
	log_row OK; echo "2 keeps:    OK, the sealed artifact is still there with its two files"
else
	log_row FAILING; row_fails "2 keeps:    FAILING, the sealed artifact has $(count_in gate/out/p1-sealed) files and not 2"
fi

# ---- 3. what has to go, goes ----
if [ "$(there_is gate/out/p1-no-seal)" = no ] && [ "$(there_is gate/out/p2-no-seal)" = no ] \
	&& [ "$(there_is scale_result.txt)" = no ]; then
	log_row OK; echo "3 deletes:  OK, what has no seal is gone, so row 2 does not pass because nothing is deleted"
else
	log_row FAILING; row_fails "3 deletes:  FAILING, with UNSEALED_OK=1 something with no seal is still there"
fi

# ---- 3b. the two exceptions that need no seal ----
if [ "$(there_is gate/out/certs/ca.pem)" = yes ] && [ "$(there_is gate/out/console.log)" = yes ]; then
	log_row OK; echo "3b exempt:  OK, the certificates and the *.log files of the first level stay with no seal"
else
	log_row FAILING; row_fails "3b exempt:  FAILING, the certificates or a *.log file are gone"
fi

# ---- 4. an empty artifact folder does not stop it ----
set_up
rm -rf gate/out/p1-no-seal gate/out/p1-local-rehearsal
rm -rf gate/out/p2-no-seal gate/out/p2-local-rehearsal
rc=0
make clean >/dev/null 2>&1 || rc=$?
if [ "${rc}" -eq 0 ]; then
	log_row OK; echo "4 empty:    OK, an empty artifact folder does not stop it"
else
	log_row FAILING; row_fails "4 empty:    FAILING, it refused with ${rc} over an empty folder"
fi

# ---- 5. a rehearsal does not stop it, and is deleted ----
set_up
rm -rf gate/out/p1-no-seal gate/out/p2-no-seal
rc=0
make clean >/dev/null 2>&1 || rc=$?
if [ "${rc}" -ne 0 ]; then
	log_row FAILING; row_fails "5 local:    FAILING, it refused over a rehearsal"
elif [ "$(there_is gate/out/p1-local-rehearsal)" = no ] && [ "$(there_is gate/out/p2-local-rehearsal)" = no ] \
	&& [ "$(count_in gate/out/p1-sealed)" -eq 2 ]; then
	log_row OK; echo "5 local:    OK, neither p1-local-* nor p2-local-* stops it, and both are gone"
else
	log_row FAILING; row_fails "5 local:    FAILING, a rehearsal is still there, or the sealed artifact is not"
fi

# ---- 5b. a p2-<run id> stops it by itself ----
# The p1 folder is taken out first. With it there, this row would pass
# for the reason of row 1.
set_up
rm -rf gate/out/p1-no-seal
rc=0
make clean >/dev/null 2>&1 || rc=$?
if [ "${rc}" -ne 0 ] && [ "$(count_in gate/out/p2-no-seal)" -eq 1 ]; then
	log_row OK; echo "5b p2:      OK, a p2-<run id> with no seal stops it by itself"
else
	log_row FAILING; row_fails "5b p2:      FAILING, a p2-<run id> with no seal did not stop it; status ${rc}"
fi

# ---- 5c. a phase that does not exist, to tell a shape from a list ----
# Nothing in this tree writes gate/out/p3-*. A guard that kept a list of
# phases would fail this row.
set_up
rm -rf gate/out/p1-no-seal gate/out/p2-no-seal
mkdir -p gate/out/p3-20260906T0000Z-1
printf 'what a run of a later phase would write\n' > gate/out/p3-20260906T0000Z-1/data.txt
rc=0
make clean >/dev/null 2>&1 || rc=$?
if [ "${rc}" -ne 0 ] && [ "$(count_in gate/out/p3-20260906T0000Z-1)" -eq 1 ]; then
	log_row OK; echo "5c shape:   OK, a p3-<run id> stops it too, and no phase here writes one"
else
	log_row FAILING; row_fails "5c shape:   FAILING, a p3-<run id> did not stop it; status ${rc}"
fi

# ---- 9. a live run stops the cleaning ----
# The recipe asks the system with `kill -0` and not the file, so the pid has to
# be of a real process: a sleep, which is stopped when the row ends.
set_up
rm -rf gate/out/p1-no-seal gate/out/p2-no-seal
mkdir -p gate/out/p2-local-running
printf 'half written\n' > gate/out/p2-local-running/data.txt
sleep 120 &
live_pid=$!
printf 'pid: %s\nrun: p2-local-running\nstarted: test\n' "${live_pid}" > gate/out/p2-local-running/RUNNING
rc=0
output=$(make clean 2>&1) || rc=$?
if [ "${rc}" -ne 0 ] && [ "$(there_is gate/out/p2-local-running/data.txt)" = yes ] \
	&& printf '%s' "${output}" | grep -q 'still writing'; then
	log_row OK; echo "9 alive:    OK, a live run stops it, and its folder is still there"
else
	log_row FAILING; row_fails "9 alive:    FAILING, a RUNNING with a live pid did not stop it; status ${rc}"
fi
kill "${live_pid}" 2>/dev/null || true
wait "${live_pid}" 2>/dev/null || true

# ---- 9b. the same with a p1-local-* ----
# Row 5 shows that a p1-local-* with no RUNNING is deleted. This one shows that
# it is not while RUNNING names a live process.
#
# The row writes RUNNING itself, so row 9c looks at gate/p1.sh, which has to
# write it after it makes the folder and remove it when it cleans up.
set_up
rm -rf gate/out/p1-no-seal gate/out/p2-no-seal
sleep 120 &
pid_p1=$!
printf 'pid: %s\nrun: p1-local-rehearsal\nstarted: test\n' "${pid_p1}" > gate/out/p1-local-rehearsal/RUNNING
rc=0
make clean >/dev/null 2>&1 || rc=$?
if [ "${rc}" -ne 0 ] && [ "$(there_is gate/out/p1-local-rehearsal/data.txt)" = yes ]; then
	log_row OK; echo "9b p1:      OK, a live p1-local-* stops it too"
else
	log_row FAILING; row_fails "9b p1:      FAILING, a live p1-local-* did not stop it; status ${rc}"
fi
kill "${pid_p1}" 2>/dev/null || true
wait "${pid_p1}" 2>/dev/null || true

P1SH="${REPO_ROOT}/gate/p1.sh"
if [ ! -f "${P1SH}" ]; then
	log_row FAILING; row_fails "9c writes:  FAILING, cannot find ${P1SH}"
else
	# ---- 9c. gate/p1.sh writes RUNNING and removes it ----
	# The definition and the calls of each function are counted apart, because a
	# function that is never called is still there for a grep. The counts end in
	# `|| true`: grep exits 1 when it finds nothing, and under set -e that would
	# end the script inside the row that has to report it.
	def_write=$(grep -cE '^write_running\(\) \{' "${P1SH}" || true)
	def_remove=$(grep -cE '^remove_running\(\) \{' "${P1SH}" || true)
	call_write=$(grep -cE '^[[:space:]]*write_running[[:space:]]*$' "${P1SH}" || true)
	call_remove=$(grep -cE '^[[:space:]]+remove_running[[:space:]]*$' "${P1SH}" || true)
	after_mkdir=$(grep -A2 'mkdir -p "${OUT_LOCAL}"' "${P1SH}" | grep -cE '^[[:space:]]*write_running[[:space:]]*$' || true)
	# A body that begins with `return 0` turns the function off and leaves
	# both counts as they were.
	body_write=$(awk '/^write_running\(\) \{/{f=1;next} f&&NF{print;exit}' "${P1SH}" || true)
	body_remove=$(awk '/^remove_running\(\) \{/{f=1;next} f&&NF{print;exit}' "${P1SH}" || true)
	if [ "${def_write}" -eq 1 ] && [ "${def_remove}" -eq 1 ] \
		&& [ "${call_write}" -ge 1 ] && [ "${call_remove}" -ge 1 ] && [ "${after_mkdir}" -ge 1 ] \
		&& ! printf '%s' "${body_write}" | grep -qE '^[[:space:]]*return 0[[:space:]]*$' \
		&& ! printf '%s' "${body_remove}" | grep -qE '^[[:space:]]*return 0[[:space:]]*$'; then
		log_row OK; echo "9c writes:  OK, gate/p1.sh writes RUNNING after it makes the folder, and removes it"
	else
		log_row FAILING; row_fails "9c writes:  FAILING, defined ${def_write}/${def_remove}, called ${call_write}/${call_remove}, after the mkdir ${after_mkdir}"
	fi
fi

# ---- 9d. a folder that holds only the RUNNING of a dead process ----
# The recipe must not count RUNNING when it asks whether a folder is
# empty. If it did, this folder could be neither sealed nor deleted. The
# row tests the condition of the Makefile; gate/p1.sh has three more like
# it, which nothing here runs.
set_up
rm -rf gate/out/p1-no-seal gate/out/p2-no-seal
sleep 0 &
gone_pid=$!
wait "${gone_pid}" 2>/dev/null || true
mkdir -p gate/out/p1-20260907T0000Z-1
printf 'pid: %s\n' "${gone_pid}" > gate/out/p1-20260907T0000Z-1/RUNNING
rc=0
make clean >/dev/null 2>&1 || rc=$?
if [ "${rc}" -eq 0 ] && [ "$(there_is gate/out/p1-20260907T0000Z-1)" = no ]; then
	log_row OK; echo "9d only:    OK, a folder that holds only the RUNNING of a dead process is deleted"
else
	log_row FAILING; row_fails "9d only:    FAILING, a folder that holds only a dead RUNNING is still there; status ${rc}"
fi

# ---- 10. a dead run does not stop the cleaning, and is named ----
# The pid belongs to a process that was started and has ended.
set_up
rm -rf gate/out/p1-no-seal gate/out/p2-no-seal
sleep 0 &
dead_pid=$!
wait "${dead_pid}" 2>/dev/null || true
mkdir -p gate/out/p2-local-leftover
printf 'what a dead run wrote\n' > gate/out/p2-local-leftover/data.txt
printf 'pid: %s\nrun: p2-local-leftover\nstarted: test\n' "${dead_pid}" > gate/out/p2-local-leftover/RUNNING
rc=0
output=$(make clean 2>&1) || rc=$?
if [ "${rc}" -eq 0 ] && [ "$(there_is gate/out/p2-local-leftover)" = no ] \
	&& printf '%s' "${output}" | grep -q 'did not finish'; then
	log_row OK; echo "10 dead:    OK, a dead run does not stop it, and is named and deleted"
else
	log_row FAILING; row_fails "10 dead:    FAILING, what a dead run left was not deleted, or not named; status ${rc}"
fi

# ---- 12. UNSEALED_OK=1 does not reach a live run ----
# UNSEALED_OK=1 allows a finished artifact with no seal to be deleted. A run
# under way needs a permission of its own.
set_up
rm -rf gate/out/p1-no-seal gate/out/p2-no-seal
mkdir -p gate/out/p2-local-running
printf 'half written\n' > gate/out/p2-local-running/data.txt
sleep 120 &
watchdog_pid=$!
printf 'pid: %s\nrun: p2-local-running\nstarted: test\n' "${watchdog_pid}" > gate/out/p2-local-running/RUNNING
rc=0
make clean UNSEALED_OK=1 >/dev/null 2>&1 || rc=$?
if [ "${rc}" -ne 0 ] && [ "$(there_is gate/out/p2-local-running/data.txt)" = yes ]; then
	log_row OK; echo "12 permit:  OK, UNSEALED_OK=1 does not reach a live run"
else
	log_row FAILING; row_fails "12 permit:  FAILING, UNSEALED_OK=1 deleted a live run; status ${rc}"
fi
rc=0
make clean KILL_RUNNING_OK=1 >/dev/null 2>&1 || rc=$?
if [ "${rc}" -eq 0 ] && [ "$(there_is gate/out/p2-local-running)" = no ]; then
	log_row OK; echo "12b own:    OK, KILL_RUNNING_OK=1 does"
else
	log_row FAILING; row_fails "12b own:    FAILING, KILL_RUNNING_OK=1 left the live run there; status ${rc}"
fi
kill "${watchdog_pid}" 2>/dev/null || true
wait "${watchdog_pid}" 2>/dev/null || true

# ---- the altered Makefiles of the red rows ----
# If an edit stopped matching, its copy would be the Makefile itself and
# the red row would test the good guard. Each copy is compared with the
# original before it runs.
#
# The first copy loses only the refusal. The second loses both lines that ask
# for SEALED, the one that keeps the folder and the one inside the refusal; its
# row runs with UNSEALED_OK=1, so what it tests is the first. The one of row 8
# asks for p1-* and nothing else.
awk '
	/^clean:$/           { print; inside = 1; next }
	inside && /^\ttest ! -d gate\/out \|\| find gate\/out/ { inside = 0 }
	inside               { next }
	                     { print }
' Makefile > Makefile-no-refusal
grep -v '! -exec test -e {}/SEALED' Makefile > Makefile-no-keeping

cat > no-running.awk <<'AWK'
/if \[ -n "\$\$alive" \]/ { sub(/\$\$alive/, "") }
{ print }
AWK
awk -f no-running.awk Makefile > Makefile-no-running

cat > back-to-p1.awk <<'AWK'
/-name .p\[0-9\]-local-/ { print "\t\t\t-name \"p1-*\" ! -name \"p1-local-*\" \\"; next }
{ print }
AWK
awk -f back-to-p1.awk Makefile > Makefile-p1-only

for m in Makefile-no-refusal Makefile-no-keeping Makefile-p1-only Makefile-no-running; do
	if cmp -s Makefile "${m}"; then
		echo "test: ${m} came out the same as the Makefile, so its red row would test nothing" >&2
		echo "test: the recipe of make clean has changed and the edit no longer matches it" >&2
		exit 1
	fi
done

# ---- 6. red: without the refusal ----
set_up
rc=0
make -f Makefile-no-refusal clean >/dev/null 2>&1 || rc=$?
if [ "${rc}" -eq 0 ] && [ "$(there_is gate/out/p1-no-seal)" = no ]; then
	log_row OK; echo "6 red:      OK, without the refusal the unsealed artifact goes and make clean exits 0"
else
	log_row FAILING; row_fails "6 red:      FAILING, the unsealed artifact stays without the refusal, so row 1 shows nothing"
fi

# ---- 7. red: without the condition that keeps the sealed ones ----
set_up
make -f Makefile-no-keeping clean UNSEALED_OK=1 >/dev/null 2>&1 || true
if [ "$(there_is gate/out/p1-sealed)" = no ]; then
	log_row OK; echo "7 red:      OK, without the condition for the seal the sealed artifact goes"
else
	log_row FAILING; row_fails "7 red:      FAILING, the sealed artifact stays without its condition, so row 2 shows nothing"
fi

# ---- 8. red: with the guard that looks at p1-* alone ----
# The p1 folder is taken out, so that the refusal does not come from it.
set_up
rm -rf gate/out/p1-no-seal
rc=0
make -f Makefile-p1-only clean >/dev/null 2>&1 || rc=$?
if [ "${rc}" -eq 0 ] && [ "$(there_is gate/out/p2-no-seal)" = no ]; then
	log_row OK; echo "8 red:      OK, with a guard for p1-* alone the unsealed p2-<run id> goes"
else
	log_row FAILING; row_fails "8 red:      FAILING, the p2-<run id> stays with a guard for p1-* alone, so row 5b shows nothing; status ${rc}"
fi

# ---- 11. red: without the refusal for RUNNING ----
set_up
rm -rf gate/out/p1-no-seal gate/out/p2-no-seal
mkdir -p gate/out/p2-local-running
printf 'half written\n' > gate/out/p2-local-running/data.txt
sleep 120 &
live_pid2=$!
printf 'pid: %s\nrun: p2-local-running\nstarted: test\n' "${live_pid2}" > gate/out/p2-local-running/RUNNING
rc=0
make -f Makefile-no-running clean >/dev/null 2>&1 || rc=$?
if [ "${rc}" -eq 0 ] && [ "$(there_is gate/out/p2-local-running)" = no ]; then
	log_row OK; echo "11 red:     OK, without the refusal for RUNNING the folder of a live run goes"
else
	log_row FAILING; row_fails "11 red:     FAILING, the live run stays without that refusal, so row 9 shows nothing; status ${rc}"
fi
kill "${live_pid2}" 2>/dev/null || true
wait "${live_pid2}" 2>/dev/null || true

# ---- 13 to 13h. two benches of gate/p2-guard-test.sh never run at once ----
#
# Two copies at once would fight for the same ports, and each row lost that way
# costs a whole rehearsal and reads as a defect of the gate. The rows look at
# both sides: a bench has to refuse while another one is alive, and what a dead
# one left must not stop it.
BENCH="${HERE}/p2-guard-test.sh"
# Without the bench, every row of this block fails here under its own
# name. A list that left one out would lose it with no failure and no
# change in the count, and going on with an empty path would end this
# script half way under set -e.
BENCH_OK=1
if [ ! -x "${BENCH}" ]; then
	BENCH_OK=0
	log_row FAILING; row_fails "13 bench:   FAILING, cannot find ${BENCH}"
	log_row FAILING; row_fails "13a file:   FAILING, there is no bench to measure"
	log_row FAILING; row_fails "13b killed: FAILING, there is no bench to measure"
	log_row FAILING; row_fails "13c red:    FAILING, there is no bench to measure"
	log_row FAILING; row_fails "13d leaves: FAILING, there is no bench to measure"
	log_row FAILING; row_fails "13e red:    FAILING, there is no bench to measure"
	log_row FAILING; row_fails "13f eight:  FAILING, there is no bench to measure"
	log_row FAILING; row_fails "13g window: FAILING, there is no bench to measure"
	log_row FAILING; row_fails "13h red:    FAILING, there is no bench to measure"
fi

if [ "${BENCH_OK}" -eq 1 ]; then
	wait_for_line() {
		# wait_for_line <file> <pattern> <seconds>: waits for the pattern to
		# appear in the file. Returns 0 if it appeared in time and 1 if not.
		wait_i=0
		while [ "${wait_i}" -lt "$(( $3 * 10 ))" ]; do
			if [ -f "$1" ] && grep -q "$2" "$1" 2>/dev/null; then return 0; fi
			sleep 0.1
			wait_i=$((wait_i + 1))
		done
		return 1
	}

	# ---- the start of the bench, without a rehearsal ----
	#
	# The rows below run the real start of gate/p2-guard-test.sh, cut where
	# release_lock ends, with its lock in a file of this folder. That takes the
	# real lock and starts no node, and it leaves alone a bench that is running
	# somewhere else on this machine.
	#
	# Each copy says when it got past the start, stays there while the file
	# named in STAY exists, and lets the lock go. Its sleep runs without
	# descriptor 9, or it would keep the lock of a copy that was killed. The
	# copies are:
	#
	#   whole      as it is
	#   noguard    without the refusal
	#   norelease  without the step that lets the lock go
	#   window     stops between opening the file and taking the lock, while
	#              the file named in WAIT exists
	#   nolook     the same, and does not look at the name of the file
	LOCK="${WORK}/lock"
	prologue_end=$(grep -n '^}' "${BENCH}" | awk -F: '$1 > '"$(grep -n '^release_lock() {' "${BENCH}" | cut -d: -f1)"' {print $1; exit}')
	# GATE_DIR is set by hand, since the copy is not next to gate/p2.sh.
	{
		sed -n "1,${prologue_end}p" "${BENCH}" \
			| sed "s|\${TMPDIR:-/tmp}/naylamp-p2-bench.lock|${LOCK}|" \
			| sed "s|^GATE_DIR=.*|GATE_DIR=\"${HERE}\"|"
		printf '%s\n' 'echo "COPY: got past the start, pid $$"' \
			'while [ -e "${STAY:-/nonexistent}" ]; do sleep 0.1 9>&-; done' \
			'release_lock' 'echo "COPY: lock released"'
	} > "${WORK}/whole.sh"
	sed 's|^if \[ "${rc_lock}" -eq 4 \]; then$|if false; then|; s|^elif \[ "${rc_lock}" -ne 0 \]; then$|elif false; then|' "${WORK}/whole.sh" > "${WORK}/noguard.sh"
	sed 's|^release_lock$|: # taken out on purpose|' "${WORK}/whole.sh" > "${WORK}/norelease.sh"
	awk '{ print } /^\texec 9>>/ { print "\techo \"COPY: opened the file\"; while [ -e \"${WAIT:-/nonexistent}\" ]; do sleep 0.1 9>&-; done" }' "${WORK}/whole.sh" > "${WORK}/window.sh"
	sed 's|^sys.exit(0 if (by_name.*|sys.exit(0)|; s|^    sys.exit(3)$|    sys.exit(0)|' "${WORK}/window.sh" > "${WORK}/nolook.sh"
	copies_wrong=""
	for c in noguard norelease window; do
		cmp -s "${WORK}/whole.sh" "${WORK}/${c}.sh" && copies_wrong="${copies_wrong} ${c}"
	done
	cmp -s "${WORK}/window.sh" "${WORK}/nolook.sh" && copies_wrong="${copies_wrong} nolook"
	if [ -n "${copies_wrong}" ]; then
		echo "test: these copies of the bench came out without their change:${copies_wrong}" >&2
		exit 1
	fi
	past_the_start() { cat "$@" 2>/dev/null | grep -c "got past the start" || true; }

	# How many folders of that bench there are. find ends well when there are none.
	bench_folders() { find "${TMPDIR:-/tmp}/" -maxdepth 1 -name 'naylamp-p2-guard-2*' | wc -l | tr -d ' '; }

	# 13: with another bench alive, it refuses and makes no folder
	: > "${WORK}/stay"
	STAY="${WORK}/stay" bash "${WORK}/whole.sh" > "${WORK}/a13-bait.txt" 2>&1 &
	pid_bait=$!
	wait_for_line "${WORK}/a13-bait.txt" "got past the start" 15 || true
	dirs_before=$(bench_folders)
	rc=0
	output_b="$(bash "${WORK}/whole.sh" 2>&1)" || rc=$?
	dirs_after=$(bench_folders)
	if [ "${rc}" -eq 2 ] && [ "${dirs_before}" = "${dirs_after}" ] \
	   && echo "${output_b}" | grep -q "another bench is already running, pid ${pid_bait}\$" \
	   && ! echo "${output_b}" | grep -q "got past the start"; then
		log_row OK; echo "13 bench:   OK, with another bench alive it exits 2, names its pid and makes no folder"
	else
		log_row FAILING; row_fails "13 bench:   FAILING, status ${rc}, folders ${dirs_before} before and ${dirs_after} after"
	fi
	# 13a: and the file of the live bench is as it was
	if grep -q "^pid: ${pid_bait}\$" "${LOCK}" 2>/dev/null; then
		log_row OK; echo "13a file:   OK, and the file of the live one is as it was"
	else
		log_row FAILING; row_fails "13a file:   FAILING, the file of the live one, pid ${pid_bait}, has changed or is gone"
	fi

	# 13b: a bench that was killed leaves its file, and the next one goes on
	kill -9 "${pid_bait}" 2>/dev/null || true
	wait "${pid_bait}" 2>/dev/null || true
	remains="$(there_is "${LOCK}")"
	output_b="$(bash "${WORK}/whole.sh" 2>&1)" || true
	if [ "${remains}" = yes ] && echo "${output_b}" | grep -q "got past the start"; then
		log_row OK; echo "13b killed: OK, the file of a bench that was killed does not stop the next one"
	else
		log_row FAILING; row_fails "13b killed: FAILING, file left by the one that was killed: ${remains}; the next one said [${output_b}]"
	fi

	# 13c, red: without the refusal, the second bench goes on with the first one
	# alive
	: > "${WORK}/stay"
	STAY="${WORK}/stay" bash "${WORK}/whole.sh" > "${WORK}/a13c-bait.txt" 2>&1 &
	pid_bait=$!
	wait_for_line "${WORK}/a13c-bait.txt" "got past the start" 15 || true
	output_c="$(bash "${WORK}/noguard.sh" 2>&1)" || true
	if echo "${output_c}" | grep -q "got past the start"; then
		log_row OK; echo "13c red:    OK, without the refusal the second bench goes on with the first one alive"
	else
		log_row FAILING; row_fails "13c red:    FAILING, it stops without the refusal, so row 13 shows nothing"
	fi
	rm -f "${WORK}/stay"
	wait "${pid_bait}" 2>/dev/null || true

	# 13d: a bench that ends leaves no file
	rm -f "${LOCK}"
	output_d="$(bash "${WORK}/whole.sh" 2>&1)" || true
	if echo "${output_d}" | grep -q "COPY: lock released" && [ ! -e "${LOCK}" ]; then
		log_row OK; echo "13d leaves: OK, a bench that ends leaves no file"
	else
		log_row FAILING; row_fails "13d leaves: FAILING, file there: $(there_is "${LOCK}")"
	fi

	# 13e, red: without that step, the file outlives the bench
	bash "${WORK}/norelease.sh" > "${WORK}/a13e.txt" 2>&1 || true
	if [ -e "${LOCK}" ]; then
		log_row OK; echo "13e red:    OK, without that step the file outlives the bench"
	else
		log_row FAILING; row_fails "13e red:    FAILING, the file goes without that step, so row 13d shows nothing"
	fi

	# 13f: eight that start at the same moment, over a file that a dead one left.
	# The first one stays until the eight have ended or refused.
	printf 'pid: 999999\nrun: test\nstarted: test\n' > "${LOCK}"
	: > "${WORK}/stay"
	eight_pids=""
	for i in 1 2 3 4 5 6 7 8; do
		STAY="${WORK}/stay" bash "${WORK}/whole.sh" > "${WORK}/a13f-${i}.txt" 2>&1 &
		eight_pids="${eight_pids} $!"
	done
	wait_i=0
	while [ "$(cat "${WORK}"/a13f-[1-8].txt | grep -c "refusing to run" || true)" -lt 7 ] && [ "${wait_i}" -lt 150 ]; do
		sleep 0.1; wait_i=$((wait_i + 1))
	done
	rm -f "${WORK}/stay"
	# shellcheck disable=SC2086
	wait ${eight_pids} 2>/dev/null || true
	got_past=$(past_the_start "${WORK}"/a13f-[1-8].txt)
	if [ "${got_past}" -eq 1 ]; then
		log_row OK; echo "13f eight:  OK, of eight that start at once over an old file, one gets past"
	else
		log_row FAILING; row_fails "13f eight:  FAILING, of eight that start at once over an old file, ${got_past} got past"
	fi

	# 13g: a bench opens the file of another one, which then ends and removes it. A
	# third makes a new file and takes the lock. The first one now locks a file
	# with no name, and has to find that out. 13h, red: without looking at the
	# name, two of them are running.
	through_the_window() {
		# through_the_window <copy>: prints how many of the last two are
		# running.
		rm -f "${LOCK}"
		: > "${WORK}/stay1"; : > "${WORK}/stay3"; : > "${WORK}/wait"
		STAY="${WORK}/stay1" bash "${WORK}/whole.sh" > "$1-1.txt" 2>&1 &
		p1=$!
		wait_for_line "$1-1.txt" "got past the start" 15 || true
		STAY="${WORK}/stay3" WAIT="${WORK}/wait" bash "$1" > "$1-2.txt" 2>&1 &
		p2=$!
		wait_for_line "$1-2.txt" "opened the file" 15 || true
		rm -f "${WORK}/stay1"
		wait "${p1}" 2>/dev/null || true
		STAY="${WORK}/stay3" bash "${WORK}/whole.sh" > "$1-3.txt" 2>&1 &
		p3=$!
		wait_for_line "$1-3.txt" "got past the start" 15 || true
		rm -f "${WORK}/wait"
		wait_for_line "$1-2.txt" "got past the start\|refusing to run" 15 || true
		rm -f "${WORK}/stay3"
		wait "${p2}" "${p3}" 2>/dev/null || true
		past_the_start "$1-2.txt" "$1-3.txt"
	}
	got_past=$(through_the_window "${WORK}/window.sh")
	if [ "${got_past}" -eq 1 ]; then
		log_row OK; echo "13g window: OK, a bench that locked a file with no name begins again, and refuses"
	else
		log_row FAILING; row_fails "13g window: FAILING, ${got_past} of the two got past"
	fi
	got_past=$(through_the_window "${WORK}/nolook.sh")
	if [ "${got_past}" -eq 2 ]; then
		log_row OK; echo "13h red:    OK, without looking at the name both got past"
	else
		log_row FAILING; row_fails "13h red:    FAILING, without looking at the name ${got_past} got past, so row 13g shows nothing"
	fi
fi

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
if [ "${n_failing}" -ne "${failing}" ]; then
	echo "test: the log has ${n_failing} failures and the counter ${failing}" >&2
	exit 1
fi
[ "${failing}" -eq 0 ] || { echo "test: ${failing} failed" >&2; exit 1; }
echo "test: make clean keeps what is sealed and what is running, and two benches never run at once"
