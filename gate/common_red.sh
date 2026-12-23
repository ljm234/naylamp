#!/usr/bin/env bash
# common_red.sh: the tests of common.sh, and of the parts of other gates that
# read what a host answers.
#
# They run ask_on, read_on and alive_on against a stub of ssh, which runs the
# remote commands for real, with bash, inside made-up home folders. Only sudo
# iptables is replaced. The rows cover the three answers of those functions, the
# read of an election log, and `omnibus.sh hygiene` from end to end, which is
# the one verdict with a subcommand of its own. The other places that use the
# three functions have no row here.
#
# The stub cannot be taken for the real ssh. It answers only for the made-up
# hosts of NAYLAMP_GATE_HOSTS and only with NAYLAMP_RED_ARM=1. Otherwise it says
# what it is on stderr and fails, so a real gate that found it first in its PATH
# would stop at its first question. The work folder is gate/out/common-red. Git
# ignores it, every run makes it again, and it is removed when every row passes.
# Nothing is exported to the shell that calls this script.
set -euo pipefail

GATE_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
RED="${GATE_DIR}/out/common-red"
AQUI_GATE="${GATE_DIR}"

FAILURES=0
row() {
	local id="$1" want="$2" got="$3" why="$4"
	if [ "${want}" = "${got}" ]; then
		echo "ROW ${id}: PASS ${why}"
	else
		echo "ROW ${id}: FAIL ${why} (wanted [${want}], got [${got}])"
		FAILURES=$((FAILURES + 1))
	fi
}

cleanup() {
	local rc=$?
	set +e
	if [ "${rc}" -eq 0 ] && [ "${FAILURES}" -eq 0 ]; then
		cd "${GATE_DIR}/out" && rm -rf common-red
		echo "common_red: all rows green; the fake fleet is swept (a kept one would still die at make clean)"
	else
		echo "common_red: ${FAILURES} failing rows or an abort; the workspace is kept at gate/out/common-red for inspection, and make clean sweeps it" >&2
	fi
}
trap cleanup EXIT

# ---- workspace ---------------------------------------------------------------

if [ -d "${RED}" ]; then
	cd "${GATE_DIR}/out" && rm -rf common-red
fi
mkdir -p "${RED}/bin" "${RED}/state"
for n in 1 2 3; do
	mkdir -p "${RED}/home/${n}/naylamp/bin" "${RED}/home/${n}/naylamp/logs" "${RED}/home/${n}/naylamp/data"
	printf 'red-arm fake naylampd, same build everywhere\n' > "${RED}/home/${n}/naylamp/bin/naylampd"
	: > "${RED}/state/rules.${n}"
	: > "${RED}/state/${n}.mode"
done
# The logs of the nodes: node 1 leads at term 1 and the others follow. Some rows
# compare them byte by byte.
printf '2026-08-25T00:00:01Z role=follower leader=0 term=0\n2026-08-25T00:00:11Z role=candidate leader=0 term=1\n2026-08-25T00:00:12Z role=leader leader=1 term=1\n' > "${RED}/home/1/naylamp/logs/node.log"
printf '2026-08-25T00:00:01Z role=follower leader=0 term=0\n2026-08-25T00:00:13Z role=follower leader=1 term=1\n' > "${RED}/home/2/naylamp/logs/node.log"
printf '2026-08-25T00:00:01Z role=follower leader=0 term=0\n2026-08-25T00:00:13Z role=follower leader=1 term=1\n' > "${RED}/home/3/naylamp/logs/node.log"
: > "${RED}/naylamp-red-key"

export NAYLAMP_RED_DIR="${RED}"
export NAYLAMP_RED_ARM=1
export NAYLAMP_GATE_HOSTS="203.0.113.11,203.0.113.12,203.0.113.13"
export NAYLAMP_GATE_PRIVATE="198.51.100.1,198.51.100.2,198.51.100.3"
export NAYLAMP_GATE_KEY="${RED}/naylamp-red-key"
export PATH="${RED}/bin:${PATH}"

# ---- the stub of ssh ----
#
# It skips the options, maps user@host to a node, and runs the command with
# bash inside the home folder of that node, with the folder of the stubs first
# in PATH so that sudo is the one below. state/<n>.mode puts a node in one of
# three states:
#
#   down   everything fails with 255 except a bare `true`, which is what
#          require_hosts_reachable sends. It is a connection that dies in the
#          middle of a run, after that check has passed
#   cut    a command that reads a file prints two lines and dies, as when ssh is
#          cut in the middle of a cat
#   nolog  everything answers except a read of the node log. cut cannot give
#          this state when the answer is one line, because the last line that
#          read_on adds still fits in the two that are kept
cat > "${RED}/bin/ssh" <<'STUB'
#!/usr/bin/env bash
set -u
RED="${NAYLAMP_RED_DIR:?stub needs NAYLAMP_RED_DIR}"
host=""
while [ $# -gt 0 ]; do
	case "$1" in
		-o|-i|-l|-p|-F) shift 2 ;;
		-*) shift ;;
		*@*) host="${1##*@}"; shift ;;
		*) break ;;
	esac
done
cmd="$*"
if [ "${NAYLAMP_RED_ARM:-}" != 1 ]; then
	echo "common_red ssh stub: refusing to answer without NAYLAMP_RED_ARM=1; this is not the real ssh" >&2
	exit 255
fi
n=0
i=0
IFS=',' read -r -a _fleet <<< "${NAYLAMP_GATE_HOSTS:-}"
for h in "${_fleet[@]}"; do
	i=$((i + 1))
	if [ "${h}" = "${host}" ]; then
		n="${i}"
		break
	fi
