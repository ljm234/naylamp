#!/usr/bin/env bash
# p1.sh: checks the central property of the index on the three hosts.
#
# The property has three clauses: (i) the ids in the index are exactly the ones
# upserted and not deleted, in both directions; (ii) every live id can be
# reached, which means that a query with its own vector returns it first; and
# (iii) a k-NN query returns min(k, live) live ids, and they agree with a
# brute-force search above a recall floor.
#
# What runs on the hosts are the test binaries of this repository, cross
# compiled for linux/arm64 as static files, and not a program written for
# this gate. They make the same checks as CI. CGO_ENABLED=0 rules out the
# race detector, so for concurrency these runs show less than CI, and the
# output says so.
#
# There is no daemon, no cluster and no TLS. The engine runs as a library,
# so gate/build.sh and its certificates are not needed. The script needs
# ssh and scp.
#
# NAYLAMP_P1_LOCAL=1 makes a rehearsal instead: three folders on this machine
# play the hosts, the binaries are native, both streams say that it is a
# rehearsal, and its output goes to p1-local-<run id>. It is for testing this
# script before machines are rented.
set -euo pipefail

GATE_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=common.sh
source "${GATE_DIR}/common.sh"

REPO_DIR="$(cd "${GATE_DIR}/.." && pwd)"

# NAYLAMP_GATE_PRIVATE is not used here, because this gate opens no socket.
# common.sh asks for it all the same, and sharing its table of hosts, ssh
# options and copy helpers is worth that.

# ---- the folder on each host ----
#
# There is one folder per run, named after the run id, and nothing is written
# anywhere else. Whatever removes it writes the prefix out and adds the run id,
# and never uses a variable alone, because an empty one would leave the home
# folder as the path.
RUN_ID="$(date -u '+%Y%m%dT%H%M%SZ')-$$"
case "${RUN_ID}" in
	[0-9]*Z-[0-9]*) ;;
	*) echo "gate: refusing to run: the run id ${RUN_ID} does not have the form of the folders this script removes" >&2; exit 2 ;;
esac
REMOTE_DIR="naylamp-p1-${RUN_ID}"

OUT_LOCAL="${OUT_DIR}/p1-${RUN_ID}"
# The mutated copies live outside the repository, in the temporary folder of the
# system. The run id keeps two runs apart.
MUT_ROOT="${TMPDIR:-/tmp}/naylamp-p1-mut-${RUN_ID}"
DST_BIN="${OUT_DIR}/p1-dst.test"
HNSW_BIN="${OUT_DIR}/p1-hnsw.test"
# The native pair answers -test.list in P1.pre. The cross compiled one cannot
# run on this machine.
DST_NATIVE="${OUT_DIR}/p1-dst.native.test"
HNSW_NATIVE="${OUT_DIR}/p1-hnsw.native.test"

# ---- the rehearsal, NAYLAMP_P1_LOCAL=1 ----
#
# The output of a rehearsal must not be taken for the one of the hosts:
#
#   - it refuses to run unless the three addresses are loopback, so its list of
#     hosts never names a real one
#   - it says what it is on both streams
#   - its folder is p1-local-<run id> and never p1-<run id>
#
# It also never runs ssh, so it cannot touch a real host.
#
# The hosts are three folders under gate/out, each one the HOME of its node, so
# the uploads, the comparison of sha256, the outputs of each node and the
# hygiene run the same code. The binaries are the native ones. The tree may have
# changes that are not committed: P1.provenance notes them and does not fail,
# because the rehearsal is for testing the script.
if [ "${NAYLAMP_P1_LOCAL:-}" = 1 ]; then
	for _n in "${NODE_IDS[@]}"; do
		case "${HOSTS[$_n]}" in
			127.0.0.1|localhost|::1) ;;
			*) echo "gate: NAYLAMP_P1_LOCAL=1 refuses to run with a non-loopback address (node ${_n} is ${HOSTS[$_n]})" >&2; exit 2 ;;
		esac
	done
	local_paths() {
		LOCAL_FLEET="${OUT_DIR}/p1-local-fleet-${RUN_ID}"
		OUT_LOCAL="${OUT_DIR}/p1-local-${RUN_ID}"
	}
	local_paths
	rehearsal_setup() {
		mkdir -p "${LOCAL_FLEET}/bin"
		local _n
		for _n in "${NODE_IDS[@]}"; do mkdir -p "${LOCAL_FLEET}/${_n}"; done
		if [ ! -x "${LOCAL_FLEET}/bin/sha256sum" ]; then
			cat > "${LOCAL_FLEET}/bin/sha256sum" <<'SHIM'
#!/usr/bin/env bash
exec shasum -a 256 "$@"
SHIM
			chmod +x "${LOCAL_FLEET}/bin/sha256sum"
		fi
	}
	# The transport. The HOME of each node is its folder, so "~" lands inside
	# it. The folder of the stand-ins goes first in PATH, because sha256sum may
	# not exist here.
	run_on() {
		local n="$1"
		shift
		( export HOME="${LOCAL_FLEET}/${n}"; cd "${LOCAL_FLEET}/${n}" && PATH="${LOCAL_FLEET}/bin:${PATH}" bash -c "$*" )
	}
	copy_to() {
		local n="$1" src="$2" dst="$3"
		cp "${src}" "${LOCAL_FLEET}/${n}/${dst}"
	}
	echo "gate: REHEARSAL RUN (NAYLAMP_P1_LOCAL=1): the hosts are directories on this machine and the binaries are native; nothing this run prints is gate evidence" >&2
	echo "gate: REHEARSAL RUN (NAYLAMP_P1_LOCAL=1): the hosts are directories on this machine and the binaries are native; nothing this run prints is gate evidence"
	echo "gate: a host of the fleet has 2 vCPU and 4 GiB, so no time or memory figure of a rehearsal says how long an iron run takes" >&2
	echo "gate: a host of the fleet has 2 vCPU and 4 GiB, so no time or memory figure of a rehearsal says how long an iron run takes"
fi

# ---- time limits ----
#
# Each one is a limit and not an estimate. A test binary run by hand has no
# timeout, so every limit is given. A test that ends on its limit is a TIMEOUT,
# which is not the same as a failed check.
#
# They are about ten times what the tests take on a laptop: 328 s for the sweep,
# 163 s for the recall at 50,000 and 598 s for the point test. A small virtual
# machine may need five times as long, and it works on burst credit and slows
# down when that runs out. No verdict depends on time.
SWEEP_TIMEOUT=3600s
RECALL_TIMEOUT=1800s
POINT_TIMEOUT=5400s

# The sweep has also been measured at 184 to 188 s. The slower figure is used,
# because this is a limit.

# The host that runs the mutations, node 1 by default. The output says which one
# it was. The mutations run on one host and not on three.
RED_NODE="${NAYLAMP_P1_RED_NODE:-1}"
case " ${NODE_IDS[*]} " in
	*" ${RED_NODE} "*) ;;
	*) echo "gate: NAYLAMP_P1_RED_NODE=${RED_NODE} is not one of the node ids ${NODE_IDS[*]}" >&2; exit 2 ;;
esac

# ---- the tests that run, by exact name ----
#
# The names are closed on both ends. Without that, Recall matches four tests
# and Scale five, and some of them take hours. Three others write files, and
# hygiene relies on those not being selected. P1.pre checks that each pattern
# selects one test.
RUN_SWEEP='^TestDST_ManySeeds$'
RUN_POINT='^TestPoint_TheThreeClausesTogetherByTheAPI$'
RUN_R500='^TestHNSW_RecallVsBruteForce$'
RUN_R5K='^TestHNSW_RecallAtScale$'
RUN_R50K='^TestHNSW_RecallLargeScale$'

# ---- variables that are refused ----
#
# NAYLAMP_DST_SEEDS sets the number of seeds of TestDST_ManySeeds, which takes
# any number above zero, so with 1 it would run one seed and pass. Only this
# script refuses it, and P1.pre checks that the refusal works.
#
# It is refused on the hosts too, because a login profile there could set it.
# GOFLAGS cannot reach a binary that is already built. It is on the list for
# this machine, where they are built.
REFUSED_VARS="NAYLAMP_DST_SEEDS NAYLAMP_CLUSTER_SEED NAYLAMP_CLUSTER_SEEDS GOFLAGS"

# ---- registry of verdicts, as in omnibus.sh and servicehealth.sh ----
VERDICTS=" "
EXPECTED=""
COMPLETED=0
# What the seal needs is kept here by phase_provenance, so that the seal
# does not ask git and the hosts again and cannot disagree with the output
# it belongs to.
PROV_HEAD=""
PROV_DIRTY=""
PROV_SHAS=""
RUN_STARTED_AT="$(date -u '+%Y-%m-%dT%H:%M:%SZ')"
SEALED_THIS_RUN=0
# SEALED_THIS_RUN is 1 when this run writes the seal and also when there was
# one already. This one is 1 only when this run wrote it. `p1.sh hygiene <run
# id>` works in the folder of another run, and finishing that seal would
# replace its verdicts.
SELLO_ESCRITO_AQUI=0
CHECK_FAILED=0
RUN_STARTED=0
HOSTS_REACHABLE=0
UPLOADED=0

pass() { echo "gate: PASS $*"; }
note() { echo "gate: $*"; }
fail() { echo "gate: FAIL $*" >&2; CHECK_FAILED=1; }
stop() { echo "gate: STOP $*" >&2; exit 1; }

record_verdict() { VERDICTS="${VERDICTS}$1=$2 "; }
# A fail wins over a none, and a none over a pass. The other gates cannot
# record that a check did not run. Here the sweep stops at the first
# violation and leaves two checks without running, and a pass written later
# must not hide that.
verdict_of() {
	case "${VERDICTS}" in
		*" $1=fail "*) printf fail ;;
		*" $1=none "*) printf none ;;
		*" $1=pass "*) printf pass ;;
		*) printf none ;;
	esac
}
begin_check() { CHECK_FAILED=0; }
end_check() {
	if [ "${CHECK_FAILED}" -eq 0 ]; then
		record_verdict "$1" pass
	else
		record_verdict "$1" fail
	fi
}

