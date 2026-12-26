#!/usr/bin/env bash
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

set -euo pipefail
export LC_ALL=C

# The first line names the bench, which tells a saved run from a
# text that quotes its rows.
echo "BENCH: cert-margin-test"

. "$(dirname "$0")/environment.sh"

HERE=$(cd "$(dirname "$0")" && pwd)
REPO_ROOT=$(cd "${HERE}/.." && pwd)

# The rows run from the root of the repository, wherever the
# script was called from.
cd "${REPO_ROOT}" || {
	echo "test: cannot enter ${REPO_ROOT}" >&2
	exit 1
}

MARGIN_FILE="${HERE}/cert-margin.sh"
if [ ! -r "${MARGIN_FILE}" ]; then
	echo "test: there is no ${MARGIN_FILE}" >&2
	echo "test: the three scripts that load it refuse to run without it" >&2
	exit 1
fi
# shellcheck source=cert-margin.sh
. "${MARGIN_FILE}"

WORK=$(mktemp -d "${TMPDIR:-/tmp}/cert-margin-test.XXXXXX")
# In bash 3.2 a script that stops under set -e or set -u exits through an EXIT
# trap with status 0. WHOLE says whether the run reached its total.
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

failing=0
ROW_LOG="${WORK}/bench-rows"
: > "${ROW_LOG}"
ok()  { echo "$1"; printf 'OK\n' >> "${ROW_LOG}"; }
row_fails() { echo "$1" >&2; printf 'FAILING\n' >> "${ROW_LOG}"; failing=$((failing + 1)); }

# The scripts that have to agree. The rows below go through this list, so a new
# script is added in one place.
USERS="build.sh p2-preflight.sh p2.sh"

# ---- the margin is there, and it is a number ----
case "${CERT_MARGIN_S:-}" in
	''|*[!0-9]*)
		row_fails "value:    FAILING, CERT_MARGIN_S is not a number of seconds: '${CERT_MARGIN_S:-}'"
		;;
	*)
		ok "value:    OK, CERT_MARGIN_S=${CERT_MARGIN_S} seconds, $((CERT_MARGIN_S / 3600)) hours"
		;;
esac

# ---- no script has the number written in it ----
literals=0
loose=""
for g in ${USERS}; do
	# The number can also come back in quotes, as in `-checkend "7200"`, or as a
	# default, as in `-checkend ${CERT_MARGIN_S:-7200}`. Only lines with
	# `checkend` are read, because a default of another variable is not this.
	n=$(grep -cE 'checkend[[:space:]]*"?[0-9]|checkend.*:-[0-9]' "${REPO_ROOT}/gate/${g}" 2>/dev/null || true)
	case "${n}" in ''|*[!0-9]*) n=0 ;; esac
	if [ "${n}" -gt 0 ]; then literals=$((literals + n)); loose="${loose} ${g}(${n})"; fi
done
if [ "${literals}" -eq 0 ]; then
	ok "literal:  OK, no script has the number written in it"
else
	row_fails "literal:  FAILING, ${literals} written by hand:${loose}"
fi

# ---- all of them load gate/cert-margin.sh ----
missing=""
for g in ${USERS}; do
	# The command that loads it is what counts. The name of the file
	# in a comment does not.
	grep -qE '^[[:space:]]*(\.|source)[[:space:]]+"\$\{GATE_DIR\}/cert-margin\.sh"' "${REPO_ROOT}/gate/${g}" \
		|| missing="${missing} ${g}"
done
if [ -z "${missing}" ]; then
	ok "source:   OK, the three scripts load gate/cert-margin.sh"
else
	row_fails "source:   FAILING, these do not load it:${missing}"
fi

# ---- no message says the duration by hand ----
# A number in an `echo` does not follow the margin when the margin changes.
prose=""
for g in ${USERS}; do
	c=$(grep -cEi '(valid for at least|expir(es|ing) within)[^"]*[0-9]+[[:space:]]*(hours?|h\b)' "${REPO_ROOT}/gate/${g}" 2>/dev/null || true)
	case "${c}" in ''|*[!0-9]*) c=0 ;; esac
	[ "${c}" -gt 0 ] && prose="${prose} ${g}(${c})"
done
if [ -z "${prose}" ]; then
	ok "message:  OK, no message of the three scripts has the duration written by hand"
else
	row_fails "message:  FAILING, messages with the duration written by hand:${prose}"
fi

