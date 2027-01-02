#!/usr/bin/env bash
# cluster-common.sh: what the gates that need a running cluster share: who leads,
# one operation of a client, which binary each host has, and how the hosts are
# left clean. A gate loads it after common.sh and verdicts.sh.
#
# A node writes a line in its log when its role changes, so the last of those
# lines says what it is, as long as it runs.
#
# shellcheck disable=SC2034  # the scripts that load this file use what it sets

ELECT_TIMEOUT_S=15    # how long a leader may take to appear; an election takes less than one second
RELOCATE_SETTLE_S=5   # after a restart, for a change of role that comes right after it
RESTART_TRIES=8       # restarts to have the leader on one node or on one of two
CUT_TRIES=3           # cuts to have one of a node that leads until then

# ---- who leads ----

# leader_role <node id>: its last role line, or nothing if it has none yet. It
# returns 2 when the host could not be read, which is not the same as having no
# role line.
leader_role() {
	local out
	out="$(read_on "$1" "0 1" 'grep -E "role=" naylamp/logs/node.log 2>/dev/null | tail -1')" || return 2
	printf '%s' "${out}"
}

# role_of <node id>: the word alone, follower, candidate or leader.
role_of() { leader_role "$1" | grep -oE 'role=(follower|candidate|leader)' | tail -1 | cut -d= -f2 || true; }

# role_line_count <node id>: how many role lines it has. While the count does not
# move, the node did not lose its role and win it back. It returns 2 when the
# count could not be read, because two empty texts would compare equal. grep
# exits 1 when there is no line yet, which is a valid 0.
role_line_count() {
	local c
	c="$(read_on "$1" "0 1" 'grep -cE "role=" naylamp/logs/node.log 2>/dev/null')" || return 2
	printf '%s' "${c}" | tr -dc '0-9'
}

# lost_count <node id> [reason]: how many times it lost the lead, for that
# reason or for any. The line of a node that leads no more says why: lost=quorum
# when a majority did not answer it, lost=client when clients hear another node
# and not it, and lost=term when another node had a higher term. It returns 2
# when the count could not be read.
lost_count() {
	local c
	c="$(read_on "$1" "0 1" "grep -c 'role=.* lost=${2:-}' naylamp/logs/node.log 2>/dev/null")" || return 2
	printf '%s' "${c}" | tr -dc '0-9'
}

# lost_in_all [reason]: the same, in the three nodes together.
lost_in_all() {
	local n c all=0
	for n in "${NODE_IDS[@]}"; do
		c="$(lost_count "$n" "${1:-}")" || return 2
		all=$((all + c))
	done
	printf '%s' "${all}"
}

# show_roles prints the last role lines of the three nodes, for a check that
# failed. The hosts of a run can be gone when somebody reads it.
show_roles() {
	local n
	for n in "${NODE_IDS[@]}"; do
		note "the last role lines of node ${n}:"
		run_on_ok "$n" "grep -E 'role=' naylamp/logs/node.log 2>/dev/null | tail -8"
	done
}

# find_leader gives one of three answers. 0: it prints the id of the node that
# runs and whose last role line says leader. 1: every host was read and none
# does. 2: none does, and at least one host could not be read.
#
# Whether the node runs is asked too, because the log of one that died still ends
# with the role it had.
find_leader() {
	local n rc rl unread=0
	for n in "${NODE_IDS[@]}"; do
		rc=0
		alive_on "$n" || rc=$?
		if [ "${rc}" -eq 2 ]; then
			echo "gate: find_leader: node ${n} could not be read and is skipped" >&2
			unread=1
			continue
		fi
		[ "${rc}" -eq 0 ] || continue
		if ! rl="$(leader_role "$n")"; then
			echo "gate: find_leader: node ${n} answers alive but its role line could not be read, and is skipped" >&2
			unread=1
			continue
		fi
		case "${rl}" in *role=leader*) printf '%s' "$n"; return 0 ;; esac
	done
	[ "${unread}" -eq 0 ] || return 2
	return 1
}