# An empty EXPECTED passes only before the run begins: a wrong subcommand, or
# `seals`, which gives no verdicts. After that it is a failure. EXPECTED is
# empty until the dispatch at the end of this file, so a signal that arrived
# before it would otherwise end the script with status 0 and no phase run.
emit_final_verdict() {
	if [ -z "${EXPECTED}" ]; then
		[ "${RUN_STARTED}" -eq 0 ] && return 0
		echo "gate: NOT A SUCCESS; the run ended before its first check" >&2
		return 1
	fi
	local id v bad=""
	for id in ${EXPECTED}; do
		v="$(verdict_of "${id}")"
		printf 'gate: verdict %s = %s\n' "${id}" "${v}" >&2
		if [ "${v}" != pass ]; then
			bad="${bad} ${id}(${v})"
		fi
	done
	if [ "${COMPLETED}" -eq 1 ] && [ -z "${bad}" ]; then
		echo "gate: all checks passed (${EXPECTED})"
		return 0
	fi
	if [ -n "${bad}" ]; then
		echo "gate: NOT A SUCCESS; checks without a passing verdict:${bad}" >&2
	else
		echo "gate: NOT A SUCCESS; the run did not reach a clean completion" >&2
	fi
	return 1
}

# not_run records a check that did not run, which is neither a pass nor a fail.
# The point test can stop on four errors that belong to no clause of the
# property, and then its five verdicts did not run.
not_run() {
	local id
	for id in "$@"; do
		record_verdict "${id}" none
		echo "gate: NOT RUN ${id}" >&2
	done
}

# ---- the seal ----
#
# `make clean` keeps a folder under gate/out that holds a file named SEALED. The
# output of a run on rented hosts cannot be made again without renting them, so
# the script writes the seal by itself.
#
# Only p1-<run id> can get one. A rehearsal is p1-local-<run id>.
is_iron_artifact() {
	# $1 is the name of the folder. The name of a rehearsal is ruled out
	# first: a seal says that the output is worth keeping, and a rehearsal
	# must not have one.
	case "$1" in
		p1-local-*) return 1 ;;
		p1-[0-9]*Z-[0-9]*) return 0 ;;
		*) return 1 ;;
	esac
}

# A file RUNNING in the folder of the output keeps `make clean` from removing it
# while the run is alive. It holds the pid, because the Makefile looks at the
# process and not only at the file, and it is removed at the end.
escribe_running() {
	# Not in the folder of another run. `p1.sh hygiene <run id>` works in it,
	# and if that call were killed, its marker would stay in a sealed folder
	# that `make clean` never removes, and would be reported from then on.
	#
	# A kill -9 between the seal and the end of this run still leaves both
	# files. The marker is removed after the seal, so that there is no moment
	# without either of them.
	if [ -e "${OUT_LOCAL}/SEALED" ]; then
		echo "gate: no RUNNING marker written: ${OUT_LOCAL} is a sealed artifact of another run" >&2
		return 0
	fi
	printf 'pid: %s\nrun: %s\nstarted: %s\nscript: %s\nhost: %s\n' \
		"$$" "$(basename "${OUT_LOCAL}")" "$(date -u '+%Y-%m-%dT%H:%M:%SZ')" \
		"gate/p1.sh" "$(hostname)" > "${OUT_LOCAL}/RUNNING"
}

retira_running() {
	# The folder has two forms of name, and each one is written out here with
	# the run id added. Any other name is reported and nothing is removed.
	case "${OUT_LOCAL}" in
		"${OUT_DIR}/p1-${RUN_ID}")
			[ -f "${OUT_DIR}/p1-${RUN_ID}/RUNNING" ] || return 0
			grep -q "^pid: $$\$" "${OUT_DIR}/p1-${RUN_ID}/RUNNING" || return 0
			rm -f -- "${OUT_DIR}/p1-${RUN_ID}/RUNNING" ;;
		"${OUT_DIR}/p1-local-${RUN_ID}")
			[ -f "${OUT_DIR}/p1-local-${RUN_ID}/RUNNING" ] || return 0
			grep -q "^pid: $$\$" "${OUT_DIR}/p1-local-${RUN_ID}/RUNNING" || return 0
			rm -f -- "${OUT_DIR}/p1-local-${RUN_ID}/RUNNING" ;;
		*)
			echo "gate: RUNNING marker NOT removed: ${OUT_LOCAL} is neither p1-${RUN_ID} nor p1-local-${RUN_ID}" >&2 ;;
	esac
}

seal_artifact() {
	[ "${NAYLAMP_P1_LOCAL:-}" = 1 ] && return 0
	[ "${RUN_STARTED}" -eq 1 ] || return 0
	is_iron_artifact "$(basename "${OUT_LOCAL}")" || return 0
	[ -d "${OUT_LOCAL}" ] || return 0
	# An empty folder gets no seal, because `make clean` would then keep it for
	# good. Some phases make their folder and write nothing in it.
	#
	# RUNNING does not count as content. phase_hygiene writes the seal while the
	# run is alive, so the marker is there, and it goes away at the end. Every
	# place that asks whether a folder is empty has to leave it out: here,
	# unsealed_iron_artifacts, phase_hygiene and the Makefile. If they did not
	# agree, a folder with only that file could be neither sealed nor removed.
	[ -n "$(ls -A "${OUT_LOCAL}" 2>/dev/null | grep -vx RUNNING)" ] || return 0
	[ -e "${OUT_LOCAL}/SEALED" ] && { SEALED_THIS_RUN=1; return 0; }
	{
		echo "Phase 1 iron gate artifact, sealed by gate/p1.sh."
		echo
		echo "run id:      ${RUN_ID}"
		echo "subcommand:  ${SEAL_CMD:-unknown}"
		echo "started:     ${RUN_STARTED_AT}"
		echo "sealed:      $(date -u '+%Y-%m-%dT%H:%M:%SZ')"
		echo "HEAD:        ${PROV_HEAD:-not recorded}"
		echo "uncommitted: ${PROV_DIRTY:-not recorded}"
		echo "hosts:       ${NAYLAMP_GATE_HOSTS:-not recorded}"
		echo "red arm on:  node ${RED_NODE}"
		echo "binaries:    ${PROV_SHAS:-not recorded}"
		echo "console:     ${NAYLAMP_GATE_CONSOLE:-not named}"
		echo "expected:    ${EXPECTED:-not recorded}"
		echo "verdicts:    ${VERDICTS# }"
		echo
		echo "make clean keeps a folder that has this file. It is written when a run"
		echo "fails too. Remove it by hand when nothing cites the run any more."
		echo "\"p1.sh seals\" names the runs that a newer one replaces, which is one"
		echo "that expected the same checks and passed them all, and removes nothing."
	} > "${OUT_LOCAL}/SEALED"
	SEALED_THIS_RUN=1
	SELLO_ESCRITO_AQUI=1
	note "sealed the artifact: ${OUT_LOCAL}/SEALED"
}

# The seal is finished in cleanup. phase_hygiene writes it before P1.hygiene has
# its own verdict, so a complete run would show one verdict less than it
# expected, the same as one that was killed there. Finished here, a complete run
# has both counts equal and a killed one is short.
completa_el_sello() {
	# Only when this run wrote it. SEALED_THIS_RUN is also 1 for a seal that was
	# already there.
	[ "${SELLO_ESCRITO_AQUI}" -eq 1 ] || return 0
	[ -f "${OUT_LOCAL}/SEALED" ] || return 0
	# One form of name only. A rehearsal never gets here, because seal_artifact
	# returns at once with NAYLAMP_P1_LOCAL=1.
	case "${OUT_LOCAL}" in
		"${OUT_DIR}/p1-${RUN_ID}") ;;
		*)
			echo "gate: the seal was written but NOT completed: ${OUT_LOCAL} is not p1-${RUN_ID}" >&2
			return 0 ;;
	esac
	local esperada marca linea vistas
	# A SEALED.a-medias left by a process that died while it wrote is
	# removed first. The seal keeps make clean away from this folder, so
	# nobody else would remove it.
	rm -f -- "${OUT_DIR}/p1-${RUN_ID}/SEALED.a-medias"
	esperada="$(grep -m1 '^expected:' "${OUT_DIR}/p1-${RUN_ID}/SEALED" 2>/dev/null)"
	marca="$(date -u '+%Y-%m-%dT%H:%M:%SZ')"
	# The new text is written beside the seal, checked, and then moved over it
	# in one step. An edit in place that died half way would leave a seal that
	# still stops make clean and has lost what it said.
	#
	# It is written with a redirection. In bash 3.2 a `case` inside `$( )` is a
	# syntax error that `bash -n` does not see, and the script goes on with the
	# wrong text and status 0.
	#
	# `|| [ -n "${linea}" ]` keeps a last line that has no line feed. `read`
	# returns false on it, and the count of lines below would not show the loss,
	# because the line `closed:` makes up for it.
	vistas=0
	{
		while IFS= read -r linea || [ -n "${linea}" ]; do
			case "${linea}" in
				verdicts:*)
					vistas=$((vistas + 1))
					printf 'verdicts:    %s\n' "${VERDICTS# }"
					printf 'closed:      %s\n' "${marca}" ;;
				closed:*) ;;
				*) printf '%s\n' "${linea}" ;;
			esac
		done < "${OUT_DIR}/p1-${RUN_ID}/SEALED"
	} > "${OUT_DIR}/p1-${RUN_ID}/SEALED.a-medias"
	# A seal with no line `verdicts:` is left as it was, and a message says so.
	#
	# The order matters. First, whether the new file was written at all: with a
	# folder that cannot be written the loop does not run, and asking for the
	# verdicts first would blame the seal. Then what it holds, and last whether
	# it agrees. The line `expected:` has to stay byte for byte the same,
	# because `seals` compares it between two seals.
	if [ ! -s "${OUT_DIR}/p1-${RUN_ID}/SEALED.a-medias" ]; then
		# The seal stays as it was, with no line `closed:`, and no
		# SEALED.a-medias is left. Row 12 of gate/sello-test.sh checks both.
		rm -f -- "${OUT_DIR}/p1-${RUN_ID}/SEALED.a-medias"
		echo "gate: the seal could not be completed; it keeps the verdicts phase_hygiene wrote" >&2
		echo "gate: nothing could be written beside it, so that seal now looks like one of an older version, which did not finish them" >&2
	elif [ "${vistas}" -eq 0 ]; then
		# No line `verdicts:`, so there is nothing to finish. Row 13 of
		# gate/sello-test.sh.
		rm -f -- "${OUT_DIR}/p1-${RUN_ID}/SEALED.a-medias"
		echo "gate: the seal has no verdicts line, so it was left as it was" >&2
	elif [ "$(grep -m1 '^expected:' "${OUT_DIR}/p1-${RUN_ID}/SEALED.a-medias" 2>/dev/null)" = "${esperada}" ] \
		&& [ "$(grep -c '' "${OUT_DIR}/p1-${RUN_ID}/SEALED.a-medias" 2>/dev/null)" -ge "$(grep -c '' "${OUT_DIR}/p1-${RUN_ID}/SEALED" 2>/dev/null)" ]; then
		mv -f -- "${OUT_DIR}/p1-${RUN_ID}/SEALED.a-medias" "${OUT_DIR}/p1-${RUN_ID}/SEALED"
	else
		rm -f -- "${OUT_DIR}/p1-${RUN_ID}/SEALED.a-medias"
		echo "gate: the seal could not be completed; it keeps the verdicts phase_hygiene wrote" >&2
		echo "gate: the rewrite did not match the seal it came from, so it was not used" >&2
	fi
}

