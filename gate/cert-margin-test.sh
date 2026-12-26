#!/bin/sh
# cert-margin-test.sh: tests that every script agrees on how long the TLS
# certificates have to be valid.
#
# gate/build.sh makes new certificates only when the ones it has fail the
# margin, and gate/p2-preflight.sh refuses to open a session when they fail
# it. If each had a number of its own, the check could refuse certificates
# that a new build would keep. The margin lives in gate/cert-margin.sh and the
# scripts load it from there.
#
# It can run in CI because it reads files of the tree and mints throwaway
# certificates with `openssl`, and needs nothing else. It powers nothing on,
# touches no cloud and writes nothing outside its own directory.
#
# Usage: ./gate/cert-margin-test.sh    (from any folder)
# Exit:  0 if every row holds

set -eu

# The first line names the bench, which tells a saved run from a
# text that quotes its rows.
echo "BENCH: cert-margin-test"

. "$(dirname "$0")/environment.sh"

AQUI=$(cd "$(dirname "$0")" && pwd)
RAIZ_REPO=$(cd "${AQUI}/.." && pwd)

# The rows run from the root of the repository, wherever the
# script was called from.
cd "${RAIZ_REPO}" || {
	echo "test: cannot enter ${RAIZ_REPO}" >&2
	exit 1
}

MARGEN_FICH="${AQUI}/cert-margin.sh"
if [ ! -r "${MARGEN_FICH}" ]; then
	echo "test: there is no ${MARGEN_FICH}" >&2
	echo "test: the three scripts that load it refuse to run without it" >&2
	exit 1
fi
. "${MARGEN_FICH}"

CAJON=$(mktemp -d "${TMPDIR:-/tmp}/cert-margin-test.XXXXXX")
# In bash 3.2 a script that stops under set -e or set -u exits through an EXIT
# trap with status 0. COMPLETO says whether the run reached its total.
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

fallos=0
ROW_LOG="${CAJON}/bench-rows"
: > "${ROW_LOG}"
ok()  { echo "$1"; printf 'OK\n' >> "${ROW_LOG}"; }
mal() { echo "$1" >&2; printf 'FAILING\n' >> "${ROW_LOG}"; fallos=$((fallos + 1)); }

# The scripts that have to agree. The rows below go through this list, so a new
# script is added in one place.
USUARIOS="build.sh p2-preflight.sh p2.sh"

# ---- the margin is there, and it is a number ----
case "${CERT_MARGEN_SEG:-}" in
	''|*[!0-9]*)
		mal "value:    FAILING, CERT_MARGEN_SEG is not a number of seconds: '${CERT_MARGEN_SEG:-}'"
		;;
	*)
		ok "value:    OK, CERT_MARGEN_SEG=${CERT_MARGEN_SEG} seconds, $((CERT_MARGEN_SEG / 3600)) hours"
		;;
esac

# ---- no script has the number written in it ----
literales=0
sueltos=""
for g in ${USUARIOS}; do
	# The number can also come back in quotes, as in `-checkend "7200"`, or as a
	# default, as in `-checkend ${CERT_MARGEN_SEG:-7200}`. Only lines with
	# `checkend` are read, because a default of another variable is not this.
	n=$(grep -cE 'checkend[[:space:]]*"?[0-9]|checkend.*:-[0-9]' "${RAIZ_REPO}/gate/${g}" 2>/dev/null || true)
	case "${n}" in ''|*[!0-9]*) n=0 ;; esac
	if [ "${n}" -gt 0 ]; then literales=$((literales + n)); sueltos="${sueltos} ${g}(${n})"; fi
done
if [ "${literales}" -eq 0 ]; then
	ok "literal:  OK, no script has the number written in it"
else
	mal "literal:  FAILING, ${literales} written by hand:${sueltos}"
fi

# ---- all of them load gate/cert-margin.sh ----
faltan=""
for g in ${USUARIOS}; do
	# The command that loads it is what counts. The name of the file
	# in a comment does not.
	grep -qE '^[[:space:]]*(\.|source)[[:space:]]+"\$\{GATE_DIR\}/cert-margin\.sh"' "${RAIZ_REPO}/gate/${g}" \
		|| faltan="${faltan} ${g}"
done
if [ -z "${faltan}" ]; then
	ok "source:   OK, the three scripts load gate/cert-margin.sh"
else
	mal "source:   FAILING, these do not load it:${faltan}"
fi

# ---- no message says the duration by hand ----
# A number in an `echo` does not follow the margin when the margin changes.
prosa=""
for g in ${USUARIOS}; do
	c=$(grep -cEi '(valid for at least|expir(es|ing) within)[^"]*[0-9]+[[:space:]]*(hours?|h\b)' "${RAIZ_REPO}/gate/${g}" 2>/dev/null || true)
	case "${c}" in ''|*[!0-9]*) c=0 ;; esac
	[ "${c}" -gt 0 ] && prosa="${prosa} ${g}(${c})"
