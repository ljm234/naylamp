#!/usr/bin/env bash
# p2-parts-test.sh: tests the functions of gate/p2.sh one by one, and above all
# the ones for the hosts, without hosts. gate/p2-hosts-test.sh runs them all
# together.
#
# It checks each decision from both sides: the function of the script as it is,
# and the same decision with a mistake in it. A row that only passes on the good
# form would not show that the code decides anything.
#
# The hosts are folders on this machine, and a stub of ssh runs the remote
# commands in them for real. The stub cannot be taken for the real ssh: it
# answers only for the addresses this file sets, which are reserved for
# documentation (RFC 5737), and only with NAYLAMP_RED_ARM=1. gate/common.sh
# refuses such an address without that variable, so a real gate that found the
# stub in its PATH would stop at its first question.
#
# The work folder is gate/out/p2-parts-bench. It is made again on every run and
# removed when every row passes.
set -uo pipefail
export LC_ALL=C

# The first line names the bench, which tells a saved run from a text that
# quotes its rows.
echo "BENCH: p2-parts-test"

. "$(dirname "$0")/environment.sh"

GATE_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# The name does not begin with p2-. `make clean` keeps the folders whose name
# has the form of a real run, and this one has to be removed.
BENCH="${GATE_DIR}/out/p2-parts-bench"

FAILING=0
RED_ROWS=0
ROWS=0
# WHOLE becomes 1 at the end. The exit trap would hide the status of a bench
# that died half way, and with this flag it says so and fails.
WHOLE=0
# A row that cannot run on this machine is not counted. It is reported
# with its reason.
SKIPPED=0
not_applicable() {
	SKIPPED=$((SKIPPED + 1))
	printf 'ROW %-4s NOT APPLICABLE %s\n' "$1" "$2"
}
row() {
	local id="$1" want="$2" got="$3" why="$4"
	ROWS=$((ROWS + 1))
	if [ "${want}" = "${got}" ]; then
		printf 'ROW %-4s OK    %s\n' "${id}" "${why}"
	else
		printf 'ROW %-4s FAILING %s (wanted [%s], got [%s])\n' "${id}" "${why}" "${want}" "${got}"
		FAILING=$((FAILING + 1))
	fi
}
red_row() {
	local id="$1" want="$2" got="$3" why="$4"
	RED_ROWS=$((RED_ROWS + 1))
	row "${id}" "${want}" "${got}" "RED ${why}"
}

# The name is not on_exit and the trap is set after sourcing p2.sh, because
# p2.sh has a function with that name, and it would replace this one.
sweep_bench() {
	local rc=$?
	set +e
	# The folder of the run that p2.sh names here is always removed. Its name is
	# the one of a real run, so `make clean` would keep it.
	#
	# The trap looks at REAL_ARTIFACT, which is set once, and not at OUT_LOCAL,
	# which the rows of the seal point elsewhere. The form of the path is
	# checked before it is removed.
	if [ -n "${REAL_ARTIFACT:-}" ] && [ "${REAL_ARTIFACT}" = "${GATE_DIR}/out/$(basename "${REAL_ARTIFACT}")" ] \
		&& [ "$(basename "${REAL_ARTIFACT}" | cut -c1-3)" = "p2-" ]; then
		rm -rf -- "${GATE_DIR}/out/$(basename "${REAL_ARTIFACT}")"
	elif [ -n "${REAL_ARTIFACT:-}" ]; then
		echo "p2-parts-test: not removing ${REAL_ARTIFACT}: it is not the path that this bench makes" >&2
	fi
	# Row 17p takes the write permission from a folder. It is given back first,
	# or nothing could remove it.
	[ -d "${BENCH}" ] && chmod -R u+w "${BENCH}" 2>/dev/null
	if [ "${WHOLE}" -ne 1 ]; then
		echo "p2-parts-test: stopped before its total, so the rows above are not a result" >&2
		echo "p2-parts-test: its work folder stays in gate/out/p2-parts-bench" >&2
		exit 1
	fi
	if [ "${rc}" -eq 0 ] && [ "${FAILING}" -eq 0 ]; then
		cd "${GATE_DIR}/out" && rm -rf p2-parts-bench
		echo "p2-parts-test: every row passes, and the work folder is removed"
	else
		echo "p2-parts-test: ${FAILING} failing rows; the work folder stays in gate/out/p2-parts-bench" >&2
	fi
}

[ -d "${BENCH}" ] && { cd "${GATE_DIR}/out" && rm -rf p2-parts-bench; }
mkdir -p "${BENCH}/bin" "${BENCH}/home" "${BENCH}/state"
: > "${BENCH}/key"
chmod 600 "${BENCH}/key"

# ---- the stubs of ssh and scp ----
#
# Each host has a home folder. The stub turns the address into that folder and
# runs the command inside it. A host marked "dead" does not answer and exits
# 255, as ssh does when the connection fails.
cat > "${BENCH}/bin/ssh" <<'SSH'
#!/usr/bin/env bash
if [ "${NAYLAMP_RED_ARM:-}" != 1 ]; then
	echo "p2-parts-test ssh stub: this is not the real ssh, and it does not answer without NAYLAMP_RED_ARM=1" >&2
	exit 255
fi
target=""
while [ $# -gt 0 ]; do
	case "$1" in
		-o|-i) shift 2 ;;
		-n) shift ;;
		*) target="$1"; shift; break ;;
	esac
done
host="${target#*@}"
case "${host}" in
	192.0.2.1) n=1 ;;
	192.0.2.2) n=2 ;;
	192.0.2.3) n=3 ;;
	*) echo "p2-parts-test ssh stub: unknown host ${host}" >&2; exit 255 ;;
esac
home="${BENCH_HOMES}/${n}"
[ -f "${BENCH_STATE}/${n}.dead" ] && exit 255
cd "${home}" || exit 255
# /proc is turned into a folder of the host, so that the functions run as they
# are written.
command="$*"
command="${command//\/proc\//${home}/proc/}"
bash -c "${command}"
SSH
chmod +x "${BENCH}/bin/ssh"

cat > "${BENCH}/bin/scp" <<'SCP'
#!/usr/bin/env bash
if [ "${NAYLAMP_RED_ARM:-}" != 1 ]; then
	echo "p2-parts-test scp stub: this is not the real scp, and it does not copy without NAYLAMP_RED_ARM=1" >&2
	exit 255
fi
args=()
while [ $# -gt 0 ]; do
	case "$1" in
		-o|-i) shift 2 ;;
		-q|-r) shift ;;
		*) args+=("$1"); shift ;;
	esac
done
source="${args[0]}"; target="${args[1]}"
translate() {
	local p="$1" h n
	case "${p}" in
		*@*:*) h="${p#*@}"; h="${h%%:*}"
		       case "${h}" in
		           192.0.2.1) n=1 ;; 192.0.2.2) n=2 ;; 192.0.2.3) n=3 ;;
		           *) echo "" ; return 1 ;;
		       esac
		       printf '%s/%s/%s' "${BENCH_HOMES}" "${n}" "${p#*:}" ;;
		*) printf '%s' "${p}" ;;
	esac
}
o="$(translate "${source}")" || exit 255
d="$(translate "${target}")" || exit 255
mkdir -p "$(dirname "${d}")" 2>/dev/null
cp -R "${o}" "${d}" 2>/dev/null
SCP
chmod +x "${BENCH}/bin/scp"

for n in 1 2 3; do
	mkdir -p "${BENCH}/home/${n}/naylamp/data" "${BENCH}/home/${n}/naylamp/logs" "${BENCH}/home/${n}/naylamp/bin"
	# The two values that are read from /proc.
	mkdir -p "${BENCH}/home/${n}/proc/sys/kernel/random"
	printf '176\n' > "${BENCH}/home/${n}/proc/sys/kernel/sysrq"
	printf 'aaaa-bbbb-cccc-000%s\n' "${n}" > "${BENCH}/home/${n}/proc/sys/kernel/random/boot_id"
	printf 'healthy binary, the same on all three\n' > "${BENCH}/home/${n}/naylamp/bin/naylampd"
done

export BENCH_HOMES="${BENCH}/home"
export BENCH_STATE="${BENCH}/state"
export PATH="${BENCH}/bin:${PATH}"
export NAYLAMP_RED_ARM=1
export NAYLAMP_GATE_HOSTS=192.0.2.1,192.0.2.2,192.0.2.3
export NAYLAMP_GATE_PRIVATE=198.51.100.1,198.51.100.2,198.51.100.3
export NAYLAMP_GATE_KEY="${BENCH}/key"
export NAYLAMP_GATE_USER=nobody
export NAYLAMP_P2_SOURCE_ONLY=1

echo "=============================================================================="
echo "The part of gate/p2.sh that runs on the hosts, tested without hosts"
echo "date: $(date -u '+%Y-%m-%dT%H:%M:%SZ')"
echo "hosts: ${NAYLAMP_GATE_HOSTS}, three folders behind a stub of ssh"
echo "=============================================================================="
echo

# shellcheck source=p2.sh
source "${GATE_DIR}/p2.sh" >/dev/null 2>&1
# The trap is set now, with the functions of p2.sh already defined.
# REAL_ARTIFACT is the folder of this run, taken before a row moves OUT_LOCAL.
REAL_ARTIFACT="${OUT_LOCAL}"
trap sweep_bench EXIT
echo "-- gate/p2.sh loaded for the hosts: ON_HOSTS=${ON_HOSTS}, output $(basename "${REAL_ARTIFACT}") --"
echo

