#!/bin/sh
# seal-test.sh: tests that gate/p1.sh finishes its seal, so that a run
# killed between the seal and its last verdict can be told from a
# complete one by its artifact.
#
# The seal, a file named SEALED, lists the verdicts a run expects and the ones
# it gave. It is written while the run is alive, before P1.hygiene gives its
# verdict, so a complete run would show 18 verdicts for 19 expected, the same as
# one that was killed there. finish_seal closes the seal at the end: it
# writes the last verdicts and a line `closed:` with the time.
#
# The rows check that both counts agree in a complete run, that a seal this run
# did not write is left alone, and that the line `expected:`, which the
# subcommand seals compares, comes out byte for byte the same.
#
# The function is taken from gate/p1.sh itself. If it is renamed or removed,
# nothing is found and the script says so.

set -eu

# The first line names the bench, which tells a saved run from a
# text that quotes its rows.
echo "BENCH: seal-test"

. "$(dirname "$0")/environment.sh"

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
P1="${ROOT}/gate/p1.sh"
[ -r "${P1}" ] || { echo "test: cannot read ${P1}" >&2; exit 2; }

WORK="${TMPDIR:-/tmp}/naylamp-seal-$$"
mkdir -p "${WORK}/out"

ROW_LOG="${WORK}/bench-rows"
: > "${ROW_LOG}"
log_row() { printf '%s\n' "$1" >> "${ROW_LOG}"; }
failing=0
row_fails() { echo "$1" >&2; failing=$((failing + 1)); }
# A row that does not apply here is announced and counted apart. gate/out is not
# in git, so the row that reads the seal of a real run has nothing to read in a
# clone, and a row about a folder that cannot be written shows nothing to root.
skipped=0
not_applicable() { echo "$1" >&2; skipped=$((skipped + 1)); }

WHOLE=0
leave() {
	if [ "${WHOLE}" -ne 1 ]; then
		echo "test: stopped before its total, so the rows above are not a result" >&2
		rm -rf -- "${TMPDIR:-/tmp}/naylamp-seal-$$" 2>/dev/null || true
		exit 1
	fi
	rm -rf -- "${TMPDIR:-/tmp}/naylamp-seal-$$" 2>/dev/null || true
}
trap leave EXIT

# ---- the function, taken from gate/p1.sh ----
SOURCE="${WORK}/finish_seal.sh"
awk '/^finish_seal\(\) \{$/,/^\}$/' "${P1}" > "${SOURCE}"
n_ext=$(grep -c '' "${SOURCE}" || true)
if [ "${n_ext}" -lt 20 ]; then
	echo "test: finish_seal was not found in gate/p1.sh, or has only ${n_ext} lines" >&2
	exit 1
fi
if ! grep -q 'SEAL_WRITTEN_HERE' "${SOURCE}"; then
	echo "test: finish_seal does not look at SEAL_WRITTEN_HERE, which is what row 4 tests" >&2
	exit 1
fi
echo "finish_seal, taken from gate/p1.sh: ${n_ext} lines"

# ---- a seal with the form of the real ones ----
WANTED="P1.pre P1.provenance P1.exact P1.ledger P1.reach P1.recall.500 P1.recall.5k P1.recall.50k P1.point.ledger P1.point.exact P1.point.reach P1.point.shape P1.point.floor P1.red.reach P1.red.ledger P1.red.ghost P1.red.floor P1.red.shape P1.hygiene"

