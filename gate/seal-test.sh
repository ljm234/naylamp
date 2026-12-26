#!/bin/sh
# seal-test.sh: tests that gate/p1.sh finishes its seal, so that a run
# killed between the seal and its last verdict can be told from a
# complete one by its artifact.
#
# The seal, a file named SEALED, lists the verdicts a run expects and the ones
# it gave. It is written while the run is alive, before P1.hygiene gives its
# verdict, so a complete run would show 18 verdicts for 19 expected, the same as
# one that was killed there. completa_el_sello closes the seal at the end: it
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

RAIZ="$(cd "$(dirname "$0")/.." && pwd)"
P1="${RAIZ}/gate/p1.sh"
[ -r "${P1}" ] || { echo "test: cannot read ${P1}" >&2; exit 2; }

CAJON="${TMPDIR:-/tmp}/naylamp-sello-$$"
mkdir -p "${CAJON}/out"

ROW_LOG="${CAJON}/bench-rows"
: > "${ROW_LOG}"
anota_fila() { printf '%s\n' "$1" >> "${ROW_LOG}"; }
fallos=0
mal() { echo "$1" >&2; fallos=$((fallos + 1)); }
# A row that does not apply here is announced and counted apart. gate/out is not
# in git, so the row that reads the seal of a real run has nothing to read in a
# clone, and a row about a folder that cannot be written shows nothing to root.
omitidas=0
no_aplica() { echo "$1" >&2; omitidas=$((omitidas + 1)); }

COMPLETO=0
limpia_y_cierra() {
	if [ "${COMPLETO}" -ne 1 ]; then
		echo "test: stopped before its total, so the rows above are not a result" >&2
		rm -rf -- "${TMPDIR:-/tmp}/naylamp-sello-$$" 2>/dev/null || true
		exit 1
	fi
	rm -rf -- "${TMPDIR:-/tmp}/naylamp-sello-$$" 2>/dev/null || true
}
trap limpia_y_cierra EXIT

# ---- the function, taken from gate/p1.sh ----
FUENTE="${CAJON}/completa_el_sello.sh"
awk '/^completa_el_sello\(\) \{$/,/^\}$/' "${P1}" > "${FUENTE}"
n_ext=$(grep -c '' "${FUENTE}" || true)
if [ "${n_ext}" -lt 20 ]; then
	echo "test: completa_el_sello was not found in gate/p1.sh, or has only ${n_ext} lines" >&2
	exit 1
fi
if ! grep -q 'SELLO_ESCRITO_AQUI' "${FUENTE}"; then
	echo "test: completa_el_sello does not look at SELLO_ESCRITO_AQUI, which is what row 4 tests" >&2
	exit 1
fi
echo "completa_el_sello, taken from gate/p1.sh: ${n_ext} lines"

# ---- a seal with the form of the real ones ----
ESPERADOS="P1.pre P1.provenance P1.exact P1.ledger P1.reach P1.recall.500 P1.recall.5k P1.recall.50k P1.point.ledger P1.point.exact P1.point.reach P1.point.shape P1.point.floor P1.red.reach P1.red.ledger P1.red.ghost P1.red.floor P1.red.shape P1.hygiene"

siembra() {
	# $1 = run id, $2 = the verdicts the seal already has
	rm -rf -- "${TMPDIR:-/tmp}/naylamp-sello-$$/out/p1-$1"
	mkdir -p "${TMPDIR:-/tmp}/naylamp-sello-$$/out/p1-$1"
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
		echo "expected:    ${ESPERADOS}"
		echo "verdicts:    $2"
		echo
		echo "This file is what keeps make clean from taking the directory."
	} > "${TMPDIR:-/tmp}/naylamp-sello-$$/out/p1-$1/SEALED"
}

cuenta() { grep -m1 "^$2:" "$1" | sed "s/^$2: *//" | tr ' ' '\n' | grep -c . || true; }