# seal_line <folder> <name>: what a line of its seal says.
seal_line() { sed -n "s/^$2: *//p" "$1/SEALED" 2>/dev/null | head -n 1; }

# seal_passes <folder>: whether the seal is of a run that ended and passed every
# check that it expected.
seal_passes() {
	local id verdicts
	[ -n "$(seal_line "$1" closed)" ] && [ -n "$(seal_line "$1" expected)" ] || return 1
	verdicts=" $(seal_line "$1" verdicts) "
	for id in $(seal_line "$1" expected); do
		case "${verdicts}" in
			*" ${id}=fail "*|*" ${id}=none "*) return 1 ;;
			*" ${id}=pass "*) ;;
			*) return 1 ;;
		esac
	done
}

# unsealed_iron_artifacts looks for outputs that the next `make clean` would
# remove. phase_hygiene checks the hosts, and this checks this machine. It runs
# after the seal, so a run checks its own.
#
# It prints how many outputs it looked at and then the ones without a seal. The
# number lets the caller say something true when there were none: "all of them
# are sealed" over an empty folder would read as the real thing. It comes
# through the output because the callers use a command substitution, where a
# variable would be lost. A rehearsal is not counted.
unsealed_iron_artifacts() {
	local d b out="" seen=0
	if [ -d "${OUT_DIR}" ]; then
		for d in "${OUT_DIR}"/*; do
			[ -d "${d}" ] || continue
			b="$(basename "${d}")"
			is_iron_artifact "${b}" || continue
			# RUNNING is left out, as in seal_artifact.
			[ -n "$(ls -A "${d}" 2>/dev/null | grep -vx RUNNING)" ] || continue
			seen=$((seen + 1))
			[ -e "${d}/SEALED" ] && continue
			out="${out} ${b}"
		done
	fi
	printf '%s%s' "${seen}" "${out}"
}

cleanup() {
	local rc=$?
	set +e
	# The marker goes last. Between removing it and writing the seal the folder
	# would have neither, and a `make clean` could remove it.
	if [ "${HOSTS_REACHABLE}" -eq 1 ] && [ "${UPLOADED}" -eq 1 ]; then
		echo "gate: the run is ending with material still on the hosts; P1.hygiene is what removes it and it did not complete" >&2
		# The command that is printed has the prefix written out and the run id
		# added, as the real one does, because it is meant to be pasted.
		echo "gate: remove it by hand with: for h in \$(echo \${NAYLAMP_GATE_HOSTS} | tr , ' '); do ssh -i \${NAYLAMP_GATE_KEY} \${NAYLAMP_GATE_USER:-ubuntu}@\$h 'rm -rf ~/naylamp-p1-${RUN_ID}'; done" >&2
		echo "gate: and on this machine: rm -rf ${TMPDIR:-/tmp}/naylamp-p1-mut-${RUN_ID}" >&2
		if [ "${NAYLAMP_P1_LOCAL:-}" = 1 ]; then
			echo "gate: and the rehearsal fleet: rm -rf ${OUT_DIR}/p1-local-fleet-${RUN_ID}" >&2
		fi
	elif [ "${RUN_STARTED}" -eq 1 ] && [ "${HOSTS_REACHABLE}" -eq 0 ]; then
		echo "gate: no host was ever confirmed reachable, so nothing was uploaded and there is nothing to remove" >&2
	fi
	# phase_hygiene writes the seal first, so that the run can check it.
	# This one is for the runs that do not get that far, so that they keep
	# what they wrote.
	seal_artifact
	completa_el_sello
	retira_running
	if ! emit_final_verdict; then
		[ "${rc}" -eq 0 ] && rc=1
	fi
	exit "${rc}"
}
trap cleanup EXIT INT TERM

# ---- the hosts ----

require_hosts_reachable() {
	local n rc=0 unreachable=""
	for n in "${NODE_IDS[@]}"; do
		if [ "${NAYLAMP_P1_LOCAL:-}" = 1 ]; then
			run_on "$n" true >/dev/null 2>&1 && rc=0 || rc=$?
		else
			ssh -o BatchMode=yes -o ConnectTimeout=10 "${SSH_OPTS[@]}" \
				"${NAYLAMP_GATE_USER}@${HOSTS[$n]}" true >/dev/null 2>&1 && rc=0 || rc=$?
		fi
		if [ "${rc}" -eq 0 ]; then
			note "reach: node ${n} (${HOSTS[$n]}) answers"
		else
			unreachable="${unreachable} ${n}(${HOSTS[$n]})"
		fi
	done
	if [ -n "${unreachable}" ]; then
		stop "unreachable host(s):${unreachable}. Check that the machines are started and that NAYLAMP_GATE_HOSTS has their public addresses, which change each time they start."
	fi
	HOSTS_REACHABLE=1
	note "reach: all three hosts answer"
}

# run_test <node> <remote binary name> <selector> <timeout> <extra args...>
#
# Both streams are kept. PASS goes to stdout, while "testing: warning: no tests
# to run" and "panic: test timed out" go to stderr. The variables of the sweep
# are refused on the host before the binary runs.
run_test() {
	local n="$1" bin="$2" sel="$3" tmo="$4"
	shift 4
	run_on "$n" "cd ~/${REMOTE_DIR} && pwd -P && for v in ${REFUSED_VARS}; do
		if [ -n \"\${!v:-}\" ]; then echo \"host: \$v is set on this host and can decide the size of the sweep\" >&2; exit 3; fi
	done && ./${bin} -test.run '${sel}' -test.v -test.timeout ${tmo} $*" 2>&1
}

# refused_on_host <file>: whether the host refused to run because one of those
# variables is set there. That is this gate working, and not a failed check.
refused_on_host() {
	grep -q 'is set on this host and can decide the size of the sweep' "$1"
}

# ---- the texts of the failures, in one table ----
#
# The checks and the mutations read the same table. If each had its own
# patterns, a wrong one in the checks would not show, because the mutation would
# still be found with the other.
#
# A wrong entry would then be wrong for both, so P1.pre runs the table over
# eighteen lines with a known verdict. Some of them come from the output of real
# mutations and most are written after the messages of the tests, because no
# mutation here turns every check red. What this shows is that each pattern
# matches the form of its message.
failure_re() {
	case "$1" in
		P1.exact|P1.point.exact)   printf 'index set mismatch' ;;
		P1.ledger|P1.point.ledger) printf 'count mismatch' ;;
		P1.reach|P1.point.reach)   printf '(expected as closest match|expected to exist but query returned nothing|query for id [0-9]+ failed)' ;;
		P1.point.shape)            printf '(returned [0-9]+ ids, want|id [0-9]+ returned more than once|id [0-9]+ was returned but is not live|queries failed the shape check|degenerate query at k=[0-9]+ (failed|over))' ;;
		P1.point.floor)            printf 'recall@[0-9]+ = [0-9.]+ at [0-9]+ live, want' ;;
		P1.point.query)            printf 'query [0-9]+ failed' ;;
		# A name without an entry must not match nothing in silence. It gets a
		# pattern that cannot occur, and the control in P1.pre fails on it.
		*)                         printf '__no_pattern_for_this_verdict__' ;;
	esac
}

# ---- reading the output ----
#
# The sweep: its line with the number of seeds comes from t.Logf, which is
# printed for a passing test only with -test.v. The line has to be there, and
# the number has to be the one in the source.
#
# The recall: a -test.run that matches nothing exits 0, like a test that passed.
# So the line with the recall has to be there and be above the floor.
#
# There are four forms of that line:
#   recall@%d over %d queries = %.3f
#   recall@%d at scale (n=%d, dim=%d, %d queries) = %.3f
#   recall@%d at LARGE scale (n=%d, dim=%d, %d queries) = %.3f
#   P1.point.floor: recall@%d = %.4f over %d queries at %d live, floor %.2f
# recall_value takes the last number of the first three, and the one after the
# equals sign of the fourth.

sweep_seeds_in_output() {
	sed -n 's/.*all \([0-9][0-9]*\) seeds passed .*/\1/p' "$1" | tail -1
}

recall_value() {
	# $1 file, $2 the anchor that identifies the line
	case "$2" in
		P1.point.floor)
			sed -n 's/.*P1\.point\.floor: recall@[0-9]* = \([0-9.][0-9.]*\) over .*/\1/p' "$1" 2>/dev/null | tail -1
			;;
		*)
			# Without `|| true`, a line that is missing would make grep exit 1,
			# and with pipefail and set -e the script would end here, in the
			# very case this has to report.
			{ grep -F "$2" "$1" 2>/dev/null || true; } | sed -n 's/.*= \([0-9.][0-9.]*\)[[:space:]]*$/\1/p' | tail -1
			;;
	esac
}

above_floor() {
	# $1 value, $2 floor. Returns 0 when the value parses and clears the floor.
	[ -n "$1" ] || return 1
	awk -v v="$1" -v f="$2" 'BEGIN { exit !(v + 0 >= f + 0) }'
}

# ---- numbers read from the source ----
#
# They are read and not repeated here. The number of seeds is looked for inside
# its function. The constants of the point test are outside any function, so
# they are looked for by name inside their const block.
declared_seeds() {
	awk '/^func /{f=0} /^func TestDST_ManySeeds\(/{f=1} f && /^[[:space:]]*numSeeds := [0-9]+$/{print $3; exit}' \
		"${REPO_DIR}/engine/dst/dst_test.go" 2>/dev/null || true
}

declared_const() {
	awk -v want="$1" '$1 == want && $2 == "=" { gsub(/[^0-9.]/, "", $3); print $3; exit }' \
		"${REPO_DIR}/engine/dst/point_test.go" 2>/dev/null || true
}