plant() {
	# $1 = run id, $2 = the verdicts the seal already has
	rm -rf -- "${TMPDIR:-/tmp}/naylamp-seal-$$/out/p1-$1"
	mkdir -p "${TMPDIR:-/tmp}/naylamp-seal-$$/out/p1-$1"
	{
		echo "Phase 1 iron gate artifact, sealed by gate/p1.sh."
		echo
		echo "run id:      $1"
		echo "subcommand:  all"
		echo "started:     2026-09-08T10:00:00Z"
		echo "sealed:      2026-09-08T11:30:00Z"
		echo "HEAD:        0000000000000000000000000000000000000000"
		echo "uncommitted: 0"
		echo "hosts:       10.0.0.1,10.0.0.2,10.0.0.3"
		echo "red arm on:  node 1"
		echo "binaries:    aa bb"
		echo "expected:    ${WANTED}"
		echo "verdicts:    $2"
		echo
		echo "This file is what keeps make clean from taking the directory."
	} > "${TMPDIR:-/tmp}/naylamp-seal-$$/out/p1-$1/SEALED"
}

count() { grep -m1 "^$2:" "$1" | sed "s/^$2: *//" | tr ' ' '\n' | grep -c . || true; }

# All the verdicts, and the ones phase_hygiene writes, which are one fewer.
VERDICTS_WHOLE=""
for e in ${WANTED}; do VERDICTS_WHOLE="${VERDICTS_WHOLE}${e}=pass "; done
VERDICTS_PART=""
for e in ${WANTED}; do
	[ "${e}" = P1.hygiene ] && continue
	VERDICTS_PART="${VERDICTS_PART}${e}=pass "
done

# run_one <run id> <flag> <out_local>: leaves what it says on
# stderr in ${WORK}/err
run_one() {
	(
		# In gate/p1.sh, cleanup turns errexit off before it calls this
		# function, so a failed redirection does not end it. The rows
		# need the same setting.
		set +e
		. "${SOURCE}"
		OUT_DIR="${TMPDIR:-/tmp}/naylamp-seal-$$/out"
		RUN_ID="$1"
		SEAL_WRITTEN_HERE="$2"
		OUT_LOCAL="$3"
		VERDICTS=" ${VERDICTS_WHOLE}"
		finish_seal
	) 2> "${WORK}/err" || true
}

# ---- 1. a complete run ----
plant 20260908T100000Z-111 "${VERDICTS_PART}"
S="${WORK}/out/p1-20260908T100000Z-111/SEALED"
before_v=$(count "${S}" verdicts)
run_one 20260908T100000Z-111 1 "${WORK}/out/p1-20260908T100000Z-111"
after_v=$(count "${S}" verdicts)
after_e=$(count "${S}" expected)
if [ "${before_v}" -eq 18 ] && [ "${after_v}" -eq 19 ] && [ "${after_e}" -eq 19 ]; then
	log_row OK; echo "1 complete:  OK, the seal had ${before_v} verdicts of ${after_e} and now has ${after_v}"
else
	log_row FAILING; row_fails "1 complete:  FAILING, ${before_v} verdicts before and ${after_v} after, of ${after_e}"
fi

# ---- 2. the line `expected:` does not change ----
if [ "$(grep -m1 '^expected:' "${S}")" = "expected:    ${WANTED}" ]; then
	log_row OK; echo "2 expected:  OK, the line expected: is the same, byte for byte"
else
	log_row FAILING; row_fails "2 expected:  FAILING, the line expected: has changed: $(grep -m1 '^expected:' "${S}" | cut -c1-70)"
fi

# ---- 3. the seal is closed, with its time ----
if grep -qE '^closed:      [0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}Z$' "${S}"; then
	log_row OK; echo "3 closed:    OK, the seal says when it was finished"
else
	log_row FAILING; row_fails "3 closed:    FAILING, there is no line closed: with a time in UTC"
fi

# ---- 4. a seal that this run did not write ----
# `p1.sh hygiene <run id>` works on the artifact of another run, which is
# finished. The guard must ask SEAL_WRITTEN_HERE. SEALED_THIS_RUN is
# also 1 when the seal was only found there, and then nineteen verdicts
# would be replaced by two.
plant 20260908T100000Z-222 "${VERDICTS_PART}"
S2="${WORK}/out/p1-20260908T100000Z-222/SEALED"
md5_before=$(md5 -q "${S2}" 2>/dev/null || md5sum "${S2}" | cut -d' ' -f1)
run_one 20260908T100000Z-222 0 "${WORK}/out/p1-20260908T100000Z-222"
md5_after=$(md5 -q "${S2}" 2>/dev/null || md5sum "${S2}" | cut -d' ' -f1)
if [ "${md5_before}" = "${md5_after}" ]; then
	log_row OK; echo "4 flag:      OK, a seal that this run did not write is left as it was"
