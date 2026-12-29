#!/usr/bin/env bash
# power-cut.sh: how the three hosts lose power, and how it is known that they
# did. p2.sh and persist.sh load it, after common.sh. It needs OUT_LOCAL, the
# folder of the run on this machine.
#
# The power goes with `echo b > /proc/sysrq-trigger`, which restarts a machine at
# once. Nothing is synced or unmounted before. The gate reads the instant of the
# cut in T_CUT.
# shellcheck disable=SC2034

# say_limits: what a run with this cut does not show. It goes to the output of the
# run, for whoever reads there what the run found.
say_limits() {
	cat <<'LIMITS'
A cut that also takes the cache of the disks. A restart empties the memory of a
host, and what its kernel had given to the disk is there afterwards, synced or
not. The lines that begin with "gate: host" say what cache each disk has, and
where the hosts are: when they are in one computer, nothing here says how a
network between two places behaves.
LIMITS
}

# ---- times ----

now() { /usr/bin/python3 -c 'import time; print("%.3f" % time.time())'; }
delta() { /usr/bin/python3 -c "print('%.2f' % ($2 - $1))"; }

# ---- what is asked of the hosts ----
#
# Every question goes through ask_on or read_on, so a host that cannot be read
# is an answer of its own and not a clean one.

# boot_id_of <n>: the boot id of the kernel. It changes if the machine restarted
# and only then, so it does not take a daemon that died for a restart, or miss a
# machine that came back at once.
boot_id_of() {
	local v
	v="$(read_on "$1" "0" 'cat /proc/sys/kernel/random/boot_id')" || return 2
	printf '%s' "$(printf '%s' "${v}" | tr -d '[:space:]')"
}

# sysrq_of <n>: the value of /proc/sys/kernel/sysrq on that host.
sysrq_of() {
	local v
	v="$(read_on "$1" "0" 'cat /proc/sys/kernel/sysrq')" || return 2
	printf '%s' "$(printf '%s' "${v}" | tr -d '[:space:]')"
}

# ---- what the cut has to leave ----

# window_within <seconds>: whether the time between a write and the cut is
# within WINDOW_MAX. After it the system may have written that by itself.
WINDOW_MAX=5
window_within() { [ "$(/usr/bin/python3 -c "print(1 if $1 > ${WINDOW_MAX} else 0)")" = 0 ]; }

# canary_verdict <size> <seed> <tail>: what the size of the canary file means
# after the cut.
canary_verdict() {
	local d="$1" seed="$2" tail="$3"
	case "${d}" in ''|*[!0-9]*) printf 'unreadable'; return ;; esac
	if [ "${d}" -lt "${seed}" ]; then printf 'below-seed'
	elif [ "${d}" -eq "${seed}" ]; then printf 'dry'
	elif [ "${d}" -ge $(( seed + tail )) ]; then printf 'whole'
	else printf 'partial'
	fi
}

# ---- the canary, which shows that the cut removed something ----
#
# With a working fsync a cut loses no acknowledged write, so a good run has
# nothing to show that the power really went out. This file does. It is written
# in two steps:
#
#   canary_plant  makes the file with SEED bytes and syncs it and its
#                 folder, so that part is there after any restart
#   canary_grow   adds TAIL bytes and syncs nothing
#
# After the cut, a size of SEED means that the bytes that were not synced are
# gone, and the power went. SEED+TAIL means that nothing was cut, or that the
# system had written them by itself. Linux looks every five seconds for what has
# waited long enough, and it counts from the first change of the file, so it can
# write a tail that has just been added. That is why the shell that cuts is the
# one that adds it, as the last thing that it does before.
#
# A restart that is not a power cut changes the boot id too, and the system syncs
# before it. This file is what tells the two apart, so it is looked at on each of
# the three.
CANARY_REMOTE="naylamp/canary.bin"
CANARY_SEED=4096
CANARY_TAIL=65536

canary_plant() {
	local n="$1"
	# Only the file and its folder are synced. A plain `sync` writes the whole
	# page cache of the host, with the Raft log in it, and would do by itself
	# what the fsync of the engine has to do.
	#
	# Syncing the folder makes the entry of the file durable. An old `sync` takes
	# no names and writes everything, so python3 does it. Without python3 it says
	# so and stops, and does not fall back to `sync`.
	ask_on "${n}" "python3 -c \"
import os
d = os.path.dirname('${CANARY_REMOTE}') or '.'
f = os.open('${CANARY_REMOTE}', os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o644)
os.write(f, b'\\0' * ${CANARY_SEED})
os.fsync(f)
os.close(f)
h = os.open(d, os.O_RDONLY)
os.fsync(h)
os.close(h)
\""
}

