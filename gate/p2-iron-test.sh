#!/usr/bin/env bash
# p2-iron-test.sh: tests the functions of gate/p2.sh one by one, and above all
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
# The work folder is gate/out/banco-iron-p2. It is made again on every run and
# removed when every row passes.
set -uo pipefail

# The first line names the bench, which tells a saved run from a text that
# quotes its rows.
echo "BENCH: p2-iron-test"

. "$(dirname "$0")/environment.sh"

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
		echo "p2-iron-test: not removing ${ARTEFACTO_REAL}: it is not the path that this bench makes" >&2
	fi
	# Row 17p takes the write permission from a folder. It is given back first,
	# or nothing could remove it.
	[ -d "${BANCO}" ] && chmod -R u+w "${BANCO}" 2>/dev/null
	if [ "${COMPLETO}" -ne 1 ]; then
		echo "p2-iron-test: stopped before its total, so the rows above are not a result" >&2
		echo "p2-iron-test: its work folder stays in gate/out/banco-iron-p2" >&2
		exit 1
	fi
	if [ "${rc}" -eq 0 ] && [ "${FALLAS}" -eq 0 ]; then
		cd "${GATE_DIR}/out" && rm -rf banco-iron-p2
		echo "p2-iron-test: every row passes, and the work folder is removed"
	else
		echo "p2-iron-test: ${FALLAS} failing rows; the work folder stays in gate/out/banco-iron-p2" >&2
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
	echo "p2-iron-test ssh stub: this is not the real ssh, and it does not answer without NAYLAMP_RED_ARM=1" >&2
	exit 255
fi
destino=""
while [ $# -gt 0 ]; do
	case "$1" in
		-o|-i) shift 2 ;;
		-n) shift ;;
		*) destino="$1"; shift; break ;;
	esac
done
host="${destino#*@}"
case "${host}" in
	192.0.2.1) n=1 ;;
	192.0.2.2) n=2 ;;
	192.0.2.3) n=3 ;;
	*) echo "p2-iron-test ssh stub: unknown host ${host}" >&2; exit 255 ;;
esac
casa="${BANCO_CASA}/${n}"
[ -f "${BANCO_ESTADO}/${n}.muerto" ] && exit 255
cd "${casa}" || exit 255
# /proc is turned into a folder of the host, so that the functions run as they
# are written.
orden="$*"
orden="${orden//\/proc\//${casa}/proc/}"
bash -c "${orden}"
SSHFIN
chmod +x "${BANCO}/bin/ssh"

cat > "${BANCO}/bin/scp" <<'SCPFIN'
#!/usr/bin/env bash
if [ "${NAYLAMP_RED_ARM:-}" != 1 ]; then
	echo "p2-iron-test scp stub: this is not the real scp, and it does not copy without NAYLAMP_RED_ARM=1" >&2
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
echo "The part of gate/p2.sh that runs on the hosts, tested without hosts"
echo "date: $(date -u '+%Y-%m-%dT%H:%M:%SZ')"
echo "hosts: ${NAYLAMP_GATE_HOSTS}, three folders behind a stub of ssh"
echo "=============================================================================="
echo

# shellcheck source=p2.sh
source "${GATE_DIR}/p2.sh" >/dev/null 2>&1
# The trap is set now, with the functions of p2.sh already defined.
# ARTEFACTO_REAL is the folder of this run, taken before a row moves OUT_LOCAL.
ARTEFACTO_REAL="${OUT_LOCAL}"
trap barre_el_banco EXIT
echo "-- gate/p2.sh loaded for the hosts: ES_FIERRO=${ES_FIERRO}, output $(basename "${ARTEFACTO_REAL}") --"
echo

# ---- 1 to 5: the value of sysrq, which is not a plain mask ----
fila 1  "yes" "$(sysrq_permite_reinicio 176 && echo yes || echo no)" "sysrq=176, the value on naylamp-1, allows the reboot"
fila 2  "yes" "$(sysrq_permite_reinicio 1   && echo yes || echo no)" "sysrq=1 enables every function"
roja 3  "no" "$(sysrq_permite_reinicio 0   && echo yes || echo no)" "sysrq=0 does not allow it"
roja 4  "no" "$(sysrq_permite_reinicio 16  && echo yes || echo no)" "sysrq=16 is a mask without the bit of the reboot"
roja 5  "no" "$(sysrq_permite_reinicio 'cat: /proc/sys/kernel/sysrq: Permission denied' && echo yes || echo no)" "an answer that is not a number does not allow it"

# ---- 6 to 10: lineas_listening gives one line, always ----
FLEET="${BANCO}/flota"; mkdir -p "${FLEET}"
printf 'starting\nnothing here\n' > "${FLEET}/node1.log"
printf 'starting\nlistening on x\n' > "${FLEET}/node2.log"
# Counts the line feeds inside a value. `wc -l` would give 0 for a value of one
# line, because it has no line feed at its end.
saltos_en() { printf '%s' "$1" | tr -cd '\n' | wc -c | tr -d ' '; }
fila 6 "0" "$(saltos_en "$(lineas_listening 1)")" "a log without the line gives a value of one line"
fila 7 "0" "$(lineas_listening 1)" "and that value is 0"
fila 8 "1" "$(lineas_listening 2)" "a log with the line gives 1"
fila 9 "0" "$(lineas_listening 9)" "a log that does not exist gives 0"
fila 10 "1" "$( set +e; [ "$(lineas_listening 1)" -gt 0 ] >/dev/null 2>&1; echo $? )" "comparing the value gives 1, which is false, and not the 2 of a syntax error"

# ---- 11 and 12: entry_log_bytes says when a segment cannot be read ----
mkdir -p "${FLEET}/node1/data"
head -c 100 /dev/zero > "${FLEET}/node1/data/raft-1.log"
head -c 50  /dev/zero > "${FLEET}/node1/data/raft-2.log"
fila 11 "150" "$(entry_log_bytes 1)" "adds up the segments it can read"
# The segment that cannot be read is a link to itself. With mode 000 stat would
# still give the size, because it does not read the content.
mkdir -p "${FLEET}/node2/data"
ln -sf "raft-1.log" "${FLEET}/node2/data/raft-1.log"
roja 12 "2" "$( entry_log_bytes 2 >/dev/null 2>&1; echo $? )" "a segment that stat cannot read returns 2, and not a total that is too low"

