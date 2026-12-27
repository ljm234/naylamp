#!/usr/bin/env bash
# seal-test.sh: tests seal.sh, so that the folder of a run that was killed can be
# told from the one of a complete run, and no seal is lost or changed by a run
# that did not write it.
#
# The seal is written before the last check has its verdict, and finished when the
# run ends. So the rows plant a seal with one verdict less than it expects, as it
# is in the middle of a run, and finish it. Each one that must be refused has to
# leave the seal as it was, byte for byte, and nothing beside it.
#
# Usage: ./gate/seal-test.sh    (from any folder)
# Exit:  0 when every row holds
#
# shellcheck disable=SC2034  # seal.sh reads what the rows set
set -euo pipefail
export LC_ALL=C

echo "BENCH: seal-test"

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
WORK="$(mktemp -d "${TMPDIR:-/tmp}/seal-test.XXXXXX")"
trap 'chmod -R u+w "${WORK}"; rm -rf "${WORK}"' EXIT
cp "${HERE}/verdicts.sh" "${HERE}/seal.sh" "${WORK}/"

ROWS=0; FAILING=0; SKIPPED=0
row() { # row <name> <expected> <got> <what it says>
	ROWS=$((ROWS + 1))
	if [ "$2" = "$3" ]; then
		echo "ROW $1: PASS $4"
	else
		FAILING=$((FAILING + 1))
		echo "ROW $1: FAILING $4; expected <$2>, got <$3>; it said <$(tr '\n' ' ' < "${WORK}/said")>"
	fi
}

ID=20260908T100000Z-111
FOLDER="${WORK}/out/p1-${ID}"
CHECKS="P1.pre P1.exact P1.reach P1.red.ghost P1.hygiene"
BEFORE=" P1.pre=pass P1.exact=pass P1.reach=pass P1.red.ghost=pass "

# in_a_run <code>: runs it as a run of p1.sh that wrote the seal of FOLDER, with
# every verdict given. What it says goes to the file `said`.
in_a_run() {
	(
		set +e
		source "${WORK}/verdicts.sh"
		GATE=p1
		source "${WORK}/seal.sh"
		seal_facts() { echo "red arm on:  node 1"; }
		OUT_DIR="${WORK}/out"; RUN_ID="${ID}"; OUT_LOCAL="${FOLDER}"
		RUN_STARTED=1; SEAL_WRITTEN_HERE=1
		EXPECTED="${CHECKS}"; VERDICTS="${BEFORE}P1.hygiene=pass "
		eval "$1"
	) 2> "${WORK}/said"
}

# plant: the folder of a run whose seal is written and not finished.
plant() {
	rm -rf "${WORK}/out"
	mkdir -p "${FOLDER}"
	echo 'what the run wrote' > "${FOLDER}/run.txt"
	in_a_run 'SEAL_WRITTEN_HERE=0; VERDICTS="${BEFORE}"; seal_artifact' > /dev/null
	cp "${FOLDER}/SEALED" "${WORK}/planted"
}
# words <name>: how many words a line of the seal has.
words() { sed -n "s/^$1: *//p" "${FOLDER}/SEALED" | wc -w | tr -d ' '; }
# state: whether the seal is as it was planted, and what is beside it.
state() {
	cmp -s "${WORK}/planted" "${FOLDER}/SEALED" && printf 'as it was|' || printf 'changed|'
	(cd "${FOLDER}" && ls -A | tr '\n' ' ')
}
AS_IT_WAS="as it was|SEALED run.txt "

# ---- a run that ends ----

