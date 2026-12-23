#!/usr/bin/env bash
# p2-iron-test.sh: tests the part of gate/p2.sh that runs on the hosts,
# without hosts.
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
# The work folder is gate/out/banco-iron-p2. It is made again on every run and
# removed when every row passes.
set -uo pipefail

# The first line names the bench, which tells a saved run from a text that
# quotes its rows.
echo "BANCO: p2-iron-test"

. "$(dirname "$0")/entorno.sh"

GATE_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# The name does not begin with p2-. `make clean` keeps the folders whose name
# has the form of a real run, and this one has to be removed.
BANCO="${GATE_DIR}/out/banco-iron-p2"

FALLAS=0
ROJAS=0
FILAS=0
# COMPLETO becomes 1 at the end. The exit trap would hide the status of a bench
# that died half way, and with this flag it says so and fails.
COMPLETO=0
# A row that cannot run on this machine is not counted. It is reported
# with its reason.
OMITIDAS=0
no_aplica() {
	OMITIDAS=$((OMITIDAS + 1))
	printf 'ROW %-4s NOT APPLICABLE %s\n' "$1" "$2"
}
fila() {
	local id="$1" quiero="$2" tengo="$3" porque="$4"
	FILAS=$((FILAS + 1))
	if [ "${quiero}" = "${tengo}" ]; then
		printf 'ROW %-4s OK    %s\n' "${id}" "${porque}"
	else
		printf 'ROW %-4s FAILING %s (wanted [%s], got [%s])\n' "${id}" "${porque}" "${quiero}" "${tengo}"
		FALLAS=$((FALLAS + 1))
	fi
}
roja() {
	local id="$1" quiero="$2" tengo="$3" porque="$4"
	ROJAS=$((ROJAS + 1))
	fila "${id}" "${quiero}" "${tengo}" "RED ${porque}"
}

# The name is not al_salir and the trap is set after sourcing p2.sh, because
# p2.sh has a function with that name, and it would replace this one.
barre_el_banco() {
	local rc=$?
	set +e
	# The folder of the run that p2.sh names here is always removed. Its name is
	# the one of a real run, so `make clean` would keep it.
	#
	# The trap looks at ARTEFACTO_REAL, which is set once, and not at OUT_LOCAL,
	# which the rows of the seal point elsewhere. The form of the path is
	# checked before it is removed.
	if [ -n "${ARTEFACTO_REAL:-}" ] && [ "${ARTEFACTO_REAL}" = "${GATE_DIR}/out/$(basename "${ARTEFACTO_REAL}")" ] \
		&& [ "$(basename "${ARTEFACTO_REAL}" | cut -c1-3)" = "p2-" ]; then
		rm -rf -- "${GATE_DIR}/out/$(basename "${ARTEFACTO_REAL}")"
	elif [ -n "${ARTEFACTO_REAL:-}" ]; then
		echo "p2-iron-test: NO retiro ${ARTEFACTO_REAL}: no es la ruta que este banco sabe borrar" >&2
	fi
	# Row 17p takes the write permission from a folder. It is given back first,
	# or nothing could remove it.
	[ -d "${BANCO}" ] && chmod -R u+w "${BANCO}" 2>/dev/null
	if [ "${COMPLETO}" -ne 1 ]; then
		echo "p2-iron-test: ABORTADO antes del resumen; lo impreso arriba NO es un resultado" >&2
		echo "p2-iron-test: the bench remains in gate/out/banco-iron-p2" >&2
		exit 1
	fi
	if [ "${rc}" -eq 0 ] && [ "${FALLAS}" -eq 0 ]; then
		cd "${GATE_DIR}/out" && rm -rf banco-iron-p2
		echo "p2-iron-test: all rows green; the bench and its artifact are swept"
	else
		echo "p2-iron-test: ${FALLAS} rows FAILING or an abort; the bench remains in gate/out/banco-iron-p2" >&2
	fi
}

[ -d "${BANCO}" ] && { cd "${GATE_DIR}/out" && rm -rf banco-iron-p2; }
mkdir -p "${BANCO}/bin" "${BANCO}/casa" "${BANCO}/estado"
: > "${BANCO}/llave"
chmod 600 "${BANCO}/llave"

# ---- the stubs of ssh and scp ----
#
# Each host has a home folder. The stub turns the address into that folder and
# runs the command inside it. A host marked "muerto" does not answer and exits
# 255, as ssh does when the connection fails.
cat > "${BANCO}/bin/ssh" <<'SSHFIN'
#!/usr/bin/env bash
if [ "${NAYLAMP_RED_ARM:-}" != 1 ]; then
	echo "p2-iron-test stub ssh: refusing to answer without NAYLAMP_RED_ARM=1" >&2
	exit 255
fi
destino=""
while [ $# -gt 0 ]; do
	case "$1" in
		-o|-i) shift 2 ;;
		-q|-r) shift ;;
		*) destino="$1"; shift; break ;;
	esac
done
host="${destino#*@}"
case "${host}" in
	192.0.2.1) n=1 ;;
	192.0.2.2) n=2 ;;
	192.0.2.3) n=3 ;;
	*) echo "stub ssh: unknown host ${host}" >&2; exit 255 ;;
esac
casa="${BANCO_CASA}/${n}"
[ -f "${BANCO_ESTADO}/${n}.muerto" ] && exit 255
cd "${casa}" || exit 255
# /proc is turned into a folder of the host, so that the functions run as they
# are written.
orden="$*"
orden="${orden//\/proc\//${casa}/proc/}"
# A host can be told to fail when the canary is armed and not when it is made,
# which are two trips. The first is the only one that adds to the file with
# `>>`, so it is recognized by that.
if [ -f "${BANCO_ESTADO}/${n}.no-arma" ]; then
	case "${orden}" in *">> naylamp/testigo-corte.bin"*) exit 1 ;; esac
fi
bash -c "${orden}"
SSHFIN
chmod +x "${BANCO}/bin/ssh"

cat > "${BANCO}/bin/scp" <<'SCPFIN'
#!/usr/bin/env bash
if [ "${NAYLAMP_RED_ARM:-}" != 1 ]; then
	echo "p2-iron-test stub scp: refusing without NAYLAMP_RED_ARM=1" >&2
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
origen="${args[0]}"; destino="${args[1]}"
traduce() {
	local p="$1" h n
	case "${p}" in
		*@*:*) h="${p#*@}"; h="${h%%:*}"
		       case "${h}" in
		           192.0.2.1) n=1 ;; 192.0.2.2) n=2 ;; 192.0.2.3) n=3 ;;
		           *) echo "" ; return 1 ;;
		       esac
		       printf '%s/%s/%s' "${BANCO_CASA}" "${n}" "${p#*:}" ;;
		*) printf '%s' "${p}" ;;
	esac
}
o="$(traduce "${origen}")" || exit 255
d="$(traduce "${destino}")" || exit 255
mkdir -p "$(dirname "${d}")" 2>/dev/null
cp -R "${o}" "${d}" 2>/dev/null
SCPFIN
chmod +x "${BANCO}/bin/scp"

for n in 1 2 3; do
	mkdir -p "${BANCO}/casa/${n}/naylamp/data" "${BANCO}/casa/${n}/naylamp/logs" "${BANCO}/casa/${n}/naylamp/bin"
	# The two values that are read from /proc.
	mkdir -p "${BANCO}/casa/${n}/proc/sys/kernel/random"
	printf '176\n' > "${BANCO}/casa/${n}/proc/sys/kernel/sysrq"
	printf 'aaaa-bbbb-cccc-000%s\n' "${n}" > "${BANCO}/casa/${n}/proc/sys/kernel/random/boot_id"
	printf 'healthy binary, the same on all three\n' > "${BANCO}/casa/${n}/naylamp/bin/naylampd"
done

export BANCO_CASA="${BANCO}/casa"
export BANCO_ESTADO="${BANCO}/estado"
export PATH="${BANCO}/bin:${PATH}"
export NAYLAMP_RED_ARM=1
export NAYLAMP_GATE_HOSTS=192.0.2.1,192.0.2.2,192.0.2.3
export NAYLAMP_GATE_PRIVATE=198.51.100.1,198.51.100.2,198.51.100.3
export NAYLAMP_GATE_KEY="${BANCO}/llave"
export NAYLAMP_GATE_USER=nadie
export NAYLAMP_P2_SOURCE_ONLY=1

echo "=============================================================================="
echo "BENCH FOR THE IRON PATH OF gate/p2.sh"
echo "date: $(date -u '+%Y-%m-%dT%H:%M:%SZ')"
echo "fake fleet: ${NAYLAMP_GATE_HOSTS} (RFC 5737), ssh stub under NAYLAMP_RED_ARM=1"
echo "=============================================================================="
echo

# shellcheck source=p2.sh
source "${GATE_DIR}/p2.sh" >/dev/null 2>&1
# The trap is set now, with the functions of p2.sh already defined.
# ARTEFACTO_REAL is the folder of this run, taken before a row moves OUT_LOCAL.
ARTEFACTO_REAL="${OUT_LOCAL}"
trap barre_el_banco EXIT
echo "-- loaded in iron mode: ES_FIERRO=${ES_FIERRO}, artifact $(basename "${ARTEFACTO_REAL}") --"
echo

# ---- 1 to 5: the value of sysrq, which is not a plain mask ----
fila 1  "yes" "$(sysrq_permite_reinicio 176 && echo yes || echo no)" "sysrq=176, the actual value on naylamp-1, allows the reboot"
fila 2  "yes" "$(sysrq_permite_reinicio 1   && echo yes || echo no)" "sysrq=1 enables every function"
roja 3  "no" "$(sysrq_permite_reinicio 0   && echo yes || echo no)" "sysrq=0 does NOT allow it: the cut would be a no-op and every green below would lie"
roja 4  "no" "$(sysrq_permite_reinicio 16  && echo yes || echo no)" "sysrq=16 is a mask WITHOUT bit 128, and reading it as a flat bitmask would accept it"
roja 5  "no" "$(sysrq_permite_reinicio 'cat: /proc/sys/kernel/sysrq: Permission denied' && echo yes || echo no)" "an answer that is not a number is NOT a permission"

# ---- 6 to 10: lineas_listening gives one line, always ----
FLEET="${BANCO}/flota"; mkdir -p "${FLEET}"
printf 'starting\nnothing here\n' > "${FLEET}/node1.log"
printf 'starting\nlistening on x\n' > "${FLEET}/node2.log"
# Counts the line feeds inside a value. `wc -l` would give 0 for a value of one
# line, because it has no line feed at its end.
saltos_en() { printf '%s' "$1" | tr -cd '\n' | wc -c | tr -d ' '; }
fila 6 "0" "$(saltos_en "$(lineas_listening 1)")" "a log that exists WITHOUT the line: ZERO newlines inside the value (the defect put one in)"
fila 7 "0" "$(lineas_listening 1)" "and its value is 0"
fila 8 "1" "$(lineas_listening 2)" "a log with the line: 1"
fila 9 "0" "$(lineas_listening 9)" "a log that does not exist: 0"
fila 10 "1" "$( set +e; [ "$(lineas_listening 1)" -gt 0 ] >/dev/null 2>&1; echo $? )" "the comparison returns 1, which is FALSE; it used to return 2, which is a syntax error disguised as false"

# ---- 11 and 12: entry_log_bytes says when a segment cannot be read ----
mkdir -p "${FLEET}/node1/data"
head -c 100 /dev/zero > "${FLEET}/node1/data/raft-1.log"
head -c 50  /dev/zero > "${FLEET}/node1/data/raft-2.log"
fila 11 "150" "$(entry_log_bytes 1)" "adds up the readable segments"
# The segment that cannot be read is a link to itself. With mode 000 stat would
# still give the size, because it does not read the content.
mkdir -p "${FLEET}/node2/data"
ln -sf "raft-1.log" "${FLEET}/node2/data/raft-1.log"
roja 12 "2" "$( entry_log_bytes 2 >/dev/null 2>&1; echo $? )" "a segment that stat cannot read returns 2, and not a silently short total"

# ---- 13 and 14: the name of the output of a run on the hosts ----
fila 13 "p2" "$(basename "${OUT_LOCAL}" | cut -d- -f1)" "on iron the artifact is p2-<run id>, that is, the one the Makefile guard requires to be sealed"
fila 14 "1" "$(printf '%s' "$(basename "${OUT_LOCAL}")" | grep -c '^p2-[0-9]')" "and NOT p2-local-, which is the one make clean sweeps without asking"

# ---- 15 to 17: the marker RUNNING, with that name ----
mkdir -p "${OUT_LOCAL}"
escribe_running
fila 15 "1" "$(grep -c "^run: $(basename "${OUT_LOCAL}")\$" "${OUT_LOCAL}/RUNNING")" "the marker carries the iron name inside"
retira_running
fila 16 "0" "$( [ -f "${OUT_LOCAL}/RUNNING" ] && echo 1 || echo 0 )" "and the removal finds it by its iron literal"
escribe_running
GUARDA_OUT="${OUT_LOCAL}"
OUT_LOCAL="${GATE_DIR}/out/p2-un-tercer-nombre"
roja 17 "1" "$(retira_running 2>&1 | grep -c 'NOT removed')" "and with a third name it refuses OUT LOUD instead of keeping quiet"
OUT_LOCAL="${GUARDA_OUT}"
rm -f -- "${OUT_LOCAL}/RUNNING"