done
if [ "${n}" -eq 0 ]; then
	echo "common_red ssh stub: ${host:-no-host} is not one of the fake fleet; this is not the real ssh" >&2
	exit 255
fi
mode="$(cat "${RED}/state/${n}.mode" 2>/dev/null || true)"
if [ "${mode}" = down ] && [ "${cmd}" != true ]; then
	exit 255
fi
if [ "${mode}" = nolog ]; then
	case "${cmd}" in
		*node.log*) exit 255 ;;
	esac
fi
if [ "${mode}" = cut ]; then
	case "${cmd}" in
		*cat\ *|*tail*)
			full="$(cd "${RED}/home/${n}" && PATH="${RED}/bin:${PATH}" NAYLAMP_RED_NODE="${n}" bash -c "${cmd}" 2>/dev/null || true)"
			printf '%s\n' "${full}" | head -n 2
			exit 255
			;;
	esac
fi
cd "${RED}/home/${n}" && PATH="${RED}/bin:${PATH}" NAYLAMP_RED_NODE="${n}" bash -c "${cmd}"
STUB
chmod +x "${RED}/bin/ssh"

# ---- the stub of sudo ----
#
# Only `sudo iptables` exists. state/rules.<n> holds one line "CHAIN PEER" for
# each DROP rule, and a rule is matched by chain and peer alone, so one that
# also names a port reads as the same rule; no row needs to tell them apart. -D
# exits 1 when the rule is not there, which is what ends the loops that delete.
cat > "${RED}/bin/sudo" <<'SHIM'
#!/usr/bin/env bash
set -u
RED="${NAYLAMP_RED_DIR:?}"
n="${NAYLAMP_RED_NODE:?}"
rules="${RED}/state/rules.${n}"
[ -f "${rules}" ] || : > "${rules}"
if [ "${1:-}" != iptables ]; then
	echo "common_red sudo stub: only iptables exists here" >&2
	exit 1
fi
shift
op="$1"
shift
chain="${1:-}"
peer=""
while [ $# -gt 0 ]; do
	case "$1" in
		-s|-d) peer="$2"; shift 2 ;;
		*) shift ;;
	esac
done
case "${op}" in
	-C)
		grep -qx "${chain} ${peer}" "${rules}"
		exit $?
		;;
	-D)
		if grep -qx "${chain} ${peer}" "${rules}"; then
			grep -vx "${chain} ${peer}" "${rules}" > "${rules}.next" || true
			mv "${rules}.next" "${rules}"
			exit 0
		fi
		exit 1
		;;
	-I|-A)
		grep -qx "${chain} ${peer}" "${rules}" || echo "${chain} ${peer}" >> "${rules}"
		exit 0
		;;
	-L)
		cat "${rules}"
		exit 0
		;;
	*)
		echo "common_red sudo stub: iptables ${op} is not staged" >&2
		exit 1
		;;
esac
SHIM
chmod +x "${RED}/bin/sudo"

# ---- 0: the stubs themselves ----

out="$("${RED}/bin/ssh" -o BatchMode=yes root@9.9.9.9 true 2>&1)" && rc=0 || rc=$?
row "0a" "255" "${rc}" "the stub refuses a host outside the fake fleet"
case "${out}" in
	*not\ the\ real\ ssh*) row "0b" "named" "named" "and it names itself doing so" ;;
	*) row "0b" "named" "silent" "and it names itself doing so" ;;
esac

out="$(env -u NAYLAMP_RED_ARM "${RED}/bin/ssh" ubuntu@203.0.113.11 true 2>&1)" && rc=0 || rc=$?
row "0c" "255" "${rc}" "the stub refuses to answer without NAYLAMP_RED_ARM=1"

out="$(env -u NAYLAMP_RED_ARM bash -c "source '${GATE_DIR}/common.sh'" 2>&1)" && rc=0 || rc=$?
row "0d" "2" "${rc}" "common.sh refuses documentation-range hosts without the red-arm variable"
case "${out}" in
	*refusing\ to\ run*) row "0e" "named" "named" "and the refusal says why" ;;
	*) row "0e" "named" "silent" "and the refusal says why" ;;
esac

out="$(bash -c "source '${GATE_DIR}/common.sh'" 2>&1)" && rc=0 || rc=$?
case "${out}" in
	*RED\ ARM\ RUN*) row "0f" "banner" "banner" "under the variable every gate announces the red arm on its output" ;;
	*) row "0f" "banner" "missing" "under the variable every gate announces the red arm on its output" ;;
esac

out="$(env NAYLAMP_GATE_HOSTS="20.9.85.173,23.101.120.59,130.131.217.188" NAYLAMP_GATE_PRIVATE="172.16.0.4,172.16.0.5,172.16.0.6" NAYLAMP_RED_ARM=0 bash -c "source '${GATE_DIR}/common.sh'" 2>&1)" && rc=0 || rc=$?
case "${out}" in
	*RED\ ARM\ RUN*) row "0g" "clean" "banner" "real fleet addresses source clean and silent" ;;
	*) row "0g" "clean" "clean" "real fleet addresses source clean and silent" ;;
esac