# ---- 13 and 14: the name of the output of a run on the hosts ----
fila 13 "p2" "$(basename "${OUT_LOCAL}" | cut -d- -f1)" "on the hosts the output is p2-<run id>, which make clean does not remove: without a seal it refuses, and with one it leaves it"
fila 14 "1" "$(printf '%s' "$(basename "${OUT_LOCAL}")" | grep -c '^p2-[0-9]')" "and not p2-local-, which make clean removes"

# ---- 15 to 17: the marker RUNNING, with that name ----
mkdir -p "${OUT_LOCAL}"
escribe_running
fila 15 "1" "$(grep -c "^run: $(basename "${OUT_LOCAL}")\$" "${OUT_LOCAL}/RUNNING")" "the marker holds that name"
retira_running
fila 16 "0" "$( [ -f "${OUT_LOCAL}/RUNNING" ] && echo 1 || echo 0 )" "and it is removed by that name"
escribe_running
GUARDA_OUT="${OUT_LOCAL}"
OUT_LOCAL="${GATE_DIR}/out/p2-un-tercer-nombre"
roja 17 "1" "$(retira_running 2>&1 | grep -c 'NOT removed')" "with another name it is not removed, and a message says so"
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
roja 17a "no|no" "$([ -e "${OUT_LOCAL}/SEALED" ] && echo yes || echo no)|$(esta_en_el_barrido)" "with only the marker inside, the output is not sealed and the search does not name it"

printf 'what this run wrote\n' > "${OUT_LOCAL}/hygiene.log"
roja 17b "no|yes" "$([ -e "${OUT_LOCAL}/SEALED" ] && echo yes || echo no)|$(esta_en_el_barrido)" "with content and no seal, the search names it"

seal_artifact
ESPERADA_ANTES="$(grep -m1 '^expected:' "${OUT_LOCAL}/SEALED")"
fila 17c "yes|no" "$([ -e "${OUT_LOCAL}/SEALED" ] && echo yes || echo no)|$(esta_en_el_barrido)" "with a seal, the search no longer names it"

roja 17d "0|1|2" "$(grep -c '^closed:' "${OUT_LOCAL}/SEALED")|$(palabras_de verdicts)|$(palabras_de expected)" "the seal of a run that has not ended has no closed line, and fewer verdicts than it expects"

# The run ends: hygiene gives the verdict that was missing and the trap
# finishes the seal.
record_verdict P2.hygiene pass
completa_el_sello
fila 17e "1|2|2" "$(grep -c '^closed:' "${OUT_LOCAL}/SEALED")|$(palabras_de verdicts)|$(palabras_de expected)" "once finished it has one closed line and all the verdicts it expects"
fila 17f "${ESPERADA_ANTES}" "$(grep -m1 '^expected:' "${OUT_LOCAL}/SEALED")" "finishing the seal leaves its expected line as it was"

completa_el_sello
fila 17g "1|1" "$(grep -c '^closed:' "${OUT_LOCAL}/SEALED")|$(grep -c '^verdicts:' "${OUT_LOCAL}/SEALED")" "finishing it twice leaves one closed line and one verdicts line"
fila 17h "0" "$(ls -1 "${OUT_LOCAL}" | grep -c '^SEALED\.a-medias$')" "and nothing is left beside the seal"

# 17i looks at both cases. A seal that this run did not write is reported and
# left alone, and the second call of the same run says nothing.
roja 17i "0|1|1" "$(seal_artifact 2>&1 | grep -c 'did not write it')|$( SELLO_ESCRITO_AQUI=0; seal_artifact 2>&1 | grep -c 'did not write it')|$(grep -c '^closed:' "${OUT_LOCAL}/SEALED")" "the second call of the same run says nothing, and a seal that this run did not write is reported and left alone"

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
	no_aplica 17u "mode 500 does not stop a write here, as happens for root"
else
	SALIDA_17U="$(seal_artifact 2>&1)"
	chmod 700 "${OUT_LOCAL}"
	roja 17u "no|0|1" "$([ -e "${OUT_LOCAL}/SEALED" ] && echo yes || echo no)|${SELLO_ESCRITO_AQUI}|$(printf '%s' "${SALIDA_17U}" | grep -c 'could not be written')" "a seal that could not be written is not announced, and a message says so"
fi
rm -rf -- "${OUT_LOCAL}"
RUN_ID="${GUARDA_RUNID2}"
OUT_LOCAL="${GUARDA_OUT}"
SELLO_ESCRITO_AQUI=1

GUARDA_OUT="${OUT_LOCAL}"
OUT_LOCAL="${BANCO}/p2-un-cuarto-nombre"
mkdir -p "${OUT_LOCAL}"
printf 'expected:    P2.build\nverdicts:    P2.build=pass\n' > "${OUT_LOCAL}/SEALED"
roja 17j "1|0" "$(completa_el_sello 2>&1 | grep -c 'is not p2-')|$(grep -c '^closed:' "${OUT_LOCAL}/SEALED")" "a folder that is not p2-<run id> is refused with a message, and its seal is left alone"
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
fila 17k "sealed|green" "$([ -e "${OUT_LOCAL}/SEALED" ] && echo sealed || echo not-sealed)|$([ "${CHECK_FAILED}" -eq 0 ] && echo green || echo red)" "veredicto_del_sello seals before it searches, so a run does not fail over its own output"

# A run that cannot seal itself. RUN_STARTED at 0 makes seal_artifact
# return at once.
rm -f -- "${OUT_LOCAL}/SEALED"
SELLO_ESCRITO_AQUI=0
CHECK_FAILED=0
RUN_STARTED=0
veredicto_del_sello
roja 17l "not-sealed|red" "$([ -e "${OUT_LOCAL}/SEALED" ] && echo sealed || echo not-sealed)|$([ "${CHECK_FAILED}" -eq 0 ] && echo green || echo red)" "a run that could not seal itself fails"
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
roja 17m "0|1|red" "$(grep -c 'this run wrote an artifact' "${BANCO}/17m.err")|$(grep -c 'p2-20200101T000000Z-1' "${BANCO}/17m.err")|$([ "${CHECK_FAILED}" -eq 0 ] && echo green || echo red)" "this run is sealed and another output is not: the check fails and names the other one"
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
roja 17s "1|0|red" "$(grep -c 'this run wrote an artifact' "${BANCO}/17s.err")|$(grep -c 'with no SEALED file' "${BANCO}/17s.err")|$([ "${CHECK_FAILED}" -eq 0 ] && echo green || echo red)" "the search finds nothing and this run has no seal: the check fails with the message about this run"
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
# loop copies that line. gate/seal-test.sh tests it on the function of p1.sh.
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
roja 17n "${ANTES_17N}|0|1" "$(huella_del_sello)|$(restos_al_lado)|$(printf '%s' "${SALIDA_17N}" | grep -c 'did not match the seal it came from')" "a rewrite that loses a line is not published: the seal stays as it was, and a message says so"