# canary_ready: a command that says whether the host can write its canary.
canary_ready() { printf 'test -w %s' "${CANARY_REMOTE}"; }

# canary_grow: the command that adds the tail. It travels with the cut.
canary_grow() { printf 'head -c %s /dev/zero >> %s' "${CANARY_TAIL}" "${CANARY_REMOTE}"; }

# canary_size <n>: the size of the canary as a plain number. `wc -c` puts
# spaces before it on BSD and macOS, and the comparisons need the digits alone.
canary_size() {
	local n="$1" v
	v="$(read_on "${n}" "0" "wc -c < ${CANARY_REMOTE}")" || return 2
	v="$(printf '%s' "${v}" | tr -d '[:space:]')"
	case "${v}" in
		''|*[!0-9]*) return 2 ;;
	esac
	printf '%s' "${v}"
}

# cut_on <n> [<check> <command>]: the cut. A host that passes the check says that
# it is about to cut, waits a moment so that the word gets out, runs the command,
# and restarts without syncing. If the command fails it does not restart. The
# instant when the word arrives goes to a file, and the cut comes CUT_WAIT
# seconds after the host said it, plus what the command takes.
#
# Nothing closes the connection of a host that lost power. ssh ends by itself
# when ServerAlive finds no answer, and its status says nothing.
CUT_WAIT=0.2
cut_on() {
	local n="$1" check="${2:-true}" command="${3:-true}" word
	# -n makes sudo fail when it needs a password, instead of waiting for one.
	run_on "${n}" "${check} && sudo -n sh -c 'echo cutting; sleep ${CUT_WAIT}; ${command} && echo b > /proc/sysrq-trigger'" 2>/dev/null \
		| while IFS= read -r word; do
			[ "${word}" = cutting ] && now > "${OUT_LOCAL}/cut-${n}.txt"
		done || true
}

# said_it_was_cutting <n>: whether that host said that it was about to cut.
said_it_was_cutting() { [ -s "${OUT_LOCAL}/cut-$1.txt" ]; }

# cut_all_three [<check> <command>]: cuts the three at the same time, and waits
# until each one has said that it is about to, or its ssh has ended without the
# word.
# T_CUT is the instant of the last cut, and empty when no host said it.
#
# The ssh of each cut stays in CUT_PIDS and is not waited for here, because it
# ends some seconds after the host is gone.
T_CUT=""
CUT_PIDS=""
cut_all_three() {
	local check="${1:-true}" command="${2:-true}" n pid missing
	declare -a pids=()
	CUT_PIDS=""
	for n in "${NODE_IDS[@]}"; do
		rm -f -- "${OUT_LOCAL}/cut-${n}.txt"
		cut_on "$n" "${check}" "${command}" &
		pids[$n]=$!
		CUT_PIDS="${CUT_PIDS} $!"
	done
	while :; do
		missing=0
		for n in "${NODE_IDS[@]}"; do
			pid="${pids[$n]}"
			if ! said_it_was_cutting "$n" && kill -0 "${pid}" 2>/dev/null; then
				missing=$((missing + 1))
			fi
		done
		[ "${missing}" -eq 0 ] && break
		sleep 0.1
	done
	# `|| true`, because with no file at all cat fails, and set -e would end the
	# run here.
	T_CUT="$({ cat "${OUT_LOCAL}"/cut-[0-9].txt 2>/dev/null || true; } \
		| /usr/bin/python3 -c "import sys; t = [float(x) for x in sys.stdin.read().split()]; print('%.3f' % (max(t) + ${CUT_WAIT}) if t else '')")"
}

# wait_for_restart <n> <boot id before> <instant of the cut>: waits until the
# host answers with another boot id, and prints the seconds since the cut. A
# host that answers with the old one has not gone down yet, and one that cannot
# be read is down or starting, so a restart too quick to be seen from here is
# not missed.
#
# It returns 1 when the host still has the old boot id after DOWN_MAX seconds,
# because then it was not cut, or when BACK_MAX seconds pass.
DOWN_MAX=60
BACK_MAX=300
wait_for_restart() {
	local n="$1" before="$2" t_cut="$3" began="${SECONDS}" id
	while [ $(( SECONDS - began )) -lt "${BACK_MAX}" ]; do
		if id="$(boot_id_of "${n}")"; then
			if [ "${id}" != "${before}" ]; then
				delta "${t_cut}" "$(now)"
				return 0
			fi
			[ $(( SECONDS - began )) -ge "${DOWN_MAX}" ] && break
		fi
		sleep 1
	done
	delta "${t_cut}" "$(now)"
	return 1
}
