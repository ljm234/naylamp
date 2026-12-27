#!/usr/bin/env bash
# session-test.sh: tests session.sh, with gates that only print. Each row says
# which of them fails, and looks at what the session runs, in what order, what
# it says and with which status it ends.
#
# The hosts are not there: a stand-in for ssh answers what common.sh asks them,
# and p2-preflight.sh and cluster.sh are stand-ins too.
#
# Usage: ./gate/session-test.sh    (from any folder)
# Exit:  0 when every row holds
set -euo pipefail
export LC_ALL=C

echo "BENCH: session-test"

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
WORK="$(mktemp -d "${TMPDIR:-/tmp}/session-test.XXXXXX")"
trap 'rm -rf "${WORK}"' EXIT
mkdir -p "${WORK}/gate" "${WORK}/bin"
cp "${HERE}/session.sh" "${HERE}/common.sh" "${HERE}/for-hosts.sh" "${WORK}/gate/"

# A gate does what the file fail says: a verdict that fails, a status, or
# nothing.
for gate in p2 persist omnibus readindex tls servicehealth checkquorum faithlog p1; do
	cat > "${WORK}/gate/${gate}.sh" <<'GATE'
#!/usr/bin/env bash
me="$(basename "$0" .sh)"; work="$(cd "$(dirname "$0")/.." && pwd)"
echo "${me}${1:+ $1} ${NAYLAMP_GATE_CONSOLE##*/}" >> "${work}/ran"
word="$(sed -n "s/^${me} //p" "${work}/fail")"
echo "gate: PASS ${me}.one: 17 of 17"
echo "gate: verdict ${me}.one = pass"
case "${word}" in
	verdict) echo "gate: FAIL ${me}.two: 3 are missing"; echo "gate: verdict ${me}.two = fail"; exit 1 ;;
	quiet) echo "gate: verdict ${me}.two = none"; exit 0 ;;
	status) exit 7 ;;
esac
echo "gate: verdict ${me}.two = pass"
GATE
done
cat > "${WORK}/gate/p2-preflight.sh" <<'HOT'
#!/usr/bin/env bash
work="$(cd "$(dirname "$0")/.." && pwd)"
echo "preflight $1" >> "${work}/ran"
! grep -q '^hot' "${work}/fail" || { echo "    FAIL  host 2 does not answer"; exit 1; }
HOT
cat > "${WORK}/gate/cluster.sh" <<'CLUSTER'
#!/usr/bin/env bash
echo "cluster $1" >> "$(cd "$(dirname "$0")/.." && pwd)/ran"
[ "$1" != status ] || echo 'node 2 (x): role=leader leader=2'
CLUSTER
printf '%s\n' '#!/bin/sh' 'for last in "$@"; do :; done' 'exec sh -c "${last}"' > "${WORK}/bin/ssh"
chmod +x "${WORK}"/gate/*.sh "${WORK}/bin/ssh"
: > "${WORK}/key"
export PATH="${WORK}/bin:${PATH}" NAYLAMP_RED_ARM=1 NAYLAMP_GATE_KEY="${WORK}/key" \
	NAYLAMP_GATE_HOSTS=192.0.2.1,192.0.2.2,192.0.2.3 NAYLAMP_GATE_PRIVATE=198.51.100.1,198.51.100.2,198.51.100.3

ROWS=0; FAILING=0
row() { # row <name> <expected> <got> <what it says>
	ROWS=$((ROWS + 1))
	if [ "$2" = "$3" ]; then
		echo "ROW $1: PASS $4"
	else
		FAILING=$((FAILING + 1))
		echo "ROW $1: FAILING $4; expected <$2>, got <$3>"
		sed 's/^/    | /' "${WORK}/said"
	fi
}
# session <what fails> [gate]...: runs it, and leaves its status in RC and what
# it ran in RAN, one word for each thing.
session() {
	printf '%s\n' "$1" > "${WORK}/fail"
	shift
	: > "${WORK}/ran"
	RC=0
	"${WORK}/gate/session.sh" "$@" > "${WORK}/said" 2>&1 || RC=$?
	RAN="$(sed 's/ .*//' "${WORK}/ran" | tr '\n' ' ')"
}
says() { grep -c -- "$1" "${WORK}/said" || true; }

session ''
row all "0|preflight p2 persist omnibus readindex tls servicehealth checkquorum faithlog p1 |9|1" \
	"${RC}|${RAN}|$(says ' pass   2 of  2 verdicts, status 0,')|$(says '^session: every gate passes$')" \
	"without a name every gate runs, in its order, and the ones that go on from a cluster take the one that is there"
row console "p1 all p1.txt|faithlog faithlog.txt" "$(grep '^p1 ' "${WORK}/ran")|$(grep '^faithlog' "${WORK}/ran")" \
	"each gate knows the file that its console goes to, and faithlog.sh gets no argument"
session 'omnibus verdict'
row next "1|preflight p2 persist omnibus preflight cluster cluster cluster readindex tls servicehealth checkquorum faithlog p1 |1|1|1" \
	"${RC}|${RAN}|$(says 'FAIL   1 of  2 verdicts, status 1,')|$(says '    | gate: FAIL omnibus.two: 3 are missing')|$(says 'NOT A SUCCESS, 1 of them did not pass')" \
	"after a gate that fails the others run, and the one that needs a cluster gets another"
session 'tls quiet' tls
row no-verdict "1|preflight cluster cluster cluster tls |1" "${RC}|${RAN}|$(says 'FAIL   1 of  2 verdicts, status 0,')" \
	"a gate that ends with 0 and left a check without a verdict does not pass"
session 'p1 status' p1
row status "1|p1 |1" "${RC}|${RAN}|$(says 'FAIL   1 of  1 verdicts, status 7,')" "nor does one that ends with another status"
session 'hot' p2 tls p1
row not-ready "1|preflight preflight p1 |2|1|1" \
	"${RC}|${RAN}|$(says '    | *FAIL  host 2 does not answer')|$(says '^p2  *FAIL  its hosts were not ready$')|$(says '^tls  *FAIL  there was no cluster for it$')" \
	"when the hosts are not ready, the gates that need them so do not run, and the others do"
session '' p3
row unknown "2|" "${RC}|${RAN}" "a name that is of no gate is refused before anything runs"

echo "RESULT: ${ROWS} rows, ${FAILING} failing"
[ "${FAILING}" -eq 0 ]