# 17o: with no line `verdicts:` there is nothing to finish.
ANTES_17O="$(siembra_sello 0 sin-verdicts)"
SALIDA_17O="$(completa_el_sello 2>&1)"
roja 17o "${ANTES_17O}|0|1" "$(huella_del_sello)|$(restos_al_lado)|$(printf '%s' "${SALIDA_17O}" | grep -c 'has no verdicts line')" "a seal with no verdicts line stays as it was, and a message says so"

# 17p: with no permission to write beside the seal, only a message can say so.
# The row first looks whether mode 500 really stops writing. It does not for
# root, and then the row does not apply.
ANTES_17P="$(siembra_sello 0)"
chmod 500 "${OUT_LOCAL}"
if ( : > "${OUT_LOCAL}/.sonda-17p" ) 2>/dev/null; then
	rm -f -- "${OUT_LOCAL}/.sonda-17p"
	chmod 700 "${OUT_LOCAL}"
	no_aplica 17p "mode 500 does not stop a write here, as happens for root"
else
	SALIDA_17P="$(completa_el_sello 2>&1)"
	chmod 700 "${OUT_LOCAL}"
	roja 17p "${ANTES_17P}|0|1" "$(huella_del_sello)|$(restos_al_lado)|$(printf '%s' "${SALIDA_17P}" | grep -c 'nothing could be written beside it')" "with no permission to write beside the seal, it stays as it was, and a message says so"
fi

# 17t: a last line without a line feed is kept. `read` returns false on it, and
# without the second half of the condition of the loop it would be lost.
rm -rf -- "${OUT_LOCAL}"; mkdir -p "${OUT_LOCAL}"
printf 'Phase 2 iron gate artifact, sealed by gate/p2.sh.\nexpected:    P2.build P2.hygiene\nverdicts:    P2.build=pass\nthe last line, and it ends WITHOUT a newline' > "${OUT_LOCAL}/SEALED"
completa_el_sello >/dev/null 2>&1
roja 17t "1|1" "$(grep -c 'the last line, and it ends WITHOUT a newline' "${OUT_LOCAL}/SEALED")|$(grep -c '^closed:' "${OUT_LOCAL}/SEALED")" "a last line without a line feed is kept"

# 17q: completa_el_sello does not finish a seal that this run did not write.
ANTES_17Q="$(siembra_sello 0)"
SELLO_ESCRITO_AQUI=0
completa_el_sello
roja 17q "${ANTES_17Q}|0" "$(huella_del_sello)|$(restos_al_lado)" "a seal that this run did not write is not finished"
SELLO_ESCRITO_AQUI=1

rm -rf -- "${BANCO}/sellos"
OUT_DIR="${GUARDA_OUTDIR}"; RUN_ID="${GUARDA_RUNID}"; OUT_LOCAL="${GUARDA_OUT}"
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
fila 17v "1|6|no|yes" "${RETIRADOS}|$(cuenta_ensayos)|$([ -d "${OUT_DIR}/p2-local-20260901T000000Z-100" ] && echo yes || echo no)|$([ -d "${OUT_LOCAL}" ] && echo yes || echo no)" "of seven rehearsals the oldest goes and the current one stays"

# 17w: with few of them nothing is removed.
ULTIMO="$(siembra_ensayos 3)"
OUT_LOCAL="${OUT_DIR}/${ULTIMO}"
RETIRADOS="$(barre_ensayos_viejos)"
fila 17w "0|3" "${RETIRADOS}|$(cuenta_ensayos)" "of three, none goes"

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
roja 17x "yes|yes" "$([ -d "${OUT_DIR}/p2-20260901T000000Z-999" ] && echo yes || echo no)|$([ -d "${OUT_DIR}/p2-20260902T000000Z-998" ] && echo yes || echo no)" "the output of a run on the hosts stays, with a seal or without it"

# 17y: the folder of nodes goes when its output is gone, and not before.
ULTIMO="$(siembra_ensayos 3)"
OUT_LOCAL="${OUT_DIR}/${ULTIMO}"
mkdir -p "${OUT_DIR}/p2-local-fleet-20260901T000000Z-100" "${OUT_DIR}/p2-local-fleet-20260999T000000Z-777"
printf 'x\n' > "${OUT_DIR}/p2-local-fleet-20260901T000000Z-100/node1.log"
printf 'x\n' > "${OUT_DIR}/p2-local-fleet-20260999T000000Z-777/node1.log"
barre_ensayos_viejos >/dev/null
roja 17y "yes|no" "$([ -d "${OUT_DIR}/p2-local-fleet-20260901T000000Z-100" ] && echo yes || echo no)|$([ -d "${OUT_DIR}/p2-local-fleet-20260999T000000Z-777" ] && echo yes || echo no)" "a folder of nodes goes when its output is gone, and not before"

# 17z: on the hosts nothing is removed.
ULTIMO="$(siembra_ensayos 7)"
OUT_LOCAL="${OUT_DIR}/${ULTIMO}"
ES_FIERRO=1
RETIRADOS="$(barre_ensayos_viejos)"
ES_FIERRO=0
roja 17z "0|7" "${RETIRADOS}|$(cuenta_ensayos)" "on the hosts nothing is removed"

# 17za: one that could not be removed is not counted.
RETIRADOS="$(rm() { return 1; }; barre_ensayos_viejos)"
roja 17za "0|7" "${RETIRADOS}|$(cuenta_ensayos)" "an output that could not be removed is not counted"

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