# ---- P1.pre ------------------------------------------------------------------

phase_pre() {
	note "P1.pre: checks made here, before any host is used"
	begin_check

	local var
	for var in ${REFUSED_VARS}; do
		if [ -n "${!var:-}" ]; then
			stop "P1.pre: ${var} is set to ${!var}, and it can change the size of the sweep. Unset it and run this again"
		fi
	done
	pass "P1.pre: none of the sweep variables is set locally (${REFUSED_VARS})"

	local seeds
	seeds="$(declared_seeds)"
	if [ -n "${seeds}" ]; then
		note "P1.pre: the sweep is ${seeds} seeds, as TestDST_ManySeeds sets it"
	else
		fail "P1.pre: the number of seeds could not be read from TestDST_ManySeeds"
	fi

	local built live pdim pk pq
	built="$(declared_const pointBuilt)"; live="$(declared_const pointLive)"
	pdim="$(declared_const pointDim)"; pk="$(declared_const pointK)"; pq="$(declared_const pointQueries)"
	if [ -n "${built}" ] && [ -n "${live}" ] && [ -n "${pdim}" ] && [ -n "${pk}" ] && [ -n "${pq}" ]; then
		note "P1.pre: the point test builds ${built}, keeps ${live} live, at dim=${pdim} k=${pk} over ${pq} queries, as engine/dst/point_test.go sets it"
	else
		fail "P1.pre: the constants of the point test could not be read from engine/dst/point_test.go"
	fi

	# Each selector has to select one test. This asks the local binaries, before
	# anything is uploaded.
	local sel bin n
	for sel in "${RUN_SWEEP}:${DST_NATIVE}" "${RUN_POINT}:${DST_NATIVE}" \
		"${RUN_R500}:${HNSW_NATIVE}" "${RUN_R5K}:${HNSW_NATIVE}" "${RUN_R50K}:${HNSW_NATIVE}"; do
		bin="${sel##*:}"
		sel="${sel%:*}"
		n="$(list_local "${bin}" "${sel}")"
		if [ "${n}" = 1 ]; then
			pass "P1.pre: ${sel} selects exactly one test"
		else
			fail "P1.pre: ${sel} selects ${n} tests and must select exactly one"
		fi
	done

	# ---- the list itself ----
	#
	# The checks above count tests, and the second negative check below expects
	# a count of zero. A binary that cannot run also gives zero. So here a
	# selector that matches everything has to give more than one, and if it does
	# not, the binary is what is wrong.
	local alive
	alive="$(list_local "${DST_NATIVE}" '.')"
	if [ "${alive}" -gt 1 ]; then
		pass "P1.pre: a selector that matches everything selects ${alive} tests, so the list of tests works"
	else
		fail "P1.pre: a selector that matches everything selects ${alive} tests, so the list of tests does not work and no count below says anything"
	fi

	# ---- the table of failures, line by line ----
	#
	# The checks and the mutations share the table, so a wrong entry would be
	# wrong in both. Each line below has the verdict it must get. A few come
	# from the output of mutations and the rest are written after the
	# messages of point_test.go. The last four must not match: three are
	# lines of a passing run, and the other asks for a verdict that is not in
	# the table. The two of the floor differ only in "over ... floor" and
	# "at ... want".
	#
	# The lines carry no file name or line number. The patterns do not look at
	# them, and they change with every edit of the test.
	local line lbl want got bad=0
	while IFS='|' read -r lbl want line; do
		[ -z "${lbl}" ] && continue
		if printf '%s\n' "${line}" | grep -qE "$(failure_re "${lbl}")"; then got=match; else got=no; fi
		if [ "${got}" != "${want}" ]; then
			fail "P1.pre: the failure table is wrong for ${lbl}: expected ${want} and got ${got} on: ${line}"
			bad=1
		fi
	done <<'FIXTURE'
P1.reach|match|    seed 4 failed: step 600: id 67 expected as closest match, got id 36
P1.ledger|match|    seed 1 failed: step 200: count mismatch: engine has 74, oracle expects 55
P1.exact|match|    seed 1 failed: step 200: index set mismatch: the index holds 19 ids the oracle does not expect ([3 15] plus 9 more), the oracle expects 0 ids the index does not hold ([])
P1.point.shape|match|    P1.point.shape: degenerate query at k=1000 over 999 live: returned 1000 ids, want min(k, live) = 999
P1.point.shape|match|    P1.point.shape: query 3 at k=10 over 50000 live: id 7 returned more than once
P1.point.shape|match|    P1.point.shape: query 3 at k=10 over 50000 live: id 7 was returned but is not live
P1.point.shape|match|    P1.point.shape: 12 queries failed the shape check, 5 of them printed above
P1.point.shape|match|    P1.point.shape: degenerate query at k=50001 failed: vector: bad dimension
P1.point.floor|match|    P1.point.floor: recall@10 = 0.4700 at 50000 live, want >= 0.95
P1.point.exact|match|    P1.point.exact: index set mismatch: the index holds 3 ids the oracle does not expect ([1 2 3]), the oracle expects 0 ids the index does not hold ([])
P1.point.ledger|match|    P1.point.ledger: count mismatch: engine has 74, oracle expects 55
P1.point.reach|match|    P1.point.reach: id 5 expected to exist but query returned nothing
P1.point.reach|match|    P1.point.reach: query for id 5 failed: vector: bad dimension
P1.point.query|match|    P1.point.query: query 3 failed: vector: bad dimension
P1.point.floor|no|    P1.point.floor: recall@10 = 0.9900 over 50 queries at 50000 live, floor 0.95
P1.point.shape|no|    P1.point.shape: 50/50 queries returned min(k, live) distinct live ids at k=10, 0.62s with the brute force inside
P1.point.reach|no|    P1.point.reach: swept 50000 live ids, 20.95s
P1.nosuchverdict|no|    anything at all
FIXTURE
	if [ "${bad}" -eq 0 ]; then
		# Not every line of the table is captured output, so the message speaks
		# of lines and not of real failures.
		pass "P1.pre: the table of failures gives the expected answer on every line it is tested with"
	fi

	# ---- negative check 1: the refusal works ----
	# The same loop runs in a subshell with the variable set, and has to stop.
	if ( NAYLAMP_DST_SEEDS=1 bash -c '
		for v in '"${REFUSED_VARS}"'; do
			if [ -n "${!v:-}" ]; then exit 1; fi
		done
		exit 0' ) ; then
		fail "P1.pre: with NAYLAMP_DST_SEEDS set the run is not refused"
	else
		pass "P1.pre: with NAYLAMP_DST_SEEDS set the run is refused"
	fi

	# ---- negative check 2: -test.list works ----
	# A selector that matches nothing has to give zero. Otherwise the check
	# above could pass because -test.list always prints something.
	n="$(list_local "${DST_NATIVE}" '^TestThisNameDoesNotExistInThisTree$')"
	if [ "${n}" != 0 ]; then
		fail "P1.pre: a selector that matches no test selects ${n}, so the counts above say nothing"
	elif [ "${alive}" -gt 1 ]; then
		pass "P1.pre: a selector that matches no test selects none"
	else
		# With a binary that cannot run, a zero here says nothing, so this check
		# does not pass.
		fail "P1.pre: a selector that matches no test selects none, which says nothing when the list of tests does not work"
	fi

	end_check P1.pre
	[ "$(verdict_of P1.pre)" = pass ] || stop "P1.pre failed, and nothing else runs without it"
}

# list_local <binary> <selector>: how many tests that selector picks. The binary
# has to be a native one. The ones for the hosts cannot run on this machine, and
# every count would be zero.
list_local() {
	local n
	n="$("$1" -test.list "$2" 2>/dev/null | grep -cE '^Test')" || n=0
	printf '%s' "${n}"
}

# list_remote <node> <remote binary> <selector>: the same question to the binary
# that is going to run. P1.pre asks the native one, which has the same source
# and not the same bytes.
list_remote() {
	local n
	n="$(run_on "$1" "cd ~/${REMOTE_DIR} && ./$2 -test.list '$3' 2>/dev/null | grep -cE '^Test'" 2>/dev/null)" || n=0
	printf '%s' "${n}"
}

# ---- P1.provenance -----------------------------------------------------------

phase_provenance() {
	note "P1.provenance: the tree of this run, and the hosts it runs on"
	begin_check

	# The commit and the time of this run. Both reads of git keep their status.
	# With set -e a git that fails would end the script here without saying why.
	# A run that cannot say which tree it ran stops, so that an empty commit
	# does not reach the output.
	local sha dirty rc
	sha="$(cd "${REPO_DIR}" && git rev-parse HEAD)" && rc=0 || rc=$?
	if [ "${rc}" -ne 0 ]; then
		fail "P1.provenance: the commit of ${REPO_DIR} could not be read (git exited ${rc})"
		end_check P1.provenance
		stop "P1.provenance failed, and nothing else runs without it"
	fi
	dirty="$(cd "${REPO_DIR}" && git status --porcelain | wc -l | tr -d ' ')" && rc=0 || rc=$?
	if [ "${rc}" -ne 0 ]; then
		fail "P1.provenance: the working tree state of ${REPO_DIR} could not be read (git exited ${rc})"
		end_check P1.provenance
		stop "P1.provenance failed, and nothing else runs without it"
	fi
	PROV_HEAD="${sha}"
	PROV_DIRTY="${dirty}"
	note "P1.provenance: HEAD ${sha}"
	note "P1.provenance: working tree entries not committed: ${dirty}"
	note "P1.provenance: run id ${RUN_ID}, started $(date -u '+%Y-%m-%dT%H:%M:%SZ')"
	if [ "${dirty}" != 0 ]; then
		if [ "${NAYLAMP_P1_LOCAL:-}" = 1 ]; then
			note "P1.provenance: the working tree has ${dirty} uncommitted entries, which a rehearsal accepts"
		else
			fail "P1.provenance: the working tree has ${dirty} uncommitted entries, so the binaries of this run come from no commit"
		fi
	else
		pass "P1.provenance: the tree is clean at ${sha}"
	fi

	# SSH_OPTS accepts a host key it has not seen and refuses one that changed.
	# Without a known_hosts file no key is known, so a different machine behind
	# the same address would not be noticed. That the private key is accepted
	# still shows that the host has its public half.
	if [ -s "${HOME}/.ssh/known_hosts" ]; then
		note "P1.provenance: ~/.ssh/known_hosts exists, so a changed host key would be rejected"
	else
		note "P1.provenance: there is no ~/.ssh/known_hosts on this machine, so a host key that changed would not be noticed"
	fi

	local n d first="" same=1
	for n in "${NODE_IDS[@]}"; do
		run_on "$n" "mkdir -p ~/${REMOTE_DIR}" || { fail "P1.provenance: could not create the working directory on node ${n}"; end_check P1.provenance; return; }
		copy_to "$n" "${DST_BIN}" "${REMOTE_DIR}/p1-dst.test" || { fail "P1.provenance: could not upload the dst binary to node ${n}"; end_check P1.provenance; return; }
		copy_to "$n" "${HNSW_BIN}" "${REMOTE_DIR}/p1-hnsw.test" || { fail "P1.provenance: could not upload the hnsw binary to node ${n}"; end_check P1.provenance; return; }
		run_on "$n" "chmod +x ~/${REMOTE_DIR}/p1-dst.test ~/${REMOTE_DIR}/p1-hnsw.test"
		UPLOADED=1
		d="$(run_on "$n" "cd ~/${REMOTE_DIR} && sha256sum p1-dst.test p1-hnsw.test | awk '{print \$1}' | tr '\n' ' '")"
		note "P1.provenance: node ${n} carries ${d}"
		if [ -z "${first}" ]; then first="${d}"; elif [ "${d}" != "${first}" ]; then same=0; fi
	done
	PROV_SHAS="${first}"
	# The selectors again, now with the binaries that are going to run.
	local k
	for k in "${RUN_SWEEP}:p1-dst.test" "${RUN_POINT}:p1-dst.test" \
		"${RUN_R500}:p1-hnsw.test" "${RUN_R5K}:p1-hnsw.test" "${RUN_R50K}:p1-hnsw.test"; do
		d="$(list_remote "${RED_NODE}" "${k##*:}" "${k%:*}")"
		if [ "${d}" = 1 ]; then
			note "P1.provenance: ${k%:*} selects exactly one test on the uploaded binary too"
		else
			fail "P1.provenance: ${k%:*} selects ${d} tests on the uploaded binary, and P1.pre said one on the native build"
		fi
	done

	if [ "${same}" -eq 1 ]; then
		pass "P1.provenance: the three hosts carry byte identical binaries (${first})"
	else
		fail "P1.provenance: the three hosts do not carry the same binaries"
	fi

	# The three hosts run the same binary over the same seeds in one thread, so
	# they must give the same numbers. A difference means a broken machine or
	# another binary, and the second is already covered by the sha256.
	note "P1.provenance: with the same binary and the same seeds, the three hosts can only disagree if a machine fails"

	end_check P1.provenance
	[ "$(verdict_of P1.provenance)" = pass ] || stop "P1.provenance failed, and nothing else runs without it"
}

# ---- the sweep: P1.exact, P1.ledger, P1.reach --------------------------------

phase_sweep() {
	note "P1.exact, P1.ledger, P1.reach: the seeded sweep, on all three hosts"
	begin_check
	local seeds n out ok_exact=1 ok_ledger=1 ok_reach=1 got
	seeds="$(declared_seeds)"

	for n in "${NODE_IDS[@]}"; do
		out="${OUT_LOCAL}/sweep-node${n}.txt"
		if run_test "$n" p1-dst.test "${RUN_SWEEP}" "${SWEEP_TIMEOUT}" > "${out}"; then
			got="$(sweep_seeds_in_output "${out}")"
			if [ -z "${got}" ]; then
				# A run that passed and has no line with the number of seeds
				# does not say what it ran.
				fail "P1.exact/ledger/reach: node ${n} passed but printed no 'all N seeds passed' line, so it is not known how many ran"
				ok_exact=0; ok_ledger=0; ok_reach=0
			elif [ "${got}" != "${seeds}" ]; then
				fail "P1.exact/ledger/reach: node ${n} ran ${got} seeds and the source declares ${seeds}"
				ok_exact=0; ok_ledger=0; ok_reach=0
			else
				note "P1.*: node ${n} swept ${got} seeds"
			fi
		else
			# The three checks share one run, and the text of the message says
			# which one failed. The sweep stops at the first violation, so the
			# other two did not run, and that is not a pass.
			if grep -qE "$(failure_re P1.exact)" "${out}"; then
				fail "P1.exact: node ${n} red, clause (i): $(grep -m1 -E "$(failure_re P1.exact)" "${out}")"
				ok_exact=0; ok_ledger=0; ok_reach=0; not_run P1.ledger P1.reach
			elif grep -qE "$(failure_re P1.ledger)" "${out}"; then
				fail "P1.ledger: node ${n} red, harness bookkeeping: $(grep -m1 -E "$(failure_re P1.ledger)" "${out}")"
				ok_ledger=0; ok_exact=0; ok_reach=0; not_run P1.exact P1.reach
			elif grep -qE "$(failure_re P1.reach)" "${out}"; then
				fail "P1.reach: node ${n} red, clause (ii): $(grep -m1 -E "$(failure_re P1.reach)" "${out}")"
				ok_reach=0; ok_exact=0; ok_ledger=0; not_run P1.exact P1.ledger
			elif refused_on_host "${out}"; then
				fail "P1.exact/ledger/reach: node ${n} refused to run, because a sweep variable is set in the environment of that host"
				not_run P1.exact P1.ledger P1.reach
				ok_exact=0; ok_ledger=0; ok_reach=0
			elif grep -q 'test timed out' "${out}"; then
				fail "P1.exact/ledger/reach: node ${n} ran out of time at ${SWEEP_TIMEOUT}, which says nothing of any clause"
				ok_exact=0; ok_ledger=0; ok_reach=0
			else
				fail "P1.exact/ledger/reach: node ${n} failed with a message this gate does not know. The output is in ${out}"
				ok_exact=0; ok_ledger=0; ok_reach=0
			fi
			break
		fi
	done

	# A none written by not_run is not replaced. verdict_of also answers none
	# for a check that has no verdict yet, so the registry is read directly.
	local id v
	for id in P1.exact P1.ledger P1.reach; do
		case "${VERDICTS}" in *" ${id}=none "*) continue ;; esac
		case "${id}" in
			P1.exact)  v="${ok_exact}" ;;
			P1.ledger) v="${ok_ledger}" ;;
			P1.reach)  v="${ok_reach}" ;;
		esac
		if [ "${v}" -eq 1 ]; then record_verdict "${id}" pass; else record_verdict "${id}" fail; fi
	done
	CHECK_FAILED=0
}

