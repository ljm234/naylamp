#!/usr/bin/env bash
# mutant.sh: a naylampd with a line changed on purpose, for the checks that need
# nodes without some part of the engine. A gate loads it after common.sh.
#
# The line changes only while the program compiles, so the tree stays as it is.
# The program goes to the hosts beside the real one, under a name of its own, and
# cluster.sh runs it when NAYLAMP_GATE_PROGRAM has that name. The gate that
# starts one calls end_mutant from its exit trap, so that the hosts are left with
# the real program alone.

MUTANT=""   # the name of the one that is on the hosts, or nothing

# build_mutant <name> <file of engine/> <text> <new text> [<file> <text> <new>]...
# builds it into gate/out/mutant. Each text has to be in one line of its file,
# and in no other, and the program has to come out different from the real one.
build_mutant() {
	local name="$1" repo dir i=0 pairs="" src
	repo="$(cd "${GATE_DIR}/.." && pwd)"
	dir="${OUT_DIR}/mutant"
	shift
	rm -rf "${dir}" || return 1
	mkdir -p "${dir}" || return 1
	while [ $# -ge 3 ]; do
		i=$((i + 1))
		src="${repo}/engine/$1"
		if ! OLD="$2" NEW="$3" awk 'BEGIN { old = ENVIRON["OLD"] }
			{ at = index($0, old); if (at) { n++; $0 = substr($0, 1, at - 1) ENVIRON["NEW"] substr($0, at + length(old)) } print }
			END { exit n == 1 ? 0 : 1 }' "${src}" > "${dir}/${i}.go"; then
			echo "gate: engine/$1 does not have this text in one line and no other, so there is no ${name}: $2" >&2
			return 1
		fi
		pairs="${pairs}${pairs:+, }\"${src}\": \"${dir}/${i}.go\""
		shift 3
	done
	printf '{"Replace": {%s}}\n' "${pairs}" > "${dir}/overlay.json"
	( cd "${repo}" || exit 1
		export GOOS=linux GOARCH=arm64 CGO_ENABLED=0
		go build -o "${dir}/real" ./engine/cmd/naylampd || exit 1
		go build -overlay "${dir}/overlay.json" -o "${dir}/${name}" ./engine/cmd/naylampd ) \
		|| { echo "gate: ${name} did not build" >&2; return 1; }
	if cmp -s "${dir}/real" "${dir}/${name}"; then
		echo "gate: ${name} is the same program as the real one, so nothing was changed" >&2
		return 1
	fi
}

# start_mutant <the arguments of build_mutant>: builds it, copies it to the hosts
# and starts the cluster with it, over the data that is there.
start_mutant() {
	local n
	build_mutant "$@" || return 1
	MUTANT="$1"
	for n in "${NODE_IDS[@]}"; do
		copy_to "$n" "${OUT_DIR}/mutant/${MUTANT}" "naylamp/bin/${MUTANT}" || return 1
		run_on "$n" "chmod +x naylamp/bin/${MUTANT}" || return 1
	done
	"${GATE_DIR}/cluster.sh" stop || return 1
	export NAYLAMP_GATE_PROGRAM="${MUTANT}"   # every start until end_mutant
	"${GATE_DIR}/cluster.sh" start
}

# end_mutant takes it off the hosts and starts the cluster with the real program.
# With no mutant it does nothing.
end_mutant() {
	local n rc=0
	[ -n "${MUTANT}" ] || return 0
	echo "gate: starting the cluster again with the real naylampd"
	"${GATE_DIR}/cluster.sh" stop || rc=1
	for n in "${NODE_IDS[@]}"; do
		run_on "$n" "rm -f naylamp/bin/${MUTANT}" || rc=1
	done
	unset NAYLAMP_GATE_PROGRAM
	"${GATE_DIR}/cluster.sh" start || rc=1
	MUTANT=""
	[ "${rc}" -eq 0 ] || echo "gate: WARNING: a host may still have the program of a red arm; run cluster.sh stop, deploy.sh and cluster.sh start" >&2
	return "${rc}"
}