else
	log_row FAILING; row_fails "4 flag:      FAILING, the seal has changed with SEAL_WRITTEN_HERE=0"
fi

# ---- 5. a folder that is not of a run on real machines ----
# The folder exists and has a seal, so that the function gets as far as
# the check of its name.
mkdir -p "${WORK}/out/p1-local-20260908T100000Z-333"
plant 20260908T100000Z-333 "${VERDICTS_PART}"
cp "${WORK}/out/p1-20260908T100000Z-333/SEALED" "${WORK}/out/p1-local-20260908T100000Z-333/SEALED"
S3="${WORK}/out/p1-local-20260908T100000Z-333/SEALED"
md5_before=$(md5 -q "${S3}" 2>/dev/null || md5sum "${S3}" | cut -d' ' -f1)
run_one 20260908T100000Z-333 1 "${WORK}/out/p1-local-20260908T100000Z-333"
md5_after=$(md5 -q "${S3}" 2>/dev/null || md5sum "${S3}" | cut -d' ' -f1)
if [ "${md5_before}" = "${md5_after}" ] && grep -q 'NOT completed' "${WORK}/err"; then
	log_row OK; echo "5 name:      OK, a folder that is not p1-<run id> is refused with a message and left as it was"
else
	log_row FAILING; row_fails "5 name:      FAILING, the seal $([ "${md5_before}" = "${md5_after}" ] && echo is the same || echo has changed), and it said [$(head -c 80 "${WORK}/err")]"
fi

# ---- 6. a second call changes nothing ----
run_one 20260908T100000Z-111 1 "${WORK}/out/p1-20260908T100000Z-111"
n_closed=$(grep -c '^closed:' "${S}" || true)
n_verdicts=$(grep -c '^verdicts:' "${S}" || true)
if [ "${n_closed}" -eq 1 ] && [ "${n_verdicts}" -eq 1 ]; then
	log_row OK; echo "6 twice:     OK, a second call leaves one line closed: and one line verdicts:"
else
	log_row FAILING; row_fails "6 twice:     FAILING, ${n_closed} lines closed: and ${n_verdicts} lines verdicts: after a second call"
fi

# ---- 7. no temporary file is left ----
leftovers=$(find "${WORK}/out" -name 'SEALED.part' | wc -l | tr -d ' ')
if [ "${leftovers}" -eq 0 ]; then
	log_row OK; echo "7 leftover:  OK, no temporary file is left"
else
	log_row FAILING; row_fails "7 leftover:  FAILING, ${leftovers} temporary files are left"
fi

# ---- 8. the seal of a real run ----
# A copy of it. The original is not touched.
REAL="${ROOT}/gate/out/p1-20260904T204300Z-48669/SEALED"
if [ -r "${REAL}" ]; then
	mkdir -p "${WORK}/out/p1-20260904T204300Z-48669"
	cp "${REAL}" "${WORK}/out/p1-20260904T204300Z-48669/SEALED"
	S4="${WORK}/out/p1-20260904T204300Z-48669/SEALED"
	a_e=$(count "${S4}" expected); a_v=$(count "${S4}" verdicts)
	run_one 20260904T204300Z-48669 1 "${WORK}/out/p1-20260904T204300Z-48669"
	d_e=$(count "${S4}" expected); d_v=$(count "${S4}" verdicts)
	if [ "${a_e}" -eq 19 ] && [ "${a_v}" -eq 18 ] && [ "${d_e}" -eq 19 ] && [ "${d_v}" -eq 19 ]; then
		log_row OK; echo "8 real:      OK, the seal of a real run had ${a_v} verdicts of ${a_e} and now has ${d_v} of ${d_e}"
	else
		log_row FAILING; row_fails "8 real:      FAILING, the seal of a real run had ${a_v} verdicts of ${a_e} and now has ${d_v} of ${d_e}"
	fi