# ---- 1 to 5: the value of sysrq, which is not a plain mask ----
row 1  "yes" "$(sysrq_allows_reboot 176 && echo yes || echo no)" "sysrq=176, the value on naylamp-1, allows the reboot"
row 2  "yes" "$(sysrq_allows_reboot 1   && echo yes || echo no)" "sysrq=1 enables every function"
red_row 3  "no" "$(sysrq_allows_reboot 0   && echo yes || echo no)" "sysrq=0 does not allow it"
red_row 4  "no" "$(sysrq_allows_reboot 16  && echo yes || echo no)" "sysrq=16 is a mask without the bit of the reboot"
red_row 5  "no" "$(sysrq_allows_reboot 'cat: /proc/sys/kernel/sysrq: Permission denied' && echo yes || echo no)" "an answer that is not a number does not allow it"

# ---- 6 to 10: listening_lines gives one line, always ----
FLEET="${BENCH}/fleet"; mkdir -p "${FLEET}"
printf 'starting\nnothing here\n' > "${FLEET}/node1.log"
printf 'starting\nlistening on x\n' > "${FLEET}/node2.log"
# Counts the line feeds inside a value. `wc -l` would give 0 for a value of one
# line, because it has no line feed at its end.
newlines_in() { printf '%s' "$1" | tr -cd '\n' | wc -c | tr -d ' '; }
row 6 "0" "$(newlines_in "$(listening_lines 1)")" "a log without the line gives a value of one line"
row 7 "0" "$(listening_lines 1)" "and that value is 0"
row 8 "1" "$(listening_lines 2)" "a log with the line gives 1"
row 9 "0" "$(listening_lines 9)" "a log that does not exist gives 0"
row 10 "1" "$( rc=0; test "$(listening_lines 1)" -gt 0 2>/dev/null || rc=$?; echo "${rc}" )" "comparing the value gives 1, which is false, and not the 2 of a syntax error"

# ---- 11 and 12: entry_log_bytes says when a segment cannot be read ----
mkdir -p "${FLEET}/node1/data"
head -c 100 /dev/zero > "${FLEET}/node1/data/raft-1.log"
head -c 50  /dev/zero > "${FLEET}/node1/data/raft-2.log"
row 11 "150" "$(entry_log_bytes 1)" "adds up the segments it can read"
# The segment that cannot be read is a link to itself. With mode 000 stat would
# still give the size, because it does not read the content.
mkdir -p "${FLEET}/node2/data"
ln -sf "raft-1.log" "${FLEET}/node2/data/raft-1.log"
red_row 12 "2" "$( entry_log_bytes 2 >/dev/null 2>&1; echo $? )" "a segment that stat cannot read returns 2, and not a total that is too low"

# ---- 13 and 14: the name of the output of a run on the hosts ----
row 13 "p2" "$(basename "${OUT_LOCAL}" | cut -d- -f1)" "on the hosts the output is p2-<run id>, which make clean does not remove: without a seal it refuses, and with one it leaves it"
row 14 "1" "$(printf '%s' "$(basename "${OUT_LOCAL}")" | grep -c '^p2-[0-9]')" "and not p2-local-, which make clean removes"

# ---- 15 to 17: the marker RUNNING, with that name ----
mkdir -p "${OUT_LOCAL}"
write_running
row 15 "1" "$(grep -c "^run: $(basename "${OUT_LOCAL}")\$" "${OUT_LOCAL}/RUNNING")" "the marker holds that name"
remove_running
row 16 "0" "$( [ -f "${OUT_LOCAL}/RUNNING" ] && echo 1 || echo 0 )" "and it is removed by that name"
write_running
SAVED_OUT="${OUT_LOCAL}"
OUT_LOCAL="${GATE_DIR}/out/p2-a-third-name"
red_row 17 "1" "$(remove_running 2>&1 | grep -c 'NOT removed')" "with another name it is not removed, and a message says so"
OUT_LOCAL="${SAVED_OUT}"
rm -f -- "${OUT_LOCAL}/RUNNING"

# ---- 17a to 17u: the seal ----
#
# They are here and not in gate/p2-guard-test.sh because that one runs the
# rehearsal, which never seals. Here p2.sh is loaded for the hosts, and
# OUT_LOCAL is a real p2-<run id>.
RUN_STARTED=1
SUBCOMMAND=all
STARTED_AT="$(date -u '+%Y-%m-%dT%H:%M:%SZ')"
EXPECTED="P2.build P2.hygiene"
VERDICTS=" P2.build=pass "

# The question is whether the search names this output, and not how many it
# finds, because gate/out may hold others.
in_the_sweep() {
	case " $(unsealed_artifacts) " in
		*" $(basename "${OUT_LOCAL}") "*) printf 'yes' ;;
		*) printf 'no' ;;
	esac
}
# Counts the words of a line of the seal. grep -c exits 1 for a count of zero,
# which here is a value.
words_of() { sed -n "s/^$1:  *//p" "${OUT_LOCAL}/SEALED" | tr ' ' '\n' | grep -c . ; }

# Row 17a needs a folder with the marker and nothing else, so it is
# made again here.
rm -rf -- "${OUT_LOCAL}"
mkdir -p "${OUT_LOCAL}"
write_running
seal_artifact
red_row 17a "no|no" "$([ -e "${OUT_LOCAL}/SEALED" ] && echo yes || echo no)|$(in_the_sweep)" "with only the marker inside, the output is not sealed and the search does not name it"

printf 'what this run wrote\n' > "${OUT_LOCAL}/hygiene.log"
red_row 17b "no|yes" "$([ -e "${OUT_LOCAL}/SEALED" ] && echo yes || echo no)|$(in_the_sweep)" "with content and no seal, the search names it"

seal_artifact
WANTED_BEFORE="$(grep -m1 '^expected:' "${OUT_LOCAL}/SEALED")"
row 17c "yes|no" "$([ -e "${OUT_LOCAL}/SEALED" ] && echo yes || echo no)|$(in_the_sweep)" "with a seal, the search no longer names it"

red_row 17d "0|1|2" "$(grep -c '^closed:' "${OUT_LOCAL}/SEALED")|$(words_of verdicts)|$(words_of expected)" "the seal of a run that has not ended has no closed line, and fewer verdicts than it expects"

# The run ends: hygiene gives the verdict that was missing and the trap
# finishes the seal.
record_verdict P2.hygiene pass
finish_seal
row 17e "1|2|2" "$(grep -c '^closed:' "${OUT_LOCAL}/SEALED")|$(words_of verdicts)|$(words_of expected)" "once finished it has one closed line and all the verdicts it expects"
row 17f "${WANTED_BEFORE}" "$(grep -m1 '^expected:' "${OUT_LOCAL}/SEALED")" "finishing the seal leaves its expected line as it was"

finish_seal
row 17g "1|1" "$(grep -c '^closed:' "${OUT_LOCAL}/SEALED")|$(grep -c '^verdicts:' "${OUT_LOCAL}/SEALED")" "finishing it twice leaves one closed line and one verdicts line"
row 17h "no" "$([ -e "${OUT_LOCAL}/SEALED.part" ] && echo yes || echo no)" "and nothing is left beside the seal"

# 17i looks at both cases. A seal that this run did not write is reported and
# left alone, and the second call of the same run says nothing.
red_row 17i "0|1|1" "$(seal_artifact 2>&1 | grep -c 'did not write it')|$( SEAL_WRITTEN_HERE=0; seal_artifact 2>&1 | grep -c 'did not write it')|$(grep -c '^closed:' "${OUT_LOCAL}/SEALED")" "the second call of the same run says nothing, and a seal that this run did not write is reported and left alone"

# 17u: a seal that could not be written is not announced. There is no file, the
# flag stays at zero, and a message says so.
SAVED_OUT="${OUT_LOCAL}"
OUT_LOCAL="${BENCH}/artifact-not-writable"
rm -rf -- "${OUT_LOCAL}"; mkdir -p "${OUT_LOCAL}"
printf 'content\n' > "${OUT_LOCAL}/manifest.txt"
SAVED_RUNID2="${RUN_ID}"; RUN_ID="$(basename "${SAVED_OUT}" | sed 's/^p2-//')"
mv -- "${OUT_LOCAL}" "${BENCH}/p2-${RUN_ID}"; OUT_LOCAL="${BENCH}/p2-${RUN_ID}"
chmod 500 "${OUT_LOCAL}"
SEAL_WRITTEN_HERE=0
if ( : > "${OUT_LOCAL}/.probe-17u" ) 2>/dev/null; then
	rm -f -- "${OUT_LOCAL}/.probe-17u"
	chmod 700 "${OUT_LOCAL}"
	not_applicable 17u "mode 500 does not stop a write here, as happens for root"
else
	OUTPUT_17U="$(seal_artifact 2>&1)"
	chmod 700 "${OUT_LOCAL}"
	red_row 17u "no|0|1" "$([ -e "${OUT_LOCAL}/SEALED" ] && echo yes || echo no)|${SEAL_WRITTEN_HERE}|$(printf '%s' "${OUTPUT_17U}" | grep -c 'could not be written')" "a seal that could not be written is not announced, and a message says so"
fi
rm -rf -- "${OUT_LOCAL}"
RUN_ID="${SAVED_RUNID2}"
OUT_LOCAL="${SAVED_OUT}"
SEAL_WRITTEN_HERE=1

SAVED_OUT="${OUT_LOCAL}"
OUT_LOCAL="${BENCH}/p2-a-fourth-name"
mkdir -p "${OUT_LOCAL}"
printf 'expected:    P2.build\nverdicts:    P2.build=pass\n' > "${OUT_LOCAL}/SEALED"
red_row 17j "1|0" "$(finish_seal 2>&1 | grep -c 'is not p2-')|$(grep -c '^closed:' "${OUT_LOCAL}/SEALED")" "a folder that is not p2-<run id> is refused with a message, and its seal is left alone"
OUT_LOCAL="${SAVED_OUT}"