# wait_for_leader waits until some node leads, and returns 1 when none does in
# ELECT_TIMEOUT_S seconds.
wait_for_leader() {
	local t=0
	while [ "${t}" -lt "${ELECT_TIMEOUT_S}" ]; do
		[ -n "$(find_leader || true)" ] && return 0
		sleep 1
		t=$((t + 1))
	done
	return 1
}

# leader_name prints the node that leads, or a question mark when none is found,
# for a line that only says where it is.
leader_name() { find_leader || printf '?'; }

# other_leader <node id> prints the node that runs and leads among the others,
# and returns 1 when none does.
other_leader() {
	local n
	for n in "${NODE_IDS[@]}"; do
		if [ "$n" != "$1" ] && alive_on "$n" && [ "$(role_of "$n")" = leader ]; then printf '%s' "$n"; return 0; fi
	done
	return 1
}

# led_until_now <node id>: whether a node that was just killed or cut off led
# until then. It hears of no leader after that, so the last one that its log
# names since it was started has to be itself. The lead can move between the look
# that finds the leader and the cut, and then the node that leads afterwards took
# nobody's place.
led_until_now() {
	local last
	if ! last="$(read_on "$1" "0 1" 'grep -E "listening on|leader=[1-9]" naylamp/logs/node.log 2>/dev/null | tail -1')"; then
		note "the log of node $1 could not be read"
		return 1
	fi
	[[ ${last} == *"leader=$1 "* ]]
}

# move_leader_to <node id>...: restarts the cluster until one of those nodes
# leads, RESTART_TRIES times at most.
move_leader_to() {
	local wanted=" $* " tries=0 L rc=0 where
	where="node $(printf '%s' "$*" | sed 's/ / or /g')"
	L="$(find_leader)" || rc=$?
	until [ -n "${L}" ] && [[ "${wanted}" == *" ${L} "* ]]; do
		tries=$((tries + 1))
		[ "${tries}" -le "${RESTART_TRIES}" ] || return 1
		# When a host cannot be read, the note says so. The run can still end
		# well after it, and "there is no leader" would then be a false line in
		# its record.
		if [ "${rc}" -eq 2 ]; then
			note "the leader could not be named, because the role line of a node could not be read; trying again (attempt ${tries} of ${RESTART_TRIES}) to have it on ${where}"
		elif [ -z "${L}" ]; then
			note "no node reports the leader role; trying again (attempt ${tries} of ${RESTART_TRIES}) to have it on ${where}"
		else
			note "the leader is on node ${L}; trying again (attempt ${tries} of ${RESTART_TRIES}) to have it on ${where}"
		fi
		"${GATE_DIR}/cluster.sh" stop >/dev/null 2>&1 || true
		"${GATE_DIR}/cluster.sh" start >/dev/null 2>&1 || true
		# An election that takes longer is one try more, and not the end.
		wait_for_leader || true
		sleep "${RELOCATE_SETTLE_S}"
		rc=0
		L="$(find_leader)" || rc=$?
	done
	return 0
}

# cut_leader <node id>...: cuts off from its peers the leader, which has to be
# one of those nodes, and leaves in CUT which one it is. The lead can move
# between the look that finds it and the cut, and what comes after that says
# nothing. So the cut is taken away and made again then, CUT_TRIES times in all.
# It returns 1 when there is no cut of a node that led until then.
CUT=""
cut_leader() {
	local try
	for ((try = 1; try <= CUT_TRIES; try++)); do
		move_leader_to "$@" || return 1
		CUT="$(find_leader || true)"
		if [[ " $* " == *" ${CUT:-none} "* ]]; then
			"${GATE_DIR}/partition.sh" apply "${CUT}" || return 1
			! led_until_now "${CUT}" || return 0
			show_roles
			clear_cuts
		fi
		note "the lead moved before the cut, so try ${try} of ${CUT_TRIES} says nothing"
		wait_for_leader || true
	done
	return 1
}