roja 17aa "yes|1" "$([ -d "${OUT_DIR}/p2-local-20260101T000000Z-111" ] && echo yes || echo no)|$(printf '%s' "${SALIDA_MARCADOR}" | grep -c 'its run is still alive')" "the output of a run that is alive stays, and a message says so"
fila 17ab "no|1" "$([ -d "${OUT_DIR}/p2-local-20260101T000000Z-222" ] && echo yes || echo no)|$(printf '%s' "${SALIDA_MARCADOR}" | grep -c 'an unfinished run')" "the one of a run that died goes, and a message says so"
roja 17ac "yes|1" "$([ -d "${OUT_DIR}/p2-local-20260101T000000Z-333" ] && echo yes || echo no)|$(printf '%s' "${SALIDA_MARCADOR}" | grep -c 'cannot be read')" "a marker with a pid that cannot be read keeps the output, and a message says so"
fila 17ad "no" "$([ -d "${OUT_DIR}/p2-local-20260101T000000Z-444" ] && echo yes || echo no)" "an output with no marker goes as usual"

# ---- 17ae and 17af: the trees of the mutants of older runs ----
#
# One tree for each case: its run is alive, its run is gone, its mark has no
# pid, and it has no mark. Only the second goes.
arboles() {
	local caso
	rm -rf -- "${BANCO}/arboles"
	for caso in vivo:"${PID_VIVO}" muerto:999999 sin-pid:x sin-marca:; do
		mkdir -p "${BANCO}/arboles/naylamp-p2-mut-${caso%%:*}"
		[ -z "${caso#*:}" ] || printf 'pid: %s\n' "${caso#*:}" > "${BANCO}/arboles/naylamp-p2-mut-${caso%%:*}/.naylamp-p2-mut"
	done
}
quedan_arboles() { ( cd "${BANCO}/arboles" && ls -d naylamp-p2-mut-* ) | sed 's/^naylamp-p2-mut-//' | tr '\n' ' '; }
arboles
( TMPDIR="${BANCO}/arboles"; barre_mutantes_huerfanos ) > "${BANCO}/arboles.txt" 2>&1
roja 17ae "sin-marca sin-pid vivo |1" "$(quedan_arboles)|$(grep -c 'swept 1 orphaned' "${BANCO}/arboles.txt")" "only the tree of a run that is gone is removed"
# With set -e, as in the script. After `||`, or in a condition, it would have no
# effect inside the function.
arboles
set +e
( set -e; TMPDIR="${BANCO}/arboles"; rm() { return 1; }; barre_mutantes_huerfanos; echo "went on" ) > "${BANCO}/arboles.txt" 2>&1
set -e
roja 17af "1|0" "$(grep -c 'went on' "${BANCO}/arboles.txt")|$(grep -c 'swept' "${BANCO}/arboles.txt")" "one that cannot be removed does not end the run, and is not counted"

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
fila 17b0 "yes|no" "$([[ ${BANNER_DESPACHADO_FIERRO} == *'THIS IS GATE EVIDENCE'* ]] && echo yes || echo no)|$([[ ${BANNER_DESPACHADO_FIERRO} == *'NOT gate evidence'* ]] && echo yes || echo no)" "with ES_FIERRO=1, banner prints the text for the hosts"
roja 17b1 "yes|no" "$([[ ${BANNER_DESPACHADO_ENSAYO} == *'NOT gate evidence'* ]] && echo yes || echo no)|$([[ ${BANNER_DESPACHADO_ENSAYO} == *'THIS IS GATE EVIDENCE'* ]] && echo yes || echo no)" "and with ES_FIERRO=0, the one for the rehearsal"

BANNER_FIERRO="$(banner_fierro 2>/dev/null)"
BANNER_ENSAYO="$(banner_ensayo 2>/dev/null)"
fila 17ba "0|0|0|1" "$(printf '%s' "${BANNER_FIERRO}" | grep -c 'NOT gate evidence')|$(printf '%s' "${BANNER_FIERRO}" | grep -c '127\.0\.0\.1')|$(printf '%s' "${BANNER_FIERRO}" | grep -c 'kill -9')|$(printf '%s' "${BANNER_FIERRO}" | grep -c 'THIS IS GATE EVIDENCE')" "the text for the hosts says that the run is evidence, and names neither loopback nor kill -9"
roja 17bb "1|1|1|0" "$(printf '%s' "${BANNER_ENSAYO}" | grep -c 'NOT gate evidence')|$(printf '%s' "${BANNER_ENSAYO}" | grep -c '127\.0\.0\.1')|$(printf '%s' "${BANNER_ENSAYO}" | grep -c 'kill -9')|$(printf '%s' "${BANNER_ENSAYO}" | grep -c 'THIS IS GATE EVIDENCE')" "the one for the rehearsal says that it is not, and names both"
# Whether the text is there, and not how many times.
fila 17bc "yes|yes" "$([[ ${BANNER_FIERRO} == *'sysrq-trigger'* ]] && echo yes || echo no)|$([[ ${BANNER_FIERRO} == *'caching: ReadWrite'* ]] && echo yes || echo no)" "the text for the hosts names sysrq-trigger and the cache of the disks"

# The verdicts that only a run on the hosts gives are the ones of its list that
# the list of the rehearsal does not have. The text of the rehearsal has to name
# each of them, and its phases have to report it as not run.
LISTAS="$(sed -n 's/^[[:space:]]*EXPECTED="\(P2[.]build P2[.]pre[.]fleet .* P2[.]hygiene\)"$/\1/p' "${GATE_DIR}/p2.sh")"
LISTA_HOSTS="$(printf '%s\n' "${LISTAS}" | sed -n 1p)"
LISTA_ENSAYO="$(printf '%s\n' "${LISTAS}" | sed -n 2p)"
FASES_ENSAYO="$(declare -f phase_pre phase_cut phase_red_local)"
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
fila 17bd "1|0" "$(printf '%s' "${CIERRE_FIERRO}" | grep -c 'all IRON checks passed')|$(printf '%s' "${CIERRE_FIERRO}" | grep -c 'rehearsal')" "the last line of a run on the hosts does not say rehearsal"
roja 17be "1" "$(printf '%s' "${CIERRE_ENSAYO}" | grep -c 'all rehearsal checks passed')" "and the one of the rehearsal does"
ES_FIERRO="${GUARDA_FIERRO}"; EXPECTED="${GUARDA_EXPECTED}"; VERDICTS="${GUARDA_VERDICTS}"
COMPLETED="${GUARDA_COMPLETED}"; RUN_STARTED="${GUARDA_STARTED}"

