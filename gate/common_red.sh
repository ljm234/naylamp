#!/usr/bin/env bash
# common_red.sh: the tests of common.sh and cluster-common.sh, and of the parts
# of other gates that read what a host answers.
#
# They run ask_on, read_on and alive_on against a stub of ssh, which runs the
# remote commands for real, with bash, inside made-up home folders. Only sudo
# iptables is replaced. The rows cover the three answers of those functions,
# `omnibus.sh hygiene` from end to end, and the functions that decide something
# by them. The ones of the gates are taken from each script by their text.
#
# The stub cannot be taken for the real ssh. It answers only for the made-up
# hosts of NAYLAMP_GATE_HOSTS and only with NAYLAMP_RED_ARM=1. Otherwise it says
# what it is on stderr and fails, so a real gate that found it first in its PATH
# would stop at its first question. The work folder is gate/out/common-red. Git
# ignores it, every run makes it again, and it is removed when every row passes.
# Nothing is exported to the shell that calls this script.
#
# shellcheck disable=SC2034  # the functions under test read what the rows set
set -euo pipefail
export LC_ALL=C

# The first line names the bench, which tells a saved run from a text that
# quotes its rows.
echo "BENCH: common_red"

GATE_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
RED="${GATE_DIR}/out/common-red"

ROWS=0
FAILURES=0
row() {
	local id="$1" want="$2" got="$3" why="$4"
	ROWS=$((ROWS + 1))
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
		echo "common_red: every row passes, and the work folder is removed"
	else
		echo "common_red: ${FAILURES} failing rows, or a run that stopped; the work folder stays in gate/out/common-red, and make clean removes it" >&2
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
# It maps user@host to a node and runs the command with bash inside the home
# folder of that node, with the folder of the stubs first in PATH so that sudo is
# the one below. The /proc of a node is a folder of its home. It skips the
# options but one: without -n it reads its input to the end, as ssh does.
# state/<n>.mode puts a node in one of four states:
#
#   down   everything fails with 255 except a bare `true`, which is what
#          require_hosts_reachable sends. It is a connection that dies in the
#          middle of a run, after that check has passed
#   cut    a command that reads a file prints two lines and dies, as when ssh is
#          cut in the middle of a cat
#   nolog  everything answers except a read of the node log. cut cannot give
#          this state when the answer is one line, because the last line that
#          read_on adds still fits in the two that are kept
#   late   what a command writes to its stderr arrives after all the rest, as it
#          can with ssh
cat > "${RED}/bin/ssh" <<'STUB'
#!/usr/bin/env bash
set -u
RED="${NAYLAMP_RED_DIR:?stub needs NAYLAMP_RED_DIR}"
host=""
reads=yes
while [ $# -gt 0 ]; do
	case "$1" in
		-o|-i|-l|-p|-F) shift 2 ;;
		-n) reads=no; shift ;;
		-*) shift ;;
		*@*) host="${1##*@}"; shift ;;
		*) break ;;
	esac
done
cmd="$*"
cmd="${cmd//\/proc\//proc/}"
[ "${reads}" = no ] || cat > /dev/null
if [ "${NAYLAMP_RED_ARM:-}" != 1 ]; then
	echo "common_red ssh stub: this is not the real ssh, and it does not answer without NAYLAMP_RED_ARM=1" >&2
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
	echo "common_red ssh stub: this is not the real ssh, and ${host:-no-host} is not one of its hosts" >&2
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
if [ "${mode}" = late ]; then
	cd "${RED}/home/${n}" && PATH="${RED}/bin:${PATH}" NAYLAMP_RED_NODE="${n}" bash -c "${cmd}" 2> "${RED}/state/${n}.stderr"
	rc=$?
	cat "${RED}/state/${n}.stderr" >&2
	exit "${rc}"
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
	echo "common_red sudo stub: it only knows iptables" >&2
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
		echo "common_red sudo stub: it does not know iptables ${op}" >&2
		exit 1
		;;
esac
SHIM
chmod +x "${RED}/bin/sudo"

# ---- 0: the stubs themselves ----

out="$("${RED}/bin/ssh" -n -o BatchMode=yes root@203.0.113.9 true 2>&1)" && rc=0 || rc=$?
row "0a" "255" "${rc}" "the stub refuses a host that is not one of the made-up ones"
case "${out}" in
	*not\ the\ real\ ssh*) row "0b" "named" "named" "and says what it is" ;;
	*) row "0b" "named" "silent" "and says what it is" ;;
esac

out="$(env -u NAYLAMP_RED_ARM "${RED}/bin/ssh" -n ubuntu@203.0.113.11 true 2>&1)" && rc=0 || rc=$?
row "0c" "255" "${rc}" "the stub refuses to answer without NAYLAMP_RED_ARM=1"

out="$(env -u NAYLAMP_RED_ARM bash -c "source '${GATE_DIR}/common.sh'" 2>&1)" && rc=0 || rc=$?
row "0d" "2" "${rc}" "common.sh refuses the hosts of the documentation range without that variable"
case "${out}" in
	*refusing\ to\ run*) row "0e" "named" "named" "and says so" ;;
	*) row "0e" "named" "silent" "and says so" ;;
esac

out="$(bash -c "source '${GATE_DIR}/common.sh'" 2>&1)" && rc=0 || rc=$?
case "${out}" in
	*NAYLAMP_RED_ARM=1,\ so\ ssh\ may\ be\ a\ stub*) row "0f" "banner" "banner" "with the variable, every gate says that it is a test run" ;;
	*) row "0f" "banner" "missing" "with the variable, every gate says that it is a test run" ;;
esac

out="$(env NAYLAMP_GATE_HOSTS="10.0.0.1,10.0.0.2,10.0.0.3" NAYLAMP_GATE_PRIVATE="172.16.0.4,172.16.0.5,172.16.0.6" NAYLAMP_RED_ARM=0 bash -c "source '${GATE_DIR}/common.sh'" 2>&1)" && rc=0 || rc=$?
case "${out}" in
	*NAYLAMP_RED_ARM=1,\ so\ ssh\ may\ be\ a\ stub*) row "0g" "clean" "banner" "with other addresses common.sh says nothing" ;;
	*) row "0g" "clean" "clean" "with other addresses common.sh says nothing" ;;
esac

export NAYLAMP_RED_NODE=2
"${RED}/bin/sudo" iptables -C INPUT -s 198.51.100.1 -j DROP 2>/dev/null && rc=0 || rc=$?
row "0h" "1" "${rc}" "stub of sudo: a rule that is not there answers 1"
echo "INPUT 198.51.100.1" >> "${RED}/state/rules.2"
"${RED}/bin/sudo" iptables -C INPUT -s 198.51.100.1 -j DROP 2>/dev/null && rc=0 || rc=$?
row "0i" "0" "${rc}" "stub of sudo: a rule that is there answers 0"
"${RED}/bin/sudo" iptables -D INPUT -s 198.51.100.1 -j DROP 2>/dev/null && rc=0 || rc=$?
row "0j" "0" "${rc}" "stub of sudo: deleting it answers 0"
"${RED}/bin/sudo" iptables -D INPUT -s 198.51.100.1 -j DROP 2>/dev/null && rc=0 || rc=$?
row "0k" "1" "${rc}" "stub of sudo: deleting it again answers 1, which is what ends the loops that clean up"
unset NAYLAMP_RED_NODE

printf 'down' > "${RED}/state/2.mode"
"${RED}/bin/ssh" -n ubuntu@203.0.113.12 true >/dev/null 2>&1 && rc=0 || rc=$?
row "0l" "0" "${rc}" "a host marked down still answers a plain true"
"${RED}/bin/ssh" -n ubuntu@203.0.113.12 uptime >/dev/null 2>&1 && rc=0 || rc=$?
row "0m" "255" "${rc}" "and fails the next call, as when the connection is lost in the middle of a run"
printf '' > "${RED}/state/2.mode"

printf 'cut' > "${RED}/state/1.mode"
out="$("${RED}/bin/ssh" -n ubuntu@203.0.113.11 'cat naylamp/logs/node.log; echo __TERMINATOR__' 2>/dev/null)" && rc=0 || rc=$?
case "${out}" in
	*__TERMINATOR__*) got="terminator" ;;
	*) got="no-terminator" ;;
esac
row "0n" "no-terminator/255" "${got}/${rc}" "an answer that was cut has no last line, and its status is 255"
printf '' > "${RED}/state/1.mode"

# nolog has rows of its own, as the other two states do. The bare probe still
# answers, so the host is alive, and only the read of the log fails.
printf 'nolog' > "${RED}/state/2.mode"
"${RED}/bin/ssh" -n ubuntu@203.0.113.12 true >/dev/null 2>&1 && rc=0 || rc=$?
row "0o" "0" "${rc}" "a host marked nolog answers a plain true"
out="$("${RED}/bin/ssh" -n ubuntu@203.0.113.12 'grep -E "role=" naylamp/logs/node.log | tail -1' 2>/dev/null)" && rc=0 || rc=$?
row "0p" "255/" "${rc}/${out}" "and only the read of its log fails"
printf '' > "${RED}/state/2.mode"

# ---- the real files, sourced once ----

source "${GATE_DIR}/common.sh"
source "${GATE_DIR}/verdicts.sh"
source "${GATE_DIR}/cluster-common.sh"

# ---- A: ask_on ----------------------------------------------------------------

ask_on 1 "true" && rc=0 || rc=$?
row "A1" "0" "${rc}" "ask_on: a true question answers yes"
ask_on 1 "false" && rc=0 || rc=$?
row "A2" "1" "${rc}" "ask_on: a false one answers no"
printf 'down' > "${RED}/state/2.mode"
ask_on 2 "true" && rc=0 || rc=$?
row "A3" "2" "${rc}" "ask_on: a host that is down cannot be read, which is not a no"
ask_on 1 "echo probe-noise-on-purpose; true" && rc=0 || rc=$?
row "A4" "0" "${rc}" "ask_on: what the question prints does not change the answer"

if run_on 2 "test -e naylamp/never-there"; then old=present; else old=absent; fi
ask_on 2 "test -e naylamp/never-there" && rc=0 || rc=$?
row "A5" "absent/2" "${old}/${rc}" "a plain ssh takes a host that is down for a no, and ask_on does not"
printf '' > "${RED}/state/2.mode"

asked=0
while read -r x; do
	ask_on 1 "test ${x} = ${x}" && asked=$((asked + 1))
done <<< "$(printf 'a\nb\nc\n')"
row "A6" "3" "${asked}" "ask_on: a loop that reads a list asks about every line of it"