# ---- 17k and 17l: the order ----
#
# These two call verdict_of_the_seal whole, which seals first and looks
# afterwards. With the two the other way round, the search would name the output
# of this run and 17k would fail.
rm -f -- "${OUT_LOCAL}/SEALED"
SEAL_WRITTEN_HERE=0
CHECK_FAILED=0
verdict_of_the_seal P2.hygiene
row 17k "sealed|green" "$([ -e "${OUT_LOCAL}/SEALED" ] && echo sealed || echo not-sealed)|$([ "${CHECK_FAILED}" -eq 0 ] && echo green || echo red)" "verdict_of_the_seal seals before it searches, so a run does not fail over its own output"

# A run that cannot seal itself. RUN_STARTED at 0 makes seal_artifact
# return at once.
rm -f -- "${OUT_LOCAL}/SEALED"
SEAL_WRITTEN_HERE=0
CHECK_FAILED=0
RUN_STARTED=0
verdict_of_the_seal P2.hygiene
red_row 17l "not-sealed|red" "$([ -e "${OUT_LOCAL}/SEALED" ] && echo sealed || echo not-sealed)|$([ "${CHECK_FAILED}" -eq 0 ] && echo green || echo red)" "a run that could not seal itself fails"
RUN_STARTED=1
CHECK_FAILED=0

# ---- 17m: two causes, two messages ----
#
# verdict_of_the_seal fails when this run did not seal itself, and also when the
# output of another run has no seal. Here this run is sealed and another is not,
# so only the second message comes out.
#
# The other output is made in the work folder and not in gate/out, where `make
# clean` would keep it.
SEAL_WRITTEN_HERE=0
seal_artifact
SAVED_OUTDIR="${OUT_DIR}"
OUT_DIR="${BENCH}/made-up-gate-out"
mkdir -p "${OUT_DIR}/p2-20200101T000000Z-1"
printf 'from another run, and without a seal\n' > "${OUT_DIR}/p2-20200101T000000Z-1/manifest.txt"
# The messages go to a file. In a command substitution the function would run in
# a subshell, and CHECK_FAILED would not reach this shell.
CHECK_FAILED=0
verdict_of_the_seal P2.hygiene 2> "${BENCH}/17m.err"
OUT_DIR="${SAVED_OUTDIR}"
red_row 17m "0|1|red" "$(grep -c 'this run wrote an artifact' "${BENCH}/17m.err")|$(grep -c 'p2-20200101T000000Z-1' "${BENCH}/17m.err")|$([ "${CHECK_FAILED}" -eq 0 ] && echo green || echo red)" "this run is sealed and another output is not: the check fails and names the other one"
CHECK_FAILED=0

# ---- 17s: the message for a run without its own seal ----
#
# OUT_DIR is an empty folder and the output of the run is outside it, so the
# search finds nothing and only that message can fail the check.
SAVED_OUTDIR="${OUT_DIR}"; SAVED_OUT="${OUT_LOCAL}"
OUT_DIR="${BENCH}/empty-work"; mkdir -p "${OUT_DIR}"
OUT_LOCAL="${BENCH}/artifact-outside"
rm -rf -- "${OUT_LOCAL}"; mkdir -p "${OUT_LOCAL}"
printf 'what the run wrote\n' > "${OUT_LOCAL}/manifest.txt"
SEAL_WRITTEN_HERE=0
CHECK_FAILED=0
verdict_of_the_seal P2.hygiene 2> "${BENCH}/17s.err"
red_row 17s "1|0|red" "$(grep -c 'this run wrote an artifact' "${BENCH}/17s.err")|$(grep -c 'with no SEALED file' "${BENCH}/17s.err")|$([ "${CHECK_FAILED}" -eq 0 ] && echo green || echo red)" "the search finds nothing and this run has no seal: the check fails with the message about this run"
OUT_DIR="${SAVED_OUTDIR}"; OUT_LOCAL="${SAVED_OUT}"
CHECK_FAILED=0

# ---- 17n to 17p: when the seal cannot be finished ----
#
# Three ways to stop finish_seal. In each one the seal has to stay byte
# for byte the same, nothing may be left beside it, and a message has to say so.
#
# The seals are made in the work folder. finish_seal works on
# ${OUT_DIR}/p2-${RUN_ID}, so both variables are set for these rows.
#
# The comparison of the line `expected:` cannot fail from outside, because the
# loop copies that line. gate/seal-test.sh has a row for it.
SAVED_OUTDIR="${OUT_DIR}"; SAVED_RUNID="${RUN_ID}"; SAVED_OUT="${OUT_LOCAL}"
OUT_DIR="${BENCH}/seals"
RUN_ID="20260908T100000Z-1"
OUT_LOCAL="${OUT_DIR}/p2-${RUN_ID}"
SEAL_WRITTEN_HERE=1
VERDICTS=" P2.build=pass P2.hygiene=pass "

# plant_seal <closed lines it already has> [no-verdicts]
plant_seal() {
	rm -rf -- "${OUT_LOCAL}"
	mkdir -p "${OUT_LOCAL}"
	{
		echo "Artifact of gate/p2.sh, sealed by the script."
		echo
		echo "expected:    P2.build P2.hygiene"
		[ "${2:-}" = no-verdicts ] || echo "verdicts:    P2.build=pass"
		local i=0
		while [ "${i}" -lt "$1" ]; do
			echo "closed:      2026-09-08T1${i}:00:00Z"
			i=$((i + 1))
		done
		echo "This file is what keeps make clean from taking the directory."
	} > "${OUT_LOCAL}/SEALED"
	seal_digest
}
seal_digest() { md5 -q "${OUT_LOCAL}/SEALED" 2>/dev/null || md5sum "${OUT_LOCAL}/SEALED" | cut -d' ' -f1; }
leftovers_beside() { if [ -e "${OUT_LOCAL}/SEALED.part" ]; then echo 1; else echo 0; fi; }

# 17n: a write that loses two lines, and the new text is not published.
BEFORE_17N="$(plant_seal 0)"
# shellcheck disable=SC2329  # finish_seal calls it
OUTPUT_17N="$(printf() { case "${2-}" in (''|This*) return 0 ;; esac; builtin printf "$@"; }; finish_seal 2>&1)"
red_row 17n "${BEFORE_17N}|0|1" "$(seal_digest)|$(leftovers_beside)|$(printf '%s' "${OUTPUT_17N}" | grep -c 'did not match the seal')" "a rewrite that loses a line is not published: the seal stays as it was, and a message says so"

# 17nc: a seal that has its line `closed:` is finished already.
BEFORE_17NC="$(plant_seal 1)"
OUTPUT_17NC="$(finish_seal 2>&1)"
red_row 17nc "${BEFORE_17NC}|0|" "$(seal_digest)|$(leftovers_beside)|${OUTPUT_17NC}" "a seal that is closed stays as it is, and nothing is said"

# 17o: with no line `verdicts:` there is nothing to finish.
BEFORE_17O="$(plant_seal 0 no-verdicts)"
OUTPUT_17O="$(finish_seal 2>&1)"
red_row 17o "${BEFORE_17O}|0|1" "$(seal_digest)|$(leftovers_beside)|$(printf '%s' "${OUTPUT_17O}" | grep -c 'has no verdicts line')" "a seal with no verdicts line stays as it was, and a message says so"

# 17p: with no permission to write beside the seal, only a message can say so.
# The row first looks whether mode 500 really stops writing. It does not for
# root, and then the row does not apply.
BEFORE_17P="$(plant_seal 0)"
chmod 500 "${OUT_LOCAL}"
if ( : > "${OUT_LOCAL}/.probe-17p" ) 2>/dev/null; then
	rm -f -- "${OUT_LOCAL}/.probe-17p"
	chmod 700 "${OUT_LOCAL}"
	not_applicable 17p "mode 500 does not stop a write here, as happens for root"
else
	OUTPUT_17P="$(finish_seal 2>&1)"
	chmod 700 "${OUT_LOCAL}"
	red_row 17p "${BEFORE_17P}|0|1" "$(seal_digest)|$(leftovers_beside)|$(printf '%s' "${OUTPUT_17P}" | grep -c 'nothing could be written beside it')" "with no permission to write beside the seal, it stays as it was, and a message says so"
fi

# 17t: a last line without a line feed is kept. `read` returns false on it, and
# without the second half of the condition of the loop it would be lost.
rm -rf -- "${OUT_LOCAL}"; mkdir -p "${OUT_LOCAL}"
printf 'Artifact of gate/p2.sh, sealed by the script.\nexpected:    P2.build P2.hygiene\nverdicts:    P2.build=pass\nthe last line, and it ends WITHOUT a newline' > "${OUT_LOCAL}/SEALED"
finish_seal >/dev/null 2>&1
red_row 17t "1|1" "$(grep -c 'the last line, and it ends WITHOUT a newline' "${OUT_LOCAL}/SEALED")|$(grep -c '^closed:' "${OUT_LOCAL}/SEALED")" "a last line without a line feed is kept"

# 17q: finish_seal does not finish a seal that this run did not write.
BEFORE_17Q="$(plant_seal 0)"
SEAL_WRITTEN_HERE=0
finish_seal
red_row 17q "${BEFORE_17Q}|0" "$(seal_digest)|$(leftovers_beside)" "a seal that this run did not write is not finished"
SEAL_WRITTEN_HERE=1

rm -rf -- "${BENCH}/seals"
OUT_DIR="${SAVED_OUTDIR}"; RUN_ID="${SAVED_RUNID}"; OUT_LOCAL="${SAVED_OUT}"
CHECK_FAILED=0