export NAYLAMP_RED_NODE=2
"${RED}/bin/sudo" iptables -C INPUT -s 198.51.100.1 -j DROP 2>/dev/null && rc=0 || rc=$?
row "0h" "1" "${rc}" "sudo shim: an absent rule answers 1"
echo "INPUT 198.51.100.1" >> "${RED}/state/rules.2"
"${RED}/bin/sudo" iptables -C INPUT -s 198.51.100.1 -j DROP 2>/dev/null && rc=0 || rc=$?
row "0i" "0" "${rc}" "sudo shim: a present rule answers 0"
"${RED}/bin/sudo" iptables -D INPUT -s 198.51.100.1 -j DROP 2>/dev/null && rc=0 || rc=$?
row "0j" "0" "${rc}" "sudo shim: deleting a present rule answers 0"
"${RED}/bin/sudo" iptables -D INPUT -s 198.51.100.1 -j DROP 2>/dev/null && rc=0 || rc=$?
row "0k" "1" "${rc}" "sudo shim: deleting an absent rule answers 1, so the teardown loops terminate"
unset NAYLAMP_RED_NODE

printf 'down' > "${RED}/state/2.mode"
"${RED}/bin/ssh" ubuntu@203.0.113.12 true >/dev/null 2>&1 && rc=0 || rc=$?
row "0l" "0" "${rc}" "a down node still answers the bare reachability true"
"${RED}/bin/ssh" ubuntu@203.0.113.12 uptime >/dev/null 2>&1 && rc=0 || rc=$?
row "0m" "255" "${rc}" "and dies on the next session, the mid-run transport failure"
printf '' > "${RED}/state/2.mode"

printf 'cut' > "${RED}/state/1.mode"
out="$("${RED}/bin/ssh" ubuntu@203.0.113.11 'cat naylamp/logs/node.log; echo __TERMINATOR__' 2>/dev/null)" && rc=0 || rc=$?
case "${out}" in
	*__TERMINATOR__*) got="terminator" ;;
	*) got="no-terminator" ;;
esac
row "0n" "no-terminator/255" "${got}/${rc}" "a cut stream loses its terminator and the status says 255"
printf '' > "${RED}/state/1.mode"

# nolog has rows of its own, as the other two states do. The bare probe still
# answers, so the host is alive, and only the read of the log fails.
printf 'nolog' > "${RED}/state/2.mode"
"${RED}/bin/ssh" ubuntu@203.0.113.12 true >/dev/null 2>&1 && rc=0 || rc=$?
row "0o" "0" "${rc}" "a nolog node is alive: the bare probe still answers"
out="$("${RED}/bin/ssh" ubuntu@203.0.113.12 'grep -E "role=" naylamp/logs/node.log | tail -1' 2>/dev/null)" && rc=0 || rc=$?
row "0p" "255/" "${rc}/${out}" "and only its log read fails, which is what separates an unreadable log from a dead host"
printf '' > "${RED}/state/2.mode"

# ---- common.sh, sourced once ----

source "${GATE_DIR}/common.sh"

# ---- A: ask_on ----------------------------------------------------------------

ask_on 1 "true" && rc=0 || rc=$?
row "A1" "0" "${rc}" "ask_on: a true probe answers YES"
ask_on 1 "false" && rc=0 || rc=$?
row "A2" "1" "${rc}" "ask_on: a false probe answers NO"
printf 'down' > "${RED}/state/2.mode"
ask_on 2 "true" && rc=0 || rc=$?
row "A3" "2" "${rc}" "ask_on: a down host is UNREADABLE, never a NO"
ask_on 1 "echo probe-noise-on-purpose; true" && rc=0 || rc=$?
row "A4" "0" "${rc}" "ask_on: probe chatter cannot pollute the answer word"

if run_on 2 "test -e naylamp/never-there"; then old=present; else old=absent; fi
ask_on 2 "test -e naylamp/never-there" && rc=0 || rc=$?
row "A5" "absent/2" "${old}/${rc}" "the DEFER-072 collapse, one host: the old idiom reads a dead host as absent, ask_on reads it as unreadable"
printf '' > "${RED}/state/2.mode"

# ---- B: read_on ---------------------------------------------------------------

out="$(read_on 1 "0" "printf '5\\n'")" && rc=0 || rc=$?
row "B1" "0/5" "${rc}/${out}" "read_on: a whole answer arrives with its value"
out="$(read_on 1 "0 1" "echo v; false")" && rc=0 || rc=$?
row "B2" "0/v" "${rc}/${out}" "read_on: an accepted non-zero status is still an answer (the grep -c case)"
out="$(read_on 1 "0" "echo v; false")" && rc=0 || rc=$?
row "B3" "2" "${rc}" "read_on: a status outside the list is not an answer"
printf 'down' > "${RED}/state/2.mode"
out="$(read_on 2 "0" "printf x")" && rc=0 || rc=$?
row "B4" "2" "${rc}" "read_on: a down host is unreadable"
printf '' > "${RED}/state/2.mode"
printf 'cut' > "${RED}/state/1.mode"
out="$(read_on 1 "0" "cat naylamp/logs/node.log")" && rc=0 || rc=$?
row "B5" "2" "${rc}" "read_on: a stream cut mid-cat loses the terminator and is unreadable, the OM.election case"
printf '' > "${RED}/state/1.mode"
out="$(read_on 1 "0" "true")" && rc=0 || rc=$?
row "B6" "0/" "${rc}/${out}" "read_on: an empty answer is a valid answer when the command succeeded"
out="$(read_on 1 "0" "cd naylamp && cat logs/node.log")" && rc=0 || rc=$?
want="$(cat "${RED}/home/1/naylamp/logs/node.log")"
row "B7" "0/$(printf '%s' "${want}" | shasum -a 256 | cut -c1-16)" "${rc}/$(printf '%s' "${out}" | shasum -a 256 | cut -c1-16)" "read_on: the election pull arrives byte for byte"
out="$(read_on 3 "0" "cd naylamp && cat logs/absent.log")" && rc=0 || rc=$?
row "B8" "2" "${rc}" "read_on: a missing log is unreadable, not an empty one"

