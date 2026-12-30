#!/usr/bin/env bash
# fuzz.sh <time for each>: runs every fuzz test of the engine, one after another,
# for that long. When one fails, it also prints the input that made it fail, which
# go test leaves in the testdata of the package. An input that is new is made
# shorter for two seconds at most, because by default that takes most of the time.
set -euo pipefail
export LC_ALL=C

each="${1:?usage: fuzz.sh <time for each, such as 10m>}"
cd "$(dirname "${BASH_SOURCE[0]}")/../engine"
bad=0 seen=0
for package in $(go list ./...); do
	names="$(go test -list '^Fuzz' "${package}")"
	for test in $(grep '^Fuzz' <<< "${names}" || true); do
		seen=$((seen + 1))
		echo "== ${test} of ${package}, for ${each}"
		if ! go test "${package}" -run '^$' -fuzz "^${test}\$" -fuzztime "${each}" -fuzzminimizetime 2s; then
			bad=$((bad + 1))
			find . -path "*/testdata/fuzz/${test}/*" -type f -exec sh -c 'echo "-- $1"; cat "$1"' _ {} \;
		fi
	done
done
[ "${seen}" -gt 0 ] || { echo "fuzz: there is no fuzz test" >&2; exit 1; }
echo "fuzz: ${seen} tests, ${bad} failing"
[ "${bad}" -eq 0 ]
