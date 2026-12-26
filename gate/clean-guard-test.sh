#!/bin/sh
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

set -eu

# The first line names the bench, which tells a saved run from a
# text that quotes its rows.
echo "BENCH: clean-guard-test"

. "$(dirname "$0")/environment.sh"

AQUI=$(cd "$(dirname "$0")" && pwd)
RAIZ_REPO=$(cd "${AQUI}/.." && pwd)
MAKEFILE_REAL="${RAIZ_REPO}/Makefile"
[ -f "${MAKEFILE_REAL}" ] || { echo "test: cannot find ${MAKEFILE_REAL}" >&2; exit 2; }

CAJON=$(mktemp -d "${TMPDIR:-/tmp}/clean-guard-test.XXXXXX")
# Each row leaves a line in ROW_LOG, and the total at the end is counted from
# it.
#
# In bash 3.2 a script that stops under set -e or set -u exits through an EXIT
# trap with status 0, so COMPLETO says whether the run reached its total.
ROW_LOG="${CAJON}/bench-rows"
: > "${ROW_LOG}"
anota_fila() { printf '%s\n' "$1" >> "${ROW_LOG}"; }
COMPLETO=0
limpia_y_cierra() {
	if [ "${COMPLETO}" -ne 1 ]; then
		echo "test: stopped before its total, so the rows above are not a result" >&2
		rm -rf -- "$CAJON" 2>/dev/null || true
		exit 1
	fi
	rm -rf -- "$CAJON" 2>/dev/null || true
}
trap limpia_y_cierra EXIT

cp "${MAKEFILE_REAL}" "${CAJON}/Makefile"

# This script runs a recipe that deletes, so it first checks that it
# stands in its own folder. A cd that fails would leave `make clean`
# pointing at the repository.
cd "${CAJON}"
if [ "$(pwd -P)" != "$(cd "${CAJON}" && pwd -P)" ] || [ "$(pwd -P)" = "${RAIZ_REPO}" ]; then
	echo "test: refusing to run: this is not the folder of the test" >&2
	exit 1
fi
[ ! -d "${CAJON}/engine" ] || { echo "test: refusing to run: the folder of the test looks like the repository" >&2; exit 1; }

monta() {
	rm -rf gate scale_result.txt
	mkdir -p gate/out/certs
	printf 'a certificate to keep\n' > gate/out/certs/ca.pem
	printf 'the console of the run\n' > gate/out/consola.log
	mkdir -p gate/out/p1-sellada
	printf 'what a sealed run wrote\n' > gate/out/p1-sellada/dato.txt
	printf 'the table of the recall cites it\n' > gate/out/p1-sellada/SEALED
	mkdir -p gate/out/p1-sin-sello
	printf 'what a run with no seal wrote\n' > gate/out/p1-sin-sello/dato.txt
	mkdir -p gate/out/p1-local-ensayo
	printf 'a rehearsal\n' > gate/out/p1-local-ensayo/dato.txt
	mkdir -p gate/out/p2-sin-sello
	printf 'what a run of Phase 2 with no seal wrote\n' > gate/out/p2-sin-sello/dato.txt
	mkdir -p gate/out/p2-local-ensayo
	printf 'a rehearsal of Phase 2\n' > gate/out/p2-local-ensayo/dato.txt
	mkdir -p gate/out/p1-vacia
	printf 'a loose file\n' > gate/out/suelto.log.txt
	printf 'x\n' > scale_result.txt
}
hay()   { [ -e "$1" ] && echo yes || echo no; }
n_en()  { ls "$1" 2>/dev/null | wc -l | tr -d ' '; }

fallos=0
mal() { echo "$1" >&2; fallos=$((fallos + 1)); }

# ---- 1. it refuses, and deletes nothing ----
monta
rc=0
make clean >/dev/null 2>&1 || rc=$?
if [ "${rc}" -eq 0 ]; then
	anota_fila FAILING; mal "1 refuses:  FAILING, make clean exited 0 with an unsealed artifact there"
elif [ "$(n_en gate/out/p1-sellada)" -eq 2 ] && [ "$(n_en gate/out/p1-sin-sello)" -eq 1 ] \
	&& [ "$(n_en gate/out/p2-sin-sello)" -eq 1 ] \
	&& [ "$(hay gate/out/suelto.log.txt)" = yes ] && [ "$(hay scale_result.txt)" = yes ]; then
	anota_fila OK; echo "1 refuses:  OK, it exits ${rc} and deletes nothing, not even what it would clean"