# ---- C: alive_on --------------------------------------------------------------

printf '%s' "$$" > "${RED}/home/1/naylamp/naylampd.pid"
alive_on 1 && rc=0 || rc=$?
row "C1" "0" "${rc}" "alive_on: a live pid answers alive"
sleep 0 & deadpid=$!
wait "${deadpid}" 2>/dev/null || true
printf '%s' "${deadpid}" > "${RED}/home/1/naylamp/naylampd.pid"
alive_on 1 && rc=0 || rc=$?
row "C2" "1" "${rc}" "alive_on: a dead pid answers dead"
alive_on 3 && rc=0 || rc=$?
row "C3" "1" "${rc}" "alive_on: no pidfile answers dead, not unreadable"
printf 'down' > "${RED}/state/2.mode"
alive_on 2 && rc=0 || rc=$?
row "C4" "2" "${rc}" "alive_on: a down host is unreadable"
printf '' > "${RED}/state/2.mode"

# ---- D: omnibus.sh hygiene, from end to end ----

out="$(bash "${GATE_DIR}/omnibus.sh" hygiene 2>&1)" && rc=0 || rc=$?
case "${out}" in
	*OM.hygiene:\ no\ partition\ rule\ remains*) got="pass" ;;
	*) got="no-pass" ;;
esac
row "D1" "0/pass" "${rc}/${got}" "OM.hygiene over a clean fleet still passes"

echo "INPUT 198.51.100.1" >> "${RED}/state/rules.2"
out="$(bash "${GATE_DIR}/omnibus.sh" hygiene 2>&1)" && rc=0 || rc=$?
case "${out}" in
	*OM.hygiene:\ node\ 2\ still\ drops\ input\ from\ node\ 1*) got="fail-leftover" ;;
	*) got="other" ;;
esac
row "D2" "fail-leftover" "${got}" "a leftover DROP rule is still caught, named with its pair"
: > "${RED}/state/rules.2"

printf 'down' > "${RED}/state/2.mode"
out="$(bash "${GATE_DIR}/omnibus.sh" hygiene 2>&1)" && rc=0 || rc=$?
case "${out}" in
	*OM.hygiene:\ no\ partition\ rule\ remains*) got="passes-anyway" ;;
	*unreadable*|*did\ not\ answer*|*could\ not\ be\ read*) got="fail-unreadable" ;;
	*) got="other" ;;
esac
row "D3" "fail-unreadable" "${got}" "the DEFER-072 row: an unreadable host can never be hygiene-clean again"
printf '' > "${RED}/state/2.mode"

printf 'red-arm fake naylampd, a DIFFERENT build on node 3\n' > "${RED}/home/3/naylamp/bin/naylampd"
out="$(bash "${GATE_DIR}/omnibus.sh" hygiene 2>&1)" && rc=0 || rc=$?
case "${out}" in
	*no\ longer\ carry\ the\ same\ naylampd*) got="fail-digest" ;;
	*) got="other" ;;
esac
row "D4" "fail-digest" "${got}" "the digest half, which already failed closed, still does"
printf 'red-arm fake naylampd, same build everywhere\n' > "${RED}/home/3/naylamp/bin/naylampd"

# ---- E: health_check of tls.sh ----
#
# The function is taken from tls.sh by its text and evaluated here, so that
# these rows run the real one. tls.sh is not run whole, because its checks need
# tcpdump, openssl, a host that captures traffic, and certificates.
#
# If the text stopped matching, awk would give nothing and the rows below would
# test nothing. So what comes out has to be long enough and to hold read_on.
hc_src="$(awk '/^health_check\(\) \{/{f=1} f{print} f&&/^\}$/{exit}' "${GATE_DIR}/tls.sh")"
hc_lines="$(printf '%s\n' "${hc_src}" | grep -c . || true)"
case "${hc_src}" in *read_on*) hc_form=si ;; *) hc_form=no ;; esac
if [ "${hc_lines}" -lt 10 ] || [ "${hc_form}" != si ]; then
	echo "common_red: health_check did not come whole out of tls.sh (${hc_lines} lines, read_on ${hc_form})" >&2
	echo "common_red: the E rows would call something else or nothing, so this is a failure and not a skip" >&2
	exit 1
fi
eval "${hc_src}"

# E1 is the control: every node can be read and one of them leads.
out="$(health_check 2>&1)" && rc=0 || rc=$?
row "E1" "0" "${rc}" "health_check: three readable nodes with a leader among them answer 0"

# E2 and E3 look at one state twice, at the status and at the text. The caller
# gets the status and the operator gets the line, and both have to be right.
printf 'nolog' > "${RED}/state/2.mode"
out="$(health_check 2>&1)" && rc=0 || rc=$?
row "E2" "0" "${rc}" "health_check: a leader was found, so an unreadable third host does not change the answer"
said="$(printf '%s\n' "${out}" | grep -c 'node 2: role line COULD NOT BE READ' || true)"
lied="$(printf '%s\n' "${out}" | grep -c 'node 2: no role line yet' || true)"
row "E3" "1/0" "${said}/${lied}" "health_check: the unreadable node is NAMED unreadable, and no longer reported as having no role line"