else
	not_applicable "8 real:      NOT APPLICABLE, ${REAL} is not in git"
fi

# ---- 9. a run that was cut short ----
# The two counts do not agree in a seal that was never closed, nor in one closed
# by a run that was interrupted. The line `closed:` is what tells them apart,
# and seals uses it to say which of the two it is.
plant 20260908T100000Z-444 "${VERDICTS_PART}"
S5="${WORK}/out/p1-20260908T100000Z-444/SEALED"
not_closed=$(grep -c '^closed:' "${S5}" || true)
c_e=$(count "${S5}" expected); c_v=$(count "${S5}" verdicts)
# The same run, interrupted. EXPECTED is set whole at the start and VERDICTS
# grows with each phase, so the function is called with some of the verdicts.
plant 20260908T100000Z-445 "${VERDICTS_PART}"
S5b="${WORK}/out/p1-20260908T100000Z-445/SEALED"
(
	. "${SOURCE}"
	OUT_DIR="${TMPDIR:-/tmp}/naylamp-seal-$$/out"
	RUN_ID=20260908T100000Z-445
	SEAL_WRITTEN_HERE=1
	OUT_LOCAL="${TMPDIR:-/tmp}/naylamp-seal-$$/out/p1-20260908T100000Z-445"
	VERDICTS=" P1.pre=pass P1.provenance=pass"
	finish_seal
) 2>/dev/null || true
with_closing=$(grep -c '^closed:' "${S5b}" || true)
d_e=$(count "${S5b}" expected); d_v=$(count "${S5b}" verdicts)
if [ "${not_closed}" -eq 0 ] && [ "${c_e}" -ne "${c_v}" ] \
	&& [ "${with_closing}" -eq 1 ] && [ "${d_e}" -ne "${d_v}" ]; then
	log_row OK; echo "9 cut short: OK, a seal that was not closed has ${c_v} verdicts of ${c_e}, and one closed by a run that was cut short ${d_v} of ${d_e}"
else
	log_row FAILING; row_fails "9 cut short: FAILING, lines closed: ${not_closed} and ${with_closing}; verdicts ${c_v} of ${c_e} and ${d_v} of ${d_e}"
fi

# ---- 10. red: row 4 with the wrong flag ----
# With SEALED_THIS_RUN in the guard, the seal of the other run is overwritten,
# and row 4 would have to fail.
sed 's/SEAL_WRITTEN_HERE/SEALED_THIS_RUN/g' "${SOURCE}" > "${WORK}/mutant.sh"
if cmp -s "${SOURCE}" "${WORK}/mutant.sh"; then
	log_row FAILING; row_fails "10 red:      FAILING, the mutation changed nothing"
else
	plant 20260908T100000Z-555 "${VERDICTS_PART}"
	S6="${WORK}/out/p1-20260908T100000Z-555/SEALED"
	m_before=$(md5 -q "${S6}" 2>/dev/null || md5sum "${S6}" | cut -d' ' -f1)
	(
		. "${WORK}/mutant.sh"
		OUT_DIR="${TMPDIR:-/tmp}/naylamp-seal-$$/out"
		RUN_ID=20260908T100000Z-555
		SEALED_THIS_RUN=1
		OUT_LOCAL="${TMPDIR:-/tmp}/naylamp-seal-$$/out/p1-20260908T100000Z-555"
		VERDICTS=" P1.pre=pass P1.hygiene=pass"
		finish_seal
	) 2>/dev/null || true
	m_after=$(md5 -q "${S6}" 2>/dev/null || md5sum "${S6}" | cut -d' ' -f1)
	m_v=$(count "${S6}" verdicts)
	if [ "${m_before}" != "${m_after}" ] && [ "${m_v}" -eq 2 ]; then
		log_row OK; echo "10 red:      OK, with the wrong flag the seal of the other run is left with ${m_v} verdicts of 18"
	else
		log_row FAILING; row_fails "10 red:      FAILING, the wrong flag changes nothing, so row 4 shows nothing"
	fi