# ---- the canary syncs its file and its folder, and not the whole machine ----
#
# A plain `sync` would write the Raft log too, and the check would pass with or
# without the fsync of the engine.
CUERPO_TESTIGO="$(awk '/^testigo_siembra\(\) \{/,/^\}$/' "${GATE_DIR}/p2.sh")"
roja 17bh "no|yes|yes" "$([[ ${CUERPO_TESTIGO}$'\n' == *'&& sync'$'\n'* || ${CUERPO_TESTIGO}$'\n' == *'; sync'$'\n'* ]] && echo yes || echo no)|$([[ ${CUERPO_TESTIGO} == *'os'[!$'\n']'fsync(f)'* ]] && echo yes || echo no)|$([[ ${CUERPO_TESTIGO} == *'os'[!$'\n']'fsync(h)'* ]] && echo yes || echo no)" "the canary syncs its file and its folder, and not the whole machine"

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
fila 17ca "6|0" "$(grep -c ' confirmed$' "${MANIFEST}")|$(grep -c ' uncertain$' "${MANIFEST}")" "while the node answers, each acknowledged write leaves one confirmed line and no uncertain one"
fila 17cb "6|0" "$(grep -c '^ack ' "${OUT_LOCAL}/en-vuelo.txt")|$(grep -c '^sin-ack ' "${OUT_LOCAL}/en-vuelo.txt")" "and a line with its time in en-vuelo.txt"
fila 17cc "1|1" "$(grep -c 'last ack:' "${OUT_LOCAL}/en-vuelo-frontera.txt")|$(grep -c '^acks:' "${OUT_LOCAL}/en-vuelo-frontera.txt")" "the last acknowledgement and how many there were stay in the output of the run"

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
roja 17cd "2|3" "$(grep -c ' confirmed$' "${MANIFEST}")|$(grep -c ' uncertain$' "${MANIFEST}")" "when the node stops answering, what was acknowledged is confirmed and what was only sent is uncertain"
roja 17ce "3" "$(grep -c '^sin-ack ' "${OUT_LOCAL}/en-vuelo.txt")" "and the writer stops after three failures in a row"
roja 17cf "0" "$(sort "${MANIFEST}" | awk '{print $2}' | uniq -d | grep -c .)" "no id has both lines"

EN_VUELO_MAX="${GUARDA_VUELO_MAX}"
printf 'healthy binary, the same on all three\n' > "${BANCO}/casa/1/naylamp/bin/naylampd"
rm -f -- "${BANCO}/estado/1.acepta" "${BANCO}/estado/1.cuenta"
rm -rf -- "${BANCO}/vuelo"
OUT_DIR="${GUARDA_OUTDIR}"; OUT_LOCAL="${GUARDA_OUT}"; ES_FIERRO="${GUARDA_FIERRO}"; MANIFEST="${GUARDA_MANIFEST}"

# ---- 17ea to 17ef: what reads the manifest ----
#
# These give the manifest to the code that makes live-ids.txt, taken from p2.sh
# by its text. An uncertain id must not be asked for after the cut.
LIVEIDS="${BANCO}/live-ids.py"
awk '/^\t\/usr\/bin\/python3 - "\$\{MANIFEST\}" > "\$\{OUT_LOCAL\}\/live-ids.txt" <<.PY.$/{f=1;next} f&&/^PY$/{exit} f{print}' "${GATE_DIR}/p2.sh" > "${LIVEIDS}"
fila 17ea "yes" "$([ -s "${LIVEIDS}" ] && echo yes || echo no)" "the code that makes live-ids.txt is found in p2.sh"

MAN_PRUEBA="${BANCO}/manifiesto-de-prueba.txt"
printf 'put 1 1,0,0,0,0,0,0,0 confirmed\nput 100 0,0,1,0,0,1,1,0 uncertain\nput 2 0,1,0,0,0,0,0,0\nput 3 1,1,0,0,0,0,0,0\nput 4 0,0,1,0,0,0,0,0 uncertain\nput 4 0,0,1,0,0,0,0,0\ndel 1\ndel 3 uncertain\n' > "${MAN_PRUEBA}"
VIVOS="$(/usr/bin/python3 "${LIVEIDS}" "${MAN_PRUEBA}" | tr '\n' ' ')"
roja 17eb "2 4 " "${VIVOS}" "the list has the ids with a confirmed write, and not the ones with a delete, confirmed or uncertain"

# The range of ids of the writer, compared with vec_for
roja 17ec "0 0" "$(comprueba_rango_en_vuelo)" "no id of the writer has a vector of the workload, or the zero vector"
GUARDA_DESDE="${ID_EN_VUELO_DESDE}"; GUARDA_MAXV="${EN_VUELO_MAX}"
ID_EN_VUELO_DESDE=500; EN_VUELO_MAX=200
roja 17ed "30 1" "$(comprueba_rango_en_vuelo)" "with the range that begins at 500 the check counts thirty repeated vectors and one zero vector"
ID_EN_VUELO_DESDE="${GUARDA_DESDE}"; EN_VUELO_MAX="${GUARDA_MAXV}"

# What was sent and not acknowledged is added, even if the writer died
GUARDA_OUT2="${OUT_LOCAL}"; GUARDA_MAN2="${MANIFEST}"
OUT_LOCAL="${BANCO}/pliegue"; rm -rf -- "${OUT_LOCAL}"; mkdir -p "${OUT_LOCAL}"
MANIFEST="${OUT_LOCAL}/manifest.txt"
printf 'put 100 %s confirmed\n' "$(vec_for 100)" > "${MANIFEST}"
printf '100 %s\n101 %s\n102 %s\n' "$(vec_for 100)" "$(vec_for 101)" "$(vec_for 102)" > "${OUT_LOCAL}/en-vuelo-enviados.txt"
pliega_en_vuelo_sin_ack
fila 17ee "1|2" "$(grep -c ' confirmed$' "${MANIFEST}")|$(grep -c ' uncertain$' "${MANIFEST}")" "an id that was sent and has no line becomes uncertain"
pliega_en_vuelo_sin_ack
roja 17ef "1|2" "$(grep -c ' confirmed$' "${MANIFEST}")|$(grep -c ' uncertain$' "${MANIFEST}")" "and doing it twice adds nothing"
OUT_LOCAL="${GUARDA_OUT2}"; MANIFEST="${GUARDA_MAN2}"
rm -rf -- "${BANCO}/pliegue"