# All the verdicts, and the ones phase_hygiene writes, which are one fewer.
VER_COMPLETO=""
for e in ${ESPERADOS}; do VER_COMPLETO="${VER_COMPLETO}${e}=pass "; done
VER_PARCIAL=""
for e in ${ESPERADOS}; do
	[ "${e}" = P1.hygiene ] && continue
	VER_PARCIAL="${VER_PARCIAL}${e}=pass "
done

# corre <run id> <flag> <out_local>: leaves what it says on
# stderr in ${CAJON}/err
corre() {
	(
		# In gate/p1.sh, cleanup turns errexit off before it calls this
		# function, so a failed redirection does not end it. The rows
		# need the same setting.
		set +e
		. "${FUENTE}"
		OUT_DIR="${TMPDIR:-/tmp}/naylamp-sello-$$/out"
		RUN_ID="$1"
		SELLO_ESCRITO_AQUI="$2"
		OUT_LOCAL="$3"
		VERDICTS=" ${VER_COMPLETO}"
		completa_el_sello
	) 2> "${CAJON}/err" || true
}

# ---- 1. a complete run ----
siembra 20260908T100000Z-111 "${VER_PARCIAL}"
S="${CAJON}/out/p1-20260908T100000Z-111/SEALED"
antes_v=$(cuenta "${S}" verdicts)
corre 20260908T100000Z-111 1 "${CAJON}/out/p1-20260908T100000Z-111"
despues_v=$(cuenta "${S}" verdicts)
despues_e=$(cuenta "${S}" expected)
if [ "${antes_v}" -eq 18 ] && [ "${despues_v}" -eq 19 ] && [ "${despues_e}" -eq 19 ]; then
	anota_fila OK; echo "1 complete:  OK, the seal had ${antes_v} verdicts of ${despues_e} and now has ${despues_v}"
else
	anota_fila FAILING; mal "1 complete:  FAILING, ${antes_v} verdicts before and ${despues_v} after, of ${despues_e}"
fi

# ---- 2. the line `expected:` does not change ----
if [ "$(grep -m1 '^expected:' "${S}")" = "expected:    ${ESPERADOS}" ]; then
	anota_fila OK; echo "2 expected:  OK, the line expected: is the same, byte for byte"
else
	anota_fila FAILING; mal "2 expected:  FAILING, the line expected: has changed: $(grep -m1 '^expected:' "${S}" | cut -c1-70)"
fi

# ---- 3. the seal is closed, with its time ----
if grep -qE '^closed:      [0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}Z$' "${S}"; then
	anota_fila OK; echo "3 closed:    OK, the seal says when it was finished"
else
	anota_fila FAILING; mal "3 closed:    FAILING, there is no line closed: with a time in UTC"
fi

# ---- 4. a seal that this run did not write ----
# `p1.sh hygiene <run id>` works on the artifact of another run, which is
# finished. The guard must ask SELLO_ESCRITO_AQUI. SEALED_THIS_RUN is
# also 1 when the seal was only found there, and then nineteen verdicts
# would be replaced by two.
siembra 20260908T100000Z-222 "${VER_PARCIAL}"
S2="${CAJON}/out/p1-20260908T100000Z-222/SEALED"
md5_antes=$(md5 -q "${S2}" 2>/dev/null || md5sum "${S2}" | cut -d' ' -f1)
corre 20260908T100000Z-222 0 "${CAJON}/out/p1-20260908T100000Z-222"
md5_despues=$(md5 -q "${S2}" 2>/dev/null || md5sum "${S2}" | cut -d' ' -f1)
if [ "${md5_antes}" = "${md5_despues}" ]; then
	anota_fila OK; echo "4 flag:      OK, a seal that this run did not write is left as it was"
else
	anota_fila FAILING; mal "4 flag:      FAILING, the seal has changed with SELLO_ESCRITO_AQUI=0"
fi