# ---- 17v to 17z: how many rehearsals are kept ----
#
# Each one needs several outputs of rehearsals, and here they are made with
# mkdir instead of running one for each. gate/p2-guard-test.sh checks the same
# over real ones.
#
# They are made in the work folder, because the function removes folders.
SAVED_OUTDIR="${OUT_DIR}"; SAVED_OUT="${OUT_LOCAL}"; SAVED_HOSTS="${ON_HOSTS}"
OUT_DIR="${BENCH}/cap"
ON_HOSTS=0

# plant_rehearsals <how many>: makes outputs with increasing dates and prints
# the name of the last one, which stands for the current run.
plant_rehearsals() {
	local i=1 n="$1" name
	rm -rf -- "${BENCH}/cap"; mkdir -p "${OUT_DIR}"
	while [ "${i}" -le "${n}" ]; do
		name="p2-local-2026090${i}T000000Z-${i}00"
		mkdir -p "${OUT_DIR}/${name}"
		printf 'manifest of run %s\n' "${i}" > "${OUT_DIR}/${name}/manifest.txt"
		# The function goes by date, so the date is set by hand.
		touch -t "20260${i}010000" "${OUT_DIR}/${name}"
		i=$((i + 1))
	done
	printf '%s' "${name}"
}
count_rehearsals() { ls -1d "${OUT_DIR}"/p2-local-[0-9]*Z-[0-9]* 2>/dev/null | wc -l | tr -d ' '; }

# 17v: of seven, the current one and five more stay, and the one that goes
# is the oldest.
LAST="$(plant_rehearsals 7)"
OUT_LOCAL="${OUT_DIR}/${LAST}"
REMOVED="$(sweep_old_rehearsals)"
row 17v "1|6|no|yes" "${REMOVED}|$(count_rehearsals)|$([ -d "${OUT_DIR}/p2-local-20260901T000000Z-100" ] && echo yes || echo no)|$([ -d "${OUT_LOCAL}" ] && echo yes || echo no)" "of seven rehearsals the oldest goes and the current one stays"

# 17w: with few of them nothing is removed.
LAST="$(plant_rehearsals 3)"
OUT_LOCAL="${OUT_DIR}/${LAST}"
REMOVED="$(sweep_old_rehearsals)"
row 17w "0|3" "${REMOVED}|$(count_rehearsals)" "of three, none goes"

# 17x: the output of a run on the hosts is not removed, with a seal
# or without it.
LAST="$(plant_rehearsals 7)"
OUT_LOCAL="${OUT_DIR}/${LAST}"
mkdir -p "${OUT_DIR}/p2-20260901T000000Z-999" "${OUT_DIR}/p2-20260902T000000Z-998"
printf 'on the hosts, sealed\n' > "${OUT_DIR}/p2-20260901T000000Z-999/manifest.txt"
printf 'artifact of a run on the hosts\n' > "${OUT_DIR}/p2-20260901T000000Z-999/SEALED"
printf 'on the hosts, WITHOUT a seal\n' > "${OUT_DIR}/p2-20260902T000000Z-998/manifest.txt"
touch -t 202601010000 "${OUT_DIR}/p2-20260901T000000Z-999" "${OUT_DIR}/p2-20260902T000000Z-998"
sweep_old_rehearsals >/dev/null
red_row 17x "yes|yes" "$([ -d "${OUT_DIR}/p2-20260901T000000Z-999" ] && echo yes || echo no)|$([ -d "${OUT_DIR}/p2-20260902T000000Z-998" ] && echo yes || echo no)" "the output of a run on the hosts stays, with a seal or without it"

# 17y: the folder of nodes goes when its output is gone, and not before.
LAST="$(plant_rehearsals 3)"
OUT_LOCAL="${OUT_DIR}/${LAST}"
mkdir -p "${OUT_DIR}/p2-local-fleet-20260901T000000Z-100" "${OUT_DIR}/p2-local-fleet-20260999T000000Z-777"
printf 'x\n' > "${OUT_DIR}/p2-local-fleet-20260901T000000Z-100/node1.log"
printf 'x\n' > "${OUT_DIR}/p2-local-fleet-20260999T000000Z-777/node1.log"
sweep_old_rehearsals >/dev/null
red_row 17y "yes|no" "$([ -d "${OUT_DIR}/p2-local-fleet-20260901T000000Z-100" ] && echo yes || echo no)|$([ -d "${OUT_DIR}/p2-local-fleet-20260999T000000Z-777" ] && echo yes || echo no)" "a folder of nodes goes when its output is gone, and not before"

# 17z: on the hosts nothing is removed.
LAST="$(plant_rehearsals 7)"
OUT_LOCAL="${OUT_DIR}/${LAST}"
ON_HOSTS=1
REMOVED="$(sweep_old_rehearsals)"
ON_HOSTS=0
red_row 17z "0|7" "${REMOVED}|$(count_rehearsals)" "on the hosts nothing is removed"

# 17za: one that could not be removed is not counted.
REMOVED="$(rm() { return 1; }; sweep_old_rehearsals)"
red_row 17za "0|7" "${REMOVED}|$(count_rehearsals)" "an output that could not be removed is not counted"

rm -rf -- "${BENCH}/cap"
OUT_DIR="${SAVED_OUTDIR}"; OUT_LOCAL="${SAVED_OUT}"; ON_HOSTS="${SAVED_HOSTS}"

# ---- 17aa to 17ad: a run that is alive ----
#
# An old output whose run is still alive is not removed. The live pid is the one
# of a real process, started here and stopped at the end.
SAVED_OUTDIR="${OUT_DIR}"; SAVED_OUT="${OUT_LOCAL}"; SAVED_HOSTS="${ON_HOSTS}"
OUT_DIR="${BENCH}/marker"
ON_HOSTS=0
rm -rf -- "${OUT_DIR}"; mkdir -p "${OUT_DIR}"

sleep 300 &
LIVE_PID=$!

# Four old outputs, one for each answer of marker_of, and six newer ones, so
# that the four are past the limit.
plant_marked() {   # <name> <RUNNING contents, or empty to leave it out>
	mkdir -p "${OUT_DIR}/$1"
	printf 'manifest\n' > "${OUT_DIR}/$1/manifest.txt"
	[ -n "${2:-}" ] && printf 'pid: %s\nrun: %s\nscript: gate/p2.sh\n' "$2" "$1" > "${OUT_DIR}/$1/RUNNING"
	touch -t 202601010000 "${OUT_DIR}/$1"
}
plant_marked p2-local-20260101T000000Z-111 "${LIVE_PID}"
plant_marked p2-local-20260101T000000Z-222 999999
plant_marked p2-local-20260101T000000Z-333 "not-a-number"
plant_marked p2-local-20260101T000000Z-444 ""
for i in 3 4 5 6 7 8; do
	mkdir -p "${OUT_DIR}/p2-local-2026020${i}T000000Z-${i}00"
	printf 'x\n' > "${OUT_DIR}/p2-local-2026020${i}T000000Z-${i}00/manifest.txt"
	touch -t "20260${i}010000" "${OUT_DIR}/p2-local-2026020${i}T000000Z-${i}00"
done
OUT_LOCAL="${OUT_DIR}/p2-local-20260208T000000Z-800"
OUTPUT_MARKER="$(sweep_old_rehearsals 2>&1 >/dev/null)"

red_row 17aa "yes|1" "$([ -d "${OUT_DIR}/p2-local-20260101T000000Z-111" ] && echo yes || echo no)|$(printf '%s' "${OUTPUT_MARKER}" | grep -c 'its run is still alive')" "the output of a run that is alive stays, and a message says so"
row 17ab "no|1" "$([ -d "${OUT_DIR}/p2-local-20260101T000000Z-222" ] && echo yes || echo no)|$(printf '%s' "${OUTPUT_MARKER}" | grep -c 'an unfinished run')" "the one of a run that died goes, and a message says so"
red_row 17ac "yes|1" "$([ -d "${OUT_DIR}/p2-local-20260101T000000Z-333" ] && echo yes || echo no)|$(printf '%s' "${OUTPUT_MARKER}" | grep -c 'cannot be read')" "a marker with a pid that cannot be read keeps the output, and a message says so"
row 17ad "no" "$([ -d "${OUT_DIR}/p2-local-20260101T000000Z-444" ] && echo yes || echo no)" "an output with no marker goes as usual"

# ---- 17ae and 17af: the trees of the mutants of older runs ----
#
# One tree for each case: its run is alive, its run is gone, its mark has no
# pid, and it has no mark. Only the second goes.
trees() {
	local entry
	rm -rf -- "${BENCH}/trees"
	for entry in alive:"${LIVE_PID}" dead:999999 no-pid:x no-mark:; do
		mkdir -p "${BENCH}/trees/naylamp-p2-mut-${entry%%:*}"
		[ -z "${entry#*:}" ] || printf 'pid: %s\n' "${entry#*:}" > "${BENCH}/trees/naylamp-p2-mut-${entry%%:*}/.naylamp-p2-mut"
	done
}
trees_left() { ( cd "${BENCH}/trees" && ls -d naylamp-p2-mut-* ) | sed 's/^naylamp-p2-mut-//' | tr '\n' ' '; }
trees
( TMPDIR="${BENCH}/trees"; sweep_orphan_mutants ) > "${BENCH}/trees.txt" 2>&1
red_row 17ae "alive no-mark no-pid |1" "$(trees_left)|$(grep -c 'swept 1 orphaned' "${BENCH}/trees.txt")" "only the tree of a run that is gone is removed"
# With set -e, as in the script. After `||`, or in a condition, it would have no
# effect inside the function.
trees
set +e
( set -e; TMPDIR="${BENCH}/trees"; rm() { return 1; }; sweep_orphan_mutants; echo "went on" ) > "${BENCH}/trees.txt" 2>&1
set -e
red_row 17af "1|0" "$(grep -c 'went on' "${BENCH}/trees.txt")|$(grep -c 'swept' "${BENCH}/trees.txt")" "one that cannot be removed does not end the run, and is not counted"