else
	anota_fila FAILING; mal "1 refuses:  FAILING, it refused and still deleted something"
fi

# ---- 2. with UNSEALED_OK=1, the sealed artifact survives ----
monta
make clean UNSEALED_OK=1 >/dev/null 2>&1 || mal "2 keeps:    FAILING, make clean UNSEALED_OK=1 did not end well"
if [ "$(n_en gate/out/p1-sellada)" -eq 2 ]; then
	anota_fila OK; echo "2 keeps:    OK, the sealed artifact is still there with its two files"
else
	anota_fila FAILING; mal "2 keeps:    FAILING, the sealed artifact has $(n_en gate/out/p1-sellada) files and not 2"
fi

# ---- 3. what has to go, goes ----
if [ "$(hay gate/out/p1-sin-sello)" = no ] && [ "$(hay gate/out/p2-sin-sello)" = no ] \
	&& [ "$(hay scale_result.txt)" = no ]; then
	anota_fila OK; echo "3 deletes:  OK, what has no seal is gone, so row 2 does not pass because nothing is deleted"
else
	anota_fila FAILING; mal "3 deletes:  FAILING, with UNSEALED_OK=1 something with no seal is still there"
fi

# ---- 3b. the two exceptions that need no seal ----
if [ "$(hay gate/out/certs/ca.pem)" = yes ] && [ "$(hay gate/out/consola.log)" = yes ]; then
	anota_fila OK; echo "3b exempt:  OK, the certificates and the *.log files of the first level stay with no seal"
else
	anota_fila FAILING; mal "3b exempt:  FAILING, the certificates or a *.log file are gone"
fi

# ---- 4. an empty artifact folder does not stop it ----
monta
rm -rf gate/out/p1-sin-sello gate/out/p1-local-ensayo
rm -rf gate/out/p2-sin-sello gate/out/p2-local-ensayo
rc=0
make clean >/dev/null 2>&1 || rc=$?
if [ "${rc}" -eq 0 ]; then
	anota_fila OK; echo "4 empty:    OK, an empty artifact folder does not stop it"
else
	anota_fila FAILING; mal "4 empty:    FAILING, it refused with ${rc} over an empty folder"
fi

# ---- 5. a rehearsal does not stop it, and is deleted ----
monta
rm -rf gate/out/p1-sin-sello gate/out/p2-sin-sello
rc=0
make clean >/dev/null 2>&1 || rc=$?
if [ "${rc}" -ne 0 ]; then
	anota_fila FAILING; mal "5 local:    FAILING, it refused over a rehearsal"
elif [ "$(hay gate/out/p1-local-ensayo)" = no ] && [ "$(hay gate/out/p2-local-ensayo)" = no ] \
	&& [ "$(n_en gate/out/p1-sellada)" -eq 2 ]; then
	anota_fila OK; echo "5 local:    OK, neither p1-local-* nor p2-local-* stops it, and both are gone"
else
	anota_fila FAILING; mal "5 local:    FAILING, a rehearsal is still there, or the sealed artifact is not"
fi

# ---- 5b. a p2-<run id> stops it by itself ----
# The p1 folder is taken out first. With it there, this row would pass
# for the reason of row 1.
monta
rm -rf gate/out/p1-sin-sello
rc=0
make clean >/dev/null 2>&1 || rc=$?
if [ "${rc}" -ne 0 ] && [ "$(n_en gate/out/p2-sin-sello)" -eq 1 ]; then
	anota_fila OK; echo "5b p2:      OK, a p2-<run id> with no seal stops it by itself"
else
	anota_fila FAILING; mal "5b p2:      FAILING, a p2-<run id> with no seal did not stop it; status ${rc}"
fi

# ---- 5c. a phase that does not exist, to tell a shape from a list ----
# Nothing in this tree writes gate/out/p3-*. A guard that kept a list of
# phases would fail this row.
monta
rm -rf gate/out/p1-sin-sello gate/out/p2-sin-sello
mkdir -p gate/out/p3-20260906T0000Z-1
printf 'what a run of a later phase would write\n' > gate/out/p3-20260906T0000Z-1/dato.txt
rc=0
make clean >/dev/null 2>&1 || rc=$?
if [ "${rc}" -ne 0 ] && [ "$(n_en gate/out/p3-20260906T0000Z-1)" -eq 1 ]; then
	anota_fila OK; echo "5c shape:   OK, a p3-<run id> stops it too, and no phase here writes one"