# ---- one operation of a client ----

# client_op <arguments>: runs one operation of the client on host 1 and adds a
# line exit=<status> after what it prints. The client exits 0 only when the
# operation was served, 1 on a refusal or when its time ran out, and 2 when it
# could not start. CLIENT_CERTS is the folder of its certificate on that host.
CLIENT_CERTS=certs
client_op() {
	local group="1=${PRIV[1]}:${NODE_PORT},2=${PRIV[2]}:${NODE_PORT},3=${PRIV[3]}:${NODE_PORT}" mine="${CLIENT_CERTS}/node-${CLIENT_ID}"
	told_on 1 "cd naylamp && NAYLAMP_TLS_CERT=${mine}.pem NAYLAMP_TLS_KEY=${mine}-key.pem NAYLAMP_TLS_CA=certs/ca.pem ./bin/naylampd client -listen ${PRIV[1]}:${CLIENT_PORT} -group '${group}' $*"
}

# ended <status> <output>: whether the last line of the output says that status.
# Other commands that the gates run on a host end with the same line.
ended() { [[ ${2##*$'\n'} == "exit=$1" ]]; }
served() { ended 0 "$1"; }
refused() { ended 1 "$1"; }

# found <id> <output>: whether the answer of a search has that id. Each of its
# lines is `id=<id> dist=<distance>`. A search is served even when it finds
# nothing or other ids, so served alone is not enough.
found() { [[ $'\n'$2 == *$'\n'"id=$1 dist="* ]]; }

# ---- the hosts ----

# run_on_ok is for leaving the hosts clean, where a rule that is not there or a
# process that has ended is no error. Everywhere else a failure has to be seen.
run_on_ok() { run_on "$@" || true; }

# clear_cuts removes from the three hosts the rules that partition.sh apply makes.
# It repeats each delete until there is no rule left, so a cut that was made half
# way, or twice, goes too, and `partition.sh heal` would stop at the first rule
# that is missing.
clear_cuts() {
	local n x
	for n in "${NODE_IDS[@]}"; do
		for x in "${NODE_IDS[@]}"; do
			[ "$x" = "$n" ] || run_on_ok "$n" "while sudo iptables -D INPUT -s ${PRIV[$x]} -j DROP 2>/dev/null; do :; done"
		done
	done
}

# wipe_hosts takes away the data and the logs of the three hosts. The binary and
# the certificates stay. A host that could not be cleared ends the run.
wipe_hosts() {
	local n
	for n in "${NODE_IDS[@]}"; do
		run_on "$n" 'cd naylamp && rm -rf data logs data.cold data.cold.* && mkdir -p data logs' \
			|| stop "the data and the logs of node ${n} could not be removed, and what an earlier run left there would count as this one's"
	done
}

# record_binary_digests notes the sha256 and the commit of the naylampd of each
# host. FIRST_DIGEST keeps the first sha256, and SAME_BINARY is 1 when the three
# could be read and are the same.
FIRST_DIGEST=""
SAME_BINARY=0
record_binary_digests() {
	local n d
	SAME_BINARY=1
	FIRST_DIGEST=""
	for n in "${NODE_IDS[@]}"; do
		if ! d="$(read_on "$n" 0 'sha256sum naylamp/bin/naylampd | cut -d" " -f1')" || [ -z "${d}" ]; then
			note "node ${n} naylampd sha256 could not be read"
			SAME_BINARY=0
			continue
		fi
		note "node ${n} naylampd sha256 ${d}, $(run_on "$n" './naylamp/bin/naylampd version' 2>/dev/null || echo 'which does not say its commit')"
		[ -n "${FIRST_DIGEST}" ] || FIRST_DIGEST="${d}"
		[ "${d}" = "${FIRST_DIGEST}" ] || SAME_BINARY=0
	done
}