# ---- B: read_on ---------------------------------------------------------------

out="$(read_on 1 "0" "printf '5\\n'")" && rc=0 || rc=$?
row "B1" "0/5" "${rc}/${out}" "read_on: a whole answer comes with its value"
out="$(read_on 1 "0 1" "echo v; false")" && rc=0 || rc=$?
row "B2" "0/v" "${rc}/${out}" "read_on: another status that is allowed is an answer too, as with grep -c"
out="$(read_on 1 "0" "echo v; false")" && rc=0 || rc=$?
row "B3" "2" "${rc}" "read_on: a status that is not allowed is not an answer"
printf 'down' > "${RED}/state/2.mode"
out="$(read_on 2 "0" "printf x")" && rc=0 || rc=$?
row "B4" "2" "${rc}" "read_on: a host that is down cannot be read"
printf '' > "${RED}/state/2.mode"
printf 'cut' > "${RED}/state/1.mode"
out="$(read_on 1 "0" "cat naylamp/logs/node.log")" && rc=0 || rc=$?
row "B5" "2" "${rc}" "read_on: an answer that was cut has no last line and cannot be read"
printf '' > "${RED}/state/1.mode"
out="$(read_on 1 "0" "true")" && rc=0 || rc=$?
row "B6" "0/" "${rc}/${out}" "read_on: an empty answer is an answer when the command ended well"
out="$(read_on 1 "0" "cd naylamp && cat logs/node.log")" && rc=0 || rc=$?
want="$(cat "${RED}/home/1/naylamp/logs/node.log")"
row "B7" "0/$(printf '%s' "${want}" | shasum -a 256 | cut -c1-16)" "${rc}/$(printf '%s' "${out}" | shasum -a 256 | cut -c1-16)" "read_on: a log arrives byte for byte"
out="$(read_on 3 "0" "cd naylamp && cat logs/absent.log")" && rc=0 || rc=$?
row "B8" "2" "${rc}" "read_on: a log that is missing cannot be read, and is not an empty one"
printf 'late' > "${RED}/state/1.mode"
out="$(told_on 1 'echo one; echo two >&2; false')"
row "B9" "one two exit=1 " "$(printf '%s\n' "${out}" | tr '\n' ' ')" "told_on: the status comes last, also when ssh brings the stderr of the command after the rest"
printf '' > "${RED}/state/1.mode"

# ---- C: alive_on and stop_on --------------------------------------------------

# runs_on <node> <program> <pid>: that process runs there, it is that program, and
# the pid file of the node has its number.
runs_on() {
	mkdir -p "${RED}/home/$1/proc/$3"
	ln -sfn "/home/ubuntu/naylamp/bin/$2" "${RED}/home/$1/proc/$3/exe"
	printf '%s' "$3" > "${RED}/home/$1/naylamp/naylampd.pid"
}

runs_on 1 naylampd "$$"
alive_on 1 && rc=0 || rc=$?
row "C1" "0" "${rc}" "alive_on: a naylampd that runs is alive"
sleep 0 & deadpid=$!
wait "${deadpid}" 2>/dev/null || true
printf '%s' "${deadpid}" > "${RED}/home/1/naylamp/naylampd.pid"
alive_on 1 && rc=0 || rc=$?
row "C2" "1" "${rc}" "alive_on: a dead pid is dead"
alive_on 3 && rc=0 || rc=$?
row "C3" "1" "${rc}" "alive_on: with no file for the pid the node is dead, and it could be read"
printf 'down' > "${RED}/state/2.mode"
alive_on 2 && rc=0 || rc=$?
row "C4" "2" "${rc}" "alive_on: a host that is down cannot be read"
printf '' > "${RED}/state/2.mode"
# After a restart of the host its number can go to a program that is not a node.
sleep 60 & other=$!
runs_on 1 bash "${other}"
alive_on 1 && rc=0 || rc=$?
stop_on 1 naylamp/naylampd.pid
case "$(ps -p "${other}" -o stat= || true)" in ''|Z*) left=ended ;; *) left=runs ;; esac
row "C5" "1/runs" "${rc}/${left}" "alive_on and stop_on: a process that is not a naylampd is not the node, and it is left alone"
kill "${other}" 2>/dev/null || true
wait "${other}" 2>/dev/null || true
printf '%s' "$$" > "${RED}/home/3/naylamp/naylampd-mutant.pid"
runs_on 3 naylampd-mutant "$$"
rm "${RED}/home/3/naylamp/naylampd.pid"
alive_on 3 naylamp/naylampd-mutant.pid && rc=0 || rc=$?
row "C6" "0" "${rc}" "alive_on: it goes by the pid file that it is given"
rm "${RED}/home/3/naylamp/naylampd-mutant.pid"

# ---- D: omnibus.sh hygiene, from end to end ----

out="$(bash "${GATE_DIR}/omnibus.sh" hygiene 2>&1)" && rc=0 || rc=$?
case "${out}" in
	*OM.hygiene:\ no\ partition\ rule\ remains*) got="pass" ;;
	*) got="no-pass" ;;
esac
row "D1" "0/pass" "${rc}/${got}" "OM.hygiene passes over a clean fleet"

echo "INPUT 198.51.100.1" >> "${RED}/state/rules.2"
out="$(bash "${GATE_DIR}/omnibus.sh" hygiene 2>&1)" && rc=0 || rc=$?
case "${out}" in
	*OM.hygiene:\ node\ 2\ still\ drops\ input\ from\ node\ 1*) got="fail-leftover" ;;
	*) got="other" ;;
esac
row "D2" "fail-leftover" "${got}" "OM.hygiene fails over a rule that was left behind, and names the pair"
: > "${RED}/state/rules.2"

printf 'down' > "${RED}/state/2.mode"
out="$(bash "${GATE_DIR}/omnibus.sh" hygiene 2>&1)" && rc=0 || rc=$?
case "${out}" in
	*OM.hygiene:\ no\ partition\ rule\ remains*) got="passes-anyway" ;;
	*unreadable*|*did\ not\ answer*|*could\ not\ be\ read*) got="fail-unreadable" ;;
	*) got="other" ;;
esac
row "D3" "fail-unreadable" "${got}" "OM.hygiene fails over a host that cannot be read"
printf '' > "${RED}/state/2.mode"

printf 'red-arm fake naylampd, a DIFFERENT build on node 3\n' > "${RED}/home/3/naylamp/bin/naylampd"
out="$(bash "${GATE_DIR}/omnibus.sh" hygiene 2>&1)" && rc=0 || rc=$?
case "${out}" in
	*no\ longer\ carry\ the\ same\ naylampd*) got="fail-digest" ;;
	*) got="other" ;;
esac
row "D4" "fail-digest" "${got}" "OM.hygiene fails over a host with another binary"
printf 'red-arm fake naylampd, same build everywhere\n' > "${RED}/home/3/naylamp/bin/naylampd"

# ---- E: health_check of tls.sh ----
#
# The function is taken from tls.sh by its text and evaluated here, so that
# these rows run the real one. tls.sh is not run whole, because its checks need
# tcpdump, openssl, a host that captures traffic, and certificates.
#
# If the text stopped matching, awk would give nothing and the rows below would
# test nothing. So what comes out has to be long enough and to hold leader_role.
hc_src="$(awk '/^health_check\(\) \{/{f=1} f{print} f&&/^\}$/{exit}' "${GATE_DIR}/tls.sh")"
hc_lines="$(printf '%s\n' "${hc_src}" | grep -c . || true)"
case "${hc_src}" in *leader_role*) hc_form=yes ;; *) hc_form=no ;; esac
if [ "${hc_lines}" -lt 10 ] || [ "${hc_form}" != yes ]; then
	echo "common_red: health_check was not found whole in tls.sh (${hc_lines} lines, leader_role in it: ${hc_form}), so the rows E would test nothing" >&2
	exit 1
fi
eval "${hc_src}"

# E1 is the control: every node can be read and one of them leads.
out="$(health_check 2>&1)" && rc=0 || rc=$?
row "E1" "0" "${rc}" "health_check: the three are read and one leads: 0"

# E2 and E3 look at one state twice, at the status and at the text. The caller
# gets the status and the operator gets the line, and both have to be right.
printf 'nolog' > "${RED}/state/2.mode"
out="$(health_check 2>&1)" && rc=0 || rc=$?
row "E2" "0" "${rc}" "health_check: one leads and a third one cannot be read: 0"
said="$(printf '%s\n' "${out}" | grep -c 'node 2: the role line could not be read' || true)"
lied="$(printf '%s\n' "${out}" | grep -c 'node 2: no role line yet' || true)"
row "E3" "1/0" "${said}/${lied}" "and that one is named as one that cannot be read"

# E4: node 1 is the only leader in these logs, so it becomes a follower for two
# rows and is put back afterwards.
cp "${RED}/home/1/naylamp/logs/node.log" "${RED}/state/node1.log.kept"
printf '2026-08-25T00:00:01Z role=follower leader=0 term=0\n2026-08-25T00:00:13Z role=follower leader=1 term=1\n' > "${RED}/home/1/naylamp/logs/node.log"
out="$(health_check 2>&1)" && rc=0 || rc=$?
row "E4" "2" "${rc}" "health_check: none leads and one cannot be read: 2"

# E5: with every host readable and no leader, the answer is 1 and not 2.
printf '' > "${RED}/state/2.mode"
out="$(health_check 2>&1)" && rc=0 || rc=$?
row "E5" "1" "${rc}" "health_check: none leads and the three are read: 1"
cp "${RED}/state/node1.log.kept" "${RED}/home/1/naylamp/logs/node.log"

# ---- F: the third answer of find_leader ----
#
# The state is a host that is alive and leads, and whose log cannot be read.
# find_leader must not answer that there is no leader. It has two ways to its
# third answer, a probe of the process and a role line that cannot be read, and
# each has a row. A dead node has a row too, because it must not give the third
# answer.

# The state of this section: the three nodes have a live pid, so alive_on
# answers 0 unless the mode says otherwise, and each row sets up the rest.
cp "${RED}/home/1/naylamp/logs/node.log" "${RED}/state/node1.log.f"
cp "${RED}/home/2/naylamp/logs/node.log" "${RED}/state/node2.log.f"
cp "${RED}/home/3/naylamp/logs/node.log" "${RED}/state/node3.log.f"
cp "${RED}/home/1/naylamp/naylampd.pid" "${RED}/state/node1.pid.f"
for n in 1 2 3; do runs_on "$n" naylampd "$$"; done
FOLLOWER_LINES='2026-08-25T00:00:01Z role=follower leader=0 term=0\n2026-08-25T00:00:13Z role=follower leader=2 term=2\n'
LEADER_LINES='2026-08-25T00:00:01Z role=follower leader=0 term=0\n2026-08-25T00:00:12Z role=leader leader=%s term=2\n'