else
	anota_fila FAILING; mal "5c shape:   FAILING, a p3-<run id> did not stop it; status ${rc}"
fi

# ---- 9. a live run stops the cleaning ----
# The recipe asks the system with `kill -0` and not the file, so the pid has to
# be of a real process: a sleep, which is stopped when the row ends.
monta
rm -rf gate/out/p1-sin-sello gate/out/p2-sin-sello
mkdir -p gate/out/p2-local-encurso
printf 'half written\n' > gate/out/p2-local-encurso/dato.txt
sleep 120 &
pid_vivo=$!
printf 'pid: %s\nrun: p2-local-encurso\nstarted: test\n' "${pid_vivo}" > gate/out/p2-local-encurso/RUNNING
rc=0
salida=$(make clean 2>&1) || rc=$?
if [ "${rc}" -ne 0 ] && [ "$(hay gate/out/p2-local-encurso/dato.txt)" = yes ] \
	&& printf '%s' "${salida}" | grep -q 'still writing'; then
	anota_fila OK; echo "9 alive:    OK, a live run stops it, and its folder is still there"
else
	anota_fila FAILING; mal "9 alive:    FAILING, a RUNNING with a live pid did not stop it; status ${rc}"
fi
kill "${pid_vivo}" 2>/dev/null || true
wait "${pid_vivo}" 2>/dev/null || true

# ---- 9b. the same with a p1-local-* ----
# Row 5 shows that a p1-local-* with no RUNNING is deleted. This one shows that
# it is not while RUNNING names a live process.
#
# The row writes RUNNING itself, so row 9c looks at gate/p1.sh, which has to
# write it after it makes the folder and remove it when it cleans up.
monta
rm -rf gate/out/p1-sin-sello gate/out/p2-sin-sello
sleep 120 &
pid_p1=$!
printf 'pid: %s\nrun: p1-local-ensayo\nstarted: test\n' "${pid_p1}" > gate/out/p1-local-ensayo/RUNNING
rc=0
make clean >/dev/null 2>&1 || rc=$?
if [ "${rc}" -ne 0 ] && [ "$(hay gate/out/p1-local-ensayo/dato.txt)" = yes ]; then
	anota_fila OK; echo "9b p1:      OK, a live p1-local-* stops it too"
else
	anota_fila FAILING; mal "9b p1:      FAILING, a live p1-local-* did not stop it; status ${rc}"
fi
kill "${pid_p1}" 2>/dev/null || true
wait "${pid_p1}" 2>/dev/null || true

P1SH="${RAIZ_REPO}/gate/p1.sh"
if [ ! -f "${P1SH}" ]; then
	anota_fila FAILING; mal "9c writes:  FAILING, cannot find ${P1SH}"
else
	# ---- 9c. gate/p1.sh writes RUNNING and removes it ----
	# The definition and the calls of each function are counted apart, because a
	# function that is never called is still there for a grep. The counts end in
	# `|| true`: grep exits 1 when it finds nothing, and under set -e that would
	# end the script inside the row that has to report it.
	def_esc=$(grep -cE '^escribe_running\(\) \{' "${P1SH}" || true)
	def_ret=$(grep -cE '^retira_running\(\) \{' "${P1SH}" || true)
	lla_esc=$(grep -cE '^[[:space:]]*escribe_running[[:space:]]*$' "${P1SH}" || true)
	lla_ret=$(grep -cE '^[[:space:]]+retira_running[[:space:]]*$' "${P1SH}" || true)
	tras_mkdir=$(grep -A2 'mkdir -p "${OUT_LOCAL}"' "${P1SH}" | grep -cE '^[[:space:]]*escribe_running[[:space:]]*$' || true)
	# A body that begins with `return 0` turns the function off and leaves
	# both counts as they were.
	cuerpo_esc=$(awk '/^escribe_running\(\) \{/{f=1;next} f&&NF{print;exit}' "${P1SH}" || true)
	cuerpo_ret=$(awk '/^retira_running\(\) \{/{f=1;next} f&&NF{print;exit}' "${P1SH}" || true)
	if [ "${def_esc}" -eq 1 ] && [ "${def_ret}" -eq 1 ] \
		&& [ "${lla_esc}" -ge 1 ] && [ "${lla_ret}" -ge 1 ] && [ "${tras_mkdir}" -ge 1 ] \
		&& ! printf '%s' "${cuerpo_esc}" | grep -qE '^[[:space:]]*return 0[[:space:]]*$' \
		&& ! printf '%s' "${cuerpo_ret}" | grep -qE '^[[:space:]]*return 0[[:space:]]*$'; then
		anota_fila OK; echo "9c writes:  OK, gate/p1.sh writes RUNNING after it makes the folder, and removes it"
	else
		anota_fila FAILING; mal "9c writes:  FAILING, defined ${def_esc}/${def_ret}, called ${lla_esc}/${lla_ret}, after the mkdir ${tras_mkdir}"
	fi