kill "${LIVE_PID}" 2>/dev/null || true
wait "${LIVE_PID}" 2>/dev/null || true
rm -rf -- "${OUT_DIR}"
OUT_DIR="${SAVED_OUTDIR}"; OUT_LOCAL="${SAVED_OUT}"; ON_HOSTS="${SAVED_HOSTS}"

# ---- 17ba to 17bh: what a run on the hosts prints, and its client ----

# ---- the banner ----
#
# A run on the hosts has a text of its own. The first row calls banner, so it
# also checks that the right one is chosen.
SAVED_HOSTS_B="${ON_HOSTS}"
ON_HOSTS=1; BANNER_SHOWN_HOSTS="$(banner 2>/dev/null)"
ON_HOSTS=0; BANNER_SHOWN_REHEARSAL="$(banner 2>/dev/null)"
ON_HOSTS="${SAVED_HOSTS_B}"
row 17b0 "yes|no" "$([[ ${BANNER_SHOWN_HOSTS} == *'THIS IS GATE EVIDENCE'* ]] && echo yes || echo no)|$([[ ${BANNER_SHOWN_HOSTS} == *'NOT gate evidence'* ]] && echo yes || echo no)" "with ON_HOSTS=1, banner prints the text for the hosts"
red_row 17b1 "yes|no" "$([[ ${BANNER_SHOWN_REHEARSAL} == *'NOT gate evidence'* ]] && echo yes || echo no)|$([[ ${BANNER_SHOWN_REHEARSAL} == *'THIS IS GATE EVIDENCE'* ]] && echo yes || echo no)" "and with ON_HOSTS=0, the one for the rehearsal"

BANNER_HOSTS="$(banner_hosts 2>/dev/null)"
BANNER_REHEARSAL="$(banner_rehearsal 2>/dev/null)"
row 17ba "0|0|0|1" "$(printf '%s' "${BANNER_HOSTS}" | grep -c 'NOT gate evidence')|$(printf '%s' "${BANNER_HOSTS}" | grep -c '127\.0\.0\.1')|$(printf '%s' "${BANNER_HOSTS}" | grep -c 'kill -9')|$(printf '%s' "${BANNER_HOSTS}" | grep -c 'THIS IS GATE EVIDENCE')" "the text for the hosts says that the run is evidence, and names neither loopback nor kill -9"
red_row 17bb "1|1|1|0" "$(printf '%s' "${BANNER_REHEARSAL}" | grep -c 'NOT gate evidence')|$(printf '%s' "${BANNER_REHEARSAL}" | grep -c '127\.0\.0\.1')|$(printf '%s' "${BANNER_REHEARSAL}" | grep -c 'kill -9')|$(printf '%s' "${BANNER_REHEARSAL}" | grep -c 'THIS IS GATE EVIDENCE')" "the one for the rehearsal says that it is not, and names both"
# Whether the text is there, and not how many times.
row 17bc "yes|yes" "$([[ ${BANNER_HOSTS} == *'sysrq-trigger'* ]] && echo yes || echo no)|$([[ ${BANNER_HOSTS} == *'the cache of the disks'* ]] && echo yes || echo no)" "the text for the hosts names sysrq-trigger and the cache of the disks"

# The verdicts that only a run on the hosts gives are the ones of its list that
# the list of the rehearsal does not have. The text of the rehearsal has to name
# each of them, and its phases have to report it as not run.
LISTS="$(sed -n 's/^[[:space:]]*EXPECTED="\(P2[.]build P2[.]pre[.]fleet .* P2[.]hygiene\)"$/\1/p' "${GATE_DIR}/p2.sh")"
LIST_HOSTS="$(printf '%s\n' "${LISTS}" | sed -n 1p)"
LIST_REHEARSAL="$(printf '%s\n' "${LISTS}" | sed -n 2p)"
REHEARSAL_PHASES="$(declare -f phase_pre phase_cut phase_red_local)"
ONLY_HOSTS=0; NOT_NAMED=""; NOT_SAID=""
for v in ${LIST_HOSTS}; do
	case " ${LIST_REHEARSAL} " in *" ${v} "*) continue ;; esac
	ONLY_HOSTS=$((ONLY_HOSTS + 1))
	[[ ${BANNER_REHEARSAL} == *"${v}"* ]] || NOT_NAMED="${NOT_NAMED} ${v}"
	[[ ${REHEARSAL_PHASES} == *"not_run ${v} "* ]] || NOT_SAID="${NOT_SAID} ${v}"
done
red_row 17bi "yes||" "$([ "${ONLY_HOSTS}" -gt 0 ] && echo yes || echo no)|${NOT_NAMED}|${NOT_SAID}" "the text of the rehearsal names the verdicts that only a run on the hosts gives, and its phases report them as not run"

# ---- the last line of the run ----
SAVED_HOSTS="${ON_HOSTS}"; SAVED_EXPECTED="${EXPECTED}"; SAVED_VERDICTS="${VERDICTS}"
SAVED_COMPLETED="${COMPLETED}"; SAVED_STARTED="${RUN_STARTED}"
EXPECTED="P2.build"; VERDICTS=" P2.build=pass "; COMPLETED=1; RUN_STARTED=1
ON_HOSTS=1; CLOSING_HOSTS="$(final_verdict 2>/dev/null)"
ON_HOSTS=0; CLOSING_REHEARSAL="$(final_verdict 2>/dev/null)"
row 17bd "1|0" "$(printf '%s' "${CLOSING_HOSTS}" | grep -c 'all checks passed on the hosts')|$(printf '%s' "${CLOSING_HOSTS}" | grep -c 'rehearsal')" "the last line of a run on the hosts does not say rehearsal"
red_row 17be "1" "$(printf '%s' "${CLOSING_REHEARSAL}" | grep -c 'all rehearsal checks passed')" "and the one of the rehearsal does"
ON_HOSTS="${SAVED_HOSTS}"; EXPECTED="${SAVED_EXPECTED}"; VERDICTS="${SAVED_VERDICTS}"
COMPLETED="${SAVED_COMPLETED}"; RUN_STARTED="${SAVED_STARTED}"

# ---- the canary syncs its file and its folder, and not the whole machine ----
#
# A plain `sync` would write the Raft log too, and the check would pass with or
# without the fsync of the engine.
CANARY_BODY="$(awk '/^canary_plant\(\) \{/,/^\}$/' "${GATE_DIR}/power-cut.sh")"
red_row 17bh "no|yes|yes" "$([[ ${CANARY_BODY}$'\n' == *'&& sync'$'\n'* || ${CANARY_BODY}$'\n' == *'; sync'$'\n'* ]] && echo yes || echo no)|$([[ ${CANARY_BODY} == *'os'[!$'\n']'fsync(f)'* ]] && echo yes || echo no)|$([[ ${CANARY_BODY} == *'os'[!$'\n']'fsync(h)'* ]] && echo yes || echo no)" "the canary syncs its file and its folder, and not the whole machine"

# ---- 17ca to 17cf: the writes at the moment of the cut ----
#
# They run writer_in_flight against the stub hosts, with a stand-in for
# naylampd that answers 0 or not as the row needs.
SAVED_OUTDIR="${OUT_DIR}"; SAVED_OUT="${OUT_LOCAL}"; SAVED_HOSTS="${ON_HOSTS}"
SAVED_MANIFEST="${MANIFEST}"
OUT_LOCAL="${BENCH}/flight"; rm -rf -- "${OUT_LOCAL}"; mkdir -p "${OUT_LOCAL}"
MANIFEST="${OUT_LOCAL}/manifest.txt"; : > "${MANIFEST}"
ON_HOSTS=1
# A lower limit, so that each row takes seconds.
SAVED_FLIGHT_MAX="${IN_FLIGHT_MAX}"; IN_FLIGHT_MAX=6

# The stand-in for naylampd. It answers 0 while a file exists, and fails once it
# is removed, which is what the client sees of a cut.
cat > "${BENCH}/home/1/naylamp/bin/naylampd" <<'FAKE'
#!/bin/sh
[ -e "${BENCH_STATE}/1.accepts" ] || exit 7
exit 0
FAKE
chmod +x "${BENCH}/home/1/naylamp/bin/naylampd"
: > "${BENCH}/state/1.accepts"

writer_in_flight
row 17ca "6|0" "$(grep -c ' confirmed$' "${MANIFEST}")|$(grep -c ' uncertain$' "${MANIFEST}")" "while the node answers, each acknowledged write leaves one confirmed line and no uncertain one"
row 17cb "6|0" "$(grep -c '^ack ' "${OUT_LOCAL}/in-flight.txt")|$(grep -c '^unacked ' "${OUT_LOCAL}/in-flight.txt")" "and a line with its time in in-flight.txt"
row 17cc "1|1" "$(grep -c 'last ack:' "${OUT_LOCAL}/in-flight-boundary.txt")|$(grep -c '^acks:' "${OUT_LOCAL}/in-flight-boundary.txt")" "the last acknowledgement and how many there were stay in the output of the run"