# Node 2 is the leader and its log cannot be read; the other two are followers.
printf "${FOLLOWER_LINES}" > "${RED}/home/1/naylamp/logs/node.log"
printf "${LEADER_LINES}" 2 > "${RED}/home/2/naylamp/logs/node.log"
printf "${FOLLOWER_LINES}" > "${RED}/home/3/naylamp/logs/node.log"
printf 'nolog' > "${RED}/state/2.mode"
lr=0; leader_role 2 >/dev/null || lr=$?
row "F1" "2" "${lr}" "leader_role: a host whose log cannot be read: 2"
rc=0; out="$(find_leader 2>/dev/null)" || rc=$?
row "F2" "2/" "${rc}/${out}" "find_leader: none leads and the log of one cannot be read: 2"
printf '' > "${RED}/state/2.mode"

# The other way in: what cannot be read is whether the node is alive.
printf 'down' > "${RED}/state/2.mode"
rc=0; out="$(find_leader 2>/dev/null)" || rc=$?
row "F3" "2/" "${rc}/${out}" "find_leader: none leads and one does not say whether it is alive: 2"
printf '' > "${RED}/state/2.mode"

# And the case it must not be confused with: a dead node does not give the third
# value, because a dead node is known not to lead.
sleep 0 & dead=$!
wait "${dead}" 2>/dev/null || true
printf '%s' "${dead}" > "${RED}/home/3/naylamp/naylampd.pid"
# Node 2 becomes a follower. With a live leader the function returns 0 before it
# looks at the dead node, and this row would test something else.
printf "${FOLLOWER_LINES}" > "${RED}/home/2/naylamp/logs/node.log"
rc=0; out="$(find_leader 2>/dev/null)" || rc=$?
row "F4" "1/" "${rc}/${out}" "find_leader: none leads and one is dead: 1"
runs_on 3 naylampd "$$"

# 2 does not take the place of 1: with every host readable and no leader,
# the answer is a plain no.
printf "${FOLLOWER_LINES}" > "${RED}/home/2/naylamp/logs/node.log"
rc=0; out="$(find_leader 2>/dev/null)" || rc=$?
row "F5" "1//?" "${rc}/${out}/$(leader_name)" "find_leader: none leads and the three are read: 1, and leader_name gives a question mark"

# A leader that is found is a leader even when another host cannot be read.
# The unreadable one comes before the leader; after it, the function would
# return before it got there.
printf 'nolog' > "${RED}/state/1.mode"
printf "${LEADER_LINES}" 3 > "${RED}/home/3/naylamp/logs/node.log"
rc=0; out="$(find_leader 2>/dev/null)" || rc=$?
row "F6" "0/3" "${rc}/${out}" "find_leader: a leader found after a host that cannot be read is the leader"
printf '' > "${RED}/state/1.mode"

# ---- F7 and F8: move_leader_to ----
#
# F7 is the note that it prints, on a path that ends well. A later look finds a
# leader where it is wanted and the run goes on, so the note stays in the record
# of a run that passed. The cluster.sh of these rows makes the log of node 2
# readable again when it is told to start, as a real start would.
#
# Both outputs are captured: the note does not name the host, and find_leader
# names it on stderr.
mkdir -p "${RED}/fakegate"
cat > "${RED}/fakegate/cluster.sh" <<'FAKE'
#!/usr/bin/env bash
[ "${1:-}" = start ] && : > "${NAYLAMP_RED_DIR}/state/2.mode"
echo "$*" >> "${NAYLAMP_RED_DIR}/state/cluster-was-told"
exit 0
FAKE
chmod +x "${RED}/fakegate/cluster.sh"

# The three logs are set, not only the two this row looks at. F6 left node 3 as
# the leader, and with a leader to be read the loop would not start.
printf "${FOLLOWER_LINES}" > "${RED}/home/1/naylamp/logs/node.log"
printf "${LEADER_LINES}" 2 > "${RED}/home/2/naylamp/logs/node.log"
printf "${FOLLOWER_LINES}" > "${RED}/home/3/naylamp/logs/node.log"
printf 'nolog' > "${RED}/state/2.mode"
# moved <node>...: what move_leader_to says and answers, with the cluster.sh above
# and without its waits.
moved() {
	set +e
	exec 2>&1
	GATE_DIR="${RED}/fakegate"
	RESTART_TRIES=3
	RELOCATE_SETTLE_S=0
	wait_for_leader() { return "${in_time}"; }
	move_leader_to "$@"
	echo "rc=$?"
}
in_time=0
note_out="$(moved 2 3)"
says="$(printf '%s\n' "${note_out}" | grep -c 'could not be named' || true)"
names_it="$(printf '%s\n' "${note_out}" | grep -c 'find_leader: node 2 .*could not be read' || true)"
lies="$(printf '%s\n' "${note_out}" | grep -c 'leader is on node none' || true)"
green="$(printf '%s\n' "${note_out}" | grep -c '^rc=0$' || true)"
row "F7" "1/1/0/1" "${says}/${names_it}/${lies}/${green}" "move_leader_to says that the leader could not be named, and why, and goes on to its end"
printf '' > "${RED}/state/2.mode"

# F8: node 2 leads and goes on leading after each restart, and node 1 is wanted.
# The second time each election takes longer than the limit.
tried=""
for in_time in 0 1; do
	note_out="$(moved 1)"
	tried="${tried}$(printf '%s\n' "${note_out}" | grep -c 'the leader is on node 2; trying again (attempt [123] of 3) to have it on node 1$' || true)/$(printf '%s\n' "${note_out}" | tail -1) "
done
row "F8" "3/rc=1 3/rc=1 " "${tried}" "move_leader_to gives up after its number of tries, and not at an election that takes long"
cp "${RED}/state/node1.log.f" "${RED}/home/1/naylamp/logs/node.log"
cp "${RED}/state/node2.log.f" "${RED}/home/2/naylamp/logs/node.log"
cp "${RED}/state/node3.log.f" "${RED}/home/3/naylamp/logs/node.log"
cp "${RED}/state/node1.pid.f" "${RED}/home/1/naylamp/naylampd.pid"

# ---- F9 to F31: a run on clean hosts, the benchmark, and who leads ----

# F9: a run starts on clean hosts or does not start. Here the removal fails on
# node 3.
wiped="$(
	run_on() { [ "$1" != 3 ]; }
	stop() { echo "stopped at node ${n}"; exit 1; }
	wipe_hosts
	echo "went on"
)" || true
row "F9" "stopped at node 3" "${wiped}" "wipe_hosts: a host that cannot be cleared ends the run"

# fl_take takes a function by its text and leaves it in fl_src. The check is
# made in the main shell. Inside `eval "$(...)"` its exit would only end a
# subshell, eval would take an empty text, and the previous definition would
# stay in use.
fl_src=""
fl_take() { # $1 file, $2 function, $3 fewest lines, $4 text it has to hold
	fl_src="$(awk -v fn="^$2\\\\(\\\\) \\\\{" '$0 ~ fn {f=1} f{print} f&&/^\}$/{exit}' "$1")"
	if [ "$(printf '%s\n' "${fl_src}" | grep -c . || true)" -lt "$3" ] || ! grep -q -- "$4" <<< "${fl_src}"; then
		echo "common_red: ${2} was not found whole in ${1}, so its rows would test nothing" >&2
		return 1
	fi
	return 0
}

# F10: the times of omnibus.sh. Only the first line is a write acknowledged at
# its first attempt.
printf 'timing op=put status=ok elapsed_us=%d attempts=%d\n' 40000 1 5000000 12 > "${RED}/state/samples"
printf 'timing op=put status=timeout elapsed_us=9000000 attempts=1\n' >> "${RED}/state/samples"
fl_take "${GATE_DIR}/omnibus.sh" times_of 5 'attempts=1' || exit 1
eval "${fl_src}"
row "F10" "1 40000 40000 40000 40000" "$(times_of "${RED}/state/samples" 1)" "times_of of omnibus.sh: a write that took twelve attempts is not counted as one of the first"
printf 'timing op=put status=ok elapsed_us=%d attempts=1\n' 9000 300 100 260 > "${RED}/state/samples"
row "F11" "3 220 100 260 300" "$(times_of "${RED}/state/samples" 2)" "times_of of omnibus.sh: how many, mean, least, median and longest, without the first line"

# F12 to F16: the verdict of the benchmark, with hosts and clients that are
# functions here.
fl_take "${GATE_DIR}/omnibus.sh" timed_writes 3 'timing' || exit 1
eval "${fl_src}"
fl_take "${GATE_DIR}/omnibus.sh" phase_bench 60 'OM.bench' || exit 1
eval "${fl_src}"
mkdir -p "${RED}/state/engine"
# benched <what goes wrong>: what phase_bench says when that does.
benched() (
	wrong="$1"
	GATE_DIR="${RED}/fakegate" REPO_DIR="${RED}/state" OUT_DIR="${RED}/state"
	TIMING_LOCAL="${RED}/state/new" STAYS_LOCAL="${RED}/state/stays" ALONE_LOCAL="${RED}/state/alone" MANIFEST_LOCAL="${RED}/state/manifest"
	BENCH_SAMPLES=4 BENCH_STAYS=5 OP_DEADLINE=1s
	wipe_hosts() { :; }
	wait_for_leader() { :; }
	find_leader() { echo 1; }
	for_hosts() { :; }
	copy_to() { :; }
	vec_for() { :; }
	begin_check() { :; }
	end_check() { :; }
	note() { :; }
	bench_row() { :; }
	pass() { echo "pass"; }
	fail() { echo "fail: $1"; }
	run_on() {
		case "${wrong}:$2" in
			engine:*) ;;
			*-test.bench*) echo 'BenchmarkWriteAckReplicated3-2 200 2000000 ns/op' ;;
		esac
	}
	client_op() { # -op put -id <id> -vec <vector> -deadline <time> -timing -count <n>
		local ok=ok attempts=1 n="${11}" i=0
		case "${wrong}:$4" in
			answer:1004) ok=timeout attempts=0 ;;
			attempt:*) attempts=2 ;;
			stays:1000) n=$((n - 1)) ;;
		esac
		while [ "${i}" -lt "${n}" ]; do
			i=$((i + 1))
			echo "timing op=put status=${ok} elapsed_us=2000 attempts=${attempts}"
		done
	}
	phase_bench
)
row "F12" "pass" "$(benched nothing)" "OM.bench passes when every write of a client is acknowledged"
row "F13" "fail: OM.bench: 3 of the 4 writes of new clients were acknowledged" "$(benched answer)" "OM.bench fails when one new client gets no answer"
row "F14" "fail: OM.bench: 0 of the 4 writes of new clients were acknowledged at the first attempt, so the nodes lose the first answer to a client" "$(benched attempt)" "OM.bench fails when the first answers are lost"
row "F15" "fail: OM.bench: a client that stays had 4 of its 5 writes acknowledged" "$(benched stays)" "OM.bench fails when one write of the client that stays is not answered"
row "F16" "fail: OM.bench: the benchmark of the engine did not run on host 1: " "$(benched engine)" "OM.bench fails when the engine by itself was not measured"