# P2.cut.envuelo is among the verdicts a run on the hosts expects
roja 17eh "yes|yes" "$(grep -q 'P2.cut.envuelo' "${GATE_DIR}/p2.sh" && echo yes || echo no)|$([ "$(grep -c '^[[:space:]]*EXPECTED=.*P2\.pre\.sysrq.*P2\.cut\.envuelo' "${GATE_DIR}/p2.sh")" -ge 1 ] && echo yes || echo no)" "P2.cut.envuelo is among the verdicts that a run on the hosts expects"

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
roja 17fa "1|0" "$(printf '%s' "${SALIDA_17FA}" | grep -c 'refusing to write in flight')|$(grep -c . "${MANIFEST}")" "with a range that repeats vectors, the writer refuses and writes nothing"

# 17fb: with the good range it writes
ID_EN_VUELO_DESDE="${GUARDA_DESDE3}"; EN_VUELO_MAX=4
: > "${MANIFEST}"
escritor_en_vuelo >/dev/null 2>&1
fila 17fb "4" "$(grep -c ' confirmed$' "${MANIFEST}")" "and with the right range it writes"

# 17fc to 17fe: the verdict. It needs a write that was acknowledged and a later
# one that got no answer, which shows that the writer was at work when the power
# went.
T_CORTE="$(ahora)"
CHECK_FAILED=0; VERDICTS=" "
veredicto_en_vuelo
roja 17fc "none" "$(verdict_of P2.cut.envuelo)" "with acknowledged writes and none without an answer, the writer had ended, and P2.cut.envuelo has no verdict"
printf 'sin-ack 104 2026-09-09T00:00:09Z\n' >> "${OUT_LOCAL}/en-vuelo.txt"
CHECK_FAILED=0; VERDICTS=" "
veredicto_en_vuelo
fila 17fe "pass" "$(verdict_of P2.cut.envuelo)" "with a later one that got no answer, it passes"
printf '' > "${OUT_LOCAL}/en-vuelo.txt"
VERDICTS=" "; CHECK_FAILED=0
veredicto_en_vuelo
roja 17fd "none" "$(verdict_of P2.cut.envuelo)" "and with none it has no verdict, which is not a failure"

EN_VUELO_MAX="${GUARDA_MAX3}"; ID_EN_VUELO_DESDE="${GUARDA_DESDE3}"
printf 'healthy binary, the same on all three\n' > "${BANCO}/casa/1/naylamp/bin/naylampd"
rm -f -- "${BANCO}/estado/1.acepta"; rm -rf -- "${BANCO}/circuito"
OUT_LOCAL="${GUARDA_OUT3}"; MANIFEST="${GUARDA_MAN3}"; ES_FIERRO="${GUARDA_FIERRO3}"
CHECK_FAILED=0

# ---- 17gb: veredicto_en_vuelo and the failures from before ----
#
# It opens a check of its own, and begin_check clears the flag of failures. So it
# is called after `end_check P2.cut.fired`, and a failure that was recorded
# there has to stay.
GUARDA_CF="${CHECK_FAILED}"; GUARDA_V="${VERDICTS}"; GUARDA_OUT4="${OUT_LOCAL}"
OUT_LOCAL="${BANCO}/veredicto"; rm -rf -- "${OUT_LOCAL}"; mkdir -p "${OUT_LOCAL}"
printf 'ack 100 2026-09-09T00:00:00Z 1788912000.000\nsin-ack 101 2026-09-09T00:00:01Z\n' > "${OUT_LOCAL}/en-vuelo.txt"
# What is looked at is the verdict of P2.cut.fired and not the flag, which by
# then belongs to the second check.
VERDICTS=" "; begin_check
fail "P2.cut.fired: a fake FAIL, to see whether it survives" >/dev/null 2>&1
end_check P2.cut.fired
veredicto_en_vuelo >/dev/null 2>&1
roja 17gb "fail|pass" "$(verdict_of P2.cut.fired)|$(verdict_of P2.cut.envuelo)" "a failure of P2.cut.fired is still there after veredicto_en_vuelo"
# A check that was given as not run stays that way, with one word in the seal.
VERDICTS=" "; begin_check
not_run P2.cut.bytes "for this row" >/dev/null 2>&1
end_check P2.cut.bytes
roja 17gc " P2.cut.bytes=none " "${VERDICTS}" "ending a check that was given as not run adds no second word for it"
OUT_LOCAL="${GUARDA_OUT4}"; CHECK_FAILED="${GUARDA_CF}"; VERDICTS="${GUARDA_V}"; T_CORTE=""

# ---- 17ha to 17hc: al_salir, whole ----
#
# Several functions are called only from the exit trap, so the row runs all of
# it, in a subshell because it ends with exit. It looks at what is left: the
# seal with its line `closed:`, no marker, and no writer that could still add to
# the output after the seal.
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
fila 17ha "yes|1|no|no" "$([ -e "${OUT_LOCAL}/SEALED" ] && echo yes || echo no)|$(grep -c '^closed:' "${OUT_LOCAL}/SEALED" 2>/dev/null || echo 0)|$([ -e "${OUT_LOCAL}/RUNNING" ] && echo yes || echo no)|${VIVE_TRAS_LA_TRAMPA}" "after the exit trap the output has a seal with its closed line, and the marker and the writer are gone"
roja 17hb "0" "$(ls -1 "${OUT_LOCAL}" 2>/dev/null | grep -c '^SEALED\.a-medias$')" "and nothing is left beside the seal"
# 17hc: a signal that comes while al_salir works. The stand-in of its first step
# sends it.
rm -rf -- "${OUT_LOCAL}"; mkdir -p "${OUT_LOCAL}"
printf 'something the run wrote\n' > "${OUT_LOCAL}/hygiene.log"
PID_EN_VUELO=""
escribe_running
set +e
(
	trap al_salir EXIT
	trap 'exit 143' TERM
	limpia_flota() { sh -c 'kill -TERM "${PPID}"'; }
	exit 0
) > /dev/null 2>&1
set -e
roja 17hc "1|no" "$(cat "${OUT_LOCAL}/SEALED" 2>/dev/null | grep -c '^closed:' || true)|$([ -e "${OUT_LOCAL}/RUNNING" ] && echo yes || echo no)" "a signal that comes meanwhile does not cut it: the seal is there and closed, and the marker is gone"
rm -rf -- "${OUT_DIR}"
OUT_DIR="${GUARDA_OD5}"; RUN_ID="${GUARDA_RID5}"; OUT_LOCAL="${GUARDA_OUT5}"
MANIFEST="${GUARDA_MAN5}"; ES_FIERRO="${GUARDA_FIERRO5}"; RUN_STARTED="${GUARDA_RUN5}"
EMITIDO="${GUARDA_EMIT5}"; VERDICTS="${GUARDA_V5}"; EXPECTED="${GUARDA_EXP5}"
SELLO_ESCRITO_AQUI=1; CHECK_FAILED=0