# ---- 5. a folder that is not of a run on real machines ----
# The folder exists and has a seal, so that the function gets as far as
# the check of its name.
mkdir -p "${CAJON}/out/p1-local-20260908T100000Z-333"
siembra 20260908T100000Z-333 "${VER_PARCIAL}"
cp "${CAJON}/out/p1-20260908T100000Z-333/SEALED" "${CAJON}/out/p1-local-20260908T100000Z-333/SEALED"
S3="${CAJON}/out/p1-local-20260908T100000Z-333/SEALED"
md5_antes=$(md5 -q "${S3}" 2>/dev/null || md5sum "${S3}" | cut -d' ' -f1)
corre 20260908T100000Z-333 1 "${CAJON}/out/p1-local-20260908T100000Z-333"
md5_despues=$(md5 -q "${S3}" 2>/dev/null || md5sum "${S3}" | cut -d' ' -f1)
if [ "${md5_antes}" = "${md5_despues}" ] && grep -q 'NOT completed' "${CAJON}/err"; then
	anota_fila OK; echo "5 name:      OK, a folder that is not p1-<run id> is refused with a message and left as it was"
else
	anota_fila FAILING; mal "5 name:      FAILING, the seal $([ "${md5_antes}" = "${md5_despues}" ] && echo is the same || echo has changed), and it said [$(head -c 80 "${CAJON}/err")]"
fi

# ---- 6. a second call changes nothing ----
corre 20260908T100000Z-111 1 "${CAJON}/out/p1-20260908T100000Z-111"
n_closed=$(grep -c '^closed:' "${S}" || true)
n_ver=$(grep -c '^verdicts:' "${S}" || true)
if [ "${n_closed}" -eq 1 ] && [ "${n_ver}" -eq 1 ]; then
	anota_fila OK; echo "6 twice:     OK, a second call leaves one line closed: and one line verdicts:"
else
	anota_fila FAILING; mal "6 twice:     FAILING, ${n_closed} lines closed: and ${n_ver} lines verdicts: after a second call"
fi

# ---- 7. no temporary file is left ----
restos=$(find "${CAJON}/out" -name 'SEALED.a-medias' | wc -l | tr -d ' ')
if [ "${restos}" -eq 0 ]; then
	anota_fila OK; echo "7 leftover:  OK, no temporary file is left"
else
	anota_fila FAILING; mal "7 leftover:  FAILING, ${restos} temporary files are left"
fi

# ---- 8. the seal of a real run ----
# A copy of it. The original is not touched.
REAL="${RAIZ}/gate/out/p1-20260904T204300Z-48669/SEALED"
if [ -r "${REAL}" ]; then
	mkdir -p "${CAJON}/out/p1-20260904T204300Z-48669"
	cp "${REAL}" "${CAJON}/out/p1-20260904T204300Z-48669/SEALED"
	S4="${CAJON}/out/p1-20260904T204300Z-48669/SEALED"
	a_e=$(cuenta "${S4}" expected); a_v=$(cuenta "${S4}" verdicts)
	corre 20260904T204300Z-48669 1 "${CAJON}/out/p1-20260904T204300Z-48669"
	d_e=$(cuenta "${S4}" expected); d_v=$(cuenta "${S4}" verdicts)
	if [ "${a_e}" -eq 19 ] && [ "${a_v}" -eq 18 ] && [ "${d_e}" -eq 19 ] && [ "${d_v}" -eq 19 ]; then
		anota_fila OK; echo "8 real:      OK, the seal of a real run had ${a_v} verdicts of ${a_e} and now has ${d_v} of ${d_e}"
	else
		anota_fila FAILING; mal "8 real:      FAILING, the seal of a real run had ${a_v} verdicts of ${a_e} and now has ${d_v} of ${d_e}"
	fi
else
	no_aplica "8 real:      NOT APPLICABLE, ${REAL} is not in git"
fi