# The cut, as the client sees it: half way, nothing answers any more.
: > "${MANIFEST}"; rm -f -- "${OUT_LOCAL}/in-flight.txt"
IN_FLIGHT_MAX=6
cat > "${BENCH}/home/1/naylamp/bin/naylampd" <<'FAKE'
#!/bin/sh
n=$(cat "${BENCH_STATE}/1.count" 2>/dev/null || echo 0)
n=$((n + 1)); echo "${n}" > "${BENCH_STATE}/1.count"
[ "${n}" -le 2 ] || exit 7
exit 0
FAKE
chmod +x "${BENCH}/home/1/naylamp/bin/naylampd"
rm -f -- "${BENCH}/state/1.count"
writer_in_flight
red_row 17cd "2|3" "$(grep -c ' confirmed$' "${MANIFEST}")|$(grep -c ' uncertain$' "${MANIFEST}")" "when the node stops answering, what was acknowledged is confirmed and what was only sent is uncertain"
red_row 17ce "3" "$(grep -c '^unacked ' "${OUT_LOCAL}/in-flight.txt")" "and the writer stops after three failures in a row"
red_row 17cf "0" "$(sort "${MANIFEST}" | awk '{print $2}' | uniq -d | grep -c .)" "no id has both lines"

IN_FLIGHT_MAX="${SAVED_FLIGHT_MAX}"
printf 'healthy binary, the same on all three\n' > "${BENCH}/home/1/naylamp/bin/naylampd"
rm -f -- "${BENCH}/state/1.accepts" "${BENCH}/state/1.count"
rm -rf -- "${BENCH}/flight"
OUT_DIR="${SAVED_OUTDIR}"; OUT_LOCAL="${SAVED_OUT}"; ON_HOSTS="${SAVED_HOSTS}"; MANIFEST="${SAVED_MANIFEST}"

# ---- 17ea to 17ef: what reads the manifest ----
#
# These give the manifest to the code that makes live-ids.txt, taken from p2.sh
# by its text. An uncertain id must not be asked for after the cut.
LIVEIDS="${BENCH}/live-ids.py"
awk '/^\t\/usr\/bin\/python3 - "\$\{MANIFEST\}" > "\$\{OUT_LOCAL\}\/live-ids.txt" <<.PY.$/{f=1;next} f&&/^PY$/{exit} f{print}' "${GATE_DIR}/p2.sh" > "${LIVEIDS}"
row 17ea "yes" "$([ -s "${LIVEIDS}" ] && echo yes || echo no)" "the code that makes live-ids.txt is found in p2.sh"

TEST_MANIFEST="${BENCH}/test-manifest.txt"
printf 'put 1 1,0,0,0,0,0,0,0 confirmed\nput 100 0,0,1,0,0,1,1,0 uncertain\nput 2 0,1,0,0,0,0,0,0\nput 3 1,1,0,0,0,0,0,0\nput 4 0,0,1,0,0,0,0,0 uncertain\nput 4 0,0,1,0,0,0,0,0\ndel 1\ndel 3 uncertain\n' > "${TEST_MANIFEST}"
ALIVE="$(/usr/bin/python3 "${LIVEIDS}" "${TEST_MANIFEST}" | tr '\n' ' ')"
red_row 17eb "2 4 " "${ALIVE}" "the list has the ids with a confirmed write, and not the ones with a delete, confirmed or uncertain"

# The range of ids of the writer, compared with vec_for
red_row 17ec "0 0" "$(check_range_in_flight)" "no id of the writer has a vector of the workload, or the zero vector"
SAVED_FIRST="${IN_FLIGHT_FIRST_ID}"; SAVED_MAXV="${IN_FLIGHT_MAX}"
IN_FLIGHT_FIRST_ID=500; IN_FLIGHT_MAX=200
red_row 17ed "30 1" "$(check_range_in_flight)" "with the range that begins at 500 the check counts thirty repeated vectors and one zero vector"
IN_FLIGHT_FIRST_ID="${SAVED_FIRST}"; IN_FLIGHT_MAX="${SAVED_MAXV}"

# What was sent and not acknowledged is added, even if the writer died
SAVED_OUT2="${OUT_LOCAL}"; SAVED_MAN2="${MANIFEST}"
OUT_LOCAL="${BENCH}/fold"; rm -rf -- "${OUT_LOCAL}"; mkdir -p "${OUT_LOCAL}"
MANIFEST="${OUT_LOCAL}/manifest.txt"
printf 'put 100 %s confirmed\n' "$(vec_for 100)" > "${MANIFEST}"
printf '100 %s\n101 %s\n102 %s\n' "$(vec_for 100)" "$(vec_for 101)" "$(vec_for 102)" > "${OUT_LOCAL}/in-flight-sent.txt"
fold_unacked_in_flight
row 17ee "1|2" "$(grep -c ' confirmed$' "${MANIFEST}")|$(grep -c ' uncertain$' "${MANIFEST}")" "an id that was sent and has no line becomes uncertain"
fold_unacked_in_flight
red_row 17ef "1|2" "$(grep -c ' confirmed$' "${MANIFEST}")|$(grep -c ' uncertain$' "${MANIFEST}")" "and doing it twice adds nothing"
OUT_LOCAL="${SAVED_OUT2}"; MANIFEST="${SAVED_MAN2}"
rm -rf -- "${BENCH}/fold"

# P2.cut.inflight is among the verdicts a run on the hosts expects
red_row 17eh "yes|yes" "$(grep -q 'P2.cut.inflight' "${GATE_DIR}/p2.sh" && echo yes || echo no)|$([ "$(grep -c '^[[:space:]]*EXPECTED=.*P2\.pre\.sysrq.*P2\.cut\.inflight' "${GATE_DIR}/p2.sh")" -ge 1 ] && echo yes || echo no)" "P2.cut.inflight is among the verdicts that a run on the hosts expects"

# ---- 17fa to 17fd: the writer and its verdict ----
#
# They call writer_in_flight and verdict_in_flight, and not only the
# functions those use.
SAVED_OUT3="${OUT_LOCAL}"; SAVED_MAN3="${MANIFEST}"; SAVED_HOSTS3="${ON_HOSTS}"
SAVED_FIRST3="${IN_FLIGHT_FIRST_ID}"; SAVED_MAX3="${IN_FLIGHT_MAX}"
OUT_LOCAL="${BENCH}/circuit"; rm -rf -- "${OUT_LOCAL}"; mkdir -p "${OUT_LOCAL}"
MANIFEST="${OUT_LOCAL}/manifest.txt"; : > "${MANIFEST}"
ON_HOSTS=1
: > "${BENCH}/state/1.accepts"
cat > "${BENCH}/home/1/naylamp/bin/naylampd" <<'FAKE'
#!/bin/sh
[ -e "${BENCH_STATE}/1.accepts" ] || exit 7
exit 0
FAKE
chmod +x "${BENCH}/home/1/naylamp/bin/naylampd"

# 17fa: with a range that repeats a vector the writer refuses, and
# writes no line
IN_FLIGHT_FIRST_ID=500; IN_FLIGHT_MAX=200
OUTPUT_17FA="$(writer_in_flight 2>&1)"
red_row 17fa "1|0" "$(printf '%s' "${OUTPUT_17FA}" | grep -c 'refusing to write in flight')|$(grep -c . "${MANIFEST}")" "with a range that repeats vectors, the writer refuses and writes nothing"

# 17fb: with the good range it writes
IN_FLIGHT_FIRST_ID="${SAVED_FIRST3}"; IN_FLIGHT_MAX=4
: > "${MANIFEST}"
writer_in_flight >/dev/null 2>&1
row 17fb "4" "$(grep -c ' confirmed$' "${MANIFEST}")" "and with the right range it writes"

# 17fc to 17fe: the verdict. It needs a write that was acknowledged and a later
# one that got no answer, which shows that the writer was at work when the power
# went.
T_CUT="$(now)"
CHECK_FAILED=0; VERDICTS=" "
verdict_in_flight
red_row 17fc "none" "$(verdict_of P2.cut.inflight)" "with acknowledged writes and none without an answer, the writer had ended, and P2.cut.inflight has no verdict"
printf 'unacked 104 2026-09-09T00:00:09Z\n' >> "${OUT_LOCAL}/in-flight.txt"
CHECK_FAILED=0; VERDICTS=" "
verdict_in_flight
row 17fe "pass" "$(verdict_of P2.cut.inflight)" "with a later one that got no answer, it passes"
printf '' > "${OUT_LOCAL}/in-flight.txt"
VERDICTS=" "; CHECK_FAILED=0
verdict_in_flight
red_row 17fd "none" "$(verdict_of P2.cut.inflight)" "and with none it has no verdict, which is not a failure"

IN_FLIGHT_MAX="${SAVED_MAX3}"; IN_FLIGHT_FIRST_ID="${SAVED_FIRST3}"
printf 'healthy binary, the same on all three\n' > "${BENCH}/home/1/naylamp/bin/naylampd"
rm -f -- "${BENCH}/state/1.accepts"; rm -rf -- "${BENCH}/circuit"
OUT_LOCAL="${SAVED_OUT3}"; MANIFEST="${SAVED_MAN3}"; ON_HOSTS="${SAVED_HOSTS3}"
CHECK_FAILED=0