# ---- 17ja and 17jb: what verify-log is asked ----
#
# A stand-in answers as verify-log does for a replica that was cut just after an
# acknowledgement: the entry is on its disk, and its hard state does not call it
# committed yet. Only -durable finds it. verifica has to give that flag, the
# manifest and the copy, and to return the status.
GUARDA_BIN="${BIN}"; GUARDA_MAN8="${MANIFEST}"
MANIFEST="${BANCO}/manifiesto-17j.txt"
printf '%s\n' '#!/bin/sh' 'printf "%s " "$@"' 'echo' 'case " $* " in *" -durable "*) exit 0 ;; esac' 'exit 1' > "${BANCO}/verify-log-falso"
chmod +x "${BANCO}/verify-log-falso"
BIN="${BANCO}/verify-log-falso"
rc=0; verifica 2 "${BANCO}/copia-17j" "${BANCO}/17j.txt" || rc=$?
fila 17ja "0|yes" "${rc}|$([[ "$(cat "${BANCO}/17j.txt")" == "verify-log -id 2 "*" -dir ${BANCO}/copia-17j -manifest ${MANIFEST} "* ]] && echo yes || echo no)" "verifica asks for what the copy has on disk, and names the copy and the manifest"
printf '%s\n' '#!/bin/sh' 'exit 1' > "${BANCO}/verify-log-falso"
rc=0; verifica 2 "${BANCO}/copia-17j" "${BANCO}/17j.txt" || rc=$?
roja 17jb "1" "${rc}" "and it returns what verify-log answers"
BIN="${GUARDA_BIN}"; MANIFEST="${GUARDA_MAN8}"

# ---- 18 to 21: the questions to a host, against the stub ----
fila 18 "aaaa-bbbb-cccc-0002" "$(boot_id_de 2)" "boot_id_de reads the boot id"
: > "${BANCO}/estado/2.muerto"
roja 19 "2" "$( boot_id_de 2 >/dev/null 2>&1; echo $? )" "a host that does not answer returns 2, and not an empty answer"
rm -f -- "${BANCO}/estado/2.muerto"
fila 20 "yes" "$(ask_on 1 'true' && echo yes || echo no)" "ask_on says yes on a host that answers"
fila 21 "176" "$(sysrq_de 1)" "sysrq_de reads the value from the host"

# ---- 22 to 25: the canary ----
testigo_siembra 1 >/dev/null 2>&1
fila 22 "${TESTIGO_SEMILLA}" "$(testigo_tamano 1)" "the canary is made with ${TESTIGO_SEMILLA} bytes"
run_on 1 "$(testigo_cola)" >/dev/null 2>&1
fila 23 "$(( TESTIGO_SEMILLA + TESTIGO_COLA ))" "$(testigo_tamano 1)" "and armed it has its tail on top"
# A cut that takes the tail with it, played by cutting the file to
# its first size.
head -c "${TESTIGO_SEMILLA}" /dev/zero > "${BANCO}/casa/1/${TESTIGO_REMOTO}"
fila 24 "${TESTIGO_SEMILLA}" "$(testigo_tamano 1)" "after a cut it is back to its first size"
roja 25 "$(( TESTIGO_SEMILLA + TESTIGO_COLA ))" "$(testigo_siembra 2 >/dev/null 2>&1; run_on 2 "$(testigo_cola)" >/dev/null 2>&1; testigo_tamano 2)" "a canary with its tail means that nothing was cut"

# ---- 26 to 31: the decisions of p2.sh, called by their names ----
fila 26 "2" "$(mayoria_de 3)" "mayoria_de(3) is 2, as in engine/cluster/config.go"
fila 27 "passes" "$(faithful_suficiente 2 3 && echo passes || echo fails)" "faithful_suficiente(2,3) passes, because the third copy may not have reached the disk"
roja 28 "fails" "$(faithful_suficiente 0 3 && echo passes || echo fails)" "faithful_suficiente(0,3) fails"
roja 29 "fails" "$(faithful_suficiente 1 3 && echo passes || echo fails)" "faithful_suficiente(1,3) fails"

# ---- 30 and 31: ventana_dentro ----
fila 30 "inside" "$(ventana_dentro 1.2 && echo inside || echo outside)" "ventana_dentro(1.2) is inside the limit of ${VENTANA_MAX} s"
roja 31 "outside" "$(ventana_dentro 31.0 && echo inside || echo outside)" "ventana_dentro(31.0) is not, and by then the file system may have written the tail"

# ---- 32 to 39: each decision with a mistake in it, beside the real one ----
echo
echo "-- the same decisions with a mistake in them --"

# 32: lineas_listening with `|| echo 0`
viejo_listening() { grep -c 'listening' "${FLEET}/node$1.log" 2>/dev/null || echo 0; }
roja 32 "2" "$(viejo_listening 1 | wc -l | tr -d ' ')" "mutant: with || echo 0 the function gives two lines"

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
roja 33 "0" "$(viejo_bytes 2 2>/dev/null)" "mutant: without its check, a segment that leads nowhere adds 0 bytes"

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
roja 33b "0 y-el-guion-siguio-vivo" "${salida_33b}" "mutant: when stat fails, the total stays at 0 and the script goes on"
# set +e, because p2.sh turns set -e on when it is sourced, and the function
# that returns 2 would end the subshell before its status is printed.
salida_33c="$(PATH="${BANCO}/bin-stat:${PATH}" bash -c 'source "'"${GATE_DIR}"'/p2.sh" >/dev/null 2>&1; set +e; FLEET="'"${FLEET}"'"; entry_log_bytes 3 >/dev/null 2>&1; echo $?' 2>/dev/null)"
fila 33c "2" "${salida_33c}" "and entry_log_bytes returns 2 in the same case"