fi

# ---- 9d. a folder that holds only the RUNNING of a dead process ----
# The recipe must not count RUNNING when it asks whether a folder is
# empty. If it did, this folder could be neither sealed nor deleted. The
# row tests the condition of the Makefile; gate/p1.sh has three more like
# it, which nothing here runs.
monta
rm -rf gate/out/p1-sin-sello gate/out/p2-sin-sello
sleep 0 &
pid_ido=$!
wait "${pid_ido}" 2>/dev/null || true
mkdir -p gate/out/p1-20260907T0000Z-1
printf 'pid: %s\n' "${pid_ido}" > gate/out/p1-20260907T0000Z-1/RUNNING
rc=0
make clean >/dev/null 2>&1 || rc=$?
if [ "${rc}" -eq 0 ] && [ "$(hay gate/out/p1-20260907T0000Z-1)" = no ]; then
	anota_fila OK; echo "9d only:    OK, a folder that holds only the RUNNING of a dead process is deleted"
else
	anota_fila FAILING; mal "9d only:    FAILING, a folder that holds only a dead RUNNING is still there; status ${rc}"
fi

# ---- 10. a dead run does not stop the cleaning, and is named ----
# The pid belongs to a process that was started and has ended.
monta
rm -rf gate/out/p1-sin-sello gate/out/p2-sin-sello
sleep 0 &
pid_muerto=$!
wait "${pid_muerto}" 2>/dev/null || true
mkdir -p gate/out/p2-local-resto
printf 'what a dead run wrote\n' > gate/out/p2-local-resto/dato.txt
printf 'pid: %s\nrun: p2-local-resto\nstarted: test\n' "${pid_muerto}" > gate/out/p2-local-resto/RUNNING
rc=0
salida=$(make clean 2>&1) || rc=$?
if [ "${rc}" -eq 0 ] && [ "$(hay gate/out/p2-local-resto)" = no ] \
	&& printf '%s' "${salida}" | grep -q 'did not finish'; then
	anota_fila OK; echo "10 dead:    OK, a dead run does not stop it, and is named and deleted"
else
	anota_fila FAILING; mal "10 dead:    FAILING, what a dead run left was not deleted, or not named; status ${rc}"
fi

# ---- 12. UNSEALED_OK=1 does not reach a live run ----
# UNSEALED_OK=1 allows a finished artifact with no seal to be deleted. A run
# under way needs a permission of its own.
monta
rm -rf gate/out/p1-sin-sello gate/out/p2-sin-sello
mkdir -p gate/out/p2-local-encurso
printf 'half written\n' > gate/out/p2-local-encurso/dato.txt
sleep 120 &
pid_valvula=$!
printf 'pid: %s\nrun: p2-local-encurso\nstarted: test\n' "${pid_valvula}" > gate/out/p2-local-encurso/RUNNING
rc=0
make clean UNSEALED_OK=1 >/dev/null 2>&1 || rc=$?
if [ "${rc}" -ne 0 ] && [ "$(hay gate/out/p2-local-encurso/dato.txt)" = yes ]; then
	anota_fila OK; echo "12 permit:  OK, UNSEALED_OK=1 does not reach a live run"
else
	anota_fila FAILING; mal "12 permit:  FAILING, UNSEALED_OK=1 deleted a live run; status ${rc}"
fi
rc=0
make clean KILL_RUNNING_OK=1 >/dev/null 2>&1 || rc=$?
if [ "${rc}" -eq 0 ] && [ "$(hay gate/out/p2-local-encurso)" = no ]; then
	anota_fila OK; echo "12b own:    OK, KILL_RUNNING_OK=1 does"
else
	anota_fila FAILING; mal "12b own:    FAILING, KILL_RUNNING_OK=1 left the live run there; status ${rc}"
fi
kill "${pid_valvula}" 2>/dev/null || true
wait "${pid_valvula}" 2>/dev/null || true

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
	/^clean:$/           { print; dentro = 1; next }
	dentro && /^\ttest ! -d gate\/out \|\| find gate\/out/ { dentro = 0 }
	dentro               { next }
	                     { print }
