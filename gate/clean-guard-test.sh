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
# Rows 13 to 13i are about the lock of gate/p2-guard-test.sh.
#
# Usage: ./gate/clean-guard-test.sh    (from any folder)
# Exit:  0 if every row holds

set -eu

# The first line names the bench, which tells a saved run from a
# text that quotes its rows.
echo "BENCH: clean-guard-test"

. "$(dirname "$0")/entorno.sh"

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

# ---- 13 to 13i. two benches of gate/p2-guard-test.sh never run at once ----
#
# Two copies at once would fight for the same ports, and each row lost
# that way costs a whole rehearsal and reads as a defect of the gate. The
# guard asks for the process and not for a file. The rows look at both
# sides: it has to refuse while another bench is alive, and a marker left
# by a dead one must not stop it.
BANCO="${AQUI}/p2-guard-test.sh"
# Without the bench, every row of this block fails here under its own
# name. A list that left one out would lose it with no failure and no
# change in the count, and going on with an empty path would end this
# script half way under set -e.
BANCO_OK=1
if [ ! -x "${BANCO}" ]; then
	BANCO_OK=0
	anota_fila FAILING; mal "13 bench:   FAILING, cannot find ${BANCO}"
	anota_fila FAILING; mal "13a marker: FAILING, there is no bench to measure"
	anota_fila FAILING; mal "13b stale:  FAILING, there is no bench to measure"
	anota_fila FAILING; mal "13c red:    FAILING, there is no bench to measure"
	anota_fila FAILING; mal "13d leaves: FAILING, there is no bench to measure"
	anota_fila FAILING; mal "13e red:    FAILING, there is no bench to measure"
	anota_fila FAILING; mal "13f other:  FAILING, there is no bench to measure"
	anota_fila FAILING; mal "13g both:   FAILING, there is no bench to measure"
	anota_fila FAILING; mal "13h window: FAILING, there is no bench to measure"
	anota_fila FAILING; mal "13i red:    FAILING, there is no bench to measure"
fi