plant
row written "4 of 5|0" "$(words verdicts) of $(words expected)|$(grep -c '^closed:' "${FOLDER}/SEALED" || true)" "in the middle of a run the seal has a verdict less than it expects, and no line closed:"
in_a_run finish_seal
row finished "5 of 5|1" "$(words verdicts) of $(words expected)|$(grep -cE '^closed:      [0-9-]{10}T[0-9:]{8}Z$' "${FOLDER}/SEALED" || true)" "at the end it has them all, and the time when it was closed"
row the-rest "" "$(diff <(grep -v '^verdicts:' "${WORK}/planted") <(sed '$d' "${FOLDER}/SEALED" | sed '$d' | sed '$d' | grep -v '^verdicts:\|^closed:'))" "every other line is the same, byte for byte, but the last three"
sums() { ( cd "${FOLDER}" && grep -E '^[0-9a-f]{64}  ' SEALED | shasum -a 256 -c > /dev/null 2>&1 && echo hold || echo 'do not hold' ); }
row sums "hold|1" "$(sums)|$(tail -n 1 "${FOLDER}/SEALED" | grep -c '  \./run\.txt$')" "the last ones have the sum of the one file that the run wrote"
cp "${FOLDER}/run.txt" "${WORK}/kept.txt"; echo more >> "${FOLDER}/run.txt"
row sums-changed "do not hold" "$(sums)" "and a file that is changed afterwards does not agree with its sum"
cp "${WORK}/kept.txt" "${FOLDER}/run.txt"
cp "${FOLDER}/SEALED" "${WORK}/planted"
in_a_run finish_seal
row twice "${AS_IT_WAS}" "$(state)" "a second call changes nothing, and nothing is left beside the seal"
plant
in_a_run 'VERDICTS=" P1.pre=pass "; finish_seal'
row cut-short "1 of 5|1" "$(words verdicts) of $(words expected)|$(grep -c '^closed:' "${FOLDER}/SEALED")" "a run that stopped half way closes its seal with the verdicts that it has"
plant
printf 'a last line with no line feed' >> "${FOLDER}/SEALED"
in_a_run finish_seal
row last-line "1|1" "$(grep -c '^a last line with no line feed$' "${FOLDER}/SEALED")|$(grep -c '^closed:' "${FOLDER}/SEALED")" "a last line with no line feed is kept"

# ---- a seal that is not touched ----

plant
in_a_run 'SEAL_WRITTEN_HERE=0; VERDICTS=" P1.hygiene=pass "; seal_artifact; finish_seal'
row not-ours "${AS_IT_WAS}|1" "$(state)|$(grep -c 'did not write it' "${WORK}/said")" "the seal of another run stays as it was, and a message says so"
plant
in_a_run 'RUN_ID=20260908T100000Z-222; finish_seal'
row other-name "${AS_IT_WAS}|1" "$(state)|$(grep -c 'NOT completed' "${WORK}/said")" "so does the one of a folder that is not p1-<run id>"
plant
in_a_run "printf() { case \"\$2\" in 'expected:'*) builtin printf 'damaged\n' ;; *) builtin printf \"\$@\" ;; esac; }; finish_seal"
row damaged "${AS_IT_WAS}|1" "$(state)|$(grep -c 'did not match' "${WORK}/said")" "a new text with another line expected: is not used"
plant
in_a_run "printf() { [ -n \"\${2-}\" ] || return 0; builtin printf \"\$@\"; }; finish_seal"
row shorter "${AS_IT_WAS}|1" "$(state)|$(grep -c 'did not match' "${WORK}/said")" "nor one with fewer lines, here without the empty ones"
plant
sed '/^verdicts:/d' "${WORK}/planted" > "${FOLDER}/SEALED"
cp "${FOLDER}/SEALED" "${WORK}/planted"
in_a_run finish_seal
row no-line "${AS_IT_WAS}|1" "$(state)|$(grep -c 'no verdicts line' "${WORK}/said")" "one with no line verdicts: has nothing to finish"
plant
in_a_run 'shasum() { return 1; }; export -f shasum; find() { command find "$@" 2>/dev/null; case "$*" in *shasum*) return 1 ;; esac; }; finish_seal'
row no-sums "${AS_IT_WAS}|1" "$(state)|$(grep -c 'sums of its files could not' "${WORK}/said")" "one whose files cannot be summed is not finished"
plant
in_a_run 'mv() { return 1; }; finish_seal'
row not-moved "${AS_IT_WAS}|1" "$(state)|$(grep -c 'could not be moved' "${WORK}/said")" "a new text that cannot be moved over the seal is removed"
plant
chmod 500 "${FOLDER}"
if ( : > "${FOLDER}/probe" ) 2> /dev/null; then
	SKIPPED=$((SKIPPED + 1))
	echo "ROW not-writable: NOT APPLICABLE, mode 500 does not stop a write here, as happens for root"