fi

# ---- 11 and 12. when the seal cannot be closed ----
# The rows above follow the path where all goes well. These two force a
# refusal, one with a mutation and one with a real cause. In both the seal has
# to stay as it was, byte for byte, with no temporary file beside it, and the
# function has to say it.
check_refusal() {
	# $1 = label, $2 = run id, $3 = what the row shows
	local label="$1" runid="$2" what="$3" m_after leftovers
	m_after=$(md5 -q "${WORK}/out/p1-${runid}/SEALED" 2>/dev/null || md5sum "${WORK}/out/p1-${runid}/SEALED" | cut -d' ' -f1)
	leftovers=$(find "${WORK}/out/p1-${runid}" -name 'SEALED.part' 2>/dev/null | wc -l | tr -d ' ')
	if [ "${m_after}" = "${MD5_BEFORE}" ] && [ "${leftovers}" -eq 0 ] \
		&& grep -q 'could not be completed' "${WORK}/err"; then
		log_row OK; echo "${label} OK, ${what}: the seal is as it was, nothing is left beside it, and a message says so"
	else
		log_row FAILING
		row_fails "${label} FAILING, the seal $([ "${m_after}" = "${MD5_BEFORE}" ] && echo is the same || echo has changed), ${leftovers} temporary files are left, and it said [$(head -c 60 "${WORK}/err")]"
	fi
}

# 11: the new text comes out damaged, and the check of `expected:` stops it.
plant 20260908T100011Z-777 "${VERDICTS_PART}"
S11="${WORK}/out/p1-20260908T100011Z-777/SEALED"
MD5_BEFORE=$(md5 -q "${S11}" 2>/dev/null || md5sum "${S11}" | cut -d' ' -f1)
sed 's|{line}" ;;|{line}XX" ;;|' "${SOURCE}" > "${WORK}/broken-11.sh"
if cmp -s "${SOURCE}" "${WORK}/broken-11.sh"; then
	log_row FAILING; row_fails "11 damaged:  FAILING, the mutation changed nothing"
else
	(
		set +e
		. "${WORK}/broken-11.sh"
		OUT_DIR="${TMPDIR:-/tmp}/naylamp-seal-$$/out"
		RUN_ID=20260908T100011Z-777
		SEAL_WRITTEN_HERE=1
		OUT_LOCAL="${TMPDIR:-/tmp}/naylamp-seal-$$/out/p1-20260908T100011Z-777"
		VERDICTS=" ${VERDICTS_WHOLE}"
		finish_seal
	) 2> "${WORK}/err" || true
	check_refusal "11 damaged: " 20260908T100011Z-777 "a new text with a damaged line is refused"
fi

# 12: nothing can be written beside the seal, which is how this happens in a real
# run. Root writes in any folder, so with root the row has nothing to show.
if [ "$(id -u)" -eq 0 ]; then
	not_applicable "12 no write: NOT APPLICABLE, root can write in any folder"
else
	plant 20260908T100012Z-777 "${VERDICTS_PART}"
	S12="${WORK}/out/p1-20260908T100012Z-777/SEALED"
	MD5_BEFORE=$(md5 -q "${S12}" 2>/dev/null || md5sum "${S12}" | cut -d' ' -f1)
	chmod 500 "${WORK}/out/p1-20260908T100012Z-777"
	run_one 20260908T100012Z-777 1 "${WORK}/out/p1-20260908T100012Z-777"
	chmod 700 "${WORK}/out/p1-20260908T100012Z-777"
	check_refusal "12 no write: " 20260908T100012Z-777 "nothing can be written beside the seal"
fi