# ---- 17a to 17u: the seal ----
#
# They are here and not in gate/p2-guard-test.sh because that one runs the
# rehearsal, which never seals. Here p2.sh is loaded for the hosts, and
# OUT_LOCAL is a real p2-<run id>.
RUN_STARTED=1
SUBCOMANDO=all
ARRANCO_A="$(date -u '+%Y-%m-%dT%H:%M:%SZ')"
EXPECTED="P2.build P2.hygiene"
VERDICTS=" P2.build=pass "

# The question is whether the search names this output, and not how many it
# finds, because gate/out may hold others.
esta_en_el_barrido() {
	case " $(artefactos_de_fierro_sin_sello) " in
		*" $(basename "${OUT_LOCAL}") "*) printf 'yes' ;;
		*) printf 'no' ;;
	esac
}
# Counts the words of a line of the seal. grep -c exits 1 for a count of zero,
# which here is a value.
palabras_de() { sed -n "s/^$1:  *//p" "${OUT_LOCAL}/SEALED" | tr ' ' '\n' | grep -c . ; }

# Row 17a needs a folder with the marker and nothing else, so it is
# made again here.
rm -rf -- "${OUT_LOCAL}"
mkdir -p "${OUT_LOCAL}"
escribe_running
seal_artifact
roja 17a "no|no" "$([ -e "${OUT_LOCAL}/SEALED" ] && echo yes || echo no)|$(esta_en_el_barrido)" "with only the marker inside it is NOT sealed and the sweep does NOT name it: it is the exception for the empty case, and seal_artifact, the sweep and the Makefile guard ask about it the same way"

printf 'what this run wrote\n' > "${OUT_LOCAL}/hygiene.log"
roja 17b "no|yes" "$([ -e "${OUT_LOCAL}/SEALED" ] && echo yes || echo no)|$(esta_en_el_barrido)" "with content and no seal the sweep NAMES IT, and that is the line that turns P2.hygiene red and the one make clean turns into a refusal"

seal_artifact
ESPERADA_ANTES="$(grep -m1 '^expected:' "${OUT_LOCAL}/SEALED")"
fila 17c "yes|no" "$([ -e "${OUT_LOCAL}/SEALED" ] && echo yes || echo no)|$(esta_en_el_barrido)" "and as soon as the seal is written, the sweep stops naming it: it is the line of the sweep that skips a sealed artifact. This row does not measure the ORDER of the two operations, row 17k does, and saying here that it did was the row claiming more than it measures"

roja 17d "0|1|2" "$(grep -c '^closed:' "${OUT_LOCAL}/SEALED")|$(palabras_de verdicts)|$(palabras_de expected)" "the partial seal carries no closed line and holds FEWER verdicts than the expected line lists, which is the shape a killed run and a complete one shared in gate/p1.sh until 2026-09-08"

# The run ends: hygiene gives the verdict that was missing and the trap
# finishes the seal.
record_verdict P2.hygiene pass
completa_el_sello
fila 17e "1|2|2" "$(grep -c '^closed:' "${OUT_LOCAL}/SEALED")|$(palabras_de verdicts)|$(palabras_de expected)" "once finished, it carries ONE closed line and as many verdicts as the expected line lists: a complete run and a killed one no longer have the same shape"
fila 17f "${ESPERADA_ANTES}" "$(grep -m1 '^expected:' "${OUT_LOCAL}/SEALED")" "the expected line comes out identical byte for byte, and it is the line two seals are compared by. What this row measures is the VERBATIM arm of the loop, not the guard that compares that line: with that guard removed entirely the bench stays green, measured, and why that guard cannot be reached from outside is written in the block of row 17n"

completa_el_sello
fila 17g "1|1" "$(grep -c '^closed:' "${OUT_LOCAL}/SEALED")|$(grep -c '^verdicts:' "${OUT_LOCAL}/SEALED")" "two passes leave only ONE closed line and only ONE verdicts line: finishing a seal that is already finished does not duplicate it"
fila 17h "0" "$(ls -1 "${OUT_LOCAL}" | grep -c '^SEALED\.a-medias$')" "and no SEALED.a-medias survives inside an artifact that the seal protects from make clean"

# 17i looks at both cases. A seal that this run did not write is reported and
# left alone, and the second call of the same run says nothing.
roja 17i "0|1|1" "$(seal_artifact 2>&1 | grep -c 'did not write it')|$( SELLO_ESCRITO_AQUI=0; seal_artifact 2>&1 | grep -c 'did not write it')|$(grep -c '^closed:' "${OUT_LOCAL}/SEALED")" "with the flag set the second call of the run says NOTHING, and without it a seal this run did not write is reported out loud and left untouched: the flag of clause 30, and one is enough here because no subcommand of gate/p2.sh adopts the id of another run"

# 17u: a seal that could not be written is not announced. There is no file, the
# flag stays at zero, and a message says so.
GUARDA_OUT="${OUT_LOCAL}"
OUT_LOCAL="${BANCO}/artefacto-sin-permiso"
rm -rf -- "${OUT_LOCAL}"; mkdir -p "${OUT_LOCAL}"
printf 'content\n' > "${OUT_LOCAL}/manifest.txt"
GUARDA_RUNID2="${RUN_ID}"; RUN_ID="$(basename "${GUARDA_OUT}" | sed 's/^p2-//')"
mv -- "${OUT_LOCAL}" "${BANCO}/p2-${RUN_ID}"; OUT_LOCAL="${BANCO}/p2-${RUN_ID}"
chmod 500 "${OUT_LOCAL}"
SELLO_ESCRITO_AQUI=0
if ( : > "${OUT_LOCAL}/.sonda-17u" ) 2>/dev/null; then
	rm -f -- "${OUT_LOCAL}/.sonda-17u"
	chmod 700 "${OUT_LOCAL}"
	no_aplica 17u "mode 500 does not deny writing in this environment, probably root"
else
	SALIDA_17U="$(seal_artifact 2>&1)"
	chmod 700 "${OUT_LOCAL}"
	roja 17u "no|0|1" "$([ -e "${OUT_LOCAL}/SEALED" ] && echo yes || echo no)|${SELLO_ESCRITO_AQUI}|$(printf '%s' "${SALIDA_17U}" | grep -c 'could NOT be written')" "a seal that could not be written leaves no flag set and does not announce that the artifact was sealed: without that check the redirection fails without the script noticing and the run closes saying it sealed something that does not exist"
fi
rm -rf -- "${OUT_LOCAL}"
RUN_ID="${GUARDA_RUNID2}"
OUT_LOCAL="${GUARDA_OUT}"
SELLO_ESCRITO_AQUI=1

GUARDA_OUT="${OUT_LOCAL}"
OUT_LOCAL="${BANCO}/p2-un-cuarto-nombre"
mkdir -p "${OUT_LOCAL}"
printf 'expected:    P2.build\nverdicts:    P2.build=pass\n' > "${OUT_LOCAL}/SEALED"
roja 17j "1|0" "$(completa_el_sello 2>&1 | grep -c 'is not p2-')|$(grep -c '^closed:' "${OUT_LOCAL}/SEALED")" "and under a name that is not p2-<run id> it refuses OUT LOUD and does not finish it, instead of writing a closed line inside a file whose owner it does not know"
OUT_LOCAL="${GUARDA_OUT}"

# ---- 17k and 17l: the order ----
#
# These two call veredicto_del_sello whole, which seals first and looks
# afterwards. With the two the other way round, the search would name the output
# of this run and 17k would fail.
rm -f -- "${OUT_LOCAL}/SEALED"
SELLO_ESCRITO_AQUI=0
CHECK_FAILED=0
veredicto_del_sello
fila 17k "sellado|verde" "$([ -e "${OUT_LOCAL}/SEALED" ] && echo sellado || echo sin-sello)|$([ "${CHECK_FAILED}" -eq 0 ] && echo verde || echo rojo)" "veredicto_del_sello seals and THEN sweeps: the artifact comes out sealed and the phase does not turn red because of it"

# A run that cannot seal itself. RUN_STARTED at 0 makes seal_artifact
# return at once.
rm -f -- "${OUT_LOCAL}/SEALED"
SELLO_ESCRITO_AQUI=0
CHECK_FAILED=0
RUN_STARTED=0
veredicto_del_sello
roja 17l "sin-sello|rojo" "$([ -e "${OUT_LOCAL}/SEALED" ] && echo sellado || echo sin-sello)|$([ "${CHECK_FAILED}" -eq 0 ] && echo verde || echo rojo)" "a run that does not manage to seal itself turns red HERE and NOW, in the same invocation, instead of the evidence being found missing months later"
RUN_STARTED=1
CHECK_FAILED=0

# ---- 17m: two causes, two messages ----
#
# veredicto_del_sello fails when this run did not seal itself, and also when the
# output of another run has no seal. Here this run is sealed and another is not,
# so only the second message comes out.
#
# The other output is made in the work folder and not in gate/out, where `make
# clean` would keep it.
SELLO_ESCRITO_AQUI=0
seal_artifact
GUARDA_OUTDIR="${OUT_DIR}"
OUT_DIR="${BANCO}/gate-out-de-mentira"
mkdir -p "${OUT_DIR}/p2-20200101T000000Z-1"
printf 'from another run, and without a seal\n' > "${OUT_DIR}/p2-20200101T000000Z-1/manifest.txt"
# The messages go to a file. In a command substitution the function would run in
# a subshell, and CHECK_FAILED would not reach this shell.
CHECK_FAILED=0
veredicto_del_sello 2> "${BANCO}/17m.err"
OUT_DIR="${GUARDA_OUTDIR}"
roja 17m "0|1|rojo" "$(grep -c 'this run wrote an artifact' "${BANCO}/17m.err")|$(grep -c 'p2-20200101T000000Z-1' "${BANCO}/17m.err")|$([ "${CHECK_FAILED}" -eq 0 ] && echo verde || echo rojo)" "with the artifact of this run sealed and a FOREIGN artifact unsealed, the line about THIS run is not printed, the sweep names the foreign one and the phase turns red: here it is the sweep that turns it red, and that is why the two red guards are not the same"
CHECK_FAILED=0

# ---- 17s: the message for a run without its own seal ----
#
# OUT_DIR is an empty folder and the output of the run is outside it, so the
# search finds nothing and only that message can fail the check.
GUARDA_OUTDIR="${OUT_DIR}"; GUARDA_OUT="${OUT_LOCAL}"
OUT_DIR="${BANCO}/taller-vacio"; mkdir -p "${OUT_DIR}"
OUT_LOCAL="${BANCO}/artefacto-fuera-del-taller"
rm -rf -- "${OUT_LOCAL}"; mkdir -p "${OUT_LOCAL}"
printf 'what the run wrote\n' > "${OUT_LOCAL}/manifest.txt"
SELLO_ESCRITO_AQUI=0
CHECK_FAILED=0
veredicto_del_sello 2> "${BANCO}/17s.err"
roja 17s "1|0|rojo" "$(grep -c 'this run wrote an artifact' "${BANCO}/17s.err")|$(grep -c 'with no SEALED file' "${BANCO}/17s.err")|$([ "${CHECK_FAILED}" -eq 0 ] && echo verde || echo rojo)" "with nothing for the sweep to name, the run that did not manage to seal ITS artifact turns red through its own line: it is the only guard that speaks of the run in progress, and until today no row watched it"
OUT_DIR="${GUARDA_OUTDIR}"; OUT_LOCAL="${GUARDA_OUT}"
CHECK_FAILED=0

# ---- 17n to 17p: when the seal cannot be finished ----
#
# Three ways to stop completa_el_sello. In each one the seal has to stay byte
# for byte the same, nothing may be left beside it, and a message has to say so.
#
# The seals are made in the work folder. completa_el_sello works on
# ${OUT_DIR}/p2-${RUN_ID}, so both variables are set for these rows.
#
# The comparison of the line `expected:` cannot fail from outside, because the
# loop copies that line. gate/sello-test.sh tests it on the function of p1.sh.
GUARDA_OUTDIR="${OUT_DIR}"; GUARDA_RUNID="${RUN_ID}"; GUARDA_OUT="${OUT_LOCAL}"
OUT_DIR="${BANCO}/sellos"
RUN_ID="20260908T100000Z-1"
OUT_LOCAL="${OUT_DIR}/p2-${RUN_ID}"
SELLO_ESCRITO_AQUI=1
VERDICTS=" P2.build=pass P2.hygiene=pass "

# siembra_sello <closed lines it already has> [sin-verdicts]
siembra_sello() {
	rm -rf -- "${OUT_LOCAL}"
	mkdir -p "${OUT_LOCAL}"
	{
		echo "Phase 2 iron gate artifact, sealed by gate/p2.sh."
		echo
		echo "expected:    P2.build P2.hygiene"
		[ "${2:-}" = sin-verdicts ] || echo "verdicts:    P2.build=pass"
		local i=0
		while [ "${i}" -lt "$1" ]; do
			echo "closed:      2026-09-08T1${i}:00:00Z"
			i=$((i + 1))
		done
		echo "This file is what keeps make clean from taking the directory."
	} > "${OUT_LOCAL}/SEALED"
	huella_del_sello
}
huella_del_sello() { md5 -q "${OUT_LOCAL}/SEALED" 2>/dev/null || md5sum "${OUT_LOCAL}/SEALED" | cut -d' ' -f1; }
restos_al_lado() { ls -1 "${OUT_LOCAL}" 2>/dev/null | grep -c '^SEALED\.a-medias$' ; }