' Makefile > Makefile-sin-negativa
grep -v '! -exec test -e {}/SEALED' Makefile > Makefile-sin-preservar

cat > sin-running.awk <<'AWK'
/if \[ -n "\$\$alive" \]/ { sub(/\$\$alive/, "") }
{ print }
AWK
awk -f sin-running.awk Makefile > Makefile-sin-running

cat > rebobina-a-p1.awk <<'AWK'
/-name .p\[0-9\]-local-/ { print "\t\t\t-name \"p1-*\" ! -name \"p1-local-*\" \\"; next }
{ print }
AWK
awk -f rebobina-a-p1.awk Makefile > Makefile-solo-p1

for m in Makefile-sin-negativa Makefile-sin-preservar Makefile-solo-p1 Makefile-sin-running; do
	if cmp -s Makefile "${m}"; then
		echo "test: ${m} came out the same as the Makefile, so its red row would test nothing" >&2
		echo "test: the recipe of make clean has changed and the edit no longer matches it" >&2
		exit 1
	fi
done

# ---- 6. red: without the refusal ----
monta
rc=0
make -f Makefile-sin-negativa clean >/dev/null 2>&1 || rc=$?
if [ "${rc}" -eq 0 ] && [ "$(hay gate/out/p1-sin-sello)" = no ]; then
	anota_fila OK; echo "6 red:      OK, without the refusal the unsealed artifact goes and make clean exits 0"
else
	anota_fila FAILING; mal "6 red:      FAILING, the unsealed artifact stays without the refusal, so row 1 shows nothing"
fi

# ---- 7. red: without the condition that keeps the sealed ones ----
monta
make -f Makefile-sin-preservar clean UNSEALED_OK=1 >/dev/null 2>&1 || true
if [ "$(hay gate/out/p1-sellada)" = no ]; then
	anota_fila OK; echo "7 red:      OK, without the condition for the seal the sealed artifact goes"
else
	anota_fila FAILING; mal "7 red:      FAILING, the sealed artifact stays without its condition, so row 2 shows nothing"
fi

# ---- 8. red: with the guard that looks at p1-* alone ----
# The p1 folder is taken out, so that the refusal does not come from it.
monta
rm -rf gate/out/p1-sin-sello
rc=0
make -f Makefile-solo-p1 clean >/dev/null 2>&1 || rc=$?
if [ "${rc}" -eq 0 ] && [ "$(hay gate/out/p2-sin-sello)" = no ]; then
	anota_fila OK; echo "8 red:      OK, with a guard for p1-* alone the unsealed p2-<run id> goes"
else
	anota_fila FAILING; mal "8 red:      FAILING, the p2-<run id> stays with a guard for p1-* alone, so row 5b shows nothing; status ${rc}"
fi

# ---- 11. red: without the refusal for RUNNING ----
monta
rm -rf gate/out/p1-sin-sello gate/out/p2-sin-sello
mkdir -p gate/out/p2-local-encurso
printf 'half written\n' > gate/out/p2-local-encurso/dato.txt
sleep 120 &
pid_vivo2=$!
printf 'pid: %s\nrun: p2-local-encurso\nstarted: test\n' "${pid_vivo2}" > gate/out/p2-local-encurso/RUNNING
rc=0
make -f Makefile-sin-running clean >/dev/null 2>&1 || rc=$?
if [ "${rc}" -eq 0 ] && [ "$(hay gate/out/p2-local-encurso)" = no ]; then
	anota_fila OK; echo "11 red:     OK, without the refusal for RUNNING the folder of a live run goes"
else
	anota_fila FAILING; mal "11 red:     FAILING, the live run stays without that refusal, so row 9 shows nothing; status ${rc}"
fi
kill "${pid_vivo2}" 2>/dev/null || true
wait "${pid_vivo2}" 2>/dev/null || true