# ---- 17gb: verdict_in_flight and the failures from before ----
#
# It opens a check of its own, and begin_check clears the flag of failures. So it
# is called after `end_check P2.cut.fired`, and a failure that was recorded
# there has to stay.
SAVED_CF="${CHECK_FAILED}"; SAVED_V="${VERDICTS}"; SAVED_OUT4="${OUT_LOCAL}"
OUT_LOCAL="${BENCH}/verdict"; rm -rf -- "${OUT_LOCAL}"; mkdir -p "${OUT_LOCAL}"
printf 'ack 100 2026-09-09T00:00:00Z 1788912000.000\nunacked 101 2026-09-09T00:00:01Z\n' > "${OUT_LOCAL}/in-flight.txt"
# What is looked at is the verdict of P2.cut.fired and not the flag, which by
# then belongs to the second check.
VERDICTS=" "; begin_check
fail "P2.cut.fired: a fake FAIL, to see whether it survives" >/dev/null 2>&1
end_check P2.cut.fired
verdict_in_flight >/dev/null 2>&1
red_row 17gb "fail|pass" "$(verdict_of P2.cut.fired)|$(verdict_of P2.cut.inflight)" "a failure of P2.cut.fired is still there after verdict_in_flight"
# A check that was given as not run stays that way, with one word in the seal.
VERDICTS=" "; begin_check
not_run P2.cut.bytes "for this row" >/dev/null 2>&1
end_check P2.cut.bytes
red_row 17gc " P2.cut.bytes=none " "${VERDICTS}" "ending a check that was given as not run adds no second word for it"
OUT_LOCAL="${SAVED_OUT4}"; CHECK_FAILED="${SAVED_CF}"; VERDICTS="${SAVED_V}"; T_CUT=""

# ---- 17ha to 17hc: on_exit, whole ----
#
# Several functions are called only from the exit trap, so the row runs all of
# it, in a subshell because it ends with exit. It looks at what is left: the
# seal with its line `closed:`, no marker, and no writer that could still add to
# the output after the seal.
SAVED_OUT5="${OUT_LOCAL}"; SAVED_MAN5="${MANIFEST}"; SAVED_HOSTS5="${ON_HOSTS}"
SAVED_RUN5="${RUN_STARTED}"; SAVED_EMIT5="${EMITTED}"; SAVED_V5="${VERDICTS}"
SAVED_EXP5="${EXPECTED}"; SAVED_RID5="${RUN_ID}"; SAVED_OD5="${OUT_DIR}"
OUT_DIR="${BENCH}/trap"; RUN_ID="20260909T000000Z-1"
OUT_LOCAL="${OUT_DIR}/p2-${RUN_ID}"
rm -rf -- "${OUT_DIR}"; mkdir -p "${OUT_LOCAL}"
MANIFEST="${OUT_LOCAL}/manifest.txt"
printf 'put 1 %s confirmed\n' "$(vec_for 1)" > "${MANIFEST}"
printf 'something the run wrote\n' > "${OUT_LOCAL}/hygiene.log"
ON_HOSTS=1; RUN_STARTED=1; EMITTED=1; SEAL_WRITTEN_HERE=0
EXPECTED="P2.build"; VERDICTS=" P2.build=pass "
SUBCOMMAND=all; STARTED_AT="2026-09-09T00:00:00Z"
write_running
# A process that stands for the writer. The trap has to stop it, or it would go
# on adding lines to the manifest after the seal.
sleep 120 &
IN_FLIGHT_PID=$!
( on_exit ) > /dev/null 2>&1
ALIVE_AFTER_THE_TRAP="$(kill -0 "${IN_FLIGHT_PID}" 2>/dev/null && echo yes || echo no)"
kill "${IN_FLIGHT_PID}" 2>/dev/null || true
row 17ha "yes|1|no|no" "$([ -e "${OUT_LOCAL}/SEALED" ] && echo yes || echo no)|$(grep -c '^closed:' "${OUT_LOCAL}/SEALED" 2>/dev/null || echo 0)|$([ -e "${OUT_LOCAL}/RUNNING" ] && echo yes || echo no)|${ALIVE_AFTER_THE_TRAP}" "after the exit trap the output has a seal with its closed line, and the marker and the writer are gone"
red_row 17hb "no" "$([ -e "${OUT_LOCAL}/SEALED.part" ] && echo yes || echo no)" "and nothing is left beside the seal"
# 17hc: a signal that comes while on_exit works. The stand-in of its first step
# sends it.
rm -rf -- "${OUT_LOCAL}"; mkdir -p "${OUT_LOCAL}"
printf 'something the run wrote\n' > "${OUT_LOCAL}/hygiene.log"
IN_FLIGHT_PID=""
write_running
set +e
(
	trap on_exit EXIT
	trap 'exit 143' TERM
	clean_fleet() { sh -c 'kill -TERM "${PPID}"'; }
	exit 0
) > /dev/null 2>&1
set -e
red_row 17hc "1|no" "$(cat "${OUT_LOCAL}/SEALED" 2>/dev/null | grep -c '^closed:' || true)|$([ -e "${OUT_LOCAL}/RUNNING" ] && echo yes || echo no)" "a signal that comes meanwhile does not cut it: the seal is there and closed, and the marker is gone"
rm -rf -- "${OUT_DIR}"
OUT_DIR="${SAVED_OD5}"; RUN_ID="${SAVED_RID5}"; OUT_LOCAL="${SAVED_OUT5}"
MANIFEST="${SAVED_MAN5}"; ON_HOSTS="${SAVED_HOSTS5}"; RUN_STARTED="${SAVED_RUN5}"
EMITTED="${SAVED_EMIT5}"; VERDICTS="${SAVED_V5}"; EXPECTED="${SAVED_EXP5}"
SEAL_WRITTEN_HERE=1; CHECK_FAILED=0

# ---- 17ja and 17jb: what verify-log is asked ----
#
# A stand-in answers as verify-log does for a replica that was cut just after an
# acknowledgement: the entry is on its disk, and its hard state does not call it
# committed yet. Only -durable finds it. verify has to give that flag, the
# manifest and the copy, and to return the status.
SAVED_BIN="${BIN}"; SAVED_MAN8="${MANIFEST}"
MANIFEST="${BENCH}/manifest-17j.txt"
printf '%s\n' '#!/bin/sh' 'printf "%s " "$@"' 'echo' 'case " $* " in *" -durable "*) exit 0 ;; esac' 'exit 1' > "${BENCH}/verify-log-fake"
chmod +x "${BENCH}/verify-log-fake"
BIN="${BENCH}/verify-log-fake"
rc=0; verify 2 "${BENCH}/copy-17j" "${BENCH}/17j.txt" || rc=$?
row 17ja "0|yes" "${rc}|$([[ "$(cat "${BENCH}/17j.txt")" == "verify-log -id 2 "*" -dir ${BENCH}/copy-17j -manifest ${MANIFEST} "* ]] && echo yes || echo no)" "verify asks for what the copy has on disk, and names the copy and the manifest"
printf '%s\n' '#!/bin/sh' 'exit 1' > "${BENCH}/verify-log-fake"
rc=0; verify 2 "${BENCH}/copy-17j" "${BENCH}/17j.txt" || rc=$?
red_row 17jb "1" "${rc}" "and it returns what verify-log answers"
BIN="${SAVED_BIN}"; MANIFEST="${SAVED_MAN8}"

# ---- 18 to 21: the questions to a host, against the stub ----
row 18 "aaaa-bbbb-cccc-0002" "$(boot_id_of 2)" "boot_id_of reads the boot id"
: > "${BENCH}/state/2.dead"
red_row 19 "2" "$( boot_id_of 2 >/dev/null 2>&1; echo $? )" "a host that does not answer returns 2, and not an empty answer"
rm -f -- "${BENCH}/state/2.dead"
row 20 "yes" "$(ask_on 1 'true' && echo yes || echo no)" "ask_on says yes on a host that answers"
row 21 "176" "$(sysrq_of 1)" "sysrq_of reads the value from the host"

# ---- 22 to 25: the canary ----
canary_plant 1 >/dev/null 2>&1
row 22 "${CANARY_SEED}" "$(canary_size 1)" "the canary is made with ${CANARY_SEED} bytes"
run_on 1 "$(canary_grow)" >/dev/null 2>&1
row 23 "$(( CANARY_SEED + CANARY_TAIL ))" "$(canary_size 1)" "and armed it has its tail on top"
# A cut that takes the tail with it, played by cutting the file to
# its first size.
head -c "${CANARY_SEED}" /dev/zero > "${BENCH}/home/1/${CANARY_REMOTE}"
row 24 "${CANARY_SEED}" "$(canary_size 1)" "after a cut it is back to its first size"
red_row 25 "$(( CANARY_SEED + CANARY_TAIL ))" "$(canary_plant 2 >/dev/null 2>&1; run_on 2 "$(canary_grow)" >/dev/null 2>&1; canary_size 2)" "a canary with its tail means that nothing was cut"

# 25b and 25c: the tail reaches the canary after the wait, right before the
# restart, and without it there is no restart. The sleep of these rows writes
# down what the canary has while the host waits.
mkdir -p "${BENCH}/cut"
printf '%s\n' '#!/bin/sh' 'shift; exec "$@"' > "${BENCH}/cut/sudo"
printf '%s\n' '#!/bin/sh' "wc -c < ${CANARY_REMOTE} | tr -d ' ' > waiting" > "${BENCH}/cut/sleep"
chmod +x "${BENCH}/cut/sudo" "${BENCH}/cut/sleep"
canary_plant 3 >/dev/null 2>&1
( PATH="${BENCH}/cut:${PATH}"; cut_on 3 "$(canary_ready)" "$(canary_grow)" )
row 25b "${CANARY_SEED}|$(( CANARY_SEED + CANARY_TAIL ))|b" "$(cat "${BENCH}/home/3/waiting")|$(canary_size 3)|$(cat "${BENCH}/home/3/proc/sysrq-trigger")" "the tail is added after the wait, right before the restart"
rm -f -- "${BENCH}/home/3/proc/sysrq-trigger"
( PATH="${BENCH}/cut:${PATH}"; cut_on 3 "$(canary_ready)" false )
red_row 25c "stays up" "$([ -e "${BENCH}/home/3/proc/sysrq-trigger" ] && echo restarts || echo "stays up")" "a host that cannot add its tail does not restart"