# 17n: with two `closed:` lines the new text has one line fewer, and it is
# not published.
ANTES_17N="$(siembra_sello 2)"
SALIDA_17N="$(completa_el_sello 2>&1)"
roja 17n "${ANTES_17N}|0|1" "$(huella_del_sello)|$(restos_al_lado)|$(printf '%s' "${SALIDA_17N}" | grep -c 'did not match the seal it came from')" "a rewrite that LOSES lines while the expected line stays intact is caught by the count: the seal comes out identical byte for byte, with no leftovers and with its warning"

# 17o: with no line `verdicts:` there is nothing to finish.
ANTES_17O="$(siembra_sello 0 sin-verdicts)"
SALIDA_17O="$(completa_el_sello 2>&1)"
roja 17o "${ANTES_17O}|0|1" "$(huella_del_sello)|$(restos_al_lado)|$(printf '%s' "${SALIDA_17O}" | grep -c 'has no verdicts line')" "a seal with no verdicts line is left EXACTLY as it is and this is reported, instead of being treated as finished in silence"

# 17p: with no permission to write beside the seal, only a message can say so.
# The row first looks whether mode 500 really stops writing. It does not for
# root, and then the row does not apply.
ANTES_17P="$(siembra_sello 0)"
chmod 500 "${OUT_LOCAL}"
if ( : > "${OUT_LOCAL}/.sonda-17p" ) 2>/dev/null; then
	rm -f -- "${OUT_LOCAL}/.sonda-17p"
	chmod 700 "${OUT_LOCAL}"
	no_aplica 17p "mode 500 does not deny writing in this environment, probably root; a row that cannot fail proves nothing and is not counted"
else
	SALIDA_17P="$(completa_el_sello 2>&1)"
	chmod 700 "${OUT_LOCAL}"
	roja 17p "${ANTES_17P}|0|1" "$(huella_del_sello)|$(restos_al_lado)|$(printf '%s' "${SALIDA_17P}" | grep -c 'nothing could be written beside it')" "with no write permission beside it, the seal comes out intact, with no leftovers, and the function confesses that this seal now looks like one from a run that did not reach its end"
fi

# 17t: a last line without a line feed is kept. `read` returns false on it, and
# without the second half of the condition of the loop it would be lost.
rm -rf -- "${OUT_LOCAL}"; mkdir -p "${OUT_LOCAL}"
printf 'Phase 2 iron gate artifact, sealed by gate/p2.sh.\nexpected:    P2.build P2.hygiene\nverdicts:    P2.build=pass\nthe last line, and it ends WITHOUT a newline' > "${OUT_LOCAL}/SEALED"
completa_el_sello >/dev/null 2>&1
roja 17t "1|1" "$(grep -c 'the last line, and it ends WITHOUT a newline' "${OUT_LOCAL}/SEALED")|$(grep -c '^closed:' "${OUT_LOCAL}/SEALED")" "the last line without a newline survives the rewrite: without that half of the loop condition it is lost, and the closed line that is added hides the loss from the count"

# 17q: completa_el_sello does not finish a seal that this run did not write.
ANTES_17Q="$(siembra_sello 0)"
SELLO_ESCRITO_AQUI=0
completa_el_sello
roja 17q "${ANTES_17Q}|0" "$(huella_del_sello)|$(restos_al_lado)" "without the flag that records the WRITE the seal is neither touched nor finished: it is what keeps an invocation that FOUND a seal from putting its own verdicts on top of it"
SELLO_ESCRITO_AQUI=1

rm -rf -- "${BANCO}/sellos"
OUT_DIR="${GUARDA_OUTDIR}"; RUN_ID="${GUARDA_RUNID}"; OUT_LOCAL="${GUARDA_OUT}"
CHECK_FAILED=0

# ---- 17r: phase_hygiene_fierro runs to its end under set -e ----
#
# ask_on answers 1 for a no, which is the normal answer in its first step. If
# that status were not handled, set -e would end the phase there. The row runs
# the whole phase against the stub hosts and looks for its last line.
mkdir -p "${ARTEFACTO_REAL}"
# The phase runs in a subshell with its own set -e and writes to a file. After
# `||`, or as the condition of an `if`, set -e has no effect inside the
# function. The set +e around it keeps this bench going if the subshell ends,
# because sourcing p2.sh turned set -e on here too.
set +e
( set -e; phase_hygiene_fierro ) > "${BANCO}/17r.out" 2>&1
set -e
roja 17r "1" "$(grep -c 'p2 iron artifacts under gate/out' "${BANCO}/17r.out")" "phase_hygiene_fierro is walked WHOLE under set -e and reaches its last line, the seal sweep: with a bare ask_on, the normal 'no' of the loop that asks whether a mutant daemon is still alive killed the phase on its first pass, and everything below it was dead code on iron"
CHECK_FAILED=0

# ---- 17v to 17z: how many rehearsals are kept ----
#
# Each one needs several outputs of rehearsals, and here they are made with
# mkdir instead of running one for each. gate/p2-guard-test.sh checks the same
# over real ones.
#
# They are made in the work folder, because the function removes folders.
GUARDA_OUTDIR="${OUT_DIR}"; GUARDA_OUT="${OUT_LOCAL}"; GUARDA_FIERRO="${ES_FIERRO}"
OUT_DIR="${BANCO}/techo"
ES_FIERRO=0

# siembra_ensayos <how many>: makes outputs with increasing dates and prints the
# name of the last one, which stands for the current run.
siembra_ensayos() {
	local i=1 n="$1" nombre
	rm -rf -- "${BANCO}/techo"; mkdir -p "${OUT_DIR}"
	while [ "${i}" -le "${n}" ]; do
		nombre="p2-local-2026090${i}T000000Z-${i}00"
		mkdir -p "${OUT_DIR}/${nombre}"
		printf 'manifest of run %s\n' "${i}" > "${OUT_DIR}/${nombre}/manifest.txt"
		# The function goes by date, so the date is set by hand.
		touch -t "20260${i}010000" "${OUT_DIR}/${nombre}"
		i=$((i + 1))
	done
	printf '%s' "${nombre}"
}
cuenta_ensayos() { ls -1d "${OUT_DIR}"/p2-local-[0-9]*Z-[0-9]* 2>/dev/null | wc -l | tr -d ' '; }

# 17v: of seven, the current one and five more stay, and the one that goes
# is the oldest.
ULTIMO="$(siembra_ensayos 7)"
OUT_LOCAL="${OUT_DIR}/${ULTIMO}"
RETIRADOS="$(barre_ensayos_viejos)"
fila 17v "1|6|no|yes" "${RETIRADOS}|$(cuenta_ensayos)|$([ -d "${OUT_DIR}/p2-local-20260901T000000Z-100" ] && echo yes || echo no)|$([ -d "${OUT_LOCAL}" ] && echo yes || echo no)" "with seven artifacts the cap removes ONE, leaves five plus the one from this run, takes the OLDEST and does not touch the artifact of the run in progress"

# 17w: with few of them nothing is removed.
ULTIMO="$(siembra_ensayos 3)"
OUT_LOCAL="${OUT_DIR}/${ULTIMO}"
RETIRADOS="$(barre_ensayos_viejos)"
fila 17w "0|3" "${RETIRADOS}|$(cuenta_ensayos)" "below the cap nothing is removed: the sweep does not delete by habit, it deletes by count"

# 17x: the output of a run on the hosts is not removed, with a seal
# or without it.
ULTIMO="$(siembra_ensayos 7)"
OUT_LOCAL="${OUT_DIR}/${ULTIMO}"
mkdir -p "${OUT_DIR}/p2-20260901T000000Z-999" "${OUT_DIR}/p2-20260902T000000Z-998"
printf 'iron, sealed\n' > "${OUT_DIR}/p2-20260901T000000Z-999/manifest.txt"
printf 'Phase 2 iron gate artifact\n' > "${OUT_DIR}/p2-20260901T000000Z-999/SEALED"
printf 'iron, WITHOUT a seal\n' > "${OUT_DIR}/p2-20260902T000000Z-998/manifest.txt"
touch -t 202601010000 "${OUT_DIR}/p2-20260901T000000Z-999" "${OUT_DIR}/p2-20260902T000000Z-998"
barre_ensayos_viejos >/dev/null
roja 17x "yes|yes" "$([ -d "${OUT_DIR}/p2-20260901T000000Z-999" ] && echo yes || echo no)|$([ -d "${OUT_DIR}/p2-20260902T000000Z-998" ] && echo yes || echo no)" "the IRON artifacts survive the cap, the sealed one and the one that is not, even if they are the oldest of all: the cap belongs to the rehearsal and that is the whole decision"

# 17y: the folder of nodes goes when its output is gone, and not before.
ULTIMO="$(siembra_ensayos 3)"
OUT_LOCAL="${OUT_DIR}/${ULTIMO}"
mkdir -p "${OUT_DIR}/p2-local-fleet-20260901T000000Z-100" "${OUT_DIR}/p2-local-fleet-20260999T000000Z-777"
printf 'x\n' > "${OUT_DIR}/p2-local-fleet-20260901T000000Z-100/node1.log"
printf 'x\n' > "${OUT_DIR}/p2-local-fleet-20260999T000000Z-777/node1.log"
barre_ensayos_viejos >/dev/null
roja 17y "yes|no" "$([ -d "${OUT_DIR}/p2-local-fleet-20260901T000000Z-100" ] && echo yes || echo no)|$([ -d "${OUT_DIR}/p2-local-fleet-20260999T000000Z-777" ] && echo yes || echo no)" "a fleet whose artifact is STILL there stays, and the orphan goes: it is an invariant, a fleet never outlives its artifact, and not a second cap"

# 17z: on the hosts nothing is removed.
ULTIMO="$(siembra_ensayos 7)"
OUT_LOCAL="${OUT_DIR}/${ULTIMO}"
ES_FIERRO=1
RETIRADOS="$(barre_ensayos_viejos)"
ES_FIERRO=0
roja 17z "0|7" "${RETIRADOS}|$(cuenta_ensayos)" "in an IRON run the sweep returns on its first line and removes nothing: a run that costs hours of VM time is not there to clean up"

rm -rf -- "${BANCO}/techo"
OUT_DIR="${GUARDA_OUTDIR}"; OUT_LOCAL="${GUARDA_OUT}"; ES_FIERRO="${GUARDA_FIERRO}"

# ---- 17aa to 17ad: a run that is alive ----
#
# An old output whose run is still alive is not removed. The live pid is the one
# of a real process, started here and stopped at the end.
GUARDA_OUTDIR="${OUT_DIR}"; GUARDA_OUT="${OUT_LOCAL}"; GUARDA_FIERRO="${ES_FIERRO}"
OUT_DIR="${BANCO}/marcador"
ES_FIERRO=0
rm -rf -- "${OUT_DIR}"; mkdir -p "${OUT_DIR}"

sleep 300 &
PID_VIVO=$!

# Four old outputs, one for each answer of marcador_de, and six newer ones, so
# that the four are past the limit.
siembra_marcado() {   # <name> <RUNNING contents, or empty to leave it out>
	mkdir -p "${OUT_DIR}/$1"
	printf 'manifest\n' > "${OUT_DIR}/$1/manifest.txt"
	[ -n "${2:-}" ] && printf 'pid: %s\nrun: %s\nscript: gate/p2.sh\n' "$2" "$1" > "${OUT_DIR}/$1/RUNNING"
	touch -t 202601010000 "${OUT_DIR}/$1"
}
siembra_marcado p2-local-20260101T000000Z-111 "${PID_VIVO}"
siembra_marcado p2-local-20260101T000000Z-222 999999
siembra_marcado p2-local-20260101T000000Z-333 "not-a-number"
siembra_marcado p2-local-20260101T000000Z-444 ""
for i in 3 4 5 6 7 8; do
	mkdir -p "${OUT_DIR}/p2-local-2026020${i}T000000Z-${i}00"
	printf 'x\n' > "${OUT_DIR}/p2-local-2026020${i}T000000Z-${i}00/manifest.txt"
	touch -t "20260${i}010000" "${OUT_DIR}/p2-local-2026020${i}T000000Z-${i}00"
done
OUT_LOCAL="${OUT_DIR}/p2-local-20260208T000000Z-800"
SALIDA_MARCADOR="$(barre_ensayos_viejos 2>&1 >/dev/null)"

roja 17aa "yes|1" "$([ -d "${OUT_DIR}/p2-local-20260101T000000Z-111" ] && echo yes || echo no)|$(printf '%s' "${SALIDA_MARCADOR}" | grep -c 'its run is still alive')" "an artifact with a LIVE pid inside survives the cap and says so: the cap is a rule about what has already finished, and without this line the sweep repeated, for the THIRD time, the incident make clean had caused twice"
fila 17ab "no|1" "$([ -d "${OUT_DIR}/p2-local-20260101T000000Z-222" ] && echo yes || echo no)|$(printf '%s' "${SALIDA_MARCADOR}" | grep -c 'an unfinished run')" "and the one with a DEAD pid does get removed, saying so: if an orphan marker protected its artifact, a run killed with -9 would block the cap forever, which is how a defence ends up removed for getting in the way"
roja 17ac "yes|1" "$([ -d "${OUT_DIR}/p2-local-20260101T000000Z-333" ] && echo yes || echo no)|$(printf '%s' "${SALIDA_MARCADOR}" | grep -c 'cannot be read')" "a pid that cannot be READ is not the same as a dead pid: there are THREE answers and not two, and the middle one keeps the artifact and says so"
fila 17ad "no" "$([ -d "${OUT_DIR}/p2-local-20260101T000000Z-444" ] && echo yes || echo no)" "and with no marker at all the cap takes it as always, which is the control without which the three above would pass with a cap that never deleted an artifact with no marker"