# E4: node 1 is the only leader in these logs, so it becomes a follower for two
# rows and is put back afterwards.
cp "${RED}/home/1/naylamp/logs/node.log" "${RED}/state/node1.log.kept"
printf '2026-08-25T00:00:01Z role=follower leader=0 term=0\n2026-08-25T00:00:13Z role=follower leader=1 term=1\n' > "${RED}/home/1/naylamp/logs/node.log"
out="$(health_check 2>&1)" && rc=0 || rc=$?
row "E4" "2" "${rc}" "health_check: no leader found AND a host unreadable answers 2, which is not the same as a fleet that has no leader"

# E5: with every host readable and no leader, the answer is 1 and not 2.
printf '' > "${RED}/state/2.mode"
out="$(health_check 2>&1)" && rc=0 || rc=$?
row "E5" "1" "${rc}" "health_check: no leader with every host readable is still a plain no, and answers 1"
cp "${RED}/state/node1.log.kept" "${RED}/home/1/naylamp/logs/node.log"

# ---- F: the third answer of find_leader ----
#
# The state is a host that is alive and leads, and whose log cannot be read.
# find_leader must not answer that there is no leader.
#
# It has two forms. The one of omnibus.sh asks alive_on before it reads the
# log, and the one of servicehealth.sh does not. The first has two ways to its
# third answer, a probe of the process and a role line that cannot be read,
# and each has a row. A dead node has a row too, because it must not give the
# third answer.
#
# fl_take takes a function by its text and leaves it in fl_src. The check is
# made in the main shell. Inside `eval "$(...)"` its exit would only end a
# subshell, eval would take an empty text, and the previous definition would
# stay in use.
fl_src=""
fl_take() { # $1 file, $2 function, $3 fewest lines, $4 text it has to hold
	fl_src="$(awk -v fn="^$2\\\\(\\\\) \\\\{" '$0 ~ fn {f=1} f{print} f&&/^\}$/{exit}' "$1")"
	if [ "$(printf '%s\n' "${fl_src}" | grep -c . || true)" -lt "$3" ] || ! grep -q -- "$4" <<< "${fl_src}"; then
		echo "common_red: ${2} did not come whole out of ${1}; the F rows would test nothing" >&2
		return 1
	fi
	return 0
}

# The state of this section: the three nodes have a live pid, so alive_on
# answers 0 unless the mode says otherwise, and each row sets up the rest.
cp "${RED}/home/1/naylamp/logs/node.log" "${RED}/state/node1.log.f"
cp "${RED}/home/2/naylamp/logs/node.log" "${RED}/state/node2.log.f"
cp "${RED}/home/3/naylamp/logs/node.log" "${RED}/state/node3.log.f"
cp "${RED}/home/1/naylamp/naylampd.pid" "${RED}/state/node1.pid.f"
for n in 1 2 3; do printf '%s' "$$" > "${RED}/home/${n}/naylamp/naylampd.pid"; done
SEGUIDOR='2026-08-25T00:00:01Z role=follower leader=0 term=0\n2026-08-25T00:00:13Z role=follower leader=2 term=2\n'
LIDER='2026-08-25T00:00:01Z role=follower leader=0 term=0\n2026-08-25T00:00:12Z role=leader leader=%s term=2\n'

fl_take "${GATE_DIR}/omnibus.sh" leader_role 4 read_on || exit 1
eval "${fl_src}"
fl_take "${GATE_DIR}/omnibus.sh" find_leader 14 'unread=1' || exit 1
eval "${fl_src}"

# Node 2 is the leader and its log cannot be read; the other two are followers.
printf "${SEGUIDOR}" > "${RED}/home/1/naylamp/logs/node.log"
printf "${LIDER}" 2 > "${RED}/home/2/naylamp/logs/node.log"
printf "${SEGUIDOR}" > "${RED}/home/3/naylamp/logs/node.log"
printf 'nolog' > "${RED}/state/2.mode"
lr=0; leader_role 2 >/dev/null || lr=$?
row "F1" "2" "${lr}" "leader_role: a live host whose log cannot be read answers 2, which is the value the OM.kill branch reads"
rc=0; out="$(find_leader 2>/dev/null)" || rc=$?
row "F2" "2/" "${rc}/${out}" "find_leader, guarded shape, unreadable ROLE LINE: no leader found AND a host unreadable answers 2, not the 1 that means there is none"
printf '' > "${RED}/state/2.mode"

# The other way in: what cannot be read is whether the node is alive.
printf 'down' > "${RED}/state/2.mode"
rc=0; out="$(find_leader 2>/dev/null)" || rc=$?
row "F3" "2/" "${rc}/${out}" "find_leader, guarded shape, unreadable LIVENESS: the other way into the third value, which no row reached before"
printf '' > "${RED}/state/2.mode"

# And the case it must not be confused with: a dead node does not give the third
# value, because a dead node is known not to lead.
sleep 0 & muerto=$!
wait "${muerto}" 2>/dev/null || true
printf '%s' "${muerto}" > "${RED}/home/3/naylamp/naylampd.pid"
# Node 2 becomes a follower. With a live leader the function returns 0 before it
# looks at the dead node, and this row would test something else.
printf "${SEGUIDOR}" > "${RED}/home/2/naylamp/logs/node.log"
rc=0; out="$(find_leader 2>/dev/null)" || rc=$?
row "F4" "1/" "${rc}/${out}" "find_leader, guarded shape: a DEAD node does not raise the third value, which is the distinction the guard exists for"
printf '%s' "$$" > "${RED}/home/3/naylamp/naylampd.pid"

# The form without that check, on the same state.
fl_take "${GATE_DIR}/servicehealth.sh" find_leader 12 'unread=1' || exit 1
eval "${fl_src}"
printf "${LIDER}" 2 > "${RED}/home/2/naylamp/logs/node.log"
printf 'nolog' > "${RED}/state/2.mode"
rc=0; out="$(find_leader 2>/dev/null)" || rc=$?
row "F5" "2/" "${rc}/${out}" "find_leader without the guard: the same state gives the same 2, so the two code shapes agree"
printf '' > "${RED}/state/2.mode"

# 2 does not take the place of 1: with every host readable and no leader,
# the answer is a plain no.
printf "${SEGUIDOR}" > "${RED}/home/2/naylamp/logs/node.log"
rc=0; out="$(find_leader 2>/dev/null)" || rc=$?
row "F6" "1/" "${rc}/${out}" "find_leader: no leader with every host readable is still a plain no, and answers 1"

# A leader that is found is a leader even when another host cannot be read.
# The unreadable one comes before the leader; after it, the function would
# return before it got there.
printf 'nolog' > "${RED}/state/1.mode"
printf "${LIDER}" 3 > "${RED}/home/3/naylamp/logs/node.log"
rc=0; out="$(find_leader 2>/dev/null)" || rc=$?
row "F7" "0/3" "${rc}/${out}" "find_leader: a leader found AFTER an unreadable host is still a leader, which is the order that proves it"
printf '' > "${RED}/state/1.mode"

# ---- F8: the note, from end to end, on a path that ends well ----
#
# The loop prints its note, a later look finds a leader, the function returns 0
# and the run goes on, so the note stays in the record of a run that passed. The
# cluster.sh of this row makes the log of node 2 readable again when it is told
# to start, as a real start would.
#
# Both outputs are captured: the note does not name the host, and find_leader
# names it on stderr.
mkdir -p "${RED}/fakegate"
cat > "${RED}/fakegate/cluster.sh" <<'FAKE'
#!/usr/bin/env bash
[ "${1:-}" = start ] && : > "${NAYLAMP_RED_DIR}/state/2.mode"
exit 0
FAKE
chmod +x "${RED}/fakegate/cluster.sh"
# find_leader goes back to the one of omnibus.sh, which is where the
# function of this row comes from. The message this row counts is
# different in the two forms.
fl_take "${GATE_DIR}/omnibus.sh" find_leader 14 'unread=1' || exit 1
eval "${fl_src}"

# The three logs are set, not only the two this row looks at. F7 left node 3 as
# the leader, and with a leader to be read the loop would not start.
printf "${SEGUIDOR}" > "${RED}/home/1/naylamp/logs/node.log"
printf "${LIDER}" 2 > "${RED}/home/2/naylamp/logs/node.log"
printf "${SEGUIDOR}" > "${RED}/home/3/naylamp/logs/node.log"
printf 'nolog' > "${RED}/state/2.mode"
nota_out="$(
	set +e
	exec 2>&1
	GATE_DIR="${RED}/fakegate"
	RESTART_TRIES=3
	RELOCATE_SETTLE_S=0
	note() { echo "gate: $*"; }
	wait_for_leader() { return 0; }
	eval "$(awk '/^ensure_leader_off_1\(\) \{/{f=1} f{print} f&&/^\}$/{exit}' "${AQUI_GATE}/omnibus.sh")"
	ensure_leader_off_1
	echo "rc=$?"
)"
dice="$(printf '%s\n' "${nota_out}" | grep -c 'could NOT BE NAMED' || true)"
nombra="$(printf '%s\n' "${nota_out}" | grep -c 'find_leader: node 2 .*could not be read' || true)"
miente="$(printf '%s\n' "${nota_out}" | grep -c 'leader is on node none' || true)"
verde="$(printf '%s\n' "${nota_out}" | grep -c '^rc=0$' || true)"
row "F8" "1/1/0/1" "${dice}/${nombra}/${miente}/${verde}" "the run says the leader could not be named AND names the host on stderr, never says none, and the loop RECOVERS so the run goes on to seal"
printf '' > "${RED}/state/2.mode"
cp "${RED}/state/node1.log.f" "${RED}/home/1/naylamp/logs/node.log"
cp "${RED}/state/node2.log.f" "${RED}/home/2/naylamp/logs/node.log"
cp "${RED}/state/node3.log.f" "${RED}/home/3/naylamp/logs/node.log"
cp "${RED}/state/node1.pid.f" "${RED}/home/1/naylamp/naylampd.pid"