# ---- the three recall points ----
#
# Each has a verdict of its own, so that one that fails is not hidden by
# two that pass.

phase_recall() {
	local id sel anchor floor n out v
	for id in \
		"P1.recall.500:${RUN_R500}:recall@10 over:0.95" \
		"P1.recall.5k:${RUN_R5K}:recall@10 at scale:0.95" \
		"P1.recall.50k:${RUN_R50K}:recall@10 at LARGE scale:0.95"; do
		sel="$(echo "${id}" | cut -d: -f2)"
		anchor="$(echo "${id}" | cut -d: -f3)"
		floor="$(echo "${id}" | cut -d: -f4)"
		id="$(echo "${id}" | cut -d: -f1)"
		note "${id}: ${sel} on all three hosts"
		begin_check
		for n in "${NODE_IDS[@]}"; do
			out="${OUT_LOCAL}/$(echo "${id}" | tr . -)-node${n}.txt"
			if run_test "$n" p1-hnsw.test "${sel}" "${RECALL_TIMEOUT}" > "${out}"; then
				v="$(recall_value "${out}" "${anchor}")"
				if above_floor "${v}" "${floor}"; then
					note "${id}: node ${n} = ${v}"
				else
					fail "${id}: node ${n} passed but its recall line is missing or does not parse above ${floor} (read: '${v}'), so it is not known whether the test ran"
				fi
			elif refused_on_host "${out}"; then
				fail "${id}: node ${n} refused to run, because a sweep variable is set in the environment of that host"
			elif grep -q 'test timed out' "${out}"; then
				fail "${id}: node ${n} TIMED OUT at ${RECALL_TIMEOUT}"
			else
				fail "${id}: node ${n} red. $(grep -m1 -E 'recall.*want|FAIL' "${out}" || echo 'see '"${out}")"
			fi
		done
		end_check "${id}"
	done
}

# ---- the point test: five verdicts ----
#
# The five come from one run over one collection, because clause (iii) is about
# any one collection: the shape of the answers on one and the recall on another
# would not show it.
#
# The test puts a label on every line, so the verdict goes by the label. It uses
# t.Errorf for the five, so one that fails does not stop the others. Four errors
# do stop it, and belong to none of the five: a corpus that differs from the one
# of package hnsw, CreateCollection, Upsert and Delete. After one of those the
# five did not run.