# ---- 13 to 13h. two benches of gate/p2-guard-test.sh never run at once ----
#
# Two copies at once would fight for the same ports, and each row lost that way
# costs a whole rehearsal and reads as a defect of the gate. The rows look at
# both sides: a bench has to refuse while another one is alive, and what a dead
# one left must not stop it.
BANCO="${AQUI}/p2-guard-test.sh"
# Without the bench, every row of this block fails here under its own
# name. A list that left one out would lose it with no failure and no
# change in the count, and going on with an empty path would end this
# script half way under set -e.
BANCO_OK=1
if [ ! -x "${BANCO}" ]; then
	BANCO_OK=0
	anota_fila FAILING; mal "13 bench:   FAILING, cannot find ${BANCO}"
	anota_fila FAILING; mal "13a file:   FAILING, there is no bench to measure"
	anota_fila FAILING; mal "13b killed: FAILING, there is no bench to measure"
	anota_fila FAILING; mal "13c red:    FAILING, there is no bench to measure"
	anota_fila FAILING; mal "13d leaves: FAILING, there is no bench to measure"
	anota_fila FAILING; mal "13e red:    FAILING, there is no bench to measure"
	anota_fila FAILING; mal "13f eight:  FAILING, there is no bench to measure"
	anota_fila FAILING; mal "13g window: FAILING, there is no bench to measure"
	anota_fila FAILING; mal "13h red:    FAILING, there is no bench to measure"
fi