# ---- G: the third answer of wait_converged ----
#
# An unreadable host must not make cluster_converged answer that a fleet has not
# converged. That answer reaches a note, and the note would say something false
# in the record of a run that passed.
#
# leader_role is taken from this same script, checkquorum.sh, and not left as
# section F had it, so that the rows speak of one file.
fl_take "${GATE_DIR}/checkquorum.sh" leader_role 4 read_on || exit 1
eval "${fl_src}"
fl_take "${GATE_DIR}/checkquorum.sh" cluster_converged 18 'return 2' || exit 1
eval "${fl_src}"
fl_take "${GATE_DIR}/checkquorum.sh" wait_converged 16 'return 2' || exit 1
eval "${fl_src}"
POLL_S=0

CONV='2026-08-25T00:00:01Z role=follower leader=0 term=0\n2026-08-25T00:00:13Z role=%s leader=1 term=2\n'
printf "${CONV}" leader   > "${RED}/home/1/naylamp/logs/node.log"
printf "${CONV}" follower > "${RED}/home/2/naylamp/logs/node.log"
printf "${CONV}" follower > "${RED}/home/3/naylamp/logs/node.log"
rc=0; wait_converged 0 || rc=$?
row "G1" "0" "${rc}" "wait_converged: one leader and all three naming it is converged, which is the control"