kill "${PID_VIVO}" 2>/dev/null || true
wait "${PID_VIVO}" 2>/dev/null || true
rm -rf -- "${OUT_DIR}"
OUT_DIR="${GUARDA_OUTDIR}"; OUT_LOCAL="${GUARDA_OUT}"; ES_FIERRO="${GUARDA_FIERRO}"

# ---- 17ba to 17bh: what a run on the hosts prints, and its client ----

# ---- the banner ----
#
# A run on the hosts has a text of its own. The first row calls banner, so it
# also checks that the right one is chosen.
GUARDA_FIERRO_B="${ES_FIERRO}"
ES_FIERRO=1; BANNER_DESPACHADO_FIERRO="$(banner 2>/dev/null)"
ES_FIERRO=0; BANNER_DESPACHADO_ENSAYO="$(banner 2>/dev/null)"
ES_FIERRO="${GUARDA_FIERRO_B}"
fila 17b0 "yes|no" "$([[ ${BANNER_DESPACHADO_FIERRO} == *'THIS IS GATE EVIDENCE'* ]] && echo yes || echo no)|$([[ ${BANNER_DESPACHADO_FIERRO} == *'NOT gate evidence'* ]] && echo yes || echo no)" "with ES_FIERRO=1, banner DISPATCHES to the iron one: it is the circuit and not the piece, and without this row, taking the branch away from banner left the whole bench green"
roja 17b1 "yes|no" "$([[ ${BANNER_DESPACHADO_ENSAYO} == *'NOT gate evidence'* ]] && echo yes || echo no)|$([[ ${BANNER_DESPACHADO_ENSAYO} == *'THIS IS GATE EVIDENCE'* ]] && echo yes || echo no)" "and with ES_FIERRO=0 it dispatches to the rehearsal one, which is the other half without which a banner that always said iron would pass too"

BANNER_FIERRO="$(banner_fierro 2>/dev/null)"
BANNER_ENSAYO="$(banner_ensayo 2>/dev/null)"
fila 17ba "0|0|0|1" "$(printf '%s' "${BANNER_FIERRO}" | grep -c 'NOT gate evidence')|$(printf '%s' "${BANNER_FIERRO}" | grep -c '127\.0\.0\.1')|$(printf '%s' "${BANNER_FIERRO}" | grep -c 'kill -9')|$(printf '%s' "${BANNER_FIERRO}" | grep -c 'THIS IS GATE EVIDENCE')" "the IRON banner does not say it is not evidence, nor speak of three directories on loopback, nor of a cut with kill -9, and it does say what it is"
roja 17bb "1|1|1|0" "$(printf '%s' "${BANNER_ENSAYO}" | grep -c 'NOT gate evidence')|$(printf '%s' "${BANNER_ENSAYO}" | grep -c '127\.0\.0\.1')|$(printf '%s' "${BANNER_ENSAYO}" | grep -c 'kill -9')|$(printf '%s' "${BANNER_ENSAYO}" | grep -c 'THIS IS GATE EVIDENCE')" "and the REHEARSAL one still says exactly what it said, word for word: the new branch did not knock out the declaration the rehearsal has to make"
# Whether the text is there, and not how many times.
fila 17bc "yes|yes" "$([[ ${BANNER_FIERRO} == *'sysrq-trigger'* ]] && echo yes || echo no)|$([[ ${BANNER_FIERRO} == *'caching: ReadWrite'* ]] && echo yes || echo no)" "and the iron one carries its real cut and the boundary of the host cache, which is the exclusion the design hangs on this banner"

# The verdicts that only a run on the hosts gives are the ones of its list that
# the list of the rehearsal does not have. The text of the rehearsal has to name
# each of them, and its phases have to report it as not run. The names of the
# phases are in quotes because gate/sitio-test.sh would read them as calls.
LISTAS="$(sed -n 's/^[[:space:]]*EXPECTED="\(P2[.]build P2[.]pre[.]fleet .* P2[.]hygiene\)"$/\1/p' "${GATE_DIR}/p2.sh")"
LISTA_HOSTS="$(printf '%s\n' "${LISTAS}" | sed -n 1p)"
LISTA_ENSAYO="$(printf '%s\n' "${LISTAS}" | sed -n 2p)"
FASES_ENSAYO="$(declare -f "phase_pre" "phase_cut" "phase_red")"
SOLO_HOSTS=0; SIN_NOMBRAR=""; SIN_DECIR=""
for v in ${LISTA_HOSTS}; do
	case " ${LISTA_ENSAYO} " in *" ${v} "*) continue ;; esac
	SOLO_HOSTS=$((SOLO_HOSTS + 1))
	[[ ${BANNER_ENSAYO} == *"${v}"* ]] || SIN_NOMBRAR="${SIN_NOMBRAR} ${v}"
	[[ ${FASES_ENSAYO} == *"not_run ${v} "* ]] || SIN_DECIR="${SIN_DECIR} ${v}"
done
roja 17bi "yes||" "$([ "${SOLO_HOSTS}" -gt 0 ] && echo yes || echo no)|${SIN_NOMBRAR}|${SIN_DECIR}" "the text of the rehearsal names the verdicts that only a run on the hosts gives, and its phases report them as not run"

# ---- the last line of the run ----
GUARDA_FIERRO="${ES_FIERRO}"; GUARDA_EXPECTED="${EXPECTED}"; GUARDA_VERDICTS="${VERDICTS}"
GUARDA_COMPLETED="${COMPLETED}"; GUARDA_STARTED="${RUN_STARTED}"
EXPECTED="P2.build"; VERDICTS=" P2.build=pass "; COMPLETED=1; RUN_STARTED=1
ES_FIERRO=1; CIERRE_FIERRO="$(emit_final_verdict 2>/dev/null)"
ES_FIERRO=0; CIERRE_ENSAYO="$(emit_final_verdict 2>/dev/null)"
fila 17bd "1|0" "$(printf '%s' "${CIERRE_FIERRO}" | grep -c 'all IRON checks passed')|$(printf '%s' "${CIERRE_FIERRO}" | grep -c 'rehearsal')" "the closing line of an IRON run does not say rehearsal"
roja 17be "1" "$(printf '%s' "${CIERRE_ENSAYO}" | grep -c 'all rehearsal checks passed')" "and the rehearsal one comes out EXACTLY as it was, which is the literal the benches match"
ES_FIERRO="${GUARDA_FIERRO}"; EXPECTED="${GUARDA_EXPECTED}"; VERDICTS="${GUARDA_VERDICTS}"
COMPLETED="${GUARDA_COMPLETED}"; RUN_STARTED="${GUARDA_STARTED}"

# ---- the client of the mutant runs on host 1 ----
#
# -listen takes the address of that host, and this machine does not have it.
CUERPO_RED_FIERRO="$(awk '/^phase_red_fierro\(\) \{/,/^\}$/' "${GATE_DIR}/p2.sh")"
fila 17bf "yes|no" "$([[ ${CUERPO_RED_FIERRO} == *'run_on 1 "cd naylamp'* ]] && echo yes || echo no)|$([[ ${CUERPO_RED_FIERRO} == *'"${BIN}" client -listen'* ]] && echo yes || echo no)" "the client of the mutant goes through run_on to host 1, like client_op, and the local binary is no longer invoked against an address this machine does not have"
roja 17bg "yes" "$([[ ${CUERPO_RED_FIERRO} == *'__RC__=0)'* ]] && echo yes || echo no)" "and it reads its status from the LAST whole line and not from a substring, which is the same guard as in client_op: a status channel that the payload can falsify is not a status channel"

# ---- the canary syncs its file and its folder, and not the whole machine ----
#
# A plain `sync` would write the Raft log too, and the check would pass with or
# without the fsync of the engine.
CUERPO_TESTIGO="$(awk '/^testigo_siembra\(\) \{/,/^\}$/' "${GATE_DIR}/p2.sh")"
roja 17bh "no|yes|yes" "$([[ ${CUERPO_TESTIGO}$'\n' == *'&& sync'$'\n'* || ${CUERPO_TESTIGO}$'\n' == *'; sync'$'\n'* ]] && echo yes || echo no)|$([[ ${CUERPO_TESTIGO} == *'os'[!$'\n']'fsync(f)'* ]] && echo yes || echo no)|$([[ ${CUERPO_TESTIGO} == *'os'[!$'\n']'fsync(h)'* ]] && echo yes || echo no)" "the canary no longer does a GLOBAL sync, and it syncs the file AND its directory: a global sync inside a durability gate is the instrument cancelling what it measures"

# ---- 17ca to 17cf: the writes at the moment of the cut ----
#
# They run escritor_en_vuelo against the stub hosts, with a stand-in for
# naylampd that answers 0 or not as the row needs.
GUARDA_OUTDIR="${OUT_DIR}"; GUARDA_OUT="${OUT_LOCAL}"; GUARDA_FIERRO="${ES_FIERRO}"
GUARDA_MANIFEST="${MANIFEST}"
OUT_LOCAL="${BANCO}/vuelo"; rm -rf -- "${OUT_LOCAL}"; mkdir -p "${OUT_LOCAL}"
MANIFEST="${OUT_LOCAL}/manifest.txt"; : > "${MANIFEST}"
ES_FIERRO=1
# A lower limit, so that each row takes seconds.
GUARDA_VUELO_MAX="${EN_VUELO_MAX}"; EN_VUELO_MAX=6

# The stand-in for naylampd. It answers 0 while a file exists, and fails once it
# is removed, which is what the client sees of a cut.
cat > "${BANCO}/casa/1/naylamp/bin/naylampd" <<'FALSO'
#!/bin/sh
[ -e "${BANCO_ESTADO}/1.acepta" ] || exit 7
exit 0
FALSO
chmod +x "${BANCO}/casa/1/naylamp/bin/naylampd"
: > "${BANCO}/estado/1.acepta"

escritor_en_vuelo
fila 17ca "6|0" "$(grep -c ' confirmed$' "${MANIFEST}")|$(grep -c ' uncertain$' "${MANIFEST}")" "with the connection alive, each ack leaves ONE confirmed line in the manifest and no uncertain one: the absence of an acked id from the log will be a verdict, which is exactly the property"
fila 17cb "6|0" "$(grep -c '^ack ' "${OUT_LOCAL}/en-vuelo.txt")|$(grep -c '^sin-ack ' "${OUT_LOCAL}/en-vuelo.txt")" "and each one is dated in the raw file of the boundary, which is what shows at what INSTANT the manifest closed"
fila 17cc "1|1" "$(grep -c 'last ack:' "${OUT_LOCAL}/en-vuelo-frontera.txt")|$(grep -c '^acks:' "${OUT_LOCAL}/en-vuelo-frontera.txt")" "and the boundary is written in the ARTIFACT and not only on the console, because it is what gets cited when the console is gone"

# The cut, as the client sees it: half way, nothing answers any more.
: > "${MANIFEST}"; rm -f -- "${OUT_LOCAL}/en-vuelo.txt"
EN_VUELO_MAX=6
cat > "${BANCO}/casa/1/naylamp/bin/naylampd" <<'FALSO'
#!/bin/sh
n=$(cat "${BANCO_ESTADO}/1.cuenta" 2>/dev/null || echo 0)
n=$((n + 1)); echo "${n}" > "${BANCO_ESTADO}/1.cuenta"
[ "${n}" -le 2 ] || exit 7
exit 0
FALSO
chmod +x "${BANCO}/casa/1/naylamp/bin/naylampd"
rm -f -- "${BANCO}/estado/1.cuenta"
escritor_en_vuelo
roja 17cd "2|3" "$(grep -c ' confirmed$' "${MANIFEST}")|$(grep -c ' uncertain$' "${MANIFEST}")" "when the connection dies halfway, what was acked stays confirmed and what was sent without an answer stays UNCERTAIN: without that line, a committed id whose ack was lost would come out as a PHANTOM and turn faithfulness red for doing exactly what it was asked to do"
roja 17ce "3" "$(grep -c '^sin-ack ' "${OUT_LOCAL}/en-vuelo.txt")" "and the loop STOPS after three failures in a row instead of going on against three machines that no longer answer, which is the bound clause 24 requires"
roja 17cf "0" "$(sort "${MANIFEST}" | awk '{print $2}' | uniq -d | grep -c .)" "and NO id gets both lines: the checker marks as AMBIGUOUS every id touched by an operation without an answer, so writing both would have cost the value comparison of those that DID come back with their ack"

EN_VUELO_MAX="${GUARDA_VUELO_MAX}"
printf 'healthy binary, the same on all three\n' > "${BANCO}/casa/1/naylamp/bin/naylampd"
rm -f -- "${BANCO}/estado/1.acepta" "${BANCO}/estado/1.cuenta"
rm -rf -- "${BANCO}/vuelo"
OUT_DIR="${GUARDA_OUTDIR}"; OUT_LOCAL="${GUARDA_OUT}"; ES_FIERRO="${GUARDA_FIERRO}"; MANIFEST="${GUARDA_MANIFEST}"