if [ "${BANCO_OK}" -eq 1 ]; then
	espera_linea() {
		# espera_linea <file> <pattern> <seconds>: waits for the pattern to
		# appear in the file. Returns 0 if it appeared in time and 1 if not.
		espera_i=0
		while [ "${espera_i}" -lt "$(( $3 * 10 ))" ]; do
			if [ -f "$1" ] && grep -q "$2" "$1" 2>/dev/null; then return 0; fi
			sleep 0.1
			espera_i=$((espera_i + 1))
		done
		return 1
	}

	# ---- the start of the bench, without a rehearsal ----
	#
	# The rows below run the real start of gate/p2-guard-test.sh, cut where
	# suelta_cerrojo ends, with its lock in a file of this folder. That takes the
	# real lock and starts no node, and it leaves alone a bench that is running
	# somewhere else on this machine.
	#
	# Each copy says when it got past the start, stays there while the file
	# named in QUEDA exists, and lets the lock go. Its sleep runs without
	# descriptor 9, or it would keep the lock of a copy that was killed. The
	# copies are:
	#
	#   entero      as it is
	#   singuarda   without the refusal
	#   sinsoltar   without the step that lets the lock go
	#   ventana     stops between opening the file and taking the lock, while
	#               the file named in ESPERA exists
	#   sinmirar    the same, and does not look at the name of the file
	CERR="${CAJON}/cerrojo"
	fin_prologo=$(grep -n '^}' "${BANCO}" | awk -F: '$1 > '"$(grep -n '^suelta_cerrojo() {' "${BANCO}" | cut -d: -f1)"' {print $1; exit}')
	# GATE_DIR is set by hand, since the copy is not next to gate/p2.sh.
	{
		sed -n "1,${fin_prologo}p" "${BANCO}" \
			| sed "s|\${TMPDIR:-/tmp}/naylamp-p2-bench.lock|${CERR}|" \
			| sed "s|^GATE_DIR=.*|GATE_DIR=\"${AQUI}\"|"
		printf '%s\n' 'echo "COPY: got past the start, pid $$"' \
			'while [ -e "${QUEDA:-/nonexistent}" ]; do sleep 0.1 9>&-; done' \
			'suelta_cerrojo' 'echo "COPY: lock released"'
	} > "${CAJON}/entero.sh"
	sed 's|^if \[ "${rc_cerrojo}" -eq 4 \]; then$|if false; then|; s|^elif \[ "${rc_cerrojo}" -ne 0 \]; then$|elif false; then|' "${CAJON}/entero.sh" > "${CAJON}/singuarda.sh"
	sed 's|^suelta_cerrojo$|: # taken out on purpose|' "${CAJON}/entero.sh" > "${CAJON}/sinsoltar.sh"
	awk '{ print } /^\texec 9>>/ { print "\techo \"COPY: opened the file\"; while [ -e \"${ESPERA:-/nonexistent}\" ]; do sleep 0.1 9>&-; done" }' "${CAJON}/entero.sh" > "${CAJON}/ventana.sh"
	sed 's|^sys.exit(0 if (con_nombre.*|sys.exit(0)|; s|^    sys.exit(3)$|    sys.exit(0)|' "${CAJON}/ventana.sh" > "${CAJON}/sinmirar.sh"
	copias_mal=""
	for c in singuarda sinsoltar ventana; do
		cmp -s "${CAJON}/entero.sh" "${CAJON}/${c}.sh" && copias_mal="${copias_mal} ${c}"
	done
	cmp -s "${CAJON}/ventana.sh" "${CAJON}/sinmirar.sh" && copias_mal="${copias_mal} sinmirar"
	if [ -n "${copias_mal}" ]; then
		echo "test: these copies of the bench came out without their change:${copias_mal}" >&2
		exit 1
	fi
	pasaron() { cat "$@" 2>/dev/null | grep -c "got past the start" || true; }

	# 13: with another bench alive, it refuses and makes no folder
	: > "${CAJON}/queda"
	QUEDA="${CAJON}/queda" bash "${CAJON}/entero.sh" > "${CAJON}/a13-cebo.txt" 2>&1 &
	pid_cebo=$!
	espera_linea "${CAJON}/a13-cebo.txt" "got past the start" 15 || true
	antes_dirs=$(ls -d "${TMPDIR:-/tmp}"/naylamp-p2-guard-2* 2>/dev/null | wc -l | tr -d ' ')
	rc=0
	salida_b="$(bash "${CAJON}/entero.sh" 2>&1)" || rc=$?
	despues_dirs=$(ls -d "${TMPDIR:-/tmp}"/naylamp-p2-guard-2* 2>/dev/null | wc -l | tr -d ' ')
	if [ "${rc}" -eq 2 ] && [ "${antes_dirs}" = "${despues_dirs}" ] \
	   && echo "${salida_b}" | grep -q "another bench is already running, pid ${pid_cebo}\$" \
	   && ! echo "${salida_b}" | grep -q "got past the start"; then
		anota_fila OK; echo "13 bench:   OK, with another bench alive it exits 2, names its pid and makes no folder"
	else
		anota_fila FAILING; mal "13 bench:   FAILING, status ${rc}, folders ${antes_dirs} before and ${despues_dirs} after"
	fi
	# 13a: and the file of the live bench is as it was
	if grep -q "^pid: ${pid_cebo}\$" "${CERR}" 2>/dev/null; then
		anota_fila OK; echo "13a file:   OK, and the file of the live one is as it was"
	else
		anota_fila FAILING; mal "13a file:   FAILING, the file of the live one, pid ${pid_cebo}, has changed or is gone"
	fi

	# 13b: a bench that was killed leaves its file, and the next one goes on
	kill -9 "${pid_cebo}" 2>/dev/null || true
	wait "${pid_cebo}" 2>/dev/null || true
	quedo="$(hay "${CERR}")"
	salida_b="$(bash "${CAJON}/entero.sh" 2>&1)" || true
	if [ "${quedo}" = yes ] && echo "${salida_b}" | grep -q "got past the start"; then
		anota_fila OK; echo "13b killed: OK, the file of a bench that was killed does not stop the next one"
	else
		anota_fila FAILING; mal "13b killed: FAILING, file left by the one that was killed: ${quedo}; the next one said [${salida_b}]"
	fi

	# 13c, red: without the refusal, the second bench goes on with the first one
	# alive
	: > "${CAJON}/queda"
	QUEDA="${CAJON}/queda" bash "${CAJON}/entero.sh" > "${CAJON}/a13c-cebo.txt" 2>&1 &
	pid_cebo=$!
	espera_linea "${CAJON}/a13c-cebo.txt" "got past the start" 15 || true
	salida_c="$(bash "${CAJON}/singuarda.sh" 2>&1)" || true
	if echo "${salida_c}" | grep -q "got past the start"; then
		anota_fila OK; echo "13c red:    OK, without the refusal the second bench goes on with the first one alive"
	else
		anota_fila FAILING; mal "13c red:    FAILING, it stops without the refusal, so row 13 shows nothing"
	fi
	rm -f "${CAJON}/queda"
	wait "${pid_cebo}" 2>/dev/null || true

	# 13d: a bench that ends leaves no file
	rm -f "${CERR}"
	salida_d="$(bash "${CAJON}/entero.sh" 2>&1)" || true
	if echo "${salida_d}" | grep -q "COPY: lock released" && [ ! -e "${CERR}" ]; then
		anota_fila OK; echo "13d leaves: OK, a bench that ends leaves no file"
	else
		anota_fila FAILING; mal "13d leaves: FAILING, file there: $(hay "${CERR}")"
	fi

	# 13e, red: without that step, the file outlives the bench
	bash "${CAJON}/sinsoltar.sh" > "${CAJON}/a13e.txt" 2>&1 || true
	if [ -e "${CERR}" ]; then
		anota_fila OK; echo "13e red:    OK, without that step the file outlives the bench"
	else
		anota_fila FAILING; mal "13e red:    FAILING, the file goes without that step, so row 13d shows nothing"
	fi

	# 13f: eight that start at the same moment, over a file that a dead one left.
	# The first one stays until the eight have ended or refused.
	printf 'pid: 999999\nrun: test\nstarted: test\n' > "${CERR}"
	: > "${CAJON}/queda"
	pids_ocho=""
	for i in 1 2 3 4 5 6 7 8; do
		QUEDA="${CAJON}/queda" bash "${CAJON}/entero.sh" > "${CAJON}/a13f-${i}.txt" 2>&1 &
		pids_ocho="${pids_ocho} $!"
	done
	espera_i=0
	while [ "$(cat "${CAJON}"/a13f-[1-8].txt | grep -c "refusing to run" || true)" -lt 7 ] && [ "${espera_i}" -lt 150 ]; do
		sleep 0.1; espera_i=$((espera_i + 1))
	done
	rm -f "${CAJON}/queda"
	# shellcheck disable=SC2086
	wait ${pids_ocho} 2>/dev/null || true
	llegaron=$(pasaron "${CAJON}"/a13f-[1-8].txt)
	if [ "${llegaron}" -eq 1 ]; then
		anota_fila OK; echo "13f eight:  OK, of eight that start at once over an old file, one gets past"
	else
		anota_fila FAILING; mal "13f eight:  FAILING, of eight that start at once over an old file, ${llegaron} got past"
	fi

	# 13g: a bench opens the file of another one, which then ends and removes it. A
	# third makes a new file and takes the lock. The first one now locks a file
	# with no name, and has to find that out. 13h, red: without looking at the
	# name, two of them are running.
	por_la_ventana() {
		# por_la_ventana <copy>: prints how many of the last two are running.
		rm -f "${CERR}"
		: > "${CAJON}/queda1"; : > "${CAJON}/queda3"; : > "${CAJON}/espera"
		QUEDA="${CAJON}/queda1" bash "${CAJON}/entero.sh" > "$1-1.txt" 2>&1 &
		p1=$!
		espera_linea "$1-1.txt" "got past the start" 15 || true
		QUEDA="${CAJON}/queda3" ESPERA="${CAJON}/espera" bash "$1" > "$1-2.txt" 2>&1 &
		p2=$!
		espera_linea "$1-2.txt" "opened the file" 15 || true
		rm -f "${CAJON}/queda1"
		wait "${p1}" 2>/dev/null || true
		QUEDA="${CAJON}/queda3" bash "${CAJON}/entero.sh" > "$1-3.txt" 2>&1 &
		p3=$!
		espera_linea "$1-3.txt" "got past the start" 15 || true
		rm -f "${CAJON}/espera"
		espera_linea "$1-2.txt" "got past the start\|refusing to run" 15 || true
		rm -f "${CAJON}/queda3"
		wait "${p2}" "${p3}" 2>/dev/null || true
		pasaron "$1-2.txt" "$1-3.txt"
	}
	llegaron=$(por_la_ventana "${CAJON}/ventana.sh")
	if [ "${llegaron}" -eq 1 ]; then
		anota_fila OK; echo "13g window: OK, a bench that locked a file with no name begins again, and refuses"
	else
		anota_fila FAILING; mal "13g window: FAILING, ${llegaron} of the two got past"
	fi
	llegaron=$(por_la_ventana "${CAJON}/sinmirar.sh")
	if [ "${llegaron}" -eq 2 ]; then
		anota_fila OK; echo "13h red:    OK, without looking at the name both got past"
	else
		anota_fila FAILING; mal "13h red:    FAILING, without looking at the name ${llegaron} got past, so row 13g shows nothing"
	fi
fi

n_filas=$(grep -c . "${ROW_LOG}" || true)
n_falla=$(grep -c '^FAILING$' "${ROW_LOG}" || true)
echo "RESULT: ${n_filas} rows, ${n_falla} failing"
# The run is complete once its total is printed. What fails after this line is a
# failure and not an interrupted run.
COMPLETO=1
if [ "${n_filas}" -eq 0 ]; then
	echo "test: no row ran, so nothing was tested" >&2
	exit 1
fi
if [ "${n_falla}" -ne "${fallos}" ]; then
	echo "test: the log has ${n_falla} failures and the counter ${fallos}" >&2
	exit 1
fi
[ "${fallos}" -eq 0 ] || { echo "test: ${fallos} failed" >&2; exit 1; }
echo "test: make clean keeps what is sealed and what is running, and two benches never run at once"