# ---- 9. a run that was cut short ----
# The two counts do not agree in a seal that was never closed, nor in one closed
# by a run that was interrupted. The line `closed:` is what tells them apart,
# and seals uses it to say which of the two it is.
siembra 20260908T100000Z-444 "${VER_PARCIAL}"
S5="${CAJON}/out/p1-20260908T100000Z-444/SEALED"
sin_cerrar=$(grep -c '^closed:' "${S5}" || true)
c_e=$(cuenta "${S5}" expected); c_v=$(cuenta "${S5}" verdicts)
# The same run, interrupted. EXPECTED is set whole at the start and VERDICTS
# grows with each phase, so the function is called with some of the verdicts.
siembra 20260908T100000Z-445 "${VER_PARCIAL}"
S5b="${CAJON}/out/p1-20260908T100000Z-445/SEALED"
(
	. "${FUENTE}"
	OUT_DIR="${TMPDIR:-/tmp}/naylamp-sello-$$/out"
	RUN_ID=20260908T100000Z-445
	SELLO_ESCRITO_AQUI=1
	OUT_LOCAL="${TMPDIR:-/tmp}/naylamp-sello-$$/out/p1-20260908T100000Z-445"
	VERDICTS=" P1.pre=pass P1.provenance=pass"
	completa_el_sello
) 2>/dev/null || true
con_cierre=$(grep -c '^closed:' "${S5b}" || true)
d_e=$(cuenta "${S5b}" expected); d_v=$(cuenta "${S5b}" verdicts)
if [ "${sin_cerrar}" -eq 0 ] && [ "${c_e}" -ne "${c_v}" ] \
	&& [ "${con_cierre}" -eq 1 ] && [ "${d_e}" -ne "${d_v}" ]; then
	anota_fila OK; echo "9 cut short: OK, a seal that was not closed has ${c_v} verdicts of ${c_e}, and one closed by a run that was cut short ${d_v} of ${d_e}"
else
	anota_fila FAILING; mal "9 cut short: FAILING, lines closed: ${sin_cerrar} and ${con_cierre}; verdicts ${c_v} of ${c_e} and ${d_v} of ${d_e}"
fi

# ---- 10. red: row 4 with the wrong flag ----
# With SEALED_THIS_RUN in the guard, the seal of the other run is overwritten,
# and row 4 would have to fail.
sed 's/SELLO_ESCRITO_AQUI/SEALED_THIS_RUN/g' "${FUENTE}" > "${CAJON}/mutante.sh"
if cmp -s "${FUENTE}" "${CAJON}/mutante.sh"; then
	anota_fila FAILING; mal "10 red:      FAILING, the mutation changed nothing"
else
	siembra 20260908T100000Z-555 "${VER_PARCIAL}"
	S6="${CAJON}/out/p1-20260908T100000Z-555/SEALED"
	m_antes=$(md5 -q "${S6}" 2>/dev/null || md5sum "${S6}" | cut -d' ' -f1)
	(
		. "${CAJON}/mutante.sh"
		OUT_DIR="${TMPDIR:-/tmp}/naylamp-sello-$$/out"
		RUN_ID=20260908T100000Z-555
		SEALED_THIS_RUN=1
		OUT_LOCAL="${TMPDIR:-/tmp}/naylamp-sello-$$/out/p1-20260908T100000Z-555"
		VERDICTS=" P1.pre=pass P1.hygiene=pass"
		completa_el_sello
	) 2>/dev/null || true
	m_despues=$(md5 -q "${S6}" 2>/dev/null || md5sum "${S6}" | cut -d' ' -f1)
	m_v=$(cuenta "${S6}" verdicts)
	if [ "${m_antes}" != "${m_despues}" ] && [ "${m_v}" -eq 2 ]; then
		anota_fila OK; echo "10 red:      OK, with the wrong flag the seal of the other run is left with ${m_v} verdicts of 18"
	else
		anota_fila FAILING; mal "10 red:      FAILING, the wrong flag changes nothing, so row 4 shows nothing"
	fi