# F17 to F27, and F32 to F37: what a check says when the lead moved, or when
# nobody leads. The hosts, the client and the firewall are functions here.
printf '#!/usr/bin/env bash\necho "$1 $2"\n' > "${RED}/fakegate/partition.sh"
chmod +x "${RED}/fakegate/partition.sh"
# said <file> <functions> <node that leads> <nodes that lead at the end> <what
# goes wrong>: what the first of those functions of a gate says, and what it
# asks of cluster.sh. moved is a lead that moves before each cut, and once one
# that does before the first. With twice two nodes say that they lead the first
# time that they are counted, and one of them the next.
said() (
	leads="$3" after="$4" wrong="${5:-}"
	for f in $2; do
		fl_take "${GATE_DIR}/$1" "$f" 5 '' || exit 1
		eval "${fl_src}"
	done
	GATE_DIR="${RED}/fakegate"
	LEADER="${leads}" FAILOVER_S=1 POLL_S=1 PARTITION_S=0 HEAL_SETTLE_S=0 SURVIVOR_ID=7 PART_IDS=(31) KILL_IDS=(21)
	CHECK_FAILED=0
	: > "${RED}/state/asked"
	: > "${RED}/state/cuts"
	: > "${RED}/state/counted"
	: > "${RED}/state/cluster-was-told"
	begin_check() { :; }
	end_check() { echo "end"; }
	note() { case "$*" in *"says nothing") echo "again" ;; esac; }
	show_roles() { echo "roles"; }
	wait_for_leader() { :; }
	pass() { echo "pass"; }
	fail() { CHECK_FAILED=1; echo "fail: $1"; }
	stop() { echo "stop: $1"; exit 1; }
	run_on() { :; }
	alive_on() { return 1; }
	move_leader_to() { :; }
	find_leader() { [ -n "${leads}" ] && echo "${leads}"; }
	role_of() { :; }
	leader_role() { :; }
	led_until_now() {
		echo x >> "${RED}/state/cuts"
		[ "${wrong}" != moved ] && { [ "${wrong}" != once ] || [ "$(grep -c x "${RED}/state/cuts")" -gt 1 ]; }
	}
	# Node 3 leads from the second look on, or up to the first one when it is late.
	other_leader() {
		echo x >> "${RED}/state/asked"
		look="$(grep -c x "${RED}/state/asked")"
		if [ "${wrong}" = late ]; then [ "${look}" -eq 1 ] || return 1; else [ "${look}" -gt 1 ] || return 1; fi
		echo 3
	}
	all_leaders() {
		echo x >> "${RED}/state/counted"
		if [ "${wrong}" = twice ] && [ "$(grep -c x "${RED}/state/counted")" -gt 1 ]; then after=3; fi
		printf '%s\n' "${after}"
		if [ "${wrong}" = unread ]; then echo "3(log)"; return 2; fi
	}
	partition_installed() { :; }
	clear_cuts() { echo "clear"; }
	manifest_put() { :; }
	vec_for() { :; }
	search_ok() { :; }
	check_back() { :; }
	start_mutant() { :; }
	{ "${2%% *}"; cat "${RED}/state/cluster-was-told"; } | tr '\n' '|'
)
partition="phase_partition wait_for_other"
again="roles|clear|again|"
no_cut="fail: OM.partition: neither node 2 nor node 3 was cut off while it led, in 3 tries|clear|end|"
row "F17" "again|again|again|${no_cut}" "$(said omnibus.sh "${partition}" "" "")" "OM.partition says that no node leads, and cuts nobody off"
row "F18" "again|again|again|${no_cut}" "$(said omnibus.sh "${partition}" 1 1)" "OM.partition does not cut off node 1, where the client runs"
row "F19" "apply 2|heal 2|pass|end|" "$(said omnibus.sh "${partition}" 2 3)" "OM.partition passes with one leader at the end"
row "F20" "apply 2|heal 2|fail: OM.partition: no node reports the leader role after the heal; the cluster did not reconverge|end|" "$(said omnibus.sh "${partition}" 2 "")" "OM.partition fails with none"
row "F21" "apply 2|heal 2|fail: OM.partition: nodes 2 and 3 report the leader role after the heal; the healed node did not accept that it lost the term|end|" "$(said omnibus.sh "${partition}" 2 "2 3")" "OM.partition fails with two"
row "F37" "apply 2|heal 2|pass|end|" "$(said omnibus.sh "${partition}" 2 "2 3" twice)" "but not when the old one says it no more a moment later"
row "F22" "apply 2|heal 2|fail: OM.partition: the leaders could not be counted; unreadable: 3(log)|end|" "$(said omnibus.sh "${partition}" 2 3 unread)" "OM.partition fails when a log cannot be read at the end"
row "F23" "apply 2|heal 2|fail: OM.partition: neither of the other two led when the cut healed, so whether node 2 counts for the majority again was not seen|end|" "$(said omnibus.sh "${partition}" 2 3 late)" "OM.partition does not pass after something of it failed"
row "F24" "apply 2|${again}apply 2|${again}apply 2|${again}${no_cut}" "$(said omnibus.sh "${partition}" 2 3 moved)" "OM.partition fails when the lead had moved before each of its cuts"
row "F32" "apply 2|${again}apply 2|heal 2|pass|end|" "$(said omnibus.sh "${partition}" 2 3 once)" "and after one of them it makes another"
killed="phase_kill kill_node after_kill wait_for_other"
row "F25" "roles|again|roles|again|roles|again|fail: OM.kill: in each of 3 tries the node that was killed had lost the lead before|end|start-node 2|start-node 2|start-node 2|" "$(said omnibus.sh "${killed}" 2 3 moved)" "OM.kill fails when the lead had moved before each kill, and starts the node again each time"
row "F33" "roles|again|pass|end|start-node 2|start-node 2|" "$(said omnibus.sh "${killed}" 2 3 once)" "and after one of them it kills another"
row "F26" "apply 2|${again}apply 2|${again}apply 2|${again}stop: F3: no node was cut off while it led, in 3 tries|" "$(said checkquorum.sh f3_once 2 3 moved)" "checkquorum.sh stops then, with its check"
row "F34" "apply 2|${again}apply 2|${again}apply 2|${again}stop: F1: no node was cut off while it led, in 3 tries|" "$(said checkquorum.sh f1_red 2 3 moved)" "and without it"
not_cut="was not cut off while it led, in 3 tries|clear|end|"
row "F27" "apply 1|${again}apply 1|${again}apply 1|${again}fail: RI.red: node 1 ${not_cut}" "$(said readindex.sh red 1 1 moved)" "RI.red fails then"
row "F35" "apply 1|${again}apply 1|${again}apply 1|${again}fail: RI.held: node 1 ${not_cut}" "$(said readindex.sh held 1 1 moved)" "and RI.held"
got="$(find_leader() { return 1; }; note() { echo "$1"; }; sleep() { :; }; wait_for_leader() { :; }; RESTART_TRIES=1 GATE_DIR="${RED}/fakegate"; for ids in "1 2 3" 2; do move_leader_to ${ids} | tail -1 || true; done)"
row "F36" "no node reports the leader role; trying again (attempt 1 of 1) to have it on node 1 or 2 or 3|no node reports the leader role; trying again (attempt 1 of 1) to have it on node 2" "$(printf '%s' "${got}" | tr '\n' '|')" "move_leader_to names the nodes that it was asked for"

# F28 to F30: who leads, as the three logs say it. Node 1 is dead, and its log
# ends where it led.
fl_take "${GATE_DIR}/omnibus.sh" all_leaders 20 'unreadable' || exit 1
eval "${fl_src}"
printf '%s' "${dead}" > "${RED}/home/1/naylamp/naylampd.pid"
for n in 1 2 3; do printf "${LEADER_LINES}" "$n" > "${RED}/home/${n}/naylamp/logs/node.log"; done
two="$(all_leaders | tr '\n' '|')"
printf 'nolog' > "${RED}/state/3.mode"
rc=0; one="$(all_leaders 2>/dev/null)" || rc=$?
row "F28" "2 3||/2/2|3(log)|" "${two}/${rc}/$(printf '%s\n' "${one}" | tr '\n' '|')" "all_leaders of omnibus.sh: the nodes that run and lead, and the ones that cannot be read"
# led <node>: 0 when led_until_now says yes, and 1 when it says no.
led() { rc=0; led_until_now "$1" >/dev/null 2>&1 || rc=$?; printf '%s' "${rc}"; }
unread="$(led 3)/$(led_until_now 3 2>/dev/null | grep -c 'the log of node 3 could not be read' || true)"
printf '' > "${RED}/state/3.mode"
printf '2026-08-25T00:00:14Z role=follower leader=0 term=2\n' >> "${RED}/home/2/naylamp/logs/node.log"
printf '2026-08-25T00:00:14Z role=follower leader=1 term=3\n2026-08-25T00:00:15Z role=candidate leader=0 term=4\n' >> "${RED}/home/3/naylamp/logs/node.log"
three="$(led 1)/$(led 2)/$(led 3)"
printf '2026-08-25T00:01:00Z listening on 10.0.0.2:9401\n2026-08-25T00:01:00Z role=follower leader=0 term=2\n' >> "${RED}/home/2/naylamp/logs/node.log"
row "F29" "0/0/1/1/1/1" "${three}/$(led 2)/${unread}" "led_until_now: a node that ended as the leader, one that let go of the lead by itself, one that had followed another, one that has not led since it was started, and a log that cannot be read"
printf "${LEADER_LINES}" 3 > "${RED}/home/3/naylamp/logs/node.log"
rc=0; nobody="$(other_leader 3)" || rc=$?
row "F30" "3/1/" "$(other_leader 2)/${rc}/${nobody}" "other_leader: the node that runs and leads and is not that one, or nothing"
for n in 1 2 3; do cp "${RED}/state/node${n}.log.f" "${RED}/home/${n}/naylamp/logs/node.log"; done
cp "${RED}/state/node1.pid.f" "${RED}/home/1/naylamp/naylampd.pid"