phase_point() {
	local n out v ok=1
	local ids="P1.point.ledger P1.point.exact P1.point.reach P1.point.shape P1.point.floor"
	note "P1.point.*: the three clauses together, through the API, at the top of the point, on all three hosts"
	for n in "${NODE_IDS[@]}"; do
		out="${OUT_LOCAL}/point-node${n}.txt"
		# The exit status counts. A run that ends in FAIL with a text this
		# script does not know is a failure.
		local rc=0
		run_test "$n" p1-dst.test "${RUN_POINT}" "${POINT_TIMEOUT}" > "${out}" || rc=$?

		if grep -q 'test timed out' "${out}"; then
			fail "P1.point.*: node ${n} ran out of time at ${POINT_TIMEOUT}, which says nothing of any clause"
			ok=0
			continue
		fi
		if refused_on_host "${out}"; then
			fail "P1.point.*: node ${n} refused to run, because a sweep variable is set in the environment of that host"
			not_run ${ids}
			ok=0
			continue
		fi
		# The four errors that stop the test, by their prefix followed by a
		# space, which the five labels do not have.
		if grep -qE 'point_test\.go:[0-9]+: P1\.point: (corpus digest is|CreateCollection|Upsert|Delete)' "${out}"; then
			fail "P1.point.*: node ${n} stopped before the clauses ran: $(grep -m1 -E 'P1\.point: (corpus digest is|CreateCollection|Upsert|Delete)' "${out}")"
			not_run ${ids}
			ok=0
			continue
		fi
		local id label
		for id in ${ids}; do
			label="${id}"
			# The pattern is the one the mutations use. The .* is there
			# because the check of the shape writes more text between the
			# label and the message.
			if grep -qE "${label}: .*$(failure_re "${label}")" "${out}"; then
				fail "${id}: node ${n} red. $(grep -m1 -E "${label}: " "${out}" | sed 's/^[[:space:]]*//')"
				ok=0
			fi
		done
		# P1.point.query is a sixth label and not a clause of the property.
		# Query fails only on a wrong dimension or on k below one, and both are
		# constants here, so it is reported as a failure of the test itself.
		if grep -qE "P1\.point\.query: .*$(failure_re P1.point.query)" "${out}"; then
			fail "P1.point.*: node ${n} failed in the query itself, before any clause: $(grep -m1 -E 'P1\.point\.query: ' "${out}" | sed 's/^[[:space:]]*//')"
			ok=0
		fi
		# The line of the floor is printed whether it passes or not, so its
		# absence means that the test did not get there.
		v="$(recall_value "${out}" P1.point.floor)"
		if above_floor "${v}" "$(declared_const pointFloor)"; then
			note "P1.point.floor: node ${n} = ${v}"
		else
			fail "P1.point.floor: node ${n} has no parsable floor line above the declared floor (read: '${v}')"
			ok=0
		fi
		if [ "${rc}" -ne 0 ] && [ "${ok}" -eq 1 ]; then
			fail "P1.point.*: node ${n} exited ${rc} with a message that none of the five checks has"
			ok=0
		fi
		if grep -q 'P1.point.reach: swept' "${out}"; then
			note "P1.point.reach: node ${n} $(grep -m1 'P1.point.reach: swept' "${out}" | sed 's/.*P1.point.reach: //')"
		else
			fail "P1.point.reach: node ${n} printed no sweep line, so it is not known whether every live id was looked for"
			ok=0
		fi
	done
	local id
	if [ "${ok}" -eq 1 ]; then
		for id in ${ids}; do record_verdict "${id}" pass; done
		pass "P1.point.*: the five verdicts are green on all three hosts"
	else
		# As in the sweep: verdict_of also answers none for a check with no
		# verdict yet, so the registry is read directly. What not_run wrote
		# stays, and the rest records its fail.
		for id in ${ids}; do
			case "${VERDICTS}" in
				*" ${id}=none "*) ;;
				*) record_verdict "${id}" fail ;;
			esac
		done
	fi
}

# ---- the mutations ----
#
# Each row breaks one thing in a copy outside the repository, runs only the
# check that should see it, and expects it to fail. A row that passes means
# that the check defends nothing. The copy is compiled first: a compile error
# is a NO-BUILD, and a run that ends on its limit is a TIMEOUT. Neither is a
# failed check.
#
# A row can also ask for a check that must keep passing. Row 4 does: the recall
# falls in its four places and the sweep still passes.
#
# They run on one host and not on three. The message about reachability names
# one id, and the row asks for the kind of message and not for that id.

mutate() {
	# mutate <copy root> <name>. Each edit counts its matches, so a mutation
	# whose target has moved fails and is not applied to nothing.
	python3 - "$1" "$2" <<'PYEOF'
import sys, os
root, mut = sys.argv[1], sys.argv[2]
def sub(path, old, new, n=1):
    s = open(path, encoding='utf-8').read()
    assert s.count(old) == n, (path, s.count(old), old[:60])
    open(path, 'w', encoding='utf-8').write(s.replace(old, new))
hnsw = os.path.join(root, 'hnsw')
nay = os.path.join(root, 'naylamp')
if mut == 'sinreparar':
    sub(os.path.join(hnsw, 'delete.go'), '\t\tidx.repairNeighborhood(neighbors, layer)\n', '')
elif mut == 'fuga':
    sub(os.path.join(nay, 'operations.go'),
        '\tif err := c.store.Delete(id); err != nil {\n\t\treturn err\n\t}\n\tc.index.Delete(id)\n\treturn nil',
        '\tc.index.Delete(id)\n\treturn nil')
elif mut == 'fantasma':
    sub(os.path.join(nay, 'operations.go'), '\tc.index.Delete(id)\n', '')
elif mut == 'ef18':
    sub(os.path.join(hnsw, 'hnsw.go'), '\tDefaultEfSearch = 300', '\tDefaultEfSearch = 18')
elif mut == 'relleno':
    sub(os.path.join(hnsw, 'search.go'),
        '\tif k < len(found) {\n\t\tfound = found[:k]\n\t}\n',
        '\tif k < len(found) {\n\t\tfound = found[:k]\n\t}\n'
        '\tfor len(found) > 0 && len(found) < k {\n\t\tfound = append(found, found[len(found)-1])\n\t}\n')
else:
    raise SystemExit('unknown mutation: ' + mut)
print('mutation %s applied under %s' % (mut, root))
PYEOF
}

build_mutant() {
	# build_mutant <name> <package dir> <out binary>. Returns 2 on NO-BUILD.
	local mut="$1" pkg="$2" out="$3"
	# Outside the repository, so that a mutation cannot reach the tree.
	local root="${MUT_ROOT}/mut-${mut}"
	rm -rf "${MUT_ROOT:?}/mut-${mut:?}"
	mkdir -p "${root}"
	( cd "${REPO_DIR}" && git archive HEAD engine ) | tar -x -C "${root}"
	# The toolchain is the one go.work names, taken from the tree.
	cp "${REPO_DIR}/go.work" "${root}/go.work"
	# The two failures have different causes: 3, the mutation did not apply, and
	# 2, the mutated tree did not compile.
	mutate "${root}/engine" "${mut}" || return 3
	if [ "${NAYLAMP_P1_LOCAL:-}" = 1 ]; then
		( cd "${root}" && go test -c -o "${out}" "./engine/${pkg}/" ) || return 2
	else
		( cd "${root}" && GOOS=linux GOARCH=arm64 CGO_ENABLED=0 go test -c -o "${out}" "./engine/${pkg}/" ) || return 2
	fi
	return 0
}

# red_row <id> <mutation> <package> <selector> <timeout> <expect-red regex>
#         <green mode> <green regex> <green presence anchor>
#
# The last three say what is asked of the other checks:
#
#   cut   the sweep stops at the first failure, so a check whose message is
#         missing did not run. It is reported as such and not as a pass
#   runs  the point test runs its five checks and prints a line for each. With
#         its line there and no failure text, the check passed, and the anchor
#         is that line
#   none  nothing is asked
#
# red_checks makes the checks of a row and gives no verdict, because row 4 has
# more to check before it gets one. red_row makes them and gives it.
#
# A row says that the mutation survived when the expected text is missing. An
# output that was cut would look the same, for example when the ssh of the run
# dies. So the output has to end with the closing line of the test binary. That
# line says that the binary ended, and not only a test.
finished_cleanly() {
	# The last line that is not blank is the closing line of go test.
	awk 'NF{last=$0} END{exit !(last=="PASS" || last=="FAIL" || last ~ /^ok[ \t]/)}' "$1"
}

red_row() {
	begin_check
	red_checks "$@"
	end_check "$1"
}

red_checks() {
	local id="$1" mut="$2" pkg="$3" sel="$4" tmo="$5" want="$6" gmode="$7" green="${8:-}" ganchor="${9:-}"
	local bin="${OUT_LOCAL}/${mut}.test" remote="p1-${mut}.test" out="${OUT_LOCAL}/red-${mut}.txt"
	note "${id}: mutation ${mut}, on node ${RED_NODE}, which has to fail ${want}"
	local brc=0
	build_mutant "${mut}" "${pkg}" "${bin}" || brc=$?
	if [ "${brc}" -eq 3 ]; then
		fail "${id}: the mutation could not be applied, because the text it changes is not in the tree. Nothing ran"
		return
	elif [ "${brc}" -ne 0 ]; then
		fail "${id}: the mutated tree did not compile. Nothing ran"
		return
	fi
	copy_to "${RED_NODE}" "${bin}" "${REMOTE_DIR}/${remote}" || { fail "${id}: could not upload the mutant"; return; }
	run_on "${RED_NODE}" "chmod +x ~/${REMOTE_DIR}/${remote}"
	run_test "${RED_NODE}" "${remote}" "${sel}" "${tmo}" > "${out}" || true

	if refused_on_host "${out}"; then
		fail "${id}: the host refused to run it, because a sweep variable is set in its environment"
		return
	fi
	if grep -q 'test timed out' "${out}"; then
		fail "${id}: it ran out of time at ${tmo}, which says nothing of its clause"
		return
	fi
	# Before either conclusion. A row also checks what must keep passing, and a
	# cut output cannot show that, even with the expected text in it.
	if ! finished_cleanly "${out}"; then
		fail "${id}: NOT RUN. The output has no last line of go test, so it was cut and says nothing. It ends with: $(tail -n1 "${out}" | sed 's/^[[:space:]]*//')"
		return
	fi
	if ! grep -qE "${want}" "${out}"; then
		fail "${id}: SURVIVED. The mutation ran to its end and the check of its clause did not fail"
		return
	fi
	pass "${id}: red as written. $(grep -m1 -E "${want}" "${out}" | sed 's/^[[:space:]]*//')"

	case "${gmode}" in
		none) ;;
		cut)
			if grep -qE "${green}" "${out}"; then
				fail "${id}: the mutation also failed the other check, so this row does not tell the two apart"
			else
				note "${id}: the other check was not reached, because the sweep stops at the first failure"
			fi
			;;
		runs)
			if ! grep -qE "${ganchor}" "${out}"; then
				fail "${id}: the other check printed no line, so it is not known whether it passed"
			elif grep -qE "${green}" "${out}"; then
				fail "${id}: the mutation also failed the other check, so this row does not tell the two apart"
			else
				note "${id}: the other check ran and passed, as written"
			fi
			;;
	esac
}