fi

# ---- 11 and 12. when the seal cannot be closed ----
# The rows above follow the path where all goes well. These two force a
# refusal, one with a mutation and one with a real cause. In both the seal has
# to stay as it was, byte for byte, with no temporary file beside it, and the
# function has to say it.
comprueba_rechazo() {
	# $1 = label, $2 = run id, $3 = what the row shows
	local eti="$1" runid="$2" glosa="$3" m_despues restos
	m_despues=$(md5 -q "${CAJON}/out/p1-${runid}/SEALED" 2>/dev/null || md5sum "${CAJON}/out/p1-${runid}/SEALED" | cut -d' ' -f1)
	restos=$(find "${CAJON}/out/p1-${runid}" -name 'SEALED.a-medias' 2>/dev/null | wc -l | tr -d ' ')
	if [ "${m_despues}" = "${MD5_ANTES}" ] && [ "${restos}" -eq 0 ] \
		&& grep -q 'could not be completed' "${CAJON}/err"; then
		anota_fila OK; echo "${eti} OK, ${glosa}: the seal is as it was, nothing is left beside it, and a message says so"
	else
		anota_fila FAILING
		mal "${eti} FAILING, the seal $([ "${m_despues}" = "${MD5_ANTES}" ] && echo is the same || echo has changed), ${restos} temporary files are left, and it said [$(head -c 60 "${CAJON}/err")]"
	fi
}

# 11: the new text comes out damaged, and the check of `expected:` stops it.
siembra 20260908T100011Z-777 "${VER_PARCIAL}"
S11="${CAJON}/out/p1-20260908T100011Z-777/SEALED"
MD5_ANTES=$(md5 -q "${S11}" 2>/dev/null || md5sum "${S11}" | cut -d' ' -f1)
sed 's|{linea}" ;;|{linea}XX" ;;|' "${FUENTE}" > "${CAJON}/rota-11.sh"
if cmp -s "${FUENTE}" "${CAJON}/rota-11.sh"; then
	anota_fila FAILING; mal "11 damaged:  FAILING, the mutation changed nothing"
else
	(
		set +e
		. "${CAJON}/rota-11.sh"
		OUT_DIR="${TMPDIR:-/tmp}/naylamp-sello-$$/out"
		RUN_ID=20260908T100011Z-777
		SELLO_ESCRITO_AQUI=1
		OUT_LOCAL="${TMPDIR:-/tmp}/naylamp-sello-$$/out/p1-20260908T100011Z-777"
		VERDICTS=" ${VER_COMPLETO}"
		completa_el_sello
	) 2> "${CAJON}/err" || true
	comprueba_rechazo "11 damaged: " 20260908T100011Z-777 "a new text with a damaged line is refused"
fi

# 12: nothing can be written beside the seal, which is how this happens in a real
# run. Root writes in any folder, so with root the row has nothing to show.
if [ "$(id -u)" -eq 0 ]; then
	no_aplica "12 no write: NOT APPLICABLE, root can write in any folder"
else
	siembra 20260908T100012Z-777 "${VER_PARCIAL}"
	S12="${CAJON}/out/p1-20260908T100012Z-777/SEALED"
	MD5_ANTES=$(md5 -q "${S12}" 2>/dev/null || md5sum "${S12}" | cut -d' ' -f1)
	chmod 500 "${CAJON}/out/p1-20260908T100012Z-777"
	corre 20260908T100012Z-777 1 "${CAJON}/out/p1-20260908T100012Z-777"
	chmod 700 "${CAJON}/out/p1-20260908T100012Z-777"
	comprueba_rechazo "12 no write: " 20260908T100012Z-777 "nothing can be written beside the seal"
fi