# ---- 17da to 17dd: the steps that p2-preflight.sh needs ----
#
# These read the text of caliente() and do not run it, because it needs the
# three machines. They check that its steps are there: it deploys again, because
# the binary of the hosts is compared byte for byte; it waits for a leader; it
# clears the data, because an old entry would read as one nobody wrote; and it
# checks the permission for sysrq.
CUERPO_CALIENTE="$(awk '/^caliente\(\) \{/,/^\}$/' "${GATE_DIR}/p2-preflight.sh")"
fila 17da "yes|yes" "$([[ ${CUERPO_CALIENTE} == *'"${GATE_DIR}/deploy'[!$'\n']'sh"'* ]] && echo yes || echo no)|$([[ ${CUERPO_CALIENTE} == *'"${GATE_DIR}/cluster'[!$'\n']'sh" start'* ]] && echo yes || echo no)" "the hot half DEPLOYS the binary and the certificates and BRINGS UP the fleet, which is what the header of gate/p2.sh had been claiming it did without doing it"
roja 17db "yes|yes|yes" "$([[ ${CUERPO_CALIENTE} == *'LITERAL_LIDER='* ]] && echo yes || echo no)|$([[ ${CUERPO_CALIENTE} == *'quien='* ]] && echo yes || echo no)|$(LIT=; IFS=$'\n'; set -f; for _l in ${CUERPO_CALIENTE}; do if [[ ${_l} == *"LITERAL_LIDER='"*"'"* ]]; then _l=${_l%"'"*}; _l=${_l##*"LITERAL_LIDER='"}; LIT=${_l%%"'"*}; break; fi; done; unset IFS; set +f; [ -n "${LIT}" ] && grep -rqF "${LIT}" "${GATE_DIR}/../engine" && echo yes || echo no)" "and it does not settle for the daemons starting: it requires that they ELECT A LEADER, and the third column CHECKS THE LITERAL AGAINST engine/ instead of against the text of the gate itself. Until the fourth round it expected 'became leader', which does not exist in the engine: the daemon writes role=leader, the case pattern never matched, and the step closed with a call to mal naming expired TLS material on a healthy fleet. Asking whether the phrase is in the gate only checks that the gate quotes itself"
fila 17dc "yes|yes|yes" "$([[ ${CUERPO_CALIENTE} == *'rm -rf data logs data-mutante'* ]] && echo yes || echo no)|$([[ ${CUERPO_CALIENTE} == *'EMPTY on the three, checked'* ]] && echo yes || echo no)|$([[ ${CUERPO_CALIENTE} == *'naylamp/data-mutante -mindepth 1'* ]] && echo yes || echo no)" "naylamp/data, naylamp/logs and naylamp/data-mutante are measured, cleaned and MEASURED again: it is a precondition and not a tolerance, and the mutant directory was left out until a reader brought it in, with the same reasoning applying to it in full: an old id 7 in there makes the red arm publish that the mutant without a barrier lost nothing"
roja 17dd "yes|yes" "$([[ ${CUERPO_CALIENTE} == *'sudo -n test -w /proc/sysrq-trigger'* ]] && echo yes || echo no)|$([[ ${CUERPO_CALIENTE} == *'os'[!$'\n']'fsync(os'[!$'\n']'open'* ]] && echo yes || echo no)" "and the two things the cut depends on, which corta_en cannot see because it discards its own status on purpose, are exercised BEFORE the cut: that sudo does not ask for a password, and that python3 can fsync a directory"

# ---- 17ea to 17ef: what reads the manifest ----
#
# These give the manifest to the code that makes live-ids.txt, taken from p2.sh
# by its text. An uncertain id must not be asked for after the cut.
LIVEIDS="${BANCO}/live-ids.py"
awk '/^\t\/usr\/bin\/python3 - "\$\{MANIFEST\}" > "\$\{OUT_LOCAL\}\/live-ids.txt" <<.PY.$/{f=1;next} f&&/^PY$/{exit} f{print}' "${GATE_DIR}/p2.sh" > "${LIVEIDS}"
fila 17ea "yes" "$([ -s "${LIVEIDS}" ] && echo yes || echo no)" "the builder of the live set is extracted from gate/p2.sh and not copied here: if it changes shape, this extraction comes out empty and the bench says so instead of testing thin air"

MAN_PRUEBA="${BANCO}/manifiesto-de-prueba.txt"
printf 'put 1 1,0,0,0,0,0,0,0 confirmed\nput 100 0,0,1,0,0,1,1,0 uncertain\nput 2 0,1,0,0,0,0,0,0\ndel 1\n' > "${MAN_PRUEBA}"
VIVOS="$(/usr/bin/python3 "${LIVEIDS}" "${MAN_PRUEBA}" | tr '\n' ' ')"
roja 17eb "2 " "${VIVOS}" "an UNCERTAIN id does not enter the live set, one without a marker DOES, and a del removes its own: without this line, every send that did not come back with an ack was required to be present, which it could not be, because it was sent to three machines that were already dead, and the run came out RED saying the engine lost an acked write"

# The range of ids of the writer, compared with vec_for
roja 17ec "0 0" "$(comprueba_rango_en_vuelo)" "no vector of the in-flight range matches one from the workload or is the zero vector: vec_for depends only on id mod 256, so the old range gave the ZERO vector at 512 and thirty collisions with the workload, which is the defect of section 10.9 reopened"
GUARDA_DESDE="${ID_EN_VUELO_DESDE}"; GUARDA_MAXV="${EN_VUELO_MAX}"
ID_EN_VUELO_DESDE=500; EN_VUELO_MAX=200
roja 17ed "30 1" "$(comprueba_rango_en_vuelo)" "and with the old range the guard BITES, and says how many: thirty collisions, one for each id of the workload, and one zero vector. Without this half, the row above would pass with a guard that always said zero"
ID_EN_VUELO_DESDE="${GUARDA_DESDE}"; EN_VUELO_MAX="${GUARDA_MAXV}"

# What was sent and not acknowledged is added, even if the writer died
GUARDA_OUT2="${OUT_LOCAL}"; GUARDA_MAN2="${MANIFEST}"
OUT_LOCAL="${BANCO}/pliegue"; rm -rf -- "${OUT_LOCAL}"; mkdir -p "${OUT_LOCAL}"
MANIFEST="${OUT_LOCAL}/manifest.txt"
printf 'put 100 %s confirmed\n' "$(vec_for 100)" > "${MANIFEST}"
printf '100 %s\n101 %s\n102 %s\n' "$(vec_for 100)" "$(vec_for 101)" "$(vec_for 102)" > "${OUT_LOCAL}/en-vuelo-enviados.txt"
pliega_en_vuelo_sin_ack
fila 17ee "1|2" "$(grep -c ' confirmed$' "${MANIFEST}")|$(grep -c ' uncertain$' "${MANIFEST}")" "every id that was SENT and left no line of its own comes back as uncertain: the window between the client answering and its line being written down exists, and a death there left a committed id ABSENT from the manifest, which is the only thing verifylog calls a phantom"
pliega_en_vuelo_sin_ack
roja 17ef "1|2" "$(grep -c ' confirmed$' "${MANIFEST}")|$(grep -c ' uncertain$' "${MANIFEST}")" "and folding twice duplicates nothing, which is what lets both the writer AND the exit trap call it without caring which one got there first"
OUT_LOCAL="${GUARDA_OUT2}"; MANIFEST="${GUARDA_MAN2}"
rm -rf -- "${BANCO}/pliegue"

# No `wait` without arguments after a cut, in either phase
CUERPO_CUT_FIERRO="$(awk '/^phase_cut_fierro\(\) \{/,/^\}$/' "${GATE_DIR}/p2.sh")"
CUERPO_RED_FIERRO2="$(awk '/^phase_red_fierro\(\) \{/,/^\}$/' "${GATE_DIR}/p2.sh")"
roja 17eg "yes|yes" "$([[ ${CUERPO_CUT_FIERRO} == *'wait ${pids_corte}'* ]] && echo yes || echo no)|$([[ ${CUERPO_RED_FIERRO2} == *'wait ${pids_corte_rojo}'* ]] && echo yes || echo no)" "neither of the two phases that cut waits with a BARE wait: a wait with no arguments waits for EVERYTHING in the background, and with the in-flight writer still running there, it would have taken the instant of the cut thirty seconds late, against a bound of five, setting the verdicts to none without saying why"

# P2.cut.envuelo is among the verdicts a run on the hosts expects
roja 17eh "yes|yes" "$(grep -q 'P2.cut.envuelo' "${GATE_DIR}/p2.sh" && echo yes || echo no)|$([ "$(grep -c '^[[:space:]]*EXPECTED=.*P2\.pre\.sysrq.*P2\.cut\.envuelo' "${GATE_DIR}/p2.sh")" -ge 1 ] && echo yes || echo no)" "there is a verdict that depends on there HAVING BEEN at least one in-flight ack, and the iron list names it: without it, a writer that acked nothing left the property just as unmeasured as before the fix, and nothing said so"

# ---- 17fa to 17fd: the writer and its verdict ----
#
# They call escritor_en_vuelo and veredicto_en_vuelo, and not only the
# functions those use.
GUARDA_OUT3="${OUT_LOCAL}"; GUARDA_MAN3="${MANIFEST}"; GUARDA_FIERRO3="${ES_FIERRO}"
GUARDA_DESDE3="${ID_EN_VUELO_DESDE}"; GUARDA_MAX3="${EN_VUELO_MAX}"
OUT_LOCAL="${BANCO}/circuito"; rm -rf -- "${OUT_LOCAL}"; mkdir -p "${OUT_LOCAL}"
MANIFEST="${OUT_LOCAL}/manifest.txt"; : > "${MANIFEST}"
ES_FIERRO=1
: > "${BANCO}/estado/1.acepta"
cat > "${BANCO}/casa/1/naylamp/bin/naylampd" <<'FALSO'
#!/bin/sh
[ -e "${BANCO_ESTADO}/1.acepta" ] || exit 7
exit 0
FALSO
chmod +x "${BANCO}/casa/1/naylamp/bin/naylampd"

# 17fa: with a range that repeats a vector the writer refuses, and
# writes no line
ID_EN_VUELO_DESDE=500; EN_VUELO_MAX=200
SALIDA_17FA="$(escritor_en_vuelo 2>&1)"
roja 17fa "1|0" "$(printf '%s' "${SALIDA_17FA}" | grep -c 'refusing to write in flight')|$(grep -c . "${MANIFEST}")" "with a range that collides, the WRITER refuses before sending anything and the manifest stays empty: the guard row on its own proved that the guard knows how to count, not that anybody looks at it"

# 17fb: with the good range it writes
ID_EN_VUELO_DESDE="${GUARDA_DESDE3}"; EN_VUELO_MAX=4
: > "${MANIFEST}"
escritor_en_vuelo >/dev/null 2>&1
fila 17fb "4" "$(grep -c ' confirmed$' "${MANIFEST}")" "and with the good range it writes, which is the half without which the one above would pass with a writer that never wrote"

# 17fc and 17fd: the verdict, with acknowledged writes and without them
CHECK_FAILED=0; VERDICTS=" "
veredicto_en_vuelo
fila 17fc "pass" "$(verdict_of P2.cut.envuelo)" "with in-flight acks, P2.cut.envuelo passes"
printf '' > "${OUT_LOCAL}/en-vuelo.txt"
VERDICTS=" "; CHECK_FAILED=0
veredicto_en_vuelo
roja 17fd "none" "$(verdict_of P2.cut.envuelo)" "and without a single in-flight ack it does NOT turn red, it goes to NONE: zero acks is not a failure of the engine, it means the run never got to ask the question, and that is reported with none and not with a red that would name the wrong cause"

EN_VUELO_MAX="${GUARDA_MAX3}"; ID_EN_VUELO_DESDE="${GUARDA_DESDE3}"
printf 'healthy binary, the same on all three\n' > "${BANCO}/casa/1/naylamp/bin/naylampd"
rm -f -- "${BANCO}/estado/1.acepta"; rm -rf -- "${BANCO}/circuito"
OUT_LOCAL="${GUARDA_OUT3}"; MANIFEST="${GUARDA_MAN3}"; ES_FIERRO="${GUARDA_FIERRO3}"
CHECK_FAILED=0

# ---- 17ga to 17gf ----
#
# 17ga: veredicto_en_vuelo is called after `end_check P2.cut.fired`. It opens a
# check of its own, and begin_check clears the flag of failures, so inside the
# other check it would erase them.
CUERPO_VEREDICTO="$(awk '/^veredicto_en_vuelo\(\) \{/,/^\}$/' "${GATE_DIR}/p2.sh")"
CUERPO_CUT2="$(awk '/^phase_cut_fierro\(\) \{/,/^\}$/' "${GATE_DIR}/p2.sh")"
POS_END="$(printf '%s\n' "${CUERPO_CUT2}" | grep -n 'end_check P2.cut.fired' | tail -1 | cut -d: -f1)"
POS_VER="$(printf '%s\n' "${CUERPO_CUT2}" | grep -n '^	veredicto_en_vuelo$' | tail -1 | cut -d: -f1)"
roja 17ga "yes" "$([ -n "${POS_END}" ] && [ -n "${POS_VER}" ] && [ "${POS_VER}" -gt "${POS_END}" ] && echo yes || echo no)" "veredicto_en_vuelo is called AFTER the last end_check of P2.cut.fired and not inside its block: begin_check sets CHECK_FAILED to zero, so, called inside, it erased the FAILs of the phase and P2.cut.fired could record PASS with its own FAILs printed above it"