# F31: servicehealth.sh also goes on after an election that takes long.
fl_take "${GATE_DIR}/servicehealth.sh" prepare_phase 8 'wait_for_leader' || exit 1
eval "${fl_src}"
got="$(GATE_DIR="${RED}/fakegate"; wipe_hosts() { :; }; wait_for_leader() { return 1; }; move_leader_to() { echo "moves it to $*"; }; STARTED_HERE=0; rc=0; prepare_phase "" || rc=$?; echo "rc=${rc} started=${STARTED_HERE}")"
row "F31" "moves it to 2 3 rc=0 started=1" "$(printf '%s\n' "${got}" | tr '\n' ' ' | sed 's/ $//')" "prepare_phase of servicehealth.sh leaves to move_leader_to what comes after, and says that the nodes were started here"

# ---- S: why a node lost the lead, and what the gates make of it ----

# health_logs leaves the three logs as the ones of nodes that never led.
health_logs() { local n; for n in 1 2 3; do printf 'role=follower leader=0 term=0\n' > "${RED}/home/${n}/naylamp/logs/node.log"; done; }
health_logs
for why in quorum client term; do
	printf 'role=leader leader=2 term=1\nrole=follower leader=0 term=1 lost=%s\n' "${why}" >> "${RED}/home/2/naylamp/logs/node.log"
done
printf 'role=leader leader=3 term=5\nrole=follower leader=2 term=6 lost=term\n' >> "${RED}/home/3/naylamp/logs/node.log"
row "S1" "3/1/0/1/4/2" "$(lost_count 2)/$(lost_count 2 client)/$(lost_count 1)/$(lost_count 3)/$(lost_in_all)/$(lost_in_all term)" "lost_count and lost_in_all: how many times the lead was lost, for one reason and for any"
printf 'nolog' > "${RED}/state/3.mode"
rc=0; got="$(lost_count 3)" || rc=$?
all=0; got="${got}$(lost_in_all)" || all=$?
row "S2" "2/2/" "${rc}/${all}/${got}" "and a log that cannot be read is not one of a node that never lost it"
printf '' > "${RED}/state/3.mode"

for f in held negative deaf positive one_round hygiene field leader_count; do
	fl_take "${GATE_DIR}/servicehealth.sh" "$f" 3 '' || exit 1
	eval "${fl_src}"