else
	in_a_run finish_seal
	row not-writable "${AS_IT_WAS}|1" "$(state)|$(grep -c 'nothing could be written' "${WORK}/said")" "in a folder that cannot be written it stays as it was"
fi
chmod 700 "${FOLDER}"

# ---- a seal that is not written ----

rm -rf "${WORK}/out"; mkdir -p "${FOLDER}"; echo 'what the run wrote' > "${FOLDER}/run.txt"
row empty "0|run.txt " "$(in_a_run 'SEAL_WRITTEN_HERE=0; echo() { :; }; seal_artifact; printf %s "${SEAL_WRITTEN_HERE}"')|$(cd "${FOLDER}" && ls -A | tr '\n' ' ')" "one that comes out empty, as on a full disk, is removed, and the run does not count on it"
rm -f "${FOLDER}/run.txt"
in_a_run 'SEAL_WRITTEN_HERE=0; write_running; seal_artifact'
row nothing-in-it "RUNNING " "$(cd "${FOLDER}" && ls -A | tr '\n' ' ')" "a folder with only the marker of a live run gets none"
mkdir -p "${WORK}/out/p1-local-${ID}"; echo 'what the rehearsal wrote' > "${WORK}/out/p1-local-${ID}/run.txt"
in_a_run 'OUT_LOCAL="${OUT_DIR}/p1-local-${RUN_ID}"; SEAL_WRITTEN_HERE=0; seal_artifact'
row rehearsal "run.txt " "$(cd "${WORK}/out/p1-local-${ID}" && ls -A | tr '\n' ' ')" "nor does a rehearsal"

# ---- the marker ----

plant
in_a_run write_running
row marker-sealed "${AS_IT_WAS}|1" "$(state)|$(grep -c 'no RUNNING marker' "${WORK}/said")" "no marker is written in the folder of another run"
rm -f "${FOLDER}/SEALED"
in_a_run 'write_running; cp "${OUT_LOCAL}/RUNNING" "${WORK}/marker"; remove_running'
row marker "1|run.txt " "$(grep -c "^pid: $$\$" "${WORK}/marker")|$(cd "${FOLDER}" && ls -A | tr '\n' ' ')" "the marker has the pid of the run, and the run removes it"
echo 'pid: 1' > "${FOLDER}/RUNNING"
in_a_run remove_running
row marker-other "pid: 1" "$(cat "${FOLDER}/RUNNING")" "and it leaves the one of another process"

# ---- with a mistake in the file ----

/usr/bin/python3 - "${WORK}/seal.sh" <<'PYTHON'
import sys
path = sys.argv[1]
text = open(path, encoding='utf-8').read()
guard = '	[ "${SEAL_WRITTEN_HERE}" -eq 1 ] && [ -f "${OUT_LOCAL}/SEALED" ] || return 0\n'
if text.count(guard) != 1:
    sys.exit('the text of the mistake is there %d times and not once' % text.count(guard))
open(path, 'w', encoding='utf-8').write(text.replace(guard, ''))
PYTHON
plant
in_a_run 'SEAL_WRITTEN_HERE=0; VERDICTS=" P1.hygiene=pass "; finish_seal'
row without-the-guard "1 of 5" "$(words verdicts) of $(words expected)" "without its first line, finish_seal leaves the seal of the other run with one verdict"

[ "${SKIPPED}" -eq 0 ] || echo "${SKIPPED} row(s) do not apply here and are not counted"
echo "RESULT: ${ROWS} rows, ${FAILING} failing"
[ "${FAILING}" -eq 0 ]