# ---- no script changes the value after it loads it ----
overriding=""
for g in ${USERS}; do
	a=$(grep -cE '^[[:space:]]*(export[[:space:]]+)?CERT_MARGIN_S=' "${REPO_ROOT}/gate/${g}" 2>/dev/null || true)
	case "${a}" in ''|*[!0-9]*) a=0 ;; esac
	[ "${a}" -gt 0 ] && overriding="${overriding} ${g}(${a})"
done
if [ -z "${overriding}" ]; then
	ok "override: OK, no script sets CERT_MARGIN_S"
else
	row_fails "override: FAILING, these set it after they load it:${overriding}"
fi

# ---- the list was not empty ----
# If a script changed its name, the rows above would go through nothing and
# pass.
seen=0
for g in ${USERS}; do
	[ -f "${REPO_ROOT}/gate/${g}" ] && seen=$((seen + 1))
done
if [ "${seen}" -eq 3 ]; then
	ok "list:     OK, the three scripts are there"
else
	row_fails "list:     FAILING, only ${seen} of the three scripts are there, so the rows above read too few"
fi

# ---- the check itself, from both sides ----
# One certificate of one day is read with two margins. It has to pass with the
# margin of the scripts and fail with that margin plus a day.
#
# `-days` is the option that every version of openssl has. Its unit is a day, so
# this cannot make a certificate that is shorter than the margin.
LONG_MARGIN=$(( CERT_MARGIN_S + 86400 ))
openssl req -x509 -newkey rsa:2048 -keyout "${WORK}/k.pem" -out "${WORK}/one-day.pem" \
	-nodes -subj "/CN=margin" -days 1 >/dev/null 2>&1 || true
if [ ! -s "${WORK}/one-day.pem" ]; then
	echo "test: openssl req -x509 -days 1 made no certificate, so the row of the limit cannot run" >&2
	exit 1
fi
short_rc=0; openssl x509 -in "${WORK}/one-day.pem" -noout -checkend "${LONG_MARGIN}" >/dev/null 2>&1 || short_rc=$?
long_rc=0; openssl x509 -in "${WORK}/one-day.pem" -noout -checkend "${CERT_MARGIN_S}" >/dev/null 2>&1 || long_rc=$?
if [ "${short_rc}" -ne 0 ] && [ "${long_rc}" -eq 0 ]; then
	ok "limit:    OK, a certificate of one day passes a margin of ${CERT_MARGIN_S}s and fails one of ${LONG_MARGIN}s"
else
	row_fails "limit:    FAILING, status ${long_rc} with a margin of ${CERT_MARGIN_S}s and ${short_rc} with one of ${LONG_MARGIN}s"
fi

# ---- without gate/cert-margin.sh, each of the three refuses to run ----
# Each script is run by its own first line. They are bash scripts, and under
# another shell they would stop for another reason with the same status.
missing_closed=""
for g in ${USERS}; do
	COPY="${WORK}/repo-${g}"
	mkdir -p "${COPY}/gate"
	cp "${REPO_ROOT}/gate/${g}" "${COPY}/gate/${g}"
	chmod +x "${COPY}/gate/${g}"
	without_rc=0
	"${COPY}/gate/${g}" > "${WORK}/without-${g}.out" 2>&1 || without_rc=$?
	if [ "${without_rc}" -ne 2 ] || ! grep -q 'cert-margin.sh' "${WORK}/without-${g}.out"; then
		missing_closed="${missing_closed} ${g}(rc=${without_rc})"
	fi
done
if [ -z "${missing_closed}" ]; then
	ok "absent:   OK, without gate/cert-margin.sh the three scripts exit 2 and name it"
else
	row_fails "absent:   FAILING, these do not refuse as they should:${missing_closed}"
fi

n_rows=$(grep -c . "${ROW_LOG}" || true)
n_failing=$(grep -c '^FAILING$' "${ROW_LOG}" || true)
WHOLE=1
echo "RESULT: ${n_rows} rows, ${n_failing} failing"
if [ "${n_rows}" -eq 0 ]; then
	echo "test: no row ran, so nothing was tested" >&2
	exit 1
fi
if [ "${n_failing}" -ne "${failing}" ]; then
	echo "test: the log has ${n_failing} failures and the counter ${failing}" >&2
	exit 1
fi
[ "${failing}" -eq 0 ] || { echo "test: ${failing} failed" >&2; exit 1; }
echo "test: the margin is written in one place and the three scripts use it"