# 17gb: the same with a failure recorded before the call, which has to stay.
GUARDA_CF="${CHECK_FAILED}"; GUARDA_V="${VERDICTS}"; GUARDA_OUT4="${OUT_LOCAL}"
OUT_LOCAL="${BANCO}/veredicto"; rm -rf -- "${OUT_LOCAL}"; mkdir -p "${OUT_LOCAL}"
printf 'ack 100 2026-09-09T00:00:00Z\n' > "${OUT_LOCAL}/en-vuelo.txt"
# What is looked at is the verdict of P2.cut.fired and not the flag, which by
# then belongs to the second check.
VERDICTS=" "; begin_check
fail "P2.cut.fired: a fake FAIL, to see whether it survives" >/dev/null 2>&1
end_check P2.cut.fired
veredicto_en_vuelo >/dev/null 2>&1
roja 17gb "fail|pass" "$(verdict_of P2.cut.fired)|$(verdict_of P2.cut.envuelo)" "in the sequence of the phase, the verdict of P2.cut.fired stays at FAIL and that of P2.cut.envuelo at pass: they are two blocks and not one, and with the call inside, the first came out pass with its own FAILs printed above it"
OUT_LOCAL="${GUARDA_OUT4}"; CHECK_FAILED="${GUARDA_CF}"; VERDICTS="${GUARDA_V}"

# 17gc to 17ge: how the entries of a folder are counted when it is empty
mkdir -p "${BANCO}/vacios/data" "${BANCO}/vacios/logs" "${BANCO}/vacios/data-mutante"
roja 17gc "3|0" "$(cd "${BANCO}/vacios" && ls -A data logs data-mutante 2>/dev/null | grep -c .)|$(cd "${BANCO}/vacios" && find data logs data-mutante -mindepth 1 2>/dev/null | grep -c .)" "on THREE EMPTY directories, ls -A with several operands gives THREE because of its headers and find -mindepth 1 gives ZERO: with the first, the precondition of the preflight failed on a spotless host, always, with the most expensive message of the design"
printf 'x\n' > "${BANCO}/vacios/data/algo"
fila 17gd "1" "$(cd "${BANCO}/vacios" && find data logs data-mutante -mindepth 1 2>/dev/null | grep -c .)" "and with one real entry inside it counts ONE, which is the half without which the one above would pass with a counter that always said zero"
rm -rf -- "${BANCO}/vacios"
roja 17ge "yes|no" "$([[ ${CUERPO_CALIENTE} == *'find naylamp/data naylamp/logs naylamp/data-mutante -mindepth 1'* ]] && echo yes || echo no)|$([[ ${CUERPO_CALIENTE} == *'ls -A naylamp/data naylamp/logs'* ]] && echo yes || echo no)" "and the preflight counts with find and no longer with ls -A"

# 17gf: the leader is asked of the three hosts, up to a limit
roja 17gf "yes|yes" "$([[ ${CUERPO_CALIENTE} == *'for h in "${hosts[@]}"'* ]] && { _k=; IFS=$'\n'; set -f; for _l in ${CUERPO_CALIENTE}; do [[ ${_l} == *'and host '*' wrote it with'* ]] && { _k=1; break; }; done; unset IFS; set +f; [[ -n ${_k} ]]; } && echo yes || echo no)|$([[ ${CUERPO_CALIENTE} == *'NOT elected a leader in 20 s, asking all THREE'* ]] && echo yes || echo no)" "all THREE are asked for the leader, and with a bound: only the node that WINS writes that line, so asking only host 1 gave a red that names the wrong cause two times out of three, on a healthy fleet with all three powered on"

# ---- 17ha and 17hb: al_salir, whole ----
#
# Several functions are called only from the exit trap, so the row runs all of
# it, in a subshell because it ends with exit. It looks at what is left: the
# seal with its line `closed:`, no marker, and the order in which it was done.
GUARDA_OUT5="${OUT_LOCAL}"; GUARDA_MAN5="${MANIFEST}"; GUARDA_FIERRO5="${ES_FIERRO}"
GUARDA_RUN5="${RUN_STARTED}"; GUARDA_EMIT5="${EMITIDO}"; GUARDA_V5="${VERDICTS}"
GUARDA_EXP5="${EXPECTED}"; GUARDA_RID5="${RUN_ID}"; GUARDA_OD5="${OUT_DIR}"
OUT_DIR="${BANCO}/trampa"; RUN_ID="20260909T000000Z-1"
OUT_LOCAL="${OUT_DIR}/p2-${RUN_ID}"
rm -rf -- "${OUT_DIR}"; mkdir -p "${OUT_LOCAL}"
MANIFEST="${OUT_LOCAL}/manifest.txt"
printf 'put 1 %s confirmed\n' "$(vec_for 1)" > "${MANIFEST}"
printf 'something the run wrote\n' > "${OUT_LOCAL}/hygiene.log"
ES_FIERRO=1; RUN_STARTED=1; EMITIDO=1; SELLO_ESCRITO_AQUI=0
EXPECTED="P2.build"; VERDICTS=" P2.build=pass "
SUBCOMANDO=all; ARRANCO_A="2026-09-09T00:00:00Z"
escribe_running
# A process that stands for the writer. The trap has to stop it, or it would go
# on adding lines to the manifest after the seal.
sleep 120 &
PID_EN_VUELO=$!
SALIDA_TRAMPA="$( al_salir 2>&1 )"
VIVE_TRAS_LA_TRAMPA="$(kill -0 "${PID_EN_VUELO}" 2>/dev/null && echo yes || echo no)"
kill "${PID_EN_VUELO}" 2>/dev/null || true
fila 17ha "yes|1|no|no" "$([ -e "${OUT_LOCAL}/SEALED" ] && echo yes || echo no)|$(grep -c '^closed:' "${OUT_LOCAL}/SEALED" 2>/dev/null || echo 0)|$([ -e "${OUT_LOCAL}/RUNNING" ] && echo yes || echo no)|${VIVE_TRAS_LA_TRAMPA}" "the exit trap, run WHOLE: it leaves the artifact SEALED, the seal FINISHED with its closed line, and the marker REMOVED. No row used to run al_salir, which is the site of five functions this bench does test one by one"
roja 17hb "0" "$(ls -1 "${OUT_LOCAL}" 2>/dev/null | grep -c '^SEALED\.a-medias$')" "and it leaves no SEALED.a-medias inside an artifact that the seal protects from make clean: the order of those calls is the only thing the site decides, and without this row a change in the order would only show in the first iron run"
rm -rf -- "${OUT_DIR}"
OUT_DIR="${GUARDA_OD5}"; RUN_ID="${GUARDA_RID5}"; OUT_LOCAL="${GUARDA_OUT5}"
MANIFEST="${GUARDA_MAN5}"; ES_FIERRO="${GUARDA_FIERRO5}"; RUN_STARTED="${GUARDA_RUN5}"
EMITIDO="${GUARDA_EMIT5}"; VERDICTS="${GUARDA_V5}"; EXPECTED="${GUARDA_EXP5}"
SELLO_ESCRITO_AQUI=1; CHECK_FAILED=0

# ---- 17hc: ES_FIERRO chooses the phase for the hosts ----
GUARDA_FIERRO6="${ES_FIERRO}"
ES_FIERRO=1
DESPACHO="$( set +e; phase_hygiene 2>&1 )"
ES_FIERRO="${GUARDA_FIERRO6}"
# It looks for a phrase that only one of the two forms prints.
roja 17hc "yes|no" "$([[ ${DESPACHO} == *'sane fleet is at'* ]] && echo yes || echo no)|$([[ ${DESPACHO} == *'is still running'* ]] && echo yes || echo no)" "with ES_FIERRO=1, phase_hygiene DISPATCHES to its iron branch and does not run the rehearsal one: it is the same circuit as the one in the banner, and the three iron phases depend on it"
CHECK_FAILED=0

# ---- 17ia and 17ib: the cut, whole ----
#
# phase_cut_fierro runs against the stub hosts, because its order cannot be seen
# from its parts: the writer starts before the cut, the wait is only for the
# cuts, and the verdict of the writer goes outside the other check. A helper in
# the background plays the cut: it marks the three hosts as down, changes their
# boot ids, leaves the canary at its first size and brings them back.
GUARDA_OUT7="${OUT_LOCAL}"; GUARDA_MAN7="${MANIFEST}"; GUARDA_FIERRO7="${ES_FIERRO}"
GUARDA_V7="${VERDICTS}"; GUARDA_CF7="${CHECK_FAILED}"; GUARDA_MAXV7="${EN_VUELO_MAX}"
OUT_LOCAL="${BANCO}/fasecorte"; rm -rf -- "${OUT_LOCAL}"; mkdir -p "${OUT_LOCAL}"
MANIFEST="${OUT_LOCAL}/manifest.txt"; : > "${MANIFEST}"
ES_FIERRO=1; VERDICTS=" "; EN_VUELO_MAX=6
: > "${BANCO}/estado/1.acepta"
cat > "${BANCO}/casa/1/naylamp/bin/naylampd" <<'FALSO'
#!/bin/sh
[ -e "${BANCO_ESTADO}/1.acepta" ] || exit 7
exit 0
FALSO
chmod +x "${BANCO}/casa/1/naylamp/bin/naylampd"

# Node 2 cannot arm its canary in this run, which is what a full disk or a cut
# ssh gives. The stub refuses only the trip that adds to the file. The phase has
# to note the node and go on.
: > "${BANCO_ESTADO}/2.no-arma"

# The helper that plays the cut. Its times are short, because the row looks at
# the order and not at how long a machine takes to come back.
(
	sleep 3
	for n in 1 2 3; do : > "${BANCO_ESTADO}/${n}.muerto"; done
	sleep 2
	for n in 1 2 3; do
		printf 'dddd-eeee-ffff-000%s\n' "${n}" > "${BANCO_CASA}/${n}/proc/sys/kernel/random/boot_id"
		head -c 4096 /dev/zero > "${BANCO_CASA}/${n}/naylamp/testigo-corte.bin" 2>/dev/null || true
		rm -f -- "${BANCO_ESTADO}/${n}.muerto"
	done
) &
AYUDANTE=$!
# The call goes through phase_cut, so that the choice of the form for the hosts
# is part of the row. Its output goes to a file and it runs in this shell. In a
# command substitution the verdicts would stay in the subshell.
set +e
phase_cut > "${BANCO}/fasecorte.salida" 2>&1
set -e
SALIDA_CORTE="$(cat "${BANCO}/fasecorte.salida")"
wait "${AYUDANTE}" 2>/dev/null || true
# Node 2 can arm again. Row 25 needs it.
rm -f -- "${BANCO_ESTADO}/2.no-arma"
rm -f -- "${BANCO}/estado/1.acepta"
printf 'healthy binary, the same on all three\n' > "${BANCO}/casa/1/naylamp/bin/naylampd"

# 17ia looks at the phase waiting for the first acknowledgement, and not only at
# the writer starting.
fila 17ia "yes|yes|yes|yes|no" "$([[ ${SALIDA_CORTE} == *'starting the in-flight writer'* ]] && echo yes || echo no)|$([[ ${SALIDA_CORTE} == *'has at least one acknowledged write'* ]] && echo yes || echo no)|$([[ ${SALIDA_CORTE} == *'cutting the THREE'* ]] && echo yes || echo no)|$([[ ${SALIDA_CORTE} == *'boot id after'* ]] && echo yes || echo no)|$([[ ${SALIDA_CORTE} == *'cutting nodes 1 and 2 with kill -9'* ]] && echo yes || echo no)" "phase_cut_fierro is walked WHOLE against the fake fleet, GOING IN THROUGH THE DISPATCH: it starts the in-flight writer, cuts, and gets as far as reading the boot ids back. It is the SITE of three functions this bench tests one by one, and nobody had exercised that site; the fifth column requires that with ES_FIERRO=1 the rehearsal branch, which cuts two nodes with kill -9 instead of three with sysrq, has not slipped in"
# There is no `case` inside `$( )`, which bash 3.2 cannot read. 17ib asks for
# pass and not for one of two answers, because in this run the writer does get
# acknowledgements.
roja 17ib "yes|pass" "$([[ ${SALIDA_CORTE} == *'in flight:'* ]] && echo yes || echo no)|$(verdict_of P2.cut.envuelo)" "and in the same walk it reads the boundary of the writer and RECORDS the in-flight verdict: the ORDER of the calls to those three functions is decided at this site and nowhere else, and without this row a change in that order would only show in the first iron run. The second column requires PASS and not an alternation: in this setup the writer acks six times, as measured, so none would be a defect and not a legitimate branch"

# ---- 17ic: the time between arming and cutting ----
#
# It has to stay under VENTANA_MAX, so the writer starts before the hosts are
# armed, the three are armed at the same time, and the phase waits for them. The
# row compares the numbers of those lines inside the function. Its comments are
# left out, because one of them could hold the same text.
CUERPO_CORTE_F="$(awk '/^phase_cut_fierro\(\) \{/,/^\}$/' "${GATE_DIR}/p2.sh" | grep -v '^[[:space:]]*#')"
roja 17ic "yes|yes|yes" "$(L_ESC=; _n=0; _t=${CUERPO_CORTE_F}$'\n'; while [[ -n ${_t} ]]; do _n=$((_n + 1)); [[ ${_t%%$'\n'*} == *'escritor_en_vuelo &'* ]] && { L_ESC=${_n}; break; }; _t=${_t#*$'\n'}; done; L_ARM=; _n=0; _t=${CUERPO_CORTE_F}$'\n'; while [[ -n ${_t} ]]; do _n=$((_n + 1)); [[ ${_t%%$'\n'*} == *'testigo_arma "$n"'* ]] && { L_ARM=${_n}; break; }; _t=${_t#*$'\n'}; done; [ -n "${L_ESC}" ] && [ -n "${L_ARM}" ] && [ "${L_ESC}" -lt "${L_ARM}" ] && echo yes || echo no)|$({ _k=; IFS=$'\n'; set -f; for _l in ${CUERPO_CORTE_F}; do _l=${_l#"${_l%%[![:space:]]*}"}; [[ ${_l} == '( if testigo_arma "$n";'*') &' ]] && { _k=1; break; }; done; unset IFS; set +f; [[ -n ${_k} ]]; } && echo yes || echo no)|$([[ ${CUERPO_CORTE_F} == *'wait ${pids_arma}'* ]] && echo yes || echo no)" "the in-flight writer starts BEFORE the arming loop, the three arming jobs go to the background WITH their call inside an if, which is their errexit exemption, and they are gathered with wait before cutting: that way the wait for the first ack overlaps with the arming instead of adding up after it, and inside the window there is ONE ssh trip to arm plus the fan-out of the cut, which already ran in parallel"