done
# health <plan> <function> [argument]...: what that function of servicehealth.sh
# says. The plan has a word for each time that a client writes. client, term and
# quorum: node 2 loses the lead for that, and node 3 takes it. alone: nobody
# does. some: it goes as with client, and two callers are not served. stall: as
# with term, and two writes are not served. served and short: node 2 keeps the
# lead, and the client is served, or two of its writes are not. back: as with
# client, and then node 3 loses it too, for something else, and node 2 has it
# again. both: node 3 loses it for the client as well. silent: node 2 keeps it,
# and the client ends with no word of what it did. Anything else: it keeps it,
# and the client is not served.
#
# When the client has written, DOWN is a node that does not run, UNREAD one
# whose log cannot be read, NO_RULE says that the rule is gone, and NO_HIT that
# it dropped nothing. STATUS is the one of a client that is served, and LEADS
# the node that leads, which is 2. RULES is what is found on each host when the
# rules have to be gone, as mute_installed says it, OTHER says that not all of
# them have the same binary at the end, NEWER that all have another one, and
# NOBODY that no node leads then. ON is a node that has the feature on at the
# end. With MOVES, node 2 loses the lead while it is looked for, once. With CUT
# the connection of the client is cut. With NO_REASON the log says how many
# times the lead was lost and not for what, and with NO_COUNT, once the client
# has written, for what and not how many times. A node that is still muted when
# the next one is, or at the end, comes out as a line of its own, and so do
# nodes that do not have the feature on when the client has it, or that have it
# at the end.
mkdir -p "${RED}/healthgate"
printf '#!/usr/bin/env bash\n[ "$1" != unmute ] || rm -f "%s/state/muted"\n[ "$1" != heal ] || [ ! -e "%s/state/stays-cut" ]\n' "${RED}" "${RED}" > "${RED}/healthgate/partition.sh"
printf '#!/usr/bin/env bash\necho "$1 [${NAYLAMP_GATE_NODE_FLAGS}]" >> "%s/state/started"\n' "${RED}" > "${RED}/healthgate/cluster.sh"
chmod +x "${RED}/healthgate/partition.sh" "${RED}/healthgate/cluster.sh"
health() (
	plan="$1"
	shift
	ROUNDS=2 TRIES=2 NOTHING=3 STARTED_HERE=0 ROUND_S=1 NEG_LOAD_S=1 DEAF_ROUNDS=1 DEAF_LONG=(3) DEAF_TWICE=(1 2 1) DEAF_LOAD_S=(9 5) LOAD_EVERY_MS=20 MANY=7 MANY_EVERY_MS=300 TICK_MS=10 RESTART_TRIES=3
	GATE_DIR="${RED}/healthgate" SAME_BINARY=1 FIRST_DIGEST=abc flags=none
	record_binary_digests() { SAME_BINARY="$([ -n "${OTHER:-}" ] || echo 1)" FIRST_DIGEST="${NEWER:-abc}"; }
	wait_for_leader() { [ -z "${NOBODY:-}" ]; }
	export NAYLAMP_GATE_NODE_FLAGS=-service-health # as the checks before the last one leave it
	health_logs
	rm -f "${RED}/state/muted"
	still_muted() { [ ! -e "${RED}/state/muted" ] || echo "a node is still muted"; }
	: > "${RED}/state/asked"
	: > "${RED}/state/started"
	word() { cut -d' ' -f"$(grep -c x "${RED}/state/asked")" <<< "${plan}"; }
	writes() {
		echo x >> "${RED}/state/asked"
		why="$(word)"
		case "${why}" in
			client|term|quorum|some|stall|back|both)
				case "${why}" in some|back|both) why=client ;; stall) why=term ;; esac
				echo "role=follower leader=0 term=1 lost=${why}" >> "${RED}/home/2/naylamp/logs/node.log"
				echo "role=leader leader=3 term=2" >> "${RED}/home/3/naylamp/logs/node.log"
				case "$(word)" in
					back) echo "role=follower leader=0 term=2 lost=quorum" >> "${RED}/home/3/naylamp/logs/node.log" ;;
					both) echo "role=follower leader=0 term=2 lost=client" >> "${RED}/home/3/naylamp/logs/node.log" ;;
				esac
				;;
			alone) echo "role=follower leader=0 term=1 lost=client" >> "${RED}/home/2/naylamp/logs/node.log" ;;
		esac
		case "$(word)" in
			silent) printf 'exit=1\n' ;;
			gone) ;;
			client|term|quorum|served|back|both) printf 'service-health first: after_ms=140%s op=0 ok index=4\nservice-health load: served=9 attempted=10 left_out=0\nexit=%s\n' "${2:-0}" "${STATUS:-0}" ;;
			some) printf 'service-health first: after_ms=1400 op=0 ok index=4\nservice-health load: served=9 attempted=20 left_out=2\nexit=1\n' ;;
			short|stall) printf 'service-health load: served=8 attempted=10 left_out=0\nexit=0\n' ;;
			*) printf 'service-health load: served=0 attempted=2 left_out=1\nexit=1\n' ;;
		esac
		[ -z "${UNREAD:-}" ] || printf 'nolog' > "${RED}/state/${UNREAD}.mode"
	}
	with() { [ "${flags}" = "$1" ] || echo "stop: the nodes have [${flags}]"; }
	client_single() { with ""; writes; [ -z "${CUT:-}" ] || return 255; }
	client_reach() { with -service-health; [ "$*" = "1 1 20" ] || [ "$*" = "1 7 300" ] || echo "stop: the load is $*"; writes "$@"; [ -z "${CUT:-}" ] || return 255; }
	client_deaf() { with -service-health; echo "silent $*" >> "${RED}/state/started"; writes | sed 's/served=9 /served=900 /'; echo "deaf_pkts=$(mute_pkts)"; }
	prepare_phase() { flags="$1"; }
	teardown() { :; }
	move_leader_to() { :; }
	rm -f "${RED}/state/moved"
	find_leader() {
		if [ -n "${MOVES:-}" ] && [ ! -e "${RED}/state/moved" ]; then
			: > "${RED}/state/moved"
			echo "role=follower leader=0 term=1 lost=term" >> "${RED}/home/2/naylamp/logs/node.log"
		fi
		echo "${LEADS:-2}"
	}
	runs_plain() { [ "$1" != "${ON:-}" ]; }
	if [ -n "${NO_REASON:-}${NO_COUNT:-}" ]; then
		eval "counted_$(declare -f lost_in_all)"
		lost_in_all() {
			[ -z "${NO_REASON:-}" ] || [ "${1:-}" != client ] || return 2
			[ -z "${NO_COUNT:-}" ] || [ -n "${1:-}" ] || [ ! -s "${RED}/state/asked" ] || return 2
			counted_lost_in_all "$@"
		}
	fi
	alive_on() { [ "$1" != "${DOWN:-}" ]; }
	mute_it() { still_muted; : > "${RED}/state/muted"; }
	mute_installed() {
		[ -z "${RULES:-}" ] || return "$(cut -d' ' -f"$1" <<< "${RULES}")"
		[ -z "${NO_RULE:-}" ]
	}
	mute_pkts() { if [ -n "${NO_HIT:-}" ]; then echo 0; else echo 4; fi; }
	show_roles() { echo "roles"; }
	end_check() { echo "end"; }
	note() { case "$*" in *"says nothing"*) echo "again" ;; esac; }
	pass() { echo "pass: ${1##*; }"; }
	fail() { CHECK_FAILED=1; echo "fail: $1"; }
	stop() { echo "stop: $1"; exit 1; }
	{ "$@"; still_muted; cat "${RED}/state/started"; } | grep -v '^service-health \|^exit=\|^deaf_pkts=' | tr '\n' '|'
	[ -z "${UNREAD:-}" ] || printf '' > "${RED}/state/${UNREAD}.mode"
)
slow="these hosts are too slow for a tick of 10 ms"
kept="pass: SH.x: with the feature off the muted leader 2 kept the lead for 3s, the rule dropped 4 packets, and the write was not served (exit 1)|end|"
wanted="fail: SH.x: expected a write with exit 1, DROP packets above 0, and node 2 running and in the lead"
row "S3" "${kept}" "$(health "stays" held SH.x 3)" "servicehealth.sh, feature off: the muted leader stays"
row "S4" "roles|again|${kept}" "$(health "term stays" held SH.x 3)" "a try in which it lost the lead by itself is made again"
row "S5" "roles|again|roles|again|fail: SH.x: the leader lost the lead by itself in each of 2 tries; ${slow}|end|" "$(health "term quorum" held SH.x 3)" "and not for ever"
row "S6" "${wanted} (got exit=0 pkts=4 and lost the lead 0 times before and 0 after)|roles|end|" "$(health "served" held SH.x 3)" "it fails when the write is served"
row "S7" "${wanted} (got exit=1 pkts=0 and lost the lead 0 times before and 0 after)|roles|end|" "$(NO_HIT=1 health "stays" held SH.x 3)" "and when the rule drops nothing"
row "S8" "${wanted} (got exit=1 pkts=4 and lost the lead 0 times before and 0 after)|roles|end|" "$(DOWN=2 health "stays" held SH.x 3)" "and when the leader does not run any more"
row "S9" "${wanted} (got exit=1 pkts=4 and lost the lead 0 times before and unread after)|roles|end|" "$(UNREAD=2 health "stays" held SH.x 3)" "and when its log cannot be read"
row "S55" "${wanted} (got exit=1 pkts=4 and lost the lead 0 times before and unread after)|roles|end|" "$(NO_COUNT=1 health "stays" held SH.x 3)" "also when only the first of the two looks at it fails"
row "S39" "fail: SH.x: a node lost the lead for this signal, and it is off|roles|end|" "$(health "client stays" held SH.x 3)" "a node that loses the lead for this signal fails the check at once, because nobody turned it on"
row "S40" "roles|again|roles|again|fail: SH.x: the leader lost the lead by itself in each of 2 tries; ${slow}|end|" "$(LEADS=1 health "stays" held SH.x 3)" "and a lead that moves to node 1 before the mute says nothing"
row "S47" "roles|again|${kept}" "$(MOVES=1 health "stays stays" held SH.x 3)" "and a lead that is lost while the leader is looked for counts too"
row "S48" "${wanted} (got exit=1 pkts=4 and lost the lead 0 times before and 1 after)|roles|end|" "$(NO_REASON=1 health "alone" held SH.x 3)" "one that is lost for a reason that could not be read fails the check"
row "S49" "|${wanted} (got exit=none pkts=4 and lost the lead 0 times before and 0 after)|roles|end|" "$(set -e; CUT=1 health "gone" held SH.x 3)" "and a client whose connection is cut"
row "S10" "roles|pass: for another reason, 1 times|end|" "$(health "term" negative)" "nobody muted: a lead that is lost for another reason is shown and counted, and is no failure"
row "S11" "fail: SH.negative: a node lost the lead for this signal, and nothing was muted|roles|end|" "$(health "client" negative)" "one that is lost for this signal is"
row "S12" "fail: SH.negative: expected exit 0, and every operation served but for the last one (got exit=1 served=9 attempted=20)|fail: SH.negative: a node lost the lead for this signal, and nothing was muted|roles|end|" "$(health "some served" negative)" "and the load is not tried again after that"
row "S13" "fail: SH.negative: expected exit 0, and every operation served but for the last one (got exit=0 served=8 attempted=10)|roles|end|" "$(health "short" negative)" "and so are two writes with no answer"
row "S14" "fail: SH.negative: expected exit 0, and every operation served but for the last one (got exit=1 served=9 attempted=10)|roles|end|" "$(STATUS=1 health "served" negative)" "and a client that ends with status 1"
row "S41" "fail: SH.negative: expected exit 0, and every operation served but for the last one (got exit=1 served=none attempted=none)|roles|end|" "$(health "silent" negative)" "and one that does not say what it did"
row "S15" "roles|again|pass: for another reason, 0 times|end|" "$(health "stall served" negative)" "but when the lead was lost for another reason meanwhile, the load is tried again"
row "S16" "roles|again|roles|again|fail: SH.negative: a node lost the lead for something else while writes waited in each of 2 tries; ${slow}|roles|end|" "$(health "stall stall" negative)" "and not for ever"
row "S50" "|fail: SH.negative: expected exit 0, and every operation served but for the last one (got exit=none served=none attempted=none)|roles|end|" "$(set -e; CUT=1 health "gone" negative)" "a client whose connection is cut fails the check, and does not end the gate"
row "S17" "fail: SH.negative: the log of a node could not be read, so it is not known whether the signal took the lead from it|roles|end|" "$(UNREAD=3 health "served" negative)" "a log that cannot be read is a failure"
row "S18" "fail: SH.negative: node 1 is not running, or it could not be read|roles|end|" "$(DOWN=1 health "served" negative)" "and a node that does not run"
waited="pass: the first answer came after 1401 1407 ms|end|"
row "S19" "${waited}" "$(health "client client" positive)" "feature on: the muted leader leaves in every round, with one caller and with many"
row "S20" "roles|again|${waited}" "$(health "client term client" positive)" "a round in which it lost the lead by itself is made again"
row "S21" "roles|again|roles|again|roles|again|fail: SH.positive: the leader lost the lead by itself in 3 rounds; ${slow}|roles|end|" "$(health "term client quorum term" positive)" "and not for ever"
row "S22" "fail: SH.positive, round 1: the log of node 2 has no new line with lost=client, so the muted leader did not step down|fail: SH.positive, round 1: callers that were not served in 1s: 1 of 1 (exit 1)|fail: SH.positive, round 1: no node other than 2 took the lead|roles|end|" "$(health "stays client" positive)" "a leader that stays fails the check in that round"
row "S23" "fail: SH.positive, round 2: callers that were not served in 1s: 1 of 7 (exit 1)|fail: SH.positive, round 2: no node other than 2 took the lead|roles|end|" "$(health "client alone" positive)" "and so does one that leaves and nobody takes its place"
row "S24" "fail: SH.positive, round 2: callers that were not served in 1s: 2 of 7 (exit 1)|roles|end|" "$(health "client some" positive)" "and one that leaves some of the callers with no answer"
unread="fail: SH.positive, round 1: the log of a node could not be read after the load, so it is not known which of them stepped down"
row "S25" "${unread}|roles|end|" "$(UNREAD=2 health "client" positive)" "and one whose log cannot be read after it"
row "S26" "${unread}|fail: SH.positive, round 1: the log of node 3 could not be read after the load, so it is not known whether it took the lead|fail: SH.positive, round 1: no node other than 2 took the lead|roles|end|" "$(UNREAD=3 health "client" positive)" "and one after which the log of the next leader cannot be read"
row "S42" "roles|again|${waited}" "$(health "back client client" positive)" "and a round in which the muted leader has the lead again says nothing"
row "S43" "fail: SH.positive, round 2: a node that was not muted lost the lead for this signal|roles|end|" "$(health "client both" positive)" "but one in which the next leader loses it for this signal fails the check"
row "S44" "fail: SH.positive, round 1: the log of node 2 has no new line with lost=client, so the muted leader did not step down|fail: SH.positive, round 1: callers that were not served in 1s: unknown of 1 (exit 1)|fail: SH.positive, round 1: no node other than 2 took the lead|roles|end|" "$(health "silent" positive)" "and so does a client that does not say what it did"
row "S51" "roles|again|${waited}" "$(MOVES=1 health "client client client" positive)" "and a round before which the lead was lost while the leader was looked for says nothing"
row "S27" "fail: SH.positive, round 1: the rule was not on node 2 after the load, or it could not be read|roles|end|" "$(NO_RULE=1 health "client" positive)" "and a rule that is gone before the last write"
row "S28" "fail: SH.positive, round 1: the rule on node 2 dropped no packet, or its counter could not be read (0)|roles|end|" "$(NO_HIT=1 health "client" positive)" "and one that drops nothing"
held="pass: no node lost the lead for this signal, and the client was served again|end|"
row "S30" "${held}silent 9 3|silent 5 1 2 1|" "$(health "served served" deaf)" "a client that hears no node for a while, and the leader stays"
row "S31" "fail: SH.deaf, round 2: a node lost the lead for this signal, and it was the client that heard nobody|roles|end|silent 9 3|silent 5 1 2 1|" "$(health "served client" deaf)" "one that leaves for that fails the check in that round"
row "S32" "fail: SH.deaf, round 1: the client was not served again (exit 0 served=8)|roles|end|silent 9 3|" "$(health "short" deaf)" "and so does a client that is not served any more"
row "S33" "fail: SH.deaf, round 1: the client was not served again (exit 1 served=900)|roles|end|silent 9 3|" "$(STATUS=1 health "served" deaf)" "and one that ends with status 1"
row "S34" "fail: SH.deaf, round 1: the rule dropped no packet|roles|end|silent 9 3|" "$(NO_HIT=1 health "served" deaf)" "and a rule that drops nothing"
row "S35" "fail: SH.deaf, round 1: the log of a node could not be read after the load, so it is not known whether the signal took the lead from it|roles|end|silent 9 3|" "$(UNREAD=3 health "served" deaf)" "and a log that cannot be read after it"
off="stop []|start []|"
gone="pass: SH.hygiene: no rule of this gate remains on any host, all three ran the same naylampd to the end (sha256 abc), and they run with the feature off again|end|${off}"
left() { printf 'fail: SH.hygiene: a rule remained on node(s)%s, or the fleet was not homogeneous (same_binary=%s digest=abc at the start and %s at the end); a node marked unreadable could not be read|end|%s' "$1" "$2" "${3:-abc}" "${off}"; }
row "S36" "${gone}" "$(RULES="1 1 1" health "" hygiene)" "at the end no host has a rule, all have one binary, and the nodes are started with the feature off"
row "S37" "$(left " 1" 1)$(left " 3" 1)" "$(RULES="0 1 1" health "" hygiene)$(RULES="1 1 0" health "" hygiene)" "a rule that is left on any of them fails the check"
row "S38" "$(left " 2(unreadable)" 1)$(left " none" "")$(left " none" 1 new)" "$(RULES="1 2 1" health "" hygiene)$(OTHER=1 RULES="1 1 1" health "" hygiene)$(NEWER=new RULES="1 1 1" health "" hygiene)" "and so do a host that does not answer, one with another binary, and three with one that was not there at the start"
row "S45" "fail: SH.hygiene: no leader within ${ELECT_TIMEOUT_S}s of starting the nodes with the feature off|end|${off}" "$(NOBODY=1 RULES="1 1 1" health "" hygiene)" "and nodes that do not elect a leader then"
row "S52" "fail: SH.hygiene: node 3 does not run with the feature off, or it could not be read|end|${off}" "$(ON=3 RULES="1 1 1" health "" hygiene)" "and a node that did not end, and has the feature on"
row "S46" "[][12]" "$(set -e; for said in 'exit=1' 'served=3 served=12'; do got="$(field served "${said}")"; printf '[%s]' "${got}"; done)" "field: what the client did not print is nothing, and does not end the gate"
# What a node runs with, as its host says it: node 1 is not there any more, node
# 2 has the feature off and node 3 on, and then node 2 cannot be read.
fl_take "${GATE_DIR}/servicehealth.sh" runs_plain 1 'cmdline' || exit 1
eval "${fl_src}"
for n in 1 2 3; do cp "${RED}/home/${n}/naylamp/naylampd.pid" "${RED}/state/pid.${n}"; echo 77 > "${RED}/home/${n}/naylamp/naylampd.pid"; done
mkdir -p "${RED}/home/2/proc/77" "${RED}/home/3/proc/77"
printf './bin/naylampd\0node\0-tick\00010ms\0' > "${RED}/home/2/proc/77/cmdline"
printf './bin/naylampd\0node\0-tick\00010ms\0-service-health\0' > "${RED}/home/3/proc/77/cmdline"
got=""
for n in 1 2 3; do rc=0; runs_plain "$n" || rc=$?; got="${got}${rc}/"; done
printf 'down' > "${RED}/state/2.mode"
rc=0; runs_plain 2 || rc=$?
printf '' > "${RED}/state/2.mode"
for n in 1 2 3; do mv "${RED}/state/pid.${n}" "${RED}/home/${n}/naylamp/naylampd.pid"; done
row "S57" "1/0/1/2" "${got}${rc}" "runs_plain: a node that is gone, one with the feature off, one with it on, and one that cannot be read"
# stopped <0 or 1>: what the exit trap of servicehealth.sh asks of cluster.sh,
# when the gate had started the nodes, and when it had not.
stopped() (
	fl_take "${GATE_DIR}/servicehealth.sh" cleanup 10 '' || exit 1
	eval "${fl_src}"
	: > "${RED}/state/started"
	export NAYLAMP_GATE_NODE_FLAGS=-service-health
	STARTED_HERE="$1" EXPECTED="" GATE_DIR="${RED}/healthgate"
	teardown() { :; }
	verify_unmuted() { :; }
	emit_final_verdict() { :; }
	(cleanup) > /dev/null
	tr '\n' '|' < "${RED}/state/started"
)
row "S54" "stop []|start []|/" "$(stopped 1)/$(stopped 0)" "a run that stops in the middle starts the nodes again with the feature off, when it had started them"
# The whole gate, beside a cluster.sh that only takes note of what it is asked.
mkdir -p "${RED}/heal"
cp "${GATE_DIR}"/*.sh "${RED}/heal/"
cp "${RED}/healthgate/cluster.sh" "${RED}/heal/"
: > "${RED}/state/started"
out="$(bash "${RED}/heal/servicehealth.sh" heal 2>&1)" && rc=0 || rc=$?
case "${out}" in
	*removed\ any\ rule*) got="clean" ;;
	*) got="other" ;;
esac
row "S56" "0/clean/" "${rc}/${got}/$(tr '\n' '|' < "${RED}/state/started")" "servicehealth.sh heal takes the rules away and starts no node"
# demoted <reason>: what checkquorum.sh says of a leader that was cut off and
# lost the lead for that.
demoted() (
	fl_take "${GATE_DIR}/checkquorum.sh" f3_once 40 'CQ.demote' || exit 1
	eval "${fl_src}"
	why="$1" WAITED=1 DEMOTE_TIMEOUT_S=1 BOUND_MS=300 POLL_S=1
	cut_leader() { CUT=2; }
	partition_installed() { :; }
	wait_role_leader() { :; }
	leader_role() { [ "${why}" != unread ] || return 2; echo "role=follower leader=0 term=1 lost=${why}"; }
	begin_check() { :; }
	keep_verdict() { exit 0; }
	note() { :; }
	pass() { echo "pass"; }
	fail() { echo "fail: $1"; }
	run_on_ok() { :; }
	f3_once | tail -1
)
row "S29" "pass/fail: CQ.demote: node 2 stepped down, and its log does not say that it was for lack of a majority: role=follower leader=0 term=1 lost=term" "$(demoted quorum)/$(demoted term)" "checkquorum.sh: a leader that is cut off has to lose the lead for lack of a majority"
row "S53" "fail: CQ.demote: node 2 stepped down, and its log could not be read again, so it is not known why" "$(demoted unread)" "and a log that cannot be read then fails the check, and says so"
# quorum <plan> <function>: what that function of checkquorum.sh says. The plan
# has a word for each time that it looks: stays is a leader that keeps the lead,
# lost one that loses it, fires one that loses it for lack of a majority, apart
# an old leader that does not come back to the others, unread a log that cannot
# be read, and nobody a cluster without a leader at the end. With STAYS_CUT the
# cut cannot be taken away.
quorum() (
	plan="$1"
	rm -f "${RED}/state/stays-cut"
	[ -z "${STAYS_CUT:-}" ] || : > "${RED}/state/stays-cut"
	for f in f1_red f3_green f3_once f4_negative keep_verdict; do
		fl_take "${GATE_DIR}/checkquorum.sh" "$f" 3 '' || exit 1
		eval "${fl_src}"
	done
	TRIES=2 WAITED=1 SETTLE_S=7 DEMOTE_TIMEOUT_S=1 CONVERGE_TIMEOUT_S=1 BOUND_MS=300 TICK_MS=10 POLL_S=1 CHECK_FAILED=0
	health_logs
	: > "${RED}/state/asked"
	word() { ! grep -q x "${RED}/state/asked" || cut -d' ' -f"$(grep -c x "${RED}/state/asked")" <<< "${plan}"; }
	goes_on() {
		echo x >> "${RED}/state/asked"
		case "$(word)" in
			lost) echo "role=follower leader=0 term=1 lost=term" >> "${RED}/home/3/naylamp/logs/node.log" ;;
			fires) echo "role=follower leader=0 term=1 lost=quorum" >> "${RED}/home/3/naylamp/logs/node.log" ;;
			unread) printf 'nolog' > "${RED}/state/3.mode" ;;
		esac
	}
	sleep() { goes_on; }
	cut_leader() { CUT=2; echo "cut"; }
	partition_installed() { :; }
	assert_stays_leader() { echo "stays"; }
	wait_role_leader() { [ "$3" = 0 ] && return 0; goes_on; [ "$(word)" = stays ]; }
	wait_converged() { :; }
	leader_role() { echo "role=follower leader=0 term=1 lost=quorum"; }
	# With LOSES, node 3 loses the lead as soon as it is named, once.
	rm -f "${RED}/state/moved"
	other_leader() {
		echo 3
		[ -n "${LOSES:-}" ] && [ ! -e "${RED}/state/moved" ] || return 0
		: > "${RED}/state/moved"
		echo "role=follower leader=0 term=1 lost=term" >> "${RED}/home/3/naylamp/logs/node.log"
	}
	find_leader() { [ "$(word)" = nobody ] || echo 3; }
	run_on_ok() { :; }
	show_roles() { echo "roles"; }
	end_check() { echo "end $1"; }
	note() { case "$*" in *"says nothing") echo "again" ;; esac; }
	pass() { echo "pass"; }
	fail() { CHECK_FAILED=1; echo "fail: $1"; }
	stop() { echo "stop: $1"; exit 1; }
	GATE_DIR="${RED}/healthgate"
	"$2" | tr '\n' '|'
	printf '' > "${RED}/state/3.mode"
)
before="cut|pass|end CQ.demote|pass|end CQ.elect|"
row "Q1" "${before}pass|end CQ.rejoin|" "$(quorum "stays" f3_green)" "checkquorum.sh: the old leader comes back as a follower of the new one"
row "Q2" "${before}roles|again|${before}pass|end CQ.rejoin|" "$(quorum "lost stays" f3_green)" "when the new one lost the lead meanwhile, all of it is done again"
row "Q3" "${before}roles|again|${before}roles|again|fail: CQ.rejoin: the node that took the lead lost it in each of 2 tries; ${slow}|roles|end CQ.rejoin|" "$(quorum "lost lost" f3_green)" "and not for ever"
row "Q4" "${before}fail: CQ.rejoin: node 2 did not reintegrate as a follower of 3 and converge within 1s|roles|end CQ.rejoin|" "$(quorum "apart" f3_green)" "one that does not come back while the new one leads fails the check"
row "Q11" "${before}roles|again|${before}pass|end CQ.rejoin|" "$(LOSES=1 quorum "apart stays" f3_green)" "unless the new one lost the lead as soon as it was named"
row "Q12" "${before}stop: F3: the cut of node 2 was not taken away|" "$(STAYS_CUT=1 quorum "stays" f3_green)" "a cut that cannot be taken away ends the gate, and it says so"
row "Q13" "cut|stays|stop: F1: the cut of node 2 was not taken away|" "$(STAYS_CUT=1 quorum "stays" f1_red)" "and so does the one of the red arm"
row "Q5" "pass|end CQ.negative|" "$(quorum "stays" f4_negative)" "with nobody cut off the leader stays"
row "Q6" "roles|again|pass|end CQ.negative|" "$(quorum "lost stays" f4_negative)" "one that loses the lead once is looked at again"
row "Q7" "roles|again|roles|again|fail: CQ.negative: a node lost the lead in each of 2 tries with nobody cut off, and not for lack of a majority; these hosts are too slow for a tick of 10 ms|roles|end CQ.negative|" "$(quorum "lost lost" f4_negative)" "and one that always does fails the check"
row "Q8" "fail: CQ.negative: the log of a node could not be read, so it is not known whether the leader stepped down|roles|end CQ.negative|" "$(quorum "unread" f4_negative)" "and so does a log that cannot be read"
row "Q9" "fail: CQ.negative: node 3 does not lead any more, or it could not be read, and no log says that the lead was lost|roles|end CQ.negative|" "$(quorum "nobody" f4_negative)" "and a node that ends without a word"
row "Q10" "fail: CQ.negative: a leader stepped down for lack of a majority with nobody cut off, so the quorum check fires while a majority is reachable|roles|end CQ.negative|" "$(quorum "fires stays" f4_negative)" "one that does it for lack of a majority fails it at the first look"

# L1: what lab-test.sh prints of a gate that passed after a try that said
# nothing.
got="$(
	for f in verdicts row; do
		fl_take "${GATE_DIR}/lab-test.sh" "$f" 5 '' || exit 1
		eval "${fl_src}"
	done
	WORK="${RED}/state" ROWS=0 FAILING=0
	said_it() { printf 'gate: PASS CQ.x: it stays\nnode 2: role=leader leader=2 term=3\nnode 2: role=follower leader=0 term=3 lost=term\ngate: F4: try 1 of 3 says nothing\n'; }
	row try pass "a gate" . said_it | sed 's/  */ /g' | sed -n '2,$p' | tr '\n' ';'
)"
row "L1" " | CQ.x: it stays; | node 2: role=follower leader=0 term=3 lost=term; | again: gate: F4: try 1 of 3 says nothing;" "${got}" "row of lab-test.sh: a gate that passes shows the tries that said nothing too"