# 34 and 35: corte_completo with a limit of two, and the one of p2.sh.
corte_completo_viejo() { [ "$1" -ge 2 ]; }
roja 34 "accepts" "$(corte_completo_viejo 2 3 && echo accepts || echo refuses)" "mutant: with a limit of two, a cut of two hosts would be accepted"
fila 35 "refuses" "$(corte_completo 2 3 && echo accepts || echo refuses)" "corte_completo(2,3) rejects it"
fila 36 "accepts" "$(corte_completo 3 3 && echo accepts || echo refuses)" "and corte_completo(3,3) accepts"

# 37: faithful_suficiente asking for the three, and the one of p2.sh
faithful_viejo() { [ "$1" -eq "$2" ]; }
roja 37 "fails" "$(faithful_viejo 2 3 && echo passes || echo fails)" "mutant: asking for the three copies would fail a healthy fleet, because Raft answers with two"

# 38 and 39: which binary runs, by content. The three sums are the one that runs,
# the one of the mutant and the one of the real build.
fila 38 "yes" "$(identidad_confirmada cafe1234 cafe1234 deadbeef && echo yes || echo no)" "identidad_confirmada accepts the mutant"
roja 39 "no|no|no" "$(identidad_confirmada deadbeef cafe1234 deadbeef && echo yes || echo no)|$(identidad_confirmada 0badf00d cafe1234 deadbeef && echo yes || echo no)|$(identidad_confirmada "" cafe1234 deadbeef && echo yes || echo no)" "and neither the real build, nor any other file, nor an empty answer"
roja 39b "no" "$(identidad_confirmada cafe1234 cafe1234 cafe1234 && echo yes || echo no)" "a mutant that is the same file as the real build is not one"

# 39c to 39g: testigo_veredicto and its five answers
fila 39c "seco"         "$(testigo_veredicto 4096 4096 65536)"  "testigo_veredicto: the first size alone is a cut"
fila 39d "entero"       "$(testigo_veredicto 69632 4096 65536)" "the whole size is not a cut"
fila 39e "parcial"      "$(testigo_veredicto 30000 4096 65536)" "a part of the tail is a cut"
roja 39f "bajo-semilla" "$(testigo_veredicto 100 4096 65536)"   "less than the first size means that synced bytes were lost"
roja 39g "ilegible"     "$(testigo_veredicto "" 4096 65536)"    "an empty answer cannot be read"

# ---- 42 to 45: the status of the client ----
#
# On the hosts the client runs inside host 1, and its status comes back as the
# last line of the output. The whole line is compared. Anywhere else in the
# output, a text of the client could pass for it.
fila 42 "0" "$(estado_del_cliente "$(printf 'id=1 score=0.9\n__RC__=0\n')")" "the client exits 0"
roja 43 "1" "$(estado_del_cliente "$(printf 'error\n__RC__=3\n')")" "the client exits with another status"
roja 44 "1" "$(estado_del_cliente "$(printf 'id=1 texto __RC__=0 pegado\n__RC__=3\n')")" "its output holds __RC__=0 and its status is 3"
roja 45 "2" "$(estado_del_cliente "$(printf 'a medias\n')")" "its output was cut and has no line with the status"

# ---- 46: committed() ----
#
# It reads the text after the last line feed and opens nothing. With grep over a
# here-string, exit=0 at the end of any line would do, and the shell would need
# a new file: with none left to open, a write that was acknowledged would read
# as one that was not. The third answer runs with a limit of three open files.
roja 46 "yes|no|yes" "$(committed $'ok index=7\nexit=0' && echo yes || echo no)|$(committed $'exit=0\nexit=1' && echo yes || echo no)|$( (ulimit -n 3 && committed $'ok index=7\nexit=0') </dev/null 2>/dev/null && echo yes || echo no)" "committed() reads exit=0 only in the last line, and opens no file to do it"

# ---- 47: replicas_vivas ----
#
# A function plays ps. Without -ww it cuts each line at the width of a terminal.
CARPETA=/home/somebody/a/folder/whose/path/is/longer/than/the/width/of/a/terminal
ps() {
	local ancho=79 o
	for o in "$@"; do [ "${o}" != -ww ] || ancho=500; done
	cut -c "1-${ancho}" <<LISTA
  101 ${CARPETA}/p2-naylampd node -id 1 -listen 127.0.0.1:19401
  102 ${CARPETA}/naylampd-mutante node -id 2 -listen 127.0.0.1:19412
  103 ${CARPETA}/naylampd node -id 3 -listen 127.0.0.1:9401
  104 vi ${CARPETA}/p2-naylampd node
  105 grep p2-naylampd node
LISTA
}
roja 47 "101 102 " "$(replicas_vivas)" "replicas_vivas finds the nodes of a rehearsal by the path of their program, however long, and neither a real node nor whoever names them"
unset -f ps

# ---- 40 and 41: the mutant has a path of its own ----
fila 40 "0" "$(printf '%s' "${MUT_REMOTO}" | grep -c '^naylamp/bin/naylampd$')" "the mutant does not go to naylamp/bin/naylampd"
fila 41 "1" "$(printf '%s' "${MUT_REMOTO}" | grep -c 'naylampd-mutante')" "it has a name of its own"

echo
echo "=============================================================================="
if [ "${OMITIDAS}" -ne 0 ]; then
	echo "${OMITIDAS} rows do not apply on this machine and are not counted; the reason of each is above"
fi
echo "RESULT: ${FILAS} rows, ${ROJAS} of them red, ${FALLAS} failing"
# COMPLETO is set here, after the summary and before the check that some row
# ran. Otherwise that exit would make the trap say that the bench stopped before
# its summary.
COMPLETO=1
if [ "${FILAS}" -eq 0 ]; then
	echo "p2-iron-test: no row ran, so nothing was checked" >&2
	exit 1
fi
echo "Not covered: this bench starts no machine and cuts none. It checks the"
echo "functions of the script one by one. gate/p2-hosts-test.sh runs them together,"
echo "and a run on the hosts cuts for real."
echo "=============================================================================="
[ "${FALLAS}" -eq 0 ] || exit 1
exit 0