# The rest of row 4. The three recall points must fail with the same mutation,
# and the seeded sweep must pass with it: the recall falls while every id can
# still be reached.
red_checks_floor_rest() {
	local hbin="${OUT_LOCAL}/ef18-hnsw.test" out sel anchor id v brc=0
	build_mutant ef18 hnsw "${hbin}" || brc=$?
	if [ "${brc}" -ne 0 ]; then
		fail "P1.red.floor: the hnsw mutant did not build (${brc}), so the three recall targets of this row did not run"
		return
	fi
	copy_to "${RED_NODE}" "${hbin}" "${REMOTE_DIR}/p1-ef18-hnsw.test" || { fail "P1.red.floor: could not upload the hnsw mutant"; return; }
	run_on "${RED_NODE}" "chmod +x ~/${REMOTE_DIR}/p1-ef18-hnsw.test"

	for id in \
		"recall.500|${RUN_R500}|recall@10 over" \
		"recall.5k|${RUN_R5K}|recall@10 at scale" \
		"recall.50k|${RUN_R50K}|recall@10 at LARGE scale"; do
		sel="$(printf '%s' "${id}" | cut -d'|' -f2)"
		anchor="$(printf '%s' "${id}" | cut -d'|' -f3)"
		id="$(printf '%s' "${id}" | cut -d'|' -f1)"
		out="${OUT_LOCAL}/red-ef18-${id}.txt"
		run_test "${RED_NODE}" p1-ef18-hnsw.test "${sel}" "${RECALL_TIMEOUT}" > "${out}" || true
		v="$(recall_value "${out}" "${anchor}")"
		if refused_on_host "${out}"; then
			fail "P1.red.floor: the host refused the ${id} target, so it did not run"
		elif [ -z "${v}" ]; then
			fail "P1.red.floor: the ${id} target printed no recall line, so it is not known whether it fell"
		elif above_floor "${v}" 0.95; then
			fail "P1.red.floor: under efSearch=18 the ${id} target still reads ${v}, above the floor. It SURVIVED the mutation"
		else
			note "P1.red.floor: ${id} falls to ${v} under the mutation, as written"
		fi
	done

	out="${OUT_LOCAL}/red-ef18-sweep.txt"
	if run_test "${RED_NODE}" p1-ef18.test "${RUN_SWEEP}" "${SWEEP_TIMEOUT}" > "${out}"; then
		note "P1.red.floor: the seeded sweep passes with efSearch=18, as written, so the mutation breaks clause (iii) and leaves clause (ii) alone"
	elif refused_on_host "${out}"; then
		fail "P1.red.floor: the host refused the sweep target, so it did not run"
	else
		fail "P1.red.floor: the seeded sweep fails with efSearch=18, so this row breaks two clauses and does not tell them apart"
	fi
}

phase_red() {
	note "the red arm, five rows, on node ${RED_NODE} only"

	# Row 1, clause (ii). It removes the repair that deleteLocked makes. Without
	# it a node can lose every neighbor and no search reaches it.
	red_row P1.red.reach sinreparar dst "${RUN_SWEEP}" "${SWEEP_TIMEOUT}" \
		"$(failure_re P1.reach)" none

	# Row 2, the store. It skips the delete in the store and leaves the ids of
	# the index right, so clause (i) still holds.
	red_row P1.red.ledger fuga dst "${RUN_SWEEP}" "${SWEEP_TIMEOUT}" \
		"$(failure_re P1.ledger)" cut "$(failure_re P1.exact)"

	# Row 3, clause (i). It skips the delete in the index, which keeps a node
	# for an id that was deleted.
	red_row P1.red.ghost fantasma dst "${RUN_SWEEP}" "${SWEEP_TIMEOUT}" \
		"$(failure_re P1.exact)" cut "$(failure_re P1.ledger)"

	# Row 4, clause (iii), the recall. It lowers a default of the search
	# that the API does not expose. The recall falls to about 0.47 at 50,000
	# ids, while the set of ids and the reachability still pass. Both of
	# those run and print. The verdict waits for the other three recalls and
	# for the sweep.
	begin_check
	red_checks P1.red.floor ef18 dst "${RUN_POINT}" "${POINT_TIMEOUT}" \
		"P1\.point\.floor: .*$(failure_re P1.point.floor)" \
		runs "P1\.point\.(exact|reach): .*($(failure_re P1.point.exact)|$(failure_re P1.point.reach))" \
		'P1\.point\.reach: swept [0-9]+ live ids'
	red_checks_floor_rest
	end_check P1.red.floor

	# Row 5, clause (iii), the shape of the answer. With 50,000 live ids a query
	# for ten always finds ten, so this mutation shows only in the query that
	# asks for more ids than there are.
	red_row P1.red.shape relleno dst "${RUN_POINT}" "${POINT_TIMEOUT}" \
		"P1\.point\.shape: .*$(failure_re P1.point.shape)" \
		runs "P1\.point\.floor: .*$(failure_re P1.point.floor)" \
		'P1\.point\.floor: recall@[0-9]+ = [0-9.]+ over'
}

# ---- P1.hygiene --------------------------------------------------------------

phase_hygiene() {
	note "P1.hygiene: nothing left behind on any host"
	begin_check

	# No test that runs here writes a file on the hosts, and this checks it. The
	# three tests of the repository that do, TestHNSW_ScaleRecallSweep,
	# TestHNSW_BuildScale and TestHNSW_SIFTScale, are not selected.
	#
	# There are three cases: nothing else is there, something is, and no answer.
	# An ssh that fails must not read as a clean host.
	local n left=0 listing probe
	for n in "${NODE_IDS[@]}"; do
		listing="$(run_on "$n" "ls -A ~/${REMOTE_DIR} 2>/dev/null | grep -v -E '^p1-.*\.test$' || true; echo __ANSWERED__" 2>/dev/null || true)"
		case "${listing}" in
			*__ANSWERED__*) ;;
			*)
				fail "P1.hygiene: node ${n} did not list its folder, so it is not known whether anything else was written there"
				left=1
				continue
				;;
		esac
		listing="${listing%__ANSWERED__*}"
		listing="$(printf '%s' "${listing}" | tr -d '[:space:]')"
		if [ -n "${listing}" ]; then
			fail "P1.hygiene: node ${n} holds files this gate did not upload, so something wrote to the working directory"
			left=1
		fi
	done

	# The prefix is written out and the run id is added, and pwd -P runs first.
	# A path that was only a variable could arrive empty.
	for n in "${NODE_IDS[@]}"; do
		run_on "$n" "cd ~ && pwd -P && rm -rf ~/naylamp-p1-${RUN_ID}" >/dev/null || {
			fail "P1.hygiene: the removal failed on node ${n}"
			left=1
		}
	done

	# And the removal is checked.
	for n in "${NODE_IDS[@]}"; do
		probe="$(run_on "$n" "if [ -e ~/naylamp-p1-${RUN_ID} ]; then echo PRESENT; else echo ABSENT; fi" 2>/dev/null || true)"
		case "${probe}" in
			ABSENT)  note "P1.hygiene: node ${n} answered and the directory is gone" ;;
			PRESENT)
				fail "P1.hygiene: node ${n} still holds the working directory after the removal"
				left=1
				;;
			*)
				fail "P1.hygiene: node ${n} gave no answer, so it is not known whether its folder is gone"
				left=1
				;;
		esac
	done
	# This machine too. The mutations copy the engine once each to the temporary
	# folder of the system, which neither `make clean` nor .gitignore covers.
	if [ -d "${TMPDIR:-/tmp}/naylamp-p1-mut-${RUN_ID}" ]; then
		rm -rf "${TMPDIR:-/tmp}/naylamp-p1-mut-${RUN_ID}"
		if [ -d "${TMPDIR:-/tmp}/naylamp-p1-mut-${RUN_ID}" ]; then
			fail "P1.hygiene: the red arm's mutated copies are still under ${TMPDIR:-/tmp}"
			left=1
		else
			note "P1.hygiene: the red arm's mutated copies are gone from this machine"
		fi
	fi

	# And the three folders of a rehearsal, under gate/out.
	if [ "${NAYLAMP_P1_LOCAL:-}" = 1 ]; then
		if [ -d "${OUT_DIR}/p1-local-fleet-${RUN_ID}" ]; then
			rm -rf "${OUT_DIR}/p1-local-fleet-${RUN_ID}"
			if [ -d "${OUT_DIR}/p1-local-fleet-${RUN_ID}" ]; then
				fail "P1.hygiene: the rehearsal fleet is still under gate/out"
				left=1
			else
				note "P1.hygiene: the rehearsal fleet is gone from gate/out"
			fi
		fi
	fi

	# And the seal. It is written first and looked for after, so the search
	# includes the output of this run.
	seal_artifact
	# Only when there was something to seal. A run that wrote nothing gets none.
	if [ "${NAYLAMP_P1_LOCAL:-}" != 1 ] && [ "${SEALED_THIS_RUN}" -eq 0 ] \
		&& [ -d "${OUT_LOCAL}" ] && [ -n "$(ls -A "${OUT_LOCAL}" 2>/dev/null | grep -vx RUNNING)" ]; then
		fail "P1.hygiene: this run wrote an artifact and did not seal it"
		left=1
	fi
	local unsealed iron_seen
	unsealed="$(unsealed_iron_artifacts)"
	iron_seen="${unsealed%% *}"
	unsealed="${unsealed#"${iron_seen}"}"
	if [ -n "${unsealed}" ]; then
		fail "P1.hygiene: iron artifacts under gate/out with no SEALED file:${unsealed}"
		left=1
	elif [ "${iron_seen}" -eq 0 ]; then
		note "P1.hygiene: there is no iron artifact under gate/out, so there are no seals to look at"
	else
		note "P1.hygiene: all ${iron_seen} iron artifacts under gate/out are sealed"
	fi

	if [ "${left}" -eq 0 ]; then
		pass "P1.hygiene: the working directory is gone from all three hosts, the mutated copies are gone from this machine, no iron artifact is left unsealed, and nothing else was written"
		# Only here. After a removal that failed, the exit trap still has to
		# print its warning and the command.
		UPLOADED=0
	fi
	end_check P1.hygiene
}

# ---- build -------------------------------------------------------------------