# ---- G: the third answer of wait_converged ----
#
# An unreadable host must not make cluster_converged answer that a fleet has not
# converged. That answer reaches a note, and the note would say something false
# in the record of a run that passed.
#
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
row "G1" "0" "${rc}" "wait_converged: one leads and the three name it: 0"

printf 'nolog' > "${RED}/state/3.mode"
rc=0; wait_converged 0 || rc=$?
row "G2" "2" "${rc}" "wait_converged: the same, with one that cannot be read: 2"
printf '' > "${RED}/state/3.mode"

printf "${CONV}" follower > "${RED}/home/1/naylamp/logs/node.log"
rc=0; wait_converged 0 || rc=$?
row "G3" "1" "${rc}" "wait_converged: none leads and the three are read: 1"

# ---- H: the three branches that use the answer ----
#
# G1 to G3 run wait_converged. These run what f1_red does with its answer: three
# branches that write a note and give no verdict, with a row for each.
#
# The block is taken from the script by its text, from the line that declares wc
# to the `fi`, and runs with wait_converged set to each of its three values.
h_src="$(awk '/^\tlocal wc=0$/{f=1} f{print} f&&/^\tfi$/{exit}' "${GATE_DIR}/checkquorum.sh")"
if [ "$(printf '%s\n' "${h_src}" | grep -c . || true)" -lt 12 ] || ! [[ ${h_src} == *'wc}" -eq 2'* ]]; then
	echo "common_red: the three branches of f1_red were not found whole in checkquorum.sh, so the rows H would test nothing" >&2
	exit 1