printf 'nolog' > "${RED}/state/3.mode"
rc=0; wait_converged 0 || rc=$?
row "G2" "2" "${rc}" "wait_converged: a fleet that IS converged with one host unreadable answers 2, where it used to answer 1 and the note said it had not reconverged"
printf '' > "${RED}/state/3.mode"

printf "${CONV}" follower > "${RED}/home/1/naylamp/logs/node.log"
rc=0; wait_converged 0 || rc=$?
row "G3" "1" "${rc}" "wait_converged: no leader with every host readable is still a plain no, so the 2 does not swallow the 1"

# ---- H: the three branches that use the answer ----
#
# G1 to G3 run wait_converged. These run what f1_red does with its answer: three
# branches that write a note and give no verdict, with a row for each.
#
# The block is taken from the script by its text, from the line that declares wc
# to the `fi`, and runs with wait_converged set to each of its three values.
h_src="$(awk '/^\tlocal wc=0$/{f=1} f{print} f&&/^\tfi$/{exit}' "${GATE_DIR}/checkquorum.sh")"
if [ "$(printf '%s\n' "${h_src}" | grep -c . || true)" -lt 12 ] || ! [[ ${h_src} == *'wc}" -eq 2'* ]]; then
	echo "common_red: el bloque de las tres ramas no salio entero de checkquorum.sh; las filas H no medirian nada" >&2
	exit 1
fi
w_src="$(awk '/^wait_converged\(\) \{/{f=1} f{print} f&&/^\}$/{exit}' "${GATE_DIR}/checkquorum.sh")"
if [ "$(printf '%s\n' "${w_src}" | grep -c . || true)" -lt 20 ] || ! [[ ${w_src} == *'unread=0'* ]]; then
	echo "common_red: wait_converged no salio entera de checkquorum.sh; H6 y H7 no medirian nada" >&2
	exit 1
fi

h_rama() { # $1 what wait_converged returns, $2 what find_leader returns
	(
		set +e
		CONVERGE_TIMEOUT_S=1
		note() { echo "gate: $*"; }
		eval "wait_converged() { return $1; }"
		eval "find_leader() { [ ${2} -eq 0 ] && printf '1'; return ${2}; }"
		eval "_h_bloque() {
${h_src}
}"
		_h_bloque
	)
}
got="$(h_rama 0 0 | grep -c 'reconverged after heal, leader is node 1' || true)"
row "H1" "1" "${got}" "the if names the leader when wait_converged answers 0, which is the branch a green run lands in normally"
got="$(h_rama 2 0 | grep -c 'could NOT BE TOLD' || true)"
lie="$(h_rama 2 0 | grep -c 'did not reconverge' || true)"
row "H2" "1/0" "${got}/${lie}" "and with 2 it says the answer could not be told, where it used to assert the cluster had not reconverged: the tenth site, on the branch that is the WIDE path"
got="$(h_rama 1 0 | grep -c 'did not reconverge' || true)"
row "H3" "1" "${got}" "and with 1 it still says the cluster did not reconverge, because that one is true and the fix must not swallow it"

# H4 and H5: the other two branches of the inner `if`, the one of find_leader.
got="$(h_rama 0 2 | grep -c 'could NOT BE NAMED because' || true)"
row "H4" "1" "${got}" "the inner if names the read as unreadable when find_leader answers 2, instead of reporting no leader"
got="$(h_rama 0 1 | grep -c 'no node reports the leader role' || true)"
row "H5" "1" "${got}" "and with 1 it says no node reports it, which is the true one and must survive the fix"

# H6: wait_converged does not give up at the first unreadable answer. G1 to G3
# call it with no time to wait, so they go through its loop once.
# cluster_converged is replaced here, because the row is about the loop and
# not about the reading.
h_bucle() { # $1 the value of the first turn, $2 the one of the others
	(
		set +e
		POLL_S=0
		# The row brings its own clock, as it brings its own cluster_converged: it
		# answers only date +%s, reads 100 for the start and the first two hundred
		# checks, and then one second more per check, so a budget of 1 runs out
		# after the 201st read in whatever second the arm runs. On the real clock
		# it runs out at the first change of second, which can come right after
		# the first read, and H6 then answers 2. A file carries the count, because
		# each $(date +%s) runs in a subshell of its own.
		echo 0 > "${RED}/state/h-clock"
		date() { [ "$*" = "+%s" ] || return 1; local n; n="$(cat "${RED}/state/h-clock")"; echo "$((n + 1))" > "${RED}/state/h-clock"; if [ "${n}" -le 200 ]; then echo 100; else echo "$((n - 100))"; fi; }
		# The cluster_converged of this row ends the row after 1000 reads, about
		# five times the 201 a sound loop makes, with an answer that begins with
		# rc= and says why. A loop whose budget never runs out then fails the
		# row, and does not hold the script. It ends the subshell with status 0,
		# so that under set -e and pipefail the answer reaches the row.
		eval "i=0; cluster_converged() { i=\$((i + 1)); if [ \"\${i}\" -gt 1000 ]; then echo \"rc=none, the row stopped the loop after 1000 reads of cluster_converged\"; exit 0; fi; [ \"\${i}\" -ne 1 ] || return $1; return $2; }"
		eval "${w_src}"
		wait_converged 1
		r=$?
		# The loop reads the clock once at the start and once after each read, and
		# stops at the first check at which the budget has run out: 202 times. Any
		# other count means it read another clock, stopped early or overshot the
		# budget, and the row says so.
		c="$(cat "${RED}/state/h-clock")"
		[ "${c}" -eq 202 ] || r="${r}, the row clock read ${c} times"
		echo "rc=${r}"
	)
}
got="$(h_bucle 2 1 | tail -1)"
row "H6" "rc=1" "${got}" "wait_converged does not let one unreadable read taint the budget: the latch describes the LAST read, not the history"
got="$(h_bucle 2 2 | tail -1)"
row "H7" "rc=2" "${got}" "and when the budget really runs out with a read still missing, it does answer 2"