if [ "${BANCO_OK}" -eq 1 ]; then
	espera_linea() {
		# espera_linea <file> <pattern> <seconds>: waits for the pattern to
		# appear in the file. Returns 0 if it appeared in time and 1 if not.
		espera_i=0
		while [ "${espera_i}" -lt "$3" ]; do
			if [ -f "$1" ] && grep -q "$2" "$1" 2>/dev/null; then return 0; fi
			sleep 1
			espera_i=$((espera_i + 1))
		done
		return 1
	}

	# ---- the start of the bench, without a rehearsal ----
	#
	# The rows below run the real start of gate/p2-guard-test.sh, cut where
	# retira_marca_banco ends, with its marker in a file of this folder. That
	# runs the real lock and starts no node, and it leaves alone the marker of a
	# bench that is running somewhere else on this machine.
	#
	# The copies keep p2-guard-test.sh in their names because the guard reads
	# the command line of the pid: a process with another name is not a bench
	# to it. For the same reason the live process of row 13 is one of these
	# copies and not a sleep.
	ARNES="${CAJON}/corto-p2-guard-test.sh"
	ARNES_LARGO="${CAJON}/cebo-p2-guard-test.sh"
	MARCA_A="${CAJON}/marca-arnes"
	fin_prologo=$(grep -n '^}' "${BANCO}" | awk -F: '$1 > '"$(grep -n '^retira_marca_banco() {' "${BANCO}" | cut -d: -f1)"' {print $1; exit}')
	# GATE_DIR is set by hand, since the copy is not next to gate/p2.sh.
	sed -n "1,${fin_prologo}p" "${BANCO}" \
		| sed "s|\${TMPDIR:-/tmp}/naylamp-p2-bench-EN-CURSO|${MARCA_A}|" \
		| sed "s|^GATE_DIR=.*|GATE_DIR=\"${AQUI}\"|" > "${ARNES}"
	printf '\necho "COPY: got past the start, pid $$"\nretira_marca_banco\necho "COPY: marker removed"\n' >> "${ARNES}"
	chmod +x "${ARNES}"
	# The same, which stays alive: it is the live bench of row 13.
	sed "s|^retira_marca_banco\$|echo \"COPY: got past the start, pid \$\$\"; sleep 90|" "${ARNES}" > "${ARNES_LARGO}"
	chmod +x "${ARNES_LARGO}"
	# A third one, which waits a moment before it removes its marker.
	# Without the wait, the two of row 13g could run one after the other
	# and both pass, rightly.
	ARNES_SOLAPA="${CAJON}/solapa-p2-guard-test.sh"
	sed "s|^retira_marca_banco\$|sleep 2; retira_marca_banco|" "${ARNES}" > "${ARNES_SOLAPA}"
	chmod +x "${ARNES_SOLAPA}"

	limpia_arnes() { rm -f "${MARCA_A}" "${MARCA_A}".tmp.* 2>/dev/null || true; rmdir "${MARCA_A}.lock" 2>/dev/null || true; }

	# 13: with another bench alive, it refuses and makes no folder
	limpia_arnes
	bash "${ARNES_LARGO}" > "${CAJON}/a13-cebo.txt" 2>&1 &
	pid_cebo=$!
	espera_linea "${CAJON}/a13-cebo.txt" "got past the start" 15 || true
	antes_dirs=$(ls -d "${TMPDIR:-/tmp}"/naylamp-p2-guard-2* 2>/dev/null | wc -l | tr -d ' ')
	rc=0
	salida_b="$(bash "${ARNES}" 2>&1)" || rc=$?
	despues_dirs=$(ls -d "${TMPDIR:-/tmp}"/naylamp-p2-guard-2* 2>/dev/null | wc -l | tr -d ' ')
	if [ "${rc}" -eq 2 ] && [ "${antes_dirs}" = "${despues_dirs}" ] \
	   && echo "${salida_b}" | grep -q "another bench is already running" \
	   && ! echo "${salida_b}" | grep -q "got past the start"; then
		anota_fila OK; echo "13 bench:   OK, with another bench alive it exits 2, stops at the start and makes no folder"
	else
		anota_fila FAILING; mal "13 bench:   FAILING, status ${rc}, folders ${antes_dirs} before and ${despues_dirs} after"
	fi
	# 13a: and the marker of the live bench is still there
	if grep -q "^pid: ${pid_cebo}\$" "${MARCA_A}" 2>/dev/null; then
		anota_fila OK; echo "13a marker: OK, and the marker of the live one is still there"
	else
		anota_fila FAILING; mal "13a marker: FAILING, the marker of the live one, pid ${pid_cebo}, is gone"
	fi
	kill -9 "${pid_cebo}" 2>/dev/null || true
	wait "${pid_cebo}" 2>/dev/null || true
	limpia_arnes

	# 13b: with a dead pid in the marker, it takes the marker out, goes
	# on, and writes its own
	printf 'pid: 999999\nrun: test\nstarted: test\n' > "${MARCA_A}"
	mkdir -p "${MARCA_A}.lock"
	salida_b="$(bash "${ARNES}" 2>&1)" || true
	if ! echo "${salida_b}" | grep -q "which is gone; removing it"; then
		anota_fila FAILING; mal "13b stale:  FAILING, a marker with a dead pid was not removed"
	elif ! echo "${salida_b}" | grep -q "got past the start"; then
		anota_fila FAILING; mal "13b stale:  FAILING, it removed the marker and did not go on"
	elif echo "${salida_b}" | grep -q "another bench is already running"; then
		anota_fila FAILING; mal "13b stale:  FAILING, it refused over a marker with a dead pid"
	elif ! echo "${salida_b}" | grep -q "COPY: marker removed"; then
		anota_fila FAILING; mal "13b stale:  FAILING, it did not get to remove its own marker"
	else
		anota_fila OK; echo "13b stale:  OK, it removes a marker with a dead pid, goes on, and removes its own at the end"
	fi
	limpia_arnes

	# 13c, red: without the refusal, the second bench goes on
	# with the first one alive
	ARNES_SIN_GUARDA="${CAJON}/singuarda-p2-guard-test.sh"
	sed 's|^if \[ -n "${OTRO}" \]; then|if false; then|' "${ARNES}" > "${ARNES_SIN_GUARDA}"
	chmod +x "${ARNES_SIN_GUARDA}"
	if cmp -s "${ARNES}" "${ARNES_SIN_GUARDA}"; then
		anota_fila FAILING; mal "13c red:    FAILING, the edit changed nothing"
	else
		limpia_arnes
		bash "${ARNES_LARGO}" > "${CAJON}/a13c-cebo.txt" 2>&1 &
		pid_cebo3=$!
		espera_linea "${CAJON}/a13c-cebo.txt" "got past the start" 15 || true
		salida_c="$(bash "${ARNES_SIN_GUARDA}" 2>&1)" || true
		if echo "${salida_c}" | grep -q "got past the start"; then
			anota_fila OK; echo "13c red:    OK, without the refusal the second bench goes on with the first one alive"
		else
			anota_fila FAILING; mal "13c red:    FAILING, it stops without the refusal, so row 13 shows nothing"
		fi
		kill -9 "${pid_cebo3}" 2>/dev/null || true
		wait "${pid_cebo3}" 2>/dev/null || true
		limpia_arnes
	fi

	# 13d: a bench that ends well takes its marker away
	limpia_arnes
	salida_d="$(bash "${ARNES}" 2>&1)" || true
	if echo "${salida_d}" | grep -q "COPY: marker removed" && [ ! -e "${MARCA_A}" ] && [ ! -d "${MARCA_A}.lock" ]; then
		anota_fila OK; echo "13d leaves: OK, a bench that ends well leaves neither marker nor lock"
	else
		anota_fila FAILING; mal "13d leaves: FAILING, marker there: $(hay "${MARCA_A}"), lock there: $(hay "${MARCA_A}.lock")"
	fi

	# 13e, red: without that step, the marker outlives the bench
	ARNES_SIN_RET="${CAJON}/sinretirada-p2-guard-test.sh"
	sed 's|^retira_marca_banco$|: # taken out on purpose|' "${ARNES}" > "${ARNES_SIN_RET}"
	chmod +x "${ARNES_SIN_RET}"
	limpia_arnes
	bash "${ARNES_SIN_RET}" > "${CAJON}/a13e.txt" 2>&1 || true
	if [ -e "${MARCA_A}" ]; then
		anota_fila OK; echo "13e red:    OK, without that step the marker outlives the bench"
	else
		anota_fila FAILING; mal "13e red:    FAILING, the marker goes without that step, so row 13d shows nothing"
	fi
	limpia_arnes

	# 13f: a bench does not take away the marker of another. The function is taken
	# from the bench, and the row fails if it is not there.
	printf 'pid: 999998\nrun: another\nstarted: test\n' > "${MARCA_A}"
	mkdir -p "${MARCA_A}.lock"
	RETIRA="${CAJON}/retira-p2-guard-test.sh"
	{
		printf 'MARCA_BANCO="%s"\nCERROJO="%s.lock"\n' "${MARCA_A}" "${MARCA_A}"
		sed -n '/^retira_marca_banco() {/,/^}/p' "${BANCO}"
		echo retira_marca_banco
	} > "${RETIRA}"
	bash "${RETIRA}" 2>/dev/null || true
	if grep -q 'rm -f -- "${MARCA_BANCO}"$' "${RETIRA}" \
		&& [ -e "${MARCA_A}" ] && grep -q "^pid: 999998\$" "${MARCA_A}"; then
		anota_fila OK; echo "13f other:  OK, a bench leaves alone the marker of another"
	else
		anota_fila FAILING; mal "13f other:  FAILING, it removed the marker of another"
	fi
	limpia_arnes

	# 13g: two benches that start at the same moment. One of them has to refuse.
	limpia_arnes
	bash "${ARNES_SOLAPA}" > "${CAJON}/a13g-1.txt" 2>&1 &
	pa=$!
	bash "${ARNES_SOLAPA}" > "${CAJON}/a13g-2.txt" 2>&1 &
	pb=$!
	wait "${pa}" 2>/dev/null || true
	wait "${pb}" 2>/dev/null || true
	llegaron=$(cat "${CAJON}/a13g-1.txt" "${CAJON}/a13g-2.txt" 2>/dev/null | grep -c "got past the start")
	if [ "${llegaron}" -le 1 ]; then
		anota_fila OK; echo "13g both:   OK, of two that start at once ${llegaron} got past"
	else
		anota_fila FAILING; mal "13g both:   FAILING, of two that start at once ${llegaron} got past"
	fi
	limpia_arnes

	# 13h: two at once again, with the window between them held open. The one
	# that has the lock waits before it writes its marker, and the other waits
	# after it asks for a live bench, so the marker shows up in between. Only
	# one may get past. 13i, red: the same with the wait as it was, which also
	# ended when it saw a marker. Both get past.
	ARNES_VENTANA="${CAJON}/ventana-p2-guard-test.sh"
	ARNES_VIEJO="${CAJON}/viejo-p2-guard-test.sh"
	awk '/^printf .pid: / { print "sleep 0.5" } { print } $0 == "\t\tOTRO=\"\"" { print "\t\tsleep 1" }' "${ARNES_SOLAPA}" > "${ARNES_VENTANA}"
	awk '{ print } $0 == "\t\tsleep 1" { print "\t\t[ -f \"${MARCA_BANCO}\" ] && break" }' "${ARNES_VENTANA}" > "${ARNES_VIEJO}"
	a_la_vez() {
		# a_la_vez <script> <files>: starts it twice at once and prints how many
		# of the two got past the start.
		limpia_arnes
		bash "$1" > "$2-1.txt" 2>&1 &
		pa=$!
		bash "$1" > "$2-2.txt" 2>&1 &
		pb=$!
		wait "${pa}" 2>/dev/null || true
		wait "${pb}" 2>/dev/null || true
		limpia_arnes
		cat "$2-1.txt" "$2-2.txt" | grep -c "got past the start" || true
	}
	largo() { wc -l < "$1"; }
	if [ $(($(largo "${ARNES_VENTANA}") - $(largo "${ARNES_SOLAPA}"))) -ne 2 ] || [ $(($(largo "${ARNES_VIEJO}") - $(largo "${ARNES_VENTANA}"))) -ne 1 ]; then
		anota_fila FAILING; mal "13h window: FAILING, the copies do not hold the window open"
		anota_fila FAILING; mal "13i red:    FAILING, the copies do not hold the window open"
	else
		llegaron=$(a_la_vez "${ARNES_VENTANA}" "${CAJON}/a13h")
		if [ "${llegaron}" -eq 1 ]; then
			anota_fila OK; echo "13h window: OK, with the window held open only one got past"
		else
			anota_fila FAILING; mal "13h window: FAILING, with the window held open ${llegaron} got past"
		fi
		llegaron=$(a_la_vez "${ARNES_VIEJO}" "${CAJON}/a13i")
		if [ "${llegaron}" -eq 2 ]; then
			anota_fila OK; echo "13i red:    OK, with a wait that ends at any marker both got past"
		else
			anota_fila FAILING; mal "13i red:    FAILING, with a wait that ends at any marker ${llegaron} got past, so row 13h shows nothing"
		fi
	fi
	rm -f "${ARNES}" "${ARNES_LARGO}" "${ARNES_SOLAPA}" "${ARNES_SIN_GUARDA}" "${ARNES_SIN_RET}" "${ARNES_VENTANA}" "${ARNES_VIEJO}"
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