# ---- 13. a seal with no line `verdicts:` ----
# There is nothing to finish in it, and the function has to say so.
mkdir -p "${WORK}/out/p1-20260908T100014Z-777"
printf 'run id:      20260908T100014Z-777\nexpected:    A B C\nfin\n' > "${WORK}/out/p1-20260908T100014Z-777/SEALED"
SV="${WORK}/out/p1-20260908T100014Z-777/SEALED"
sv_before=$(md5 -q "${SV}" 2>/dev/null || md5sum "${SV}" | cut -d' ' -f1)
run_one 20260908T100014Z-777 1 "${WORK}/out/p1-20260908T100014Z-777"
sv_after=$(md5 -q "${SV}" 2>/dev/null || md5sum "${SV}" | cut -d' ' -f1)
if [ "${sv_before}" = "${sv_after}" ] && grep -q 'no verdicts line' "${WORK}/err"; then
	log_row OK; echo "13 no line:  OK, a seal with no line verdicts: is left as it was, and a message says so"
else
	log_row FAILING; row_fails "13 no line:  FAILING, the seal $([ "${sv_before}" = "${sv_after}" ] && echo is the same || echo has changed), and it said [$(head -c 60 "${WORK}/err")]"
fi

# ---- 14. a seal whose last line has no line feed ----
# `read` returns false on that line, and it would be lost. The count
# of lines would not show it, because the line `closed:` makes up for
# the one that is missing.
mkdir -p "${WORK}/out/p1-20260908T100015Z-777"
printf 'run id:      20260908T100015Z-777\nexpected:    A B C\nverdicts:    A=pass\na last line with no line feed' > "${WORK}/out/p1-20260908T100015Z-777/SEALED"
run_one 20260908T100015Z-777 1 "${WORK}/out/p1-20260908T100015Z-777"
if grep -q '^a last line with no line feed$' "${WORK}/out/p1-20260908T100015Z-777/SEALED"; then
	log_row OK; echo "14 last:     OK, a last line with no line feed is kept"
else
	log_row FAILING; row_fails "14 last:     FAILING, a last line with no line feed is lost"
fi

# ---- 15. the count of lines ----
# It guards against a new text that loses lines and keeps `expected:` as it was.
# The mutation drops the empty lines, so the text ends up one line short. The
# case of row 14 is another one: there the count comes out right.
plant 20260908T100015Z-777 "${VERDICTS_PART}"
S15="${WORK}/out/p1-20260908T100015Z-777/SEALED"
MD5_BEFORE=$(md5 -q "${S15}" 2>/dev/null || md5sum "${S15}" | cut -d' ' -f1)
sed 's|closed:\*) ;;|closed:*\|"") ;;|' "${SOURCE}" > "${WORK}/broken-15.sh"
if cmp -s "${SOURCE}" "${WORK}/broken-15.sh"; then
	log_row FAILING; row_fails "15 shorter:  FAILING, the mutation changed nothing"
else
	(
		set +e
		. "${WORK}/broken-15.sh"
		OUT_DIR="${TMPDIR:-/tmp}/naylamp-seal-$$/out"
		RUN_ID=20260908T100015Z-777
		SEAL_WRITTEN_HERE=1
		OUT_LOCAL="${TMPDIR:-/tmp}/naylamp-seal-$$/out/p1-20260908T100015Z-777"
		VERDICTS=" ${VERDICTS_WHOLE}"
		finish_seal
	) 2> "${WORK}/err" || true
	check_refusal "15 shorter: " 20260908T100015Z-777 "a new text with fewer lines is refused"
fi

# ---- the total ----
n_rows=$(grep -c . "${ROW_LOG}" || true)
n_failing=$(grep -c '^FAILING$' "${ROW_LOG}" || true)
if [ "${skipped}" -ne 0 ]; then
	echo "${skipped} row(s) do not apply here and are not counted"
fi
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
echo "test: gate/p1.sh finishes its own seal and no other, and a run that was cut short can be told from a complete one"