# H8 and H9: the two branches of the precondition of F0.
p_src="$(awk '/^precondition\(\) \{/{f=1} f{print} f&&/^\}$/{exit}' "${GATE_DIR}/checkquorum.sh")"
if [ "$(printf '%s\n' "${p_src}" | grep -c . || true)" -lt 25 ] || ! [[ ${p_src} == *'rl0rc}" -ne 0'* ]]; then
	echo "common_red: precondition no salio entera de checkquorum.sh; las filas H8 y H9 no medirian nada" >&2
	exit 1
fi
h_pre() { # $1 what leader_role returns, $2 what wait_converged returns
	(
		set +e
		CONVERGE_TIMEOUT_S=1
		NODE_IDS=(1 2 3)
		note() { :; }
		stop() { echo "STOP $*"; exit 3; }
		alive_on() { return 0; }
		role_line_count() { printf '7'; return 0; }
		find_leader() { printf '1'; return 0; }
		eval "leader_role() { [ ${1} -eq 0 ] && printf 'role=leader leader=1'; return ${1}; }"
		eval "wait_converged() { return ${2}; }"
		eval "${p_src}"
		precondition
	)
}
got="$(h_pre 2 0 | grep -c 'answers alive but its role line could not be read' || true)"
row "H8" "1" "${got}" "F0 stops naming the unreadable role line instead of claiming the node has none, which is what used to make the branch below unreachable"
got="$(h_pre 0 2 | grep -c 'could not be told' || true)"
row "H9" "1" "${got}" "and F0's own third value has a row, which it did not: a mutant killing its condition left the whole arm green"

cp "${RED}/state/node1.log.f" "${RED}/home/1/naylamp/logs/node.log"
cp "${RED}/state/node2.log.f" "${RED}/home/2/naylamp/logs/node.log"
cp "${RED}/state/node3.log.f" "${RED}/home/3/naylamp/logs/node.log"

# ---- T: the two forms that must not be used ----
#
# run_on in a condition, and run_on piped into a local grep -q, hide a host that
# cannot be read. This sweep looks for both in every script of gate/. It does
# not see into a quoted string, so a pipe that runs on the host is not counted.
#
# The sweep judges nothing and leaves nothing out, not even comments or this
# file. What it finds has to be equal, byte for byte, to
# gate/common_red_pins.txt. Each line there has the file and the exact text, and
# no line number, so that an edit above it changes nothing, while a new line, a
# changed one or a missing one gives a difference. To accept a new one, run the
# sweep, read the difference and write the file again. The file is not a script,
# so the sweep does not read it.
BANNED_RE='\b(if|while|until)[[:space:]]+!?[[:space:]]*run_on[[:space:]]|run_on.*\|[[:space:]]*grep -q'
PINS="${GATE_DIR}/common_red_pins.txt"
sweep() {
	local f
	for f in $(cd "${GATE_DIR}" && printf '%s\n' *.sh | LC_ALL=C sort); do
		(cd "${GATE_DIR}" && grep -HE "${BANNED_RE}" -- "${f}" || true)
	done | LC_ALL=C sort
}
hits="$(sweep)"
if [ "${hits}" = "$(cat "${PINS}")" ]; then
	eq=equal
else
	# diff exits 1 when the files differ. Under pipefail and set -e that status
	# would end the script here, before the row is printed, so it is kept. It
	# has three values: 0 and 1 say whether the files are equal, and 2 says that
	# diff could not compare them, which must not read as a difference.
	diff_out="$(diff <(printf '%s\n' "${hits}") "${PINS}" 2>&1)" && diff_rc=0 || diff_rc=$?
	# head ends after its lines, and with a long difference printf then writes
	# to a closed pipe. Under pipefail that status would end the script too. It
	# says nothing about the files, so here it is dropped.
	if [ "${diff_rc}" -gt 1 ]; then
		eq="UNREADABLE: diff could not compare the sweep against ${PINS} (status ${diff_rc}): $(printf '%s' "${diff_out}" | head -n 1 || true)"
	else
		eq="MISMATCH: $(printf '%s\n' "${diff_out}" | head -n 4 | tr '\n' ';' || true)"
	fi
fi
row "T1" "equal" "${eq}" "tripwire: the sweep over the gates equals the pinned set byte for byte, nobody judges a hit"

staged="${RED}/state/tripwire-stage.sh"
printf 'if run_on 1 "test -e x"; then :; fi\nrun_on 1 "cat f" 2>/dev/null | grep -q yes\n' > "${staged}"
hits="$(grep -cE "${BANNED_RE}" "${staged}" || true)"
row "T2" "2" "${hits}" "tripwire, red of the tripwire: the two banned shapes are caught when staged"

printf '# if run_on 1 "test -e x"; then :; fi\n' > "${staged}"
hits="$(grep -cE "${BANNED_RE}" "${staged}" || true)"
row "T3" "1" "${hits}" "tripwire: a comment naming the idiom shows in the sweep like any other line, so it can only live as a pin, never as a judgment call"

# ---- verdict ------------------------------------------------------------------

echo "common_red: ${FAILURES} failing rows"
[ "${FAILURES}" -eq 0 ]
