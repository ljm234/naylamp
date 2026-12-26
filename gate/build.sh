#!/usr/bin/env bash
# build.sh: build the binaries and mint the certificates the gate needs, all on
# this machine. naylampd is cross compiled for linux/arm64 as a static binary
# (CGO_ENABLED=0), ready to scp to an EC2 host. The demo naylamp is built
# natively only to mint certificates with its gencerts subcommand. Certificates
# are minted once and reused, so re-running does not rotate identities.
set -euo pipefail
export LC_ALL=C

GATE_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

# The margin that the TLS material must have left is in cert-margin.sh, because
# three scripts look at it. If they had different numbers, there would be a
# stretch in which the preflight refuses to start and building again, which is
# the remedy, leaves the certificates as they are. A missing file is a failure:
# without the margin there is nothing to check.
if [ ! -r "${GATE_DIR}/cert-margin.sh" ]; then
	echo "gate: ${GATE_DIR}/cert-margin.sh is missing, and that is where the TLS margin lives" >&2
	exit 2
fi
. "${GATE_DIR}/cert-margin.sh"
case "${CERT_MARGIN_S:-}" in
	''|*[!0-9]*)
		echo "gate: CERT_MARGIN_S is not a number of seconds: '${CERT_MARGIN_S:-}'" >&2
		exit 2
		;;
esac
REPO_DIR="$(cd "${GATE_DIR}/.." && pwd)"
OUT_DIR="${GATE_DIR}/out"
CERT_DIR="${OUT_DIR}/certs"

# These settings change what is built, and nothing in the record of a run would
# show it. go env also gives the ones that `go env -w` keeps.
for _var in GOFLAGS GOEXPERIMENT; do
	_value="$(go env "${_var}")"
	if [ -n "${_value}" ]; then
		echo "gate: ${_var} is ${_value}, and it can change what is built. Take it out of the environment and of go env, and run this again" >&2
		exit 2
	fi
done

mkdir -p "${OUT_DIR}"

echo "gate: building the native demo (only for gencerts)"
( cd "${REPO_DIR}" && go build -o "${OUT_DIR}/naylamp" ./engine/cmd/naylamp )

echo "gate: cross compiling naylampd for linux/arm64 (static, CGO_ENABLED=0)"
( cd "${REPO_DIR}" && GOOS=linux GOARCH=arm64 CGO_ENABLED=0 go build -o "${OUT_DIR}/naylampd" ./engine/cmd/naylampd )

# The log-fidelity gate (faithlog.sh) runs the faultlog injector on the hosts,
# and faultlog is a subcommand of the demo naylamp and not of naylampd. So
# naylamp is cross compiled for the hosts too. The gate runs it on copies of the
# data and never as a daemon.
echo "gate: cross compiling naylamp for linux/arm64 (the faultlog injector for the log-fidelity gate)"
( cd "${REPO_DIR}" && GOOS=linux GOARCH=arm64 CGO_ENABLED=0 go build -o "${OUT_DIR}/naylamp-linux" ./engine/cmd/naylamp )

# The ids this gate mints for, written once. The check below goes through this
# same list, so a new id is both minted and checked.
CERT_IDS="1,2,3,90"

mint_certs() {
	echo "gate: minting certificates for ids ${CERT_IDS} into ${CERT_DIR}"
	"${OUT_DIR}/naylamp" gencerts -dir "${CERT_DIR}" -ids "${CERT_IDS}"
}

# The certificates are reused only when all of them are present and have time
# left. They are valid for a short time, and a run with expired ones does not
# fail with a certificate error: the TLS handshake breaks and no leader appears,
# which takes long to diagnose on the hosts. checkend refuses a certificate that
# has expired or expires within the margin. The private keys are not
# certificates and are not checked.
if [ ! -f "${CERT_DIR}/ca.pem" ]; then
	mint_certs
else
	# The loop goes through the list of ids and not through the files that are
	# there. A glob would find nothing wrong in a folder whose certificates
	# are gone, and a count would accept the right number of certificates for
	# the wrong ids.
	IFS=',' read -r -a _cert_ids <<< "${CERT_IDS}"
	# With an empty list every check below would pass, because read -a leaves an
	# empty array and does not fail.
	if [ "${#_cert_ids[@]}" -eq 0 ]; then
		echo "gate: CERT_IDS is empty, so there is no identity set to check the certificate directory against" >&2
		exit 2
	fi
	missing=""
	stale=""
	# The CA first, then one certificate per id.
	for pem in "${CERT_DIR}/ca.pem" "${_cert_ids[@]/#/${CERT_DIR}/node-}"; do
		case "${pem}" in "${CERT_DIR}/node-"*) pem="${pem}.pem" ;; esac
		if [ ! -f "${pem}" ]; then
			missing="${missing} $(basename "${pem}")"
			continue
		fi
		if ! openssl x509 -in "${pem}" -checkend "${CERT_MARGIN_S}" -noout >/dev/null 2>&1; then
			stale="${pem}"
			break
		fi
	done
	if [ -n "${missing}" ] && [ -z "${stale}" ]; then
		echo "gate: ${CERT_DIR} is missing the certificates this gate mints for ids ${CERT_IDS}:${missing}; re-minting the whole set"
		rm -rf "${CERT_DIR}"
		mint_certs
	elif [ -n "${stale}" ]; then
		echo "gate: certificate ${stale} is expired or expires within ${CERT_MARGIN_S}s; re-minting the whole set into ${CERT_DIR}"
		rm -rf "${CERT_DIR}"
		mint_certs
	else
		echo "gate: the CA and one certificate per id (${CERT_IDS}) are present in ${CERT_DIR} and valid for at least ${CERT_MARGIN_S}s, keeping them"
	fi
fi

echo "gate: naylampd binary is"
file "${OUT_DIR}/naylampd"
echo "gate: naylamp (linux, faultlog) binary is"
file "${OUT_DIR}/naylamp-linux"