done
if [ -z "${prosa}" ]; then
	ok "message:  OK, no message of the three scripts has the duration written by hand"
else
	mal "message:  FAILING, messages with the duration written by hand:${prosa}"
fi

# ---- no script changes the value after it loads it ----
pisan=""
for g in ${USUARIOS}; do
	a=$(grep -cE '^[[:space:]]*(export[[:space:]]+)?CERT_MARGEN_SEG=' "${RAIZ_REPO}/gate/${g}" 2>/dev/null || true)
	case "${a}" in ''|*[!0-9]*) a=0 ;; esac
	[ "${a}" -gt 0 ] && pisan="${pisan} ${g}(${a})"
done
if [ -z "${pisan}" ]; then
	ok "override: OK, no script sets CERT_MARGEN_SEG"
else
	mal "override: FAILING, these set it after they load it:${pisan}"
fi

# ---- the list was not empty ----
# If a script changed its name, the rows above would go through nothing and
# pass.
vistos=0
for g in ${USUARIOS}; do
	[ -f "${RAIZ_REPO}/gate/${g}" ] && vistos=$((vistos + 1))
done
if [ "${vistos}" -eq 3 ]; then
	ok "list:     OK, the three scripts are there"
else
	mal "list:     FAILING, only ${vistos} of the three scripts are there, so the rows above read too few"
fi

# ---- the check itself, from both sides ----
# One certificate of one day is read with two margins. It has to pass with the
# margin of the scripts and fail with that margin plus a day.
#
# `-days` is the option that every version of openssl has. Its unit is a day, so
# this cannot make a certificate that is shorter than the margin.
MARGEN_LARGO=$(( CERT_MARGEN_SEG + 86400 ))
openssl req -x509 -newkey rsa:2048 -keyout "${CAJON}/k.pem" -out "${CAJON}/un-dia.pem" \
	-nodes -subj "/CN=margen" -days 1 >/dev/null 2>&1 || true
if [ ! -s "${CAJON}/un-dia.pem" ]; then
	echo "test: openssl req -x509 -days 1 made no certificate, so the row of the limit cannot run" >&2
	exit 1
fi
corto_rc=0; openssl x509 -in "${CAJON}/un-dia.pem" -noout -checkend "${MARGEN_LARGO}" >/dev/null 2>&1 || corto_rc=$?
largo_rc=0; openssl x509 -in "${CAJON}/un-dia.pem" -noout -checkend "${CERT_MARGEN_SEG}" >/dev/null 2>&1 || largo_rc=$?
if [ "${corto_rc}" -ne 0 ] && [ "${largo_rc}" -eq 0 ]; then
	ok "limit:    OK, a certificate of one day passes a margin of ${CERT_MARGEN_SEG}s and fails one of ${MARGEN_LARGO}s"
else
	mal "limit:    FAILING, status ${largo_rc} with a margin of ${CERT_MARGEN_SEG}s and ${corto_rc} with one of ${MARGEN_LARGO}s"
fi

# ---- without gate/cert-margin.sh, each of the three refuses to run ----
# Each script is run by its own first line. They are bash scripts, and under
# another shell they would stop for another reason with the same status.
faltan_cerrados=""
for g in ${USUARIOS}; do
	COPIA="${CAJON}/repo-${g}"
	mkdir -p "${COPIA}/gate"
	cp "${RAIZ_REPO}/gate/${g}" "${COPIA}/gate/${g}"
	chmod +x "${COPIA}/gate/${g}"
	sin_rc=0
	"${COPIA}/gate/${g}" > "${CAJON}/sin-${g}.out" 2>&1 || sin_rc=$?
	if [ "${sin_rc}" -ne 2 ] || ! grep -q 'cert-margin.sh' "${CAJON}/sin-${g}.out"; then
		faltan_cerrados="${faltan_cerrados} ${g}(rc=${sin_rc})"
	fi
done
if [ -z "${faltan_cerrados}" ]; then
	ok "absent:   OK, without gate/cert-margin.sh the three scripts exit 2 and name it"
else
	mal "absent:   FAILING, these do not refuse as they should:${faltan_cerrados}"
fi

n_filas=$(grep -c . "${ROW_LOG}" || true)
n_falla=$(grep -c '^FAILING$' "${ROW_LOG}" || true)
COMPLETO=1
echo "RESULT: ${n_filas} rows, ${n_falla} failing"
if [ "${n_filas}" -eq 0 ]; then
	echo "test: no row ran, so nothing was tested" >&2
	exit 1
fi
if [ "${n_falla}" -ne "${fallos}" ]; then
	echo "test: the log has ${n_falla} failures and the counter ${fallos}" >&2
	exit 1
fi
[ "${fallos}" -eq 0 ] || { echo "test: ${fallos} failed" >&2; exit 1; }
echo "test: the margin is written in one place and the three scripts use it"