fi
w_src="$(awk '/^wait_converged\(\) \{/{f=1} f{print} f&&/^\}$/{exit}' "${GATE_DIR}/checkquorum.sh")"
if [ "$(printf '%s\n' "${w_src}" | grep -c . || true)" -lt 20 ] || ! [[ ${w_src} == *'unread=0'* ]]; then
	echo "common_red: wait_converged was not found whole in checkquorum.sh, so H6 and H7 would test nothing" >&2
	exit 1
fi

h_branch() { # $1 what wait_converged returns, $2 what find_leader returns
	(
		set +e
		CONVERGE_TIMEOUT_S=1
		note() { echo "gate: $*"; }
		eval "wait_converged() { return $1; }"
		eval "find_leader() { [ ${2} -eq 0 ] && printf '1'; return ${2}; }"
		eval "_h_block() {
${h_src}
}"
		_h_block
	)
}
got="$(h_branch 0 0 | grep -c 'reconverged after heal, leader is node 1' || true)"
row "H1" "1" "${got}" "f1_red: with a 0 from wait_converged the note names the leader"
got="$(h_branch 2 0 | grep -c 'could not be told within' || true)"
lie="$(h_branch 2 0 | grep -c 'did not reconverge' || true)"
row "H2" "1/0" "${got}/${lie}" "f1_red: with a 2 it says that this could not be told"
got="$(h_branch 1 0 | grep -c 'did not reconverge' || true)"
row "H3" "1" "${got}" "f1_red: with a 1 it says that the cluster did not reconverge"

# H4 and H5: the other two branches of the inner `if`, the one of find_leader.
got="$(h_branch 0 2 | grep -c 'could not be named because' || true)"
row "H4" "1" "${got}" "f1_red: with a 2 from find_leader the note says that the leader could not be named"
got="$(h_branch 0 1 | grep -c 'no node reports the leader role' || true)"
row "H5" "1" "${got}" "f1_red: with a 1 from find_leader it says that no node reports the role"

# H6: wait_converged does not give up at the first unreadable answer. G1 to G3
# call it with no time to wait, so they go through its loop once.
# cluster_converged is replaced here, because the row is about the loop and
# not about the reading.
h_loop() { # $1 the value of the first turn, $2 the one of the others, $3 the step of the clock
	(
		set +e
		POLL_S=0
		# The row brings its own clock, as it brings its own cluster_converged: it
		# answers only date +%s, reads 100 for the start and the first two hundred
		# checks, and then one second more per check, so a budget of 1 runs out
		# after the 201st read in whatever second the arm runs. On the real clock
		# it runs out at the first change of second, which can come right after
		# the first read, and H6 then answers 2. A file carries the count, because
		# each $(date +%s) runs in a subshell of its own. With a step of 2 the
		# clock never shows the second in which the budget runs out, only the one
		# after it, as a slow ssh can make it.
		h_step="${3:-1}"
		echo 0 > "${RED}/state/h-clock"
		date() { [ "$*" = "+%s" ] || return 1; local n; n="$(cat "${RED}/state/h-clock")"; echo "$((n + 1))" > "${RED}/state/h-clock"; if [ "${n}" -le 200 ]; then echo 100; else echo "$((100 + (n - 200) * h_step))"; fi; }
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
got="$(h_loop 2 1 | tail -1)"
row "H6" "rc=1" "${got}" "wait_converged: the answer comes from its last look, and not from one before it"
got="$(h_loop 2 2 | tail -1)"
row "H7" "rc=2" "${got}" "wait_converged: when time runs out and its last look could not read a host: 2"
got="$(h_loop 1 1 2 | tail -1)"
row "H10" "rc=1" "${got}" "wait_converged: it also ends when the clock jumps over the second in which time runs out"

# H8 and H9: the two branches of the precondition of F0.
p_src="$(awk '/^precondition\(\) \{/{f=1} f{print} f&&/^\}$/{exit}' "${GATE_DIR}/checkquorum.sh")"
if [ "$(printf '%s\n' "${p_src}" | grep -c . || true)" -lt 25 ] || ! [[ ${p_src} == *'rl0rc}" -ne 0'* ]]; then
	echo "common_red: precondition was not found whole in checkquorum.sh, so H8 and H9 would test nothing" >&2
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
row "H8" "1" "${got}" "precondition: a role line that cannot be read stops the run, and the message says so"
got="$(h_pre 0 2 | grep -c 'could not be told' || true)"
row "H9" "1" "${got}" "precondition: so does a convergence that could not be told"

cp "${RED}/state/node1.log.f" "${RED}/home/1/naylamp/logs/node.log"
cp "${RED}/state/node2.log.f" "${RED}/home/2/naylamp/logs/node.log"
cp "${RED}/state/node3.log.f" "${RED}/home/3/naylamp/logs/node.log"

# ---- T: the two forms that must not be used ----
#
# run_on in a condition, and run_on piped into a local grep -q, hide a host that
# cannot be read. This sweep looks for both in every script of gate/. It reads
# lines and not quotes, so a grep -q that runs on the host, inside the text given
# to run_on, is found too.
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
		eq="diff failed with status ${diff_rc}: $(printf '%s' "${diff_out}" | head -n 1 || true)"
	else
		eq="different: $(printf '%s\n' "${diff_out}" | head -n 4 | tr '\n' ';' || true)"
	fi
fi
row "T1" "equal" "${eq}" "the lines of gate/ with one of the two forms are the ones of gate/common_red_pins.txt"

staged="${RED}/state/tripwire-stage.sh"
printf 'if run_on 1 "test -e x"; then :; fi\nrun_on 1 "cat f" 2>/dev/null | grep -q yes\n' > "${staged}"
hits="$(grep -cE "${BANNED_RE}" "${staged}" || true)"
row "T2" "2" "${hits}" "both forms are found in a file made for it"

printf '# if run_on 1 "test -e x"; then :; fi\n' > "${staged}"
hits="$(grep -cE "${BANNED_RE}" "${staged}" || true)"
row "T3" "1" "${hits}" "and in a comment too"

# A gate loads several files, and of two functions with one name it has the last
# one, whatever the other did. The tests load other files, and are left out.
loaded="$(cd "${GATE_DIR}" && printf '%s\n' *.sh | grep -v -e '-test\.sh$' -e '^common_red\.sh$' \
	| xargs grep -hoE '^[[:space:]]*(\.|source) "[^"]*/[a-z0-9-]+\.sh"' | sed -e 's|.*/||' -e 's|"$||' | sort -u)"
twice="$(cd "${GATE_DIR}" && printf '%s\n' "${loaded}" | xargs grep -hoE '^[a-z_][a-z0-9_]*\(\)' | sort | uniq -d | tr '\n' ' ')"
row "T4" "common.sh p2-common.sh/" "$(printf '%s\n' "${loaded}" | grep -E '^(p2-)?common\.sh$' | tr '\n' ' ' | sed 's/ $//')/${twice}" "no function is defined in two of the files that the gates load"

# A status that comes as the last line of what a command says needs the two
# outputs of that command in one, as in told_on.
apart="$(cd "${GATE_DIR}" && printf '%s\n' *.sh | grep -v -e '-test\.sh$' -e '^common_red\.sh$' | xargs grep -nE 'echo (exit|__RC__)=' \
	| grep -v -e 'exec 2>&1;' -e '^[a-z0-9_-]*\.sh:[0-9]*:[[:space:]]*#' | cut -c1-60 || true)"
row "T5" "" "${apart}" "every status that a host gives as a last line comes after the two outputs of its command"

# ---- verdict ------------------------------------------------------------------

echo "RESULT: ${ROWS} rows, ${FAILURES} failing"
[ "${FAILURES}" -eq 0 ]