phase_build() {
	mkdir -p "${OUT_DIR}" "${OUT_LOCAL}"
	if [ "${NAYLAMP_P1_LOCAL:-}" = 1 ]; then
		note "rehearsal: building the two test binaries for this machine; an iron run builds them for linux/arm64"
		( cd "${REPO_DIR}/engine" && go test -c -o "${DST_BIN}" ./dst/ ) \
			|| stop "the dst test binary did not build"
		( cd "${REPO_DIR}/engine" && go test -c -o "${HNSW_BIN}" ./hnsw/ ) \
			|| stop "the hnsw test binary did not build"
		# In a rehearsal both pairs are the same build under two names.
		cp "${DST_BIN}" "${DST_NATIVE}"
		cp "${HNSW_BIN}" "${HNSW_NATIVE}"
	else
		note "cross compiling the two test binaries to linux/arm64, static"
		( cd "${REPO_DIR}/engine" && GOOS=linux GOARCH=arm64 CGO_ENABLED=0 go test -c -o "${DST_BIN}" ./dst/ ) \
			|| stop "the dst test binary did not cross compile"
		( cd "${REPO_DIR}/engine" && GOOS=linux GOARCH=arm64 CGO_ENABLED=0 go test -c -o "${HNSW_BIN}" ./hnsw/ ) \
			|| stop "the hnsw test binary did not cross compile"
		# The native pair, which only answers -test.list. The other one cannot
		# run on this machine.
		( cd "${REPO_DIR}/engine" && go test -c -o "${DST_NATIVE}" ./dst/ ) \
			|| stop "the native dst test binary did not build, so P1.pre cannot list its selectors"
		( cd "${REPO_DIR}/engine" && go test -c -o "${HNSW_NATIVE}" ./hnsw/ ) \
			|| stop "the native hnsw test binary did not build, so P1.pre cannot list its selectors"
	fi
	note "built $(basename "${DST_BIN}") $(stat -f%z "${DST_BIN}" 2>/dev/null || stat -c%s "${DST_BIN}") bytes and $(basename "${HNSW_BIN}") $(stat -f%z "${HNSW_BIN}" 2>/dev/null || stat -c%s "${HNSW_BIN}") bytes"
	if [ "${NAYLAMP_P1_LOCAL:-}" = 1 ]; then
		note "no -race in the rehearsal either; CI runs these tests with it"
	else
		note "no -race, because CGO_ENABLED=0 does not allow it; CI runs these tests with it"
	fi
}

# ---- main ----
#
# There is no default subcommand. This gate uploads to three machines and takes
# close to two hours, so a call without arguments prints the usage and exits 2.

usage() {
	cat >&2 <<'USAGE'
usage: p1.sh <all|pre|provenance|sweep|recall|point|red|hygiene <run id>|seals>

  all         every phase below, in this order
  pre         refuses the variables that change the sweep, reads its size from
              the source, and checks that each selector picks one test. Uses no
              host
  provenance  records the commit, uploads the two test binaries and compares
              their sha256 on the three hosts
  sweep       the seeded sweep: P1.exact, P1.ledger and P1.reach
  recall      the three recall tests, with a verdict each
  point       the three clauses together, through the API, over 50,000 vectors.
              Five verdicts from one collection
  red         five mutations on one host. Each has to fail the check of its
              clause
  hygiene     removes what a run uploaded and checks that it is gone. It needs
              the id of that run
  seals       says which iron artifacts under gate/out have no seal, and which
              ones a newer run replaces. It writes and removes nothing

hygiene runs after red, because red uploads the mutated binaries.

pre and seals use no host, so they run with the machines off. seals still needs
the three variables of gate/common.sh to be set, to any value of the right form.

NAYLAMP_P1_LOCAL=1 runs a rehearsal: the hosts are three folders on this
machine, the binaries are native, and the artifact is p1-local-<run id>. It
tests this script and says nothing about the engine.

The time limits are about ten times what the tests take on a laptop. They were
not measured on the hosts, which slow down when they run out of credits, so run
the whole test on one host before an iron run.
USAGE
}

cmd="${1:-}"
# hygiene on its own needs the id of the run it cleans. Without it, it would
# look for a folder that never existed and pass.
if [ "${cmd}" = hygiene ]; then
	case "${2:-}" in
		[0-9]*Z-[0-9]*) RUN_ID="$2"; REMOTE_DIR="naylamp-p1-${RUN_ID}"
			# The local names follow that id too. Otherwise the hygiene of a
			# rehearsal would write a folder named p1-<run id>, which only a
			# real run may have.
			if [ "${NAYLAMP_P1_LOCAL:-}" = 1 ]; then local_paths; else OUT_LOCAL="${OUT_DIR}/p1-${RUN_ID}"; fi ;;
		'') echo "gate: hygiene needs the id of the run to clean, which is in the name of its folder under gate/out" >&2; exit 2 ;;
		*) echo "gate: ${2} does not have the form of a run id" >&2; exit 2 ;;
	esac
fi
case "${cmd}" in
	pre|provenance|sweep|recall|point|red|hygiene|all|seals) ;;
	*) usage; exit 2 ;;
esac
SEAL_CMD="${cmd}"

# seals needs no host and writes nothing. It says which outputs would not
# survive a `make clean`, and which ones a newer run has replaced. It only
# proposes them, and removes nothing.
if [ "${cmd}" = seals ]; then
	echo "=== NAYLAMP PHASE 1 GATE, seals under ${OUT_DIR} ==="
	rc=0
	unsealed="$(unsealed_iron_artifacts)"
	iron_seen="${unsealed%% *}"
	unsealed="${unsealed#"${iron_seen}"}"
	if [ -n "${unsealed}" ]; then
		echo "gate: these have no seal:${unsealed}" >&2
		echo "gate: seal one by writing gate/out/<name>/SEALED with who cites it and why it is kept" >&2
		rc=1
	elif [ "${iron_seen}" -eq 0 ]; then
		echo "gate: there is no iron artifact under gate/out"
	else
		echo "gate: all ${iron_seen} iron artifacts under gate/out are sealed"
	fi
	for d in "${OUT_DIR}"/*; do
		[ -d "${d}" ] || continue
		b="$(basename "${d}")"
		is_iron_artifact "${b}" || continue
		[ -e "${d}/SEALED" ] || continue
		echo "gate: sealed  ${b}"
		# And whether the seal is finished. It holds the checks the run expected
		# and the verdicts it gave, and a run that did every check has as many
		# of one as of the other. Any run that did not reach every phase is
		# short, for example one stopped with Ctrl-C. The counts do not say why.
		#
		# It does not make this subcommand fail. An output without a seal can be
		# fixed, and a short seal cannot: it is what happened. A seal with no
		# line `closed:` comes from an older version, which did not finish them,
		# and is reported as that.
		n_esp="$(seal_line "${d}" expected | tr ' ' '\n' | grep -c . || true)"
		n_ver="$(seal_line "${d}" verdicts | tr ' ' '\n' | grep -c . || true)"
		if ! grep -q '^closed:' "${d}/SEALED" 2>/dev/null; then
			echo "gate:         seal of an older version, which did not finish them: ${n_ver} verdicts of ${n_esp} expected"
		elif [ "${n_esp}" -ne "${n_ver}" ]; then
			echo "gate:         SHORT: ${n_ver} verdicts of ${n_esp} expected; the file does not say why"
		fi
	done
	# A run replaces an older one that expected the same checks, and only when it
	# passed them all. One that failed or was cut short replaces nothing, because
	# the older one may be all the evidence there is.
	for d in "${OUT_DIR}"/*; do
		b="$(basename "${d}")"
		[ -e "${d}/SEALED" ] && is_iron_artifact "${b}" || continue
		for e in "${OUT_DIR}"/*; do
			c="$(basename "${e}")"
			[ -e "${e}/SEALED" ] && is_iron_artifact "${c}" && [ "${c}" \> "${b}" ] || continue
			[ "$(seal_line "${e}" expected)" = "$(seal_line "${d}" expected)" ] && seal_passes "${e}" || continue
			echo "gate: replaced by ${c}, which expected the same checks and passed them all: ${b}"
			proposed=1
			break
		done
	done
	[ "${proposed:-0}" -eq 1 ] && echo "gate: this subcommand removes nothing"

	exit "${rc}"
fi
RUN_STARTED=1

# The folders of a rehearsal are made once the run id is final, because hygiene
# takes it from its argument.
if [ "${NAYLAMP_P1_LOCAL:-}" = 1 ]; then
	rehearsal_setup
fi

echo "=== NAYLAMP PHASE 1 IRON GATE, $(date -u) ==="
echo "subcommand: ${cmd}"
echo "run id: ${RUN_ID}"
echo "hosts (pub): ${NAYLAMP_GATE_HOSTS}"
echo "red arm host: node ${RED_NODE}"
echo "time limits: sweep=${SWEEP_TIMEOUT} recall=${RECALL_TIMEOUT} point=${POINT_TIMEOUT}"
# What this gate does not check. The line goes to the output of the run and not
# to the seal.
cat <<'NOTCHECKED'
not checked by this gate:
  the order of the results, speed, durability, concurrency, memory, metrics
  other than cosine, vectors that tie, isolation between collections, and
  whether one seed always builds the same graph
  vectors of dimensions other than 16, 32 and 64
  the red arm runs on one host, and over 50,000 vectors it only breaks
  clause (iii)
  the recall comes from a fixed set of queries: it is a sample, not a bound
NOTCHECKED

mkdir -p "${OUT_LOCAL}"
escribe_running

if [ "${cmd}" != pre ]; then
	require_hosts_reachable
fi

case "${cmd}" in
	pre)
		EXPECTED="P1.pre"
		phase_build
		phase_pre
		;;
	provenance)
		EXPECTED="P1.pre P1.provenance"
		phase_build
		phase_pre
		phase_provenance
		;;
	sweep)
		EXPECTED="P1.pre P1.exact P1.ledger P1.reach"
		phase_build; phase_pre; phase_provenance; phase_sweep
		;;
	recall)
		EXPECTED="P1.pre P1.recall.500 P1.recall.5k P1.recall.50k"
		phase_build; phase_pre; phase_provenance; phase_recall
		;;
	point)
		EXPECTED="P1.pre P1.point.ledger P1.point.exact P1.point.reach P1.point.shape P1.point.floor"
		phase_build; phase_pre; phase_provenance; phase_point
		;;
	red)
		EXPECTED="P1.pre P1.red.reach P1.red.ledger P1.red.ghost P1.red.floor P1.red.shape"
		phase_build; phase_pre; phase_provenance; phase_red
		;;
	hygiene)
		EXPECTED="P1.hygiene"
		phase_hygiene
		;;
	all)
		EXPECTED="P1.pre P1.provenance P1.exact P1.ledger P1.reach P1.recall.500 P1.recall.5k P1.recall.50k P1.point.ledger P1.point.exact P1.point.reach P1.point.shape P1.point.floor P1.red.reach P1.red.ledger P1.red.ghost P1.red.floor P1.red.shape P1.hygiene"
		phase_build
		phase_pre
		phase_provenance
		phase_sweep
		phase_recall
		phase_point
		phase_red
		phase_hygiene
		;;
esac

COMPLETED=1
note "artifacts for this run are under ${OUT_LOCAL}"