# ---- 13. a seal with no line `verdicts:` ----
# There is nothing to finish in it, and the function has to say so.
mkdir -p "${CAJON}/out/p1-20260908T100014Z-777"
printf 'run id:      20260908T100014Z-777\nexpected:    A B C\nfin\n' > "${CAJON}/out/p1-20260908T100014Z-777/SEALED"
SV="${CAJON}/out/p1-20260908T100014Z-777/SEALED"
sv_antes=$(md5 -q "${SV}" 2>/dev/null || md5sum "${SV}" | cut -d' ' -f1)
corre 20260908T100014Z-777 1 "${CAJON}/out/p1-20260908T100014Z-777"
sv_despues=$(md5 -q "${SV}" 2>/dev/null || md5sum "${SV}" | cut -d' ' -f1)
if [ "${sv_antes}" = "${sv_despues}" ] && grep -q 'no verdicts line' "${CAJON}/err"; then
	anota_fila OK; echo "13 no line:  OK, a seal with no line verdicts: is left as it was, and a message says so"
else
	anota_fila FAILING; mal "13 no line:  FAILING, the seal $([ "${sv_antes}" = "${sv_despues}" ] && echo is the same || echo has changed), and it said [$(head -c 60 "${CAJON}/err")]"
fi

# ---- 14. a seal whose last line has no line feed ----
# `read` returns false on that line, and it would be lost. The count
# of lines would not show it, because the line `closed:` makes up for
# the one that is missing.
mkdir -p "${CAJON}/out/p1-20260908T100015Z-777"
printf 'run id:      20260908T100015Z-777\nexpected:    A B C\nverdicts:    A=pass\na last line with no line feed' > "${CAJON}/out/p1-20260908T100015Z-777/SEALED"
corre 20260908T100015Z-777 1 "${CAJON}/out/p1-20260908T100015Z-777"
if grep -q '^a last line with no line feed$' "${CAJON}/out/p1-20260908T100015Z-777/SEALED"; then
	anota_fila OK; echo "14 last:     OK, a last line with no line feed is kept"
else
	anota_fila FAILING; mal "14 last:     FAILING, a last line with no line feed is lost"
fi

# ---- 15. the count of lines ----
# It guards against a new text that loses lines and keeps `expected:` as it was.
# The mutation drops the empty lines, so the text ends up one line short. The
# case of row 14 is another one: there the count comes out right.
siembra 20260908T100015Z-777 "${VER_PARCIAL}"
S15="${CAJON}/out/p1-20260908T100015Z-777/SEALED"
MD5_ANTES=$(md5 -q "${S15}" 2>/dev/null || md5sum "${S15}" | cut -d' ' -f1)
sed 's|closed:\*) ;;|closed:*\|"") ;;|' "${FUENTE}" > "${CAJON}/rota-15.sh"
if cmp -s "${FUENTE}" "${CAJON}/rota-15.sh"; then
	anota_fila FAILING; mal "15 shorter:  FAILING, the mutation changed nothing"
else
	(
		set +e
		. "${CAJON}/rota-15.sh"
		OUT_DIR="${TMPDIR:-/tmp}/naylamp-sello-$$/out"
		RUN_ID=20260908T100015Z-777
		SELLO_ESCRITO_AQUI=1
		OUT_LOCAL="${TMPDIR:-/tmp}/naylamp-sello-$$/out/p1-20260908T100015Z-777"
		VERDICTS=" ${VER_COMPLETO}"
		completa_el_sello
	) 2> "${CAJON}/err" || true
	comprueba_rechazo "15 shorter: " 20260908T100015Z-777 "a new text with fewer lines is refused"
fi

# ---- the total ----
n_filas=$(grep -c . "${ROW_LOG}" || true)
n_falla=$(grep -c '^FAILING$' "${ROW_LOG}" || true)
if [ "${omitidas}" -ne 0 ]; then
	echo "${omitidas} row(s) do not apply here and are not counted"
fi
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
echo "test: gate/p1.sh finishes its own seal and no other, and a run that was cut short can be told from a complete one"