# ---- 26 to 31: the decisions of p2.sh, called by their names ----
row 26 "2" "$(majority_of 3)" "majority_of(3) is 2, as in engine/cluster/config.go"
row 27 "passes" "$(faithful_enough 2 3 && echo passes || echo fails)" "faithful_enough(2,3) passes, because the third copy may not have reached the disk"
red_row 28 "fails" "$(faithful_enough 0 3 && echo passes || echo fails)" "faithful_enough(0,3) fails"
red_row 29 "fails" "$(faithful_enough 1 3 && echo passes || echo fails)" "faithful_enough(1,3) fails"

# ---- 30 and 31: window_within ----
row 30 "inside" "$(window_within 1.2 && echo inside || echo outside)" "window_within(1.2) is inside the limit of ${WINDOW_MAX} s"
red_row 31 "outside" "$(window_within 31.0 && echo inside || echo outside)" "window_within(31.0) is not, and by then the system may have written it"

# ---- 32 to 39: each decision with a mistake in it, beside the real one ----
echo
echo "-- the same decisions with a mistake in them --"

# 32: listening_lines with `|| echo 0`
old_listening() { grep -c 'listening' "${FLEET}/node$1.log" 2>/dev/null || echo 0; }
red_row 32 "2" "$(old_listening 1 | wc -l | tr -d ' ')" "mutant: with || echo 0 the function gives two lines"

# 33 and 33b: entry_log_bytes without its check of what it reads.
#   33   the name exists and leads nowhere, which the -L of p2.sh catches
#   33b  the file is there and stat fails, so the arithmetic runs with an
#        empty operand
old_bytes() {
	local n="$1" t=0 f
	for f in "${FLEET}/node${n}/data"/raft-*.log; do
		[ -e "${f}" ] || continue
		t=$(( t + $(stat -f%z "${f}" 2>/dev/null || stat -c%s "${f}" 2>/dev/null) )) 2>/dev/null
	done
	printf '%d' "${t}"
}
red_row 33 "0" "$(old_bytes 2 2>/dev/null)" "mutant: without its check, a segment that leads nowhere adds 0 bytes"

# A stat that always fails, with the file there and readable.
mkdir -p "${BENCH}/bin-stat"
printf '#!/bin/sh\nexit 1\n' > "${BENCH}/bin-stat/stat"
chmod +x "${BENCH}/bin-stat/stat"
mkdir -p "${FLEET}/node3/data"
head -c 77 /dev/zero > "${FLEET}/node3/data/raft-1.log"
output_33b="$(PATH="${BENCH}/bin-stat:${PATH}" bash -c '
	set -euo pipefail
	t=0
	for f in "'"${FLEET}"'/node3/data"/raft-*.log; do
		[ -e "${f}" ] || continue
		t=$(( t + $(stat -f%z "${f}" 2>/dev/null || stat -c%s "${f}" 2>/dev/null) ))
	done
	printf "%d" "${t}"
	echo " and-the-script-went-on"' 2>/dev/null)"
red_row 33b "0 and-the-script-went-on" "${output_33b}" "mutant: when stat fails, the total stays at 0 and the script goes on"
# set +e, because p2.sh turns set -e on when it is sourced, and the function
# that returns 2 would end the subshell before its status is printed.
output_33c="$(PATH="${BENCH}/bin-stat:${PATH}" bash -c 'source "'"${GATE_DIR}"'/p2.sh" >/dev/null 2>&1; set +e; FLEET="'"${FLEET}"'"; entry_log_bytes 3 >/dev/null 2>&1; echo $?' 2>/dev/null)"
row 33c "2" "${output_33c}" "and entry_log_bytes returns 2 in the same case"

# 34 and 35: cut_whole with a limit of two, and the one of p2.sh.
old_cut_whole() { [ "$1" -ge 2 ]; }
red_row 34 "accepts" "$(old_cut_whole 2 3 && echo accepts || echo refuses)" "mutant: with a limit of two, a cut of two hosts would be accepted"
row 35 "refuses" "$(cut_whole 2 3 && echo accepts || echo refuses)" "cut_whole(2,3) rejects it"
row 36 "accepts" "$(cut_whole 3 3 && echo accepts || echo refuses)" "and cut_whole(3,3) accepts"

# 37: faithful_enough asking for the three, and the one of p2.sh
old_faithful() { [ "$1" -eq "$2" ]; }
red_row 37 "fails" "$(old_faithful 2 3 && echo passes || echo fails)" "mutant: asking for the three copies would fail a healthy fleet, because Raft answers with two"

# 38 and 39: which binary runs, by content. The three sums are the one that runs,
# the one of the mutant and the one of the real build.
row 38 "yes" "$(identity_confirmed cafe1234 cafe1234 deadbeef && echo yes || echo no)" "identity_confirmed accepts the mutant"
red_row 39 "no|no|no" "$(identity_confirmed deadbeef cafe1234 deadbeef && echo yes || echo no)|$(identity_confirmed 0badf00d cafe1234 deadbeef && echo yes || echo no)|$(identity_confirmed "" cafe1234 deadbeef && echo yes || echo no)" "and neither the real build, nor any other file, nor an empty answer"
red_row 39b "no" "$(identity_confirmed cafe1234 cafe1234 cafe1234 && echo yes || echo no)" "a mutant that is the same file as the real build is not one"

# 39c to 39g: canary_verdict and its five answers
row 39c "dry"         "$(canary_verdict 4096 4096 65536)"  "canary_verdict: the first size alone is a cut"
row 39d "whole"       "$(canary_verdict 69632 4096 65536)" "the whole size is not a cut"
row 39e "partial"      "$(canary_verdict 30000 4096 65536)" "a part of the tail is a cut"
red_row 39f "below-seed" "$(canary_verdict 100 4096 65536)"   "less than the first size means that synced bytes were lost"
red_row 39g "unreadable"     "$(canary_verdict "" 4096 65536)"    "an empty answer cannot be read"

# ---- 42 to 45: the status of the client ----
#
# On the hosts the client runs inside host 1, and its status comes back as the
# last line of the output. The whole line is compared. Anywhere else in the
# output, a text of the client could pass for it.
row 42 "0" "$(client_status "$(printf 'id=1 score=0.9\n__RC__=0\n')")" "the client exits 0"
red_row 43 "1" "$(client_status "$(printf 'error\n__RC__=3\n')")" "the client exits with another status"
red_row 44 "1" "$(client_status "$(printf 'id=1 text __RC__=0 glued\n__RC__=3\n')")" "its output holds __RC__=0 and its status is 3"
red_row 45 "2" "$(client_status "$(printf 'a half\n')")" "its output was cut and has no line with the status"

# ---- 46: committed() ----
#
# It reads the text after the last line feed and opens nothing. With grep over a
# here-string, exit=0 at the end of any line would do, and the shell would need
# a new file: with none left to open, a write that was acknowledged would read
# as one that was not. The third answer runs with a limit of three open files.
red_row 46 "yes|no|yes" "$(committed $'ok index=7\nexit=0' && echo yes || echo no)|$(committed $'exit=0\nexit=1' && echo yes || echo no)|$( (ulimit -n 3 && committed $'ok index=7\nexit=0') </dev/null 2>/dev/null && echo yes || echo no)" "committed() reads exit=0 only in the last line, and opens no file to do it"

# ---- 47: live_replicas ----
#
# A function plays ps. Without -ww it cuts each line at the width of a terminal.
FOLDER=/home/somebody/a/folder/whose/path/is/longer/than/the/width/of/a/terminal
ps() {
	local width=79 o
	for o in "$@"; do [ "${o}" != -ww ] || width=500; done
	cut -c "1-${width}" <<LISTING
  101 ${FOLDER}/p2-naylampd node -id 1 -listen 127.0.0.1:19401
  102 ${FOLDER}/naylampd-mutant node -id 2 -listen 127.0.0.1:19412
  103 ${FOLDER}/naylampd node -id 3 -listen 127.0.0.1:9401
  104 vi ${FOLDER}/p2-naylampd node
  105 grep p2-naylampd node
LISTING
}
red_row 47 "101 102 " "$(live_replicas)" "live_replicas finds the nodes of a rehearsal by the path of their program, however long, and neither a real node nor whoever names them"
unset -f ps

# ---- 40 and 41: the mutant has a path of its own ----
row 40 "0" "$(printf '%s' "${MUT_REMOTE}" | grep -c '^naylamp/bin/naylampd$')" "the mutant does not go to naylamp/bin/naylampd"
row 41 "1" "$(printf '%s' "${MUT_REMOTE}" | grep -c 'naylampd-mutant')" "it has a name of its own"

echo
echo "=============================================================================="
if [ "${SKIPPED}" -ne 0 ]; then
	echo "${SKIPPED} rows do not apply on this machine and are not counted; the reason of each is above"
fi
echo "RESULT: ${ROWS} rows, ${RED_ROWS} of them red, ${FAILING} failing"
# WHOLE is set here, after the summary and before the check that some row
# ran. Otherwise that exit would make the trap say that the bench stopped before
# its summary.
WHOLE=1
if [ "${ROWS}" -eq 0 ]; then
	echo "p2-parts-test: no row ran, so nothing was checked" >&2
	exit 1
fi
echo "Not covered: this bench starts no machine and cuts none. It checks the"
echo "functions of the script one by one. gate/p2-hosts-test.sh runs them together,"
echo "and a run on the hosts cuts for real."
echo "=============================================================================="
[ "${FAILING}" -eq 0 ] || exit 1
exit 0