# ---- 17id: one host that does not arm does not end the run ----
#
# It reads the output of 17ia. The host is named, the phase goes on to the cut,
# and P2.cut.fired gets its verdict.
roja 17id "yes|yes|fail" "$([[ ${SALIDA_CORTE} == *'node 2 would not arm its canary'* ]] && echo yes || echo no)|$([[ ${SALIDA_CORTE} == *'cutting the THREE'* ]] && echo yes || echo no)|$(verdict_of P2.cut.fired)" "with the stub denying node 2 the only trip that does a >> on the canary, its arming really fails and the seeding goes through: P2.cut.fired is noted against THAT node, the phase survives and fires the cut, and the verdict comes out FAIL and not none. Without the errexit exemption inside the subshell of the parallel arming these three columns stay green, because the phase runs here between set +e and set -e: row 17ie is the one that measures it"

# ---- 17ie: the same under set -e ----
#
# 17id cannot see whether set -e would end the phase, because it runs with
# set -e off. So the lines that arm the hosts are taken from p2.sh, from the
# one that declares pids_arma to its wait, and run in a script with `set
# -euo pipefail` and a testigo_arma that always fails. The script has to
# reach its last line.
#
# What is taken is checked first: it has to hold the line that the row looks for
# and end where it should. If the lines had moved, the row would otherwise fail
# for the wrong cause. It is read from a file and not through a pipe, because
# under pipefail `grep -q` closes the pipe early and the status would say that
# nothing was found.
piece_ok() {	# piece_ok <file> <pattern>
	grep -q '[^[:space:]]' "$1" && grep -q "$2" "$1"
}
range_ok() {	# range_ok <file> <pattern> <closing line>
	piece_ok "$1" "$2" || return 1
	[ "$(tail -n1 "$1" | sed 's/^[[:space:]]*//')" = "$3" ]
}
ARM_PIECE="$(printf '%s\n' "${CUERPO_CORTE_F}" | awk '/pids_arma=""/,/wait \$\{pids_arma\}/')"
mkdir -p "${BANCO}/errexit-arm"
printf '%s\n' "${ARM_PIECE}" > "${BANCO}/errexit-arm.piece"
{
	printf '%s\n' 'set -euo pipefail' 'NODE_IDS=(1 2 3)'
	printf 'OUT_LOCAL=%s\n' "'${BANCO}/errexit-arm'"
	printf '%s\n' 'testigo_arma() { return 1; }' 'fail() { :; }' 'arm_the_three() {'
	printf '%s\n' "${ARM_PIECE}"
	printf '%s\n' '}' 'arm_the_three' 'echo SURVIVED'
} > "${BANCO}/errexit-arm.sh"
roja 17ie "1|3|yes" "$(bash "${BANCO}/errexit-arm.sh" 2>/dev/null | grep -c SURVIVED)|$(ls -1 "${BANCO}/errexit-arm" 2>/dev/null | grep -c '^arma-rc-')|$(range_ok "${BANCO}/errexit-arm.piece" 'testigo_arma' 'wait ${pids_arma}' && echo yes || echo no)" "the piece of the parallel arming, EXTRACTED from the script and run in a child with set -euo pipefail and a testigo_arma that always fails: it reaches its last line and leaves the THREE rc files written. Without the if inside the subshell, errexit kills it before the echo, wait returns non-zero, and the child prints nothing and writes no rc. The third column is the EXTRACTION GUARD: if the piece comes out empty, or comes out long because the closing anchor moved, or does not carry the call this row matches on, it falls here instead of falling in the first two naming a cause that is not its own"

# ---- 17if: what testigo_arma prints does not reach its status ----
#
# Each host writes a 0 or a 1 to a file, and the phase compares the whole file.
# If the redirection covered the whole `if`, anything testigo_arma printed
# would go into the file, and a host that armed well would count as one that
# did not. Here testigo_arma prints a line, and the writer and the reader are
# both taken from p2.sh.
CHANNEL_PIECE="$(printf '%s\n' "${CUERPO_CORTE_F}" | awk '/pids_arma=""/,/wait \$\{pids_arma\}/')"
READER_PATTERN='rc_arma="$(cat'
printf '%s\n' "${CUERPO_CORTE_F}" > "${BANCO}/phase-cut-fierro.body"
READER_LINE="$(grep -m1 "${READER_PATTERN}" "${BANCO}/phase-cut-fierro.body")"
mkdir -p "${BANCO}/arming-channel"; rm -f -- "${BANCO}"/arming-channel/arma-rc-*
printf '%s\n' "${CHANNEL_PIECE}" > "${BANCO}/arming-channel.piece"
printf '%s\n' "${READER_LINE}" > "${BANCO}/arming-channel.reader"
{
	printf '%s\n' 'set -euo pipefail' 'NODE_IDS=(1 2 3)'
	printf 'OUT_LOCAL=%s\n' "'${BANCO}/arming-channel'"
	printf '%s\n' 'testigo_arma() { echo "arming the canary on node $1"; return 0; }' 'fail() { :; }' 'arm_the_three() {'
	printf '%s\n' "${CHANNEL_PIECE}"
	printf '%s\n' '}' 'arm_the_three' 'armed=0'
	printf '%s\n' 'for n in "${NODE_IDS[@]}"; do'
	printf '%s\n' "${READER_LINE}"
	printf '%s\n' '	if [ "${rc_arma}" = 0 ]; then armed=$((armed + 1)); fi'
	printf '%s\n' 'done'
	printf '%s\n' 'echo "ARMED ${armed}"'
} > "${BANCO}/arming-channel.sh"
roja 17if "1|3|yes|yes" "$(bash "${BANCO}/arming-channel.sh" 2>/dev/null | grep -c '^ARMED 3$')|$(cat "${BANCO}"/arming-channel/arma-rc-* 2>/dev/null | awk 'END{print NR}')|$(range_ok "${BANCO}/arming-channel.piece" 'testigo_arma' 'wait ${pids_arma}' && echo yes || echo no)|$(piece_ok "${BANCO}/arming-channel.reader" "${READER_PATTERN}" && echo yes || echo no)" "the parallel arming, with the writer and the reader EXTRACTED from the phase and a testigo_arma that arms well and ALSO prints one line: the three canaries are read as armed and the status channel keeps ONE line per node. With the redirect behind the fi, the testigo's line lands in the status file, the reader compares the WHOLE FILE against 0, the three nodes are noted as unable to arm and the phase reddens over a healthy fleet. The third and fourth columns are the EXTRACTION GUARDS of the two halves this row takes out of the phase: the arming range, which has to end on the anchor that closes it, and the reader's line, which has to keep being the one that reads the status file. Without them either anchor moving would bring the first two columns down for a cause that is not the one being measured"

# ---- 17ja and 17jb: verify-log runs with -durable ----
#
# p2.sh calls it in phase_recover_lecturas and in phase_red_fierro. With
# -durable it looks at what the copy holds on disk, and without it at what its
# hard state calls committed. A replica that is cut just after an
# acknowledgement has the entry on disk and does not know yet that it is
# committed, so without the flag a correct one would read as one that lost it.
#
# Each row takes its loop from p2.sh and runs it with a stand-in for verify-log
# that answers faithful only when it gets -durable. It counts what the loop
# finds, how many of its three calls had the flag, and what the same loop finds
# without it. The last column says that the loop was taken whole.
DURABLE_DIR="${BANCO}/durable"
rm -rf -- "${DURABLE_DIR}"
mkdir -p "${DURABLE_DIR}"
printf '%s\n' '#!/bin/sh' \
	'# verify-log as a copy cut right after an ack answers it: the entry is on disk and' \
	'# the hard state does not yet call it committed (stub of rows 17ja and 17jb)' \
	'[ "$1" = verify-log ] || exit 2' \
	'd=no' \
	'for a in "$@"; do [ "${a}" = -durable ] && d=yes; done' \
	'echo "durable=${d}" >> "${DURABLE_CALLS}"' \
	'[ "${d}" = yes ] && exit 0' \
	'echo "verify: NOT FAITHFUL instrument=committed (stub of rows 17ja and 17jb)"' \
	'exit 1' > "${DURABLE_DIR}/naylampd"
chmod +x "${DURABLE_DIR}/naylampd"
# durable_piece <function> <first line of the piece> <file>: the lines of that
# function in p2.sh, from the first one that holds the text to the `done` that
# closes its loop.
durable_piece() {
	awk -v f="$1" '$0 == f "() {" {p = 1} p {print} p && $0 == "}" {exit}' "${GATE_DIR}/p2.sh" > "$3.body"
	awk -v a="$2" 'index($0, a) {p = 1} p {print} p && $0 == "\tdone" {exit}' "$3.body" > "$3"
}
# durable_run <piece> <folder> <name of the count> <script>: writes a script
# that runs the piece inside a function, with the stand-in as BIN, runs it, and
# prints the count.
durable_run() {
	rm -rf -- "$2"
	mkdir -p "$2/cold-node1" "$2/cold-node2" "$2/cold-node3"
	{
		printf '%s\n' 'set -euo pipefail' 'NODE_IDS=(1 2 3)' 'ES_FIERRO=1' 'DIM=3'
		printf '%s\n' 'HOSTS=([1]=192.0.2.1 [2]=192.0.2.2 [3]=192.0.2.3)' 'SSH_OPTS=(-o BatchMode=yes)' 'NAYLAMP_GATE_USER=stub'
		printf 'OUT_LOCAL=%s\n' "'$2'"
		printf 'MANIFEST=%s\n' "'$2/manifest.txt'"
		printf 'BIN=%s\n' "'${DURABLE_DIR}/naylampd'"
		printf 'export DURABLE_CALLS=%s\n' "'$2/calls'"
		printf '%s\n' 'fail() { :; }' 'note() { :; }' 'scp() { return 0; }' 'vec_for() { echo "[1 0 0]"; }'
		printf '%s\n' 'peers_of() { echo "1=a,2=b,3=c"; }' 'mayoria_de() { echo 2; }'
		printf '%s\n' 'echo "put 7 [1 0 0] confirmed" > "${MANIFEST}"' ': > "${DURABLE_CALLS}"'
		printf '%s\n' 'the_loop() {' '	local perdidas=0 fieles=0'
		cat "$1"
		printf '%s\n' "	echo \"$3 \${$3}\"" '}' 'the_loop'
	} > "$4"
	bash "$4" > "$4.out" 2>&1
	sed -n "s/^$3 //p" "$4.out"
}
durable_piece 'phase_recover_lecturas' 'local copia fieles=0 mayoria' "${DURABLE_DIR}/recover.piece"
durable_piece 'phase_red_fierro' 'local ilegibles_perdida=0' "${DURABLE_DIR}/red.piece"
DURABLE_TEXT="$(cat "${DURABLE_DIR}/recover.piece")"
printf '%s\n' "${DURABLE_TEXT// -durable / }" > "${DURABLE_DIR}/recover-without.piece"
DURABLE_TEXT="$(cat "${DURABLE_DIR}/red.piece")"
printf '%s\n' "${DURABLE_TEXT// -durable / }" > "${DURABLE_DIR}/red-without.piece"
roja 17ja "3|3|0|yes" "$(durable_run "${DURABLE_DIR}/recover.piece" "${DURABLE_DIR}/recover" fieles "${DURABLE_DIR}/recover.sh")|$(awk '$0 == "durable=yes" {n++} END {print n + 0}' "${DURABLE_DIR}/recover/calls" 2>/dev/null)|$(durable_run "${DURABLE_DIR}/recover-without.piece" "${DURABLE_DIR}/recover-without" fieles "${DURABLE_DIR}/recover-without.sh")|$(range_ok "${DURABLE_DIR}/recover.piece" 'verify-log' 'done' && echo yes || echo no)" "P2.recover.faithful asks verify-log the DURABLE question: its loop, extracted from phase_recover_lecturas and run against a verify-log that answers as a replica cut right after an ack, with the entry on disk and its hard state not yet calling it committed, counts the three cold copies faithful, and each of its three calls carries -durable. With -durable taken out of the same loop it counts none, which is the committed reading calling a correct engine unfaithful. The fourth column is the extraction guard: the range holds the call and ends on the done of its loop"
roja 17jb "0|3|3|yes" "$(durable_run "${DURABLE_DIR}/red.piece" "${DURABLE_DIR}/red" perdidas "${DURABLE_DIR}/red.sh")|$(awk '$0 == "durable=yes" {n++} END {print n + 0}' "${DURABLE_DIR}/red/calls" 2>/dev/null)|$(durable_run "${DURABLE_DIR}/red-without.piece" "${DURABLE_DIR}/red-without" perdidas "${DURABLE_DIR}/red-without.sh")|$(range_ok "${DURABLE_DIR}/red.piece" 'verify-log' 'done' && echo yes || echo no)" "and P2.red.barrier asks the barrierless mutant the same question: its loop, extracted from phase_red_fierro and run against the same verify-log, counts no host as having lost the acked write, and each of its three calls carries -durable. With -durable taken out it counts a loss on all three, which would let the red arm pass over a barrier whose absence cost the mutant nothing. The fourth column is the extraction guard of that loop"

# The stub hosts go back to how they were, because row 18 reads their boot ids.
for n in 1 2 3; do
	printf 'aaaa-bbbb-cccc-000%s\n' "${n}" > "${BANCO}/casa/${n}/proc/sys/kernel/random/boot_id"
	rm -f -- "${BANCO}/estado/${n}.muerto"
done
rm -f -- "${BANCO}/casa/1/naylamp/testigo-corte.bin" "${BANCO}/casa/2/naylamp/testigo-corte.bin" "${BANCO}/casa/3/naylamp/testigo-corte.bin"
rm -rf -- "${OUT_LOCAL}"
OUT_LOCAL="${GUARDA_OUT7}"; MANIFEST="${GUARDA_MAN7}"; ES_FIERRO="${GUARDA_FIERRO7}"
VERDICTS="${GUARDA_V7}"; CHECK_FAILED="${GUARDA_CF7}"; EN_VUELO_MAX="${GUARDA_MAXV7}"

# ---- 18 to 21: the questions to a host, against the stub ----
fila 18 "aaaa-bbbb-cccc-0002" "$(boot_id_de 2)" "boot_id_de reads the boot id through the three-state channel"
: > "${BANCO}/estado/2.muerto"
roja 19 "2" "$( boot_id_de 2 >/dev/null 2>&1; echo $? )" "a host that does not answer returns 2, and NOT an empty string that passes for an answer"
rm -f -- "${BANCO}/estado/2.muerto"
fila 20 "yes" "$(ask_on 1 'true' && echo yes || echo no)" "ask_on answers YES on the live host"
fila 21 "176" "$(sysrq_de 1)" "sysrq_de fetches the value from the host"

# ---- 22 to 25: the canary ----
testigo_siembra 1 >/dev/null 2>&1
fila 22 "${TESTIGO_SEMILLA}" "$(testigo_tamano 1)" "seeded and synced: ${TESTIGO_SEMILLA} bytes, durable by construction"
testigo_arma 1 >/dev/null 2>&1
fila 23 "$(( TESTIGO_SEMILLA + TESTIGO_COLA ))" "$(testigo_tamano 1)" "armed: the unsynced tail sits on top"
# A cut that takes the tail with it, played by cutting the file to
# its first size.
head -c "${TESTIGO_SEMILLA}" /dev/zero > "${BANCO}/casa/1/${TESTIGO_REMOTO}"
fila 24 "${TESTIGO_SEMILLA}" "$(testigo_tamano 1)" "after a dry cut it goes back to the seed, which is the signal the gate reads"
roja 25 "$(( TESTIGO_SEMILLA + TESTIGO_COLA ))" "$(testigo_siembra 2 >/dev/null 2>&1; testigo_arma 2 >/dev/null 2>&1; testigo_tamano 2)" "a canary that comes back WHOLE means nothing was cut there, and that is the case that cannot be read as green"

# ---- 26 to 31: the decisions of p2.sh, called by their names ----
fila 26 "2" "$(mayoria_de 3)" "mayoria_de(3) in p2.sh gives 2, the same as cluster.Config.Quorum() in engine/cluster/config.go"
fila 27 "pasa" "$(faithful_suficiente 2 3 && echo pasa || echo cae)" "faithful_suficiente(2,3): two faithful cold copies PASS, the third may not have persisted"
roja 28 "cae" "$(faithful_suficiente 0 3 && echo pasa || echo cae)" "faithful_suficiente(0,3) FAILS, which is where the mutant without a barrier ends up"
roja 29 "cae" "$(faithful_suficiente 1 3 && echo pasa || echo cae)" "faithful_suficiente(1,3) FAILS too: the majority is not relaxed to the point of becoming decorative"

# ---- 30 and 31: ventana_dentro ----
fila 30 "dentro" "$(ventana_dentro 1.2 && echo dentro || echo fuera)" "ventana_dentro(1.2) with the bound at ${VENTANA_MAX} s"
roja 31 "fuera" "$(ventana_dentro 31.0 && echo dentro || echo fuera)" "ventana_dentro(31.0) falls OUTSIDE: with the root at commit=30 the journal could have flushed the tail"

# ---- 32 to 39: each decision with a mistake in it, beside the real one ----
echo
echo "-- mutants: each one rewinds a decision taken on 2026-09-07 --"

# 32: lineas_listening with `|| echo 0`
viejo_listening() { grep -c 'listening' "${FLEET}/node$1.log" 2>/dev/null || echo 0; }
roja 32 "2" "$(viejo_listening 1 | wc -l | tr -d ' ')" "MUTANT: with the || echo 0 the function returns TWO lines and the comparison blows up"

# 33 and 33b: entry_log_bytes without its check of what it reads.
#   33   the name exists and leads nowhere, which the -L of p2.sh catches
#   33b  the file is there and stat fails, so the arithmetic runs with an
#        empty operand
viejo_bytes() {
	local n="$1" t=0 f
	for f in "${FLEET}/node${n}/data"/raft-*.log; do
		[ -e "${f}" ] || continue
		t=$(( t + $(stat -f%z "${f}" 2>/dev/null || stat -c%s "${f}" 2>/dev/null) )) 2>/dev/null
	done
	printf '%d' "${t}"
}
roja 33 "0" "$(viejo_bytes 2 2>/dev/null)" "MUTANT: the old form returns 0 for the segment that does not resolve, that is, 'the log shrank'"

# A stat that always fails, with the file there and readable.
mkdir -p "${BANCO}/bin-stat"
printf '#!/bin/sh\nexit 1\n' > "${BANCO}/bin-stat/stat"
chmod +x "${BANCO}/bin-stat/stat"
mkdir -p "${FLEET}/node3/data"
head -c 77 /dev/zero > "${FLEET}/node3/data/raft-1.log"
salida_33b="$(PATH="${BANCO}/bin-stat:${PATH}" bash -c '
	set -euo pipefail
	t=0
	for f in "'"${FLEET}"'/node3/data"/raft-*.log; do
		[ -e "${f}" ] || continue
		t=$(( t + $(stat -f%z "${f}" 2>/dev/null || stat -c%s "${f}" 2>/dev/null) ))
	done
	printf "%d" "${t}"
	echo " y-el-guion-siguio-vivo"' 2>/dev/null)"
roja 33b "0 y-el-guion-siguio-vivo" "${salida_33b}" "MUTANT: with stat really failing, the arithmetic blows up on stderr, t keeps its value and the script GOES ON with rc 0; that is the fail-open that set -e does not catch"
# set +e, because p2.sh turns set -e on when it is sourced, and the function
# that returns 2 would end the subshell before its status is printed.
salida_33c="$(PATH="${BANCO}/bin-stat:${PATH}" bash -c 'source "'"${GATE_DIR}"'/p2.sh" >/dev/null 2>&1; set +e; FLEET="'"${FLEET}"'"; entry_log_bytes 3 >/dev/null 2>&1; echo $?' 2>/dev/null)"
fila 33c "2" "${salida_33c}" "and the current form, in the SAME setup, returns 2 instead of a short total"

# 34 and 35: corte_completo with a limit of two, and the one of p2.sh.
corte_completo_viejo() { [ "$1" -ge 2 ]; }
roja 34 "acepta" "$(corte_completo_viejo 2 3 && echo acepta || echo rechaza)" "MUTANT: with a threshold of TWO, two changed boot ids are enough and the survivor heals the others"
fila 35 "rechaza" "$(corte_completo 2 3 && echo acepta || echo rechaza)" "corte_completo(2,3) in p2.sh REJECTS: the decision taken on 2026-09-07 requires all three"
fila 36 "acepta" "$(corte_completo 3 3 && echo acepta || echo rechaza)" "and corte_completo(3,3) accepts, so that the row above cannot pass just because the answer is always negative"

# 37: faithful_suficiente asking for the three, and the one of p2.sh
faithful_viejo() { [ "$1" -eq "$2" ]; }
roja 37 "cae" "$(faithful_viejo 2 3 && echo pasa || echo cae)" "MUTANT: requiring all THREE turns healthy hardware red, because Raft acks on two"

# 38 and 39: which binary runs, by content
roja 38 "no-distingue" "$(identidad_confirmada deadbeef deadbeef && echo distingue || echo no-distingue)" "identidad_confirmada with the SAME sha does not tell them apart: a mutant deployed over the healthy name has the same path but not the same content"
fila 39 "distingue" "$(identidad_confirmada cafe1234 deadbeef && echo distingue || echo no-distingue)" "identidad_confirmada in p2.sh tells different contents apart"
roja 39b "no-distingue" "$(identidad_confirmada "" deadbeef && echo distingue || echo no-distingue)" "and an EMPTY reading does not count as different: a dead pid confirms nothing"

# 39c to 39g: testigo_veredicto and its five answers
fila 39c "seco"         "$(testigo_veredicto 4096 4096 65536)"  "testigo_veredicto: the seed alone is a DRY cut"
fila 39d "entero"       "$(testigo_veredicto 69632 4096 65536)" "the total is WHOLE, that is, nothing was cut there"
fila 39e "parcial"      "$(testigo_veredicto 30000 4096 65536)" "partial is still a cut"
roja 39f "bajo-semilla" "$(testigo_veredicto 100 4096 65536)"   "BELOW the synced seed it is not a dry cut: it is a broken barrier under the filesystem"
roja 39g "ilegible"     "$(testigo_veredicto "" 4096 65536)"    "and an empty reading is UNREADABLE, not zero"

# ---- 42 to 45: the status of the client ----
#
# On the hosts the client runs inside host 1, and its status comes back as the
# last line of the output. The whole line is compared. Anywhere else in the
# output, a text of the client could pass for it.
cliente_estado() {
	local salida="$1" ultima rc
	ultima="$(printf '%s' "${salida}" | tail -1)"
	rc=1
	case "${ultima}" in
		__RC__=0) rc=0 ;;
		__RC__=[0-9]*) rc=1 ;;
		*) rc=2 ;;
	esac
	printf '%s' "${rc}"
}
fila 42 "0" "$(cliente_estado "$(printf 'id=1 score=0.9\n__RC__=0\n')")" "the remote answers and exits 0"
roja 43 "1" "$(cliente_estado "$(printf 'error\n__RC__=3\n')")" "exits non-zero: not committed"
roja 44 "1" "$(cliente_estado "$(printf 'id=1 texto __RC__=0 pegado\n__RC__=3\n')")" "the OUTPUT carries __RC__=0 inside and the real status is 3: it cannot be falsified"
roja 45 "2" "$(cliente_estado "$(printf 'a medias\n')")" "the channel was cut and there is no status line: that is UNREADABLE, not a failure of the program"

# ---- 46: committed() ----
#
# It reads the text after the last line feed and opens nothing. With grep over a
# here-string, exit=0 at the end of any line would do, and the shell would need
# a new file: with none left to open, a write that was acknowledged would read
# as one that was not. The third answer runs with a limit of three open files.
roja 46 "yes|no|yes" "$(committed $'ok index=7\nexit=0' && echo yes || echo no)|$(committed $'exit=0\nexit=1' && echo yes || echo no)|$( (ulimit -n 3 && committed $'ok index=7\nexit=0') </dev/null 2>/dev/null && echo yes || echo no)" "committed() of p2.sh takes exit=0 from the text after the last newline, where client_op prints the status, and not from a line before it, and a shell that can open no new file and no pipe still reads the answer it already holds"

# ---- 40 and 41: the mutant has a path of its own ----
fila 40 "0" "$(printf '%s' "${MUT_REMOTO}" | grep -c '^naylamp/bin/naylampd$')" "the mutant does NOT go to naylamp/bin/naylampd, which is what record_binary_digests reads in gate/omnibus.sh"
fila 41 "1" "$(printf '%s' "${MUT_REMOTO}" | grep -c 'naylampd-mutante')" "it goes to its own name"

echo
echo "=============================================================================="
if [ "${OMITIDAS}" -ne 0 ]; then
	echo "${OMITIDAS} fila(s) no aplican en este entorno y no se cuentan como filas; el motivo va impreso arriba"
fi
echo "RESULTADO: ${FILAS} rows, ${ROJAS} of them red, ${FALLAS} failing"
# COMPLETO is set here, after the summary and before the check that some row
# ran. Otherwise that exit would make the trap say that the bench stopped before
# its summary.
COMPLETO=1
if [ "${FILAS}" -eq 0 ]; then
	echo "p2-iron-test: VACIO. Cero filas, asi que este banco no ha probado nada, y eso NO es un pase" >&2
	exit 1
fi
echo "WHAT THIS BENCH DOES NOT COVER, and it is written down: it powers on no VM,"
echo "fires no real sysrq-b and measures no real cut. It tests the PREDICATES of"
echo "the iron path and their mutants; the first iron run is the one that tests"
echo "them in anger, and that is a declared limit and not an oversight."
echo "=============================================================================="
[ "${FALLAS}" -eq 0 ] || exit 1
exit 0
