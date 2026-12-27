#!/usr/bin/env bash
# p2-preflight.sh: what has to be checked before and after a run of gate/p2.sh
# on the hosts, so that a run does not stop on something that could have been
# seen before renting them.
#
#   cold    with the hosts off. The tree is clean and signed, CI is green, the
#           TLS material has time left, the ports are free, nothing of an
#           earlier run is alive, no snapshot is left, and the rehearsal of
#           p2.sh passes
#   hot     with the three hosts on. They answer, their clocks are right, they
#           allow the restart by sysrq, their disks have a snapshot from today,
#           the binary of this commit is on them, the data is empty, and the
#           cluster has a leader. It can be run again: it stops the nodes that it
#           finds running
#   close   at the end. It turns the three off, reads that they are off, removes
#           the snapshots, and counts that none is left
#
# cold does not turn on a machine and writes nothing to the cloud. It does run
# the rehearsal, which builds binaries, starts replicas on loopback and writes
# under gate/out and the temporary folder. hot and close do write to the
# cloud: they make and remove snapshots, and turn machines off. Turning them on
# is done by hand.
set -euo pipefail
export LC_ALL=C

GATE_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

# The margin that the TLS material must have left is in cert-margin.sh, because
# three scripts look at it. If they had different numbers, there would be a
# stretch in which this script refuses to start and building again, which is the
# remedy, leaves the certificates as they are. A missing file is a failure:
# without the margin there is nothing to check.
if [ ! -r "${GATE_DIR}/cert-margin.sh" ]; then
	echo "gate: ${GATE_DIR}/cert-margin.sh is missing, and the TLS material margin lives there" >&2
	exit 2
fi
. "${GATE_DIR}/cert-margin.sh"
case "${CERT_MARGIN_S:-}" in
	''|*[!0-9]*)
		echo "gate: CERT_MARGIN_S is not a number of seconds: '${CERT_MARGIN_S:-}'" >&2
		exit 2
		;;
esac
# What this script and p2.sh have to agree on is in p2-common.sh.
if [ ! -r "${GATE_DIR}/p2-common.sh" ]; then
	echo "gate: ${GATE_DIR}/p2-common.sh is missing, and the width of the vectors and the ports live there" >&2
	exit 2
fi
. "${GATE_DIR}/p2-common.sh"
if [ -z "${P2_NODE_FLAGS:-}" ]; then
	echo "gate: P2_NODE_FLAGS is empty, so the nodes would start with another width than the one of gate/p2.sh" >&2
	exit 2
fi
REPO_DIR="$(cd "${GATE_DIR}/.." && pwd)"
OUT_DIR="${GATE_DIR}/out"
CERT_DIR="${OUT_DIR}/certs"

NODE_IDS=(1 2 3)
CLIENT_ID=90

# The hosts, with their region written out. The group is in another region than
# its content, and a command that did not name one would take the one of the
# group, which the policy of the subscription refuses.
GROUP=NAYLAMP-GATE
REGION=centralus
VMS=(naylamp-1 naylamp-2 naylamp-3)
SNAP_SUFFIX=osdisk-before-gate-p2
# The names of the snapshots are looked for by this shorter text, so that one
# made with another ending is found too.
SNAP_FAMILY=osdisk-before

FAILING=0
STEPS_BAD=0
declare -a STEP_NAMES=()
declare -a STEP_FAILURES=()

step() {
	STEP_NAMES+=("$*")
	STEP_FAILURES+=(0)
	printf '\n[%d] %s\n' "${#STEP_NAMES[@]}" "$*"
}
ok()   { printf '    OK    %s\n' "$*"; }
bad()  {
	FAILING=$((FAILING + 1))
	local i=$(( ${#STEP_NAMES[@]} - 1 ))
	if [ "${i}" -ge 0 ] && [ "${STEP_FAILURES[$i]}" -eq 0 ]; then
		STEP_FAILURES[$i]=1
		STEPS_BAD=$((STEPS_BAD + 1))
	fi
	printf '    FAIL  %s\n' "$*"
}
info() { printf '          %s\n' "$*"; }

# az_lee runs an az command that only reads, and returns its status. An az that
# failed prints nothing, and an empty answer would read as an empty list, so
# whoever asks for a list looks at the status too. Every call is in a condition
# or ends in `||`: with set -e, a session that expired half way would stop
# `close` after turning the machines off and before removing the snapshots,
# without a word.
az_lee() { "${AZ}" "$@" 2>/dev/null; }

# gate_snapshots: the names of the snapshots of this gate, one per line. It
# returns 1 when they could not be listed.
gate_snapshots() {
	az_lee snapshot list -g "${GROUP}" --query "[?contains(name,'${SNAP_FAMILY}')].name" -o tsv
}

AZ=""
has_az() {
	if [ -n "${AZ}" ]; then return 0; fi
	if command -v az >/dev/null 2>&1; then AZ="$(command -v az)"
	elif [ -x /opt/homebrew/bin/az ]; then AZ=/opt/homebrew/bin/az
	else return 1; fi
	"${AZ}" account show >/dev/null 2>&1 || { AZ=""; return 1; }
	return 0
}
snap_name() { printf '%s-%s' "$1" "${SNAP_SUFFIX}"; }

# check_certificates: that the CA and the certificate and the key of every id
# are there and have time left. It returns 1 when something is missing.
check_certificates() {
	local id missing=0
	for id in "${NODE_IDS[@]}" "${CLIENT_ID}"; do
		[ -f "${CERT_DIR}/node-${id}.pem" ] || { bad "there is no certificate for id ${id}"; missing=1; continue; }
		[ -f "${CERT_DIR}/node-${id}-key.pem" ] || { bad "there is no private key for id ${id}"; missing=1; continue; }
		if ! openssl x509 -in "${CERT_DIR}/node-${id}.pem" -noout -checkend "${CERT_MARGIN_S}" >/dev/null 2>&1; then
			bad "the certificate for id ${id} is expired or has fewer than $((CERT_MARGIN_S/3600)) hours left"; missing=1
		fi
	done
	if [ ! -f "${CERT_DIR}/ca.pem" ]; then
		bad "there is no CA"; missing=1
	elif ! openssl x509 -in "${CERT_DIR}/ca.pem" -noout -checkend "${CERT_MARGIN_S}" >/dev/null 2>&1; then
		bad "the CA is expired or has fewer than $((CERT_MARGIN_S/3600)) hours left"; missing=1
	fi
	[ "${missing}" -eq 0 ] || return 1
	ok "all the certificates are there and last at least $((CERT_MARGIN_S/3600)) hours more"
	info "CA valid until $(openssl x509 -in "${CERT_DIR}/ca.pem" -noout -enddate | cut -d= -f2)"
}

# ---- cold: with the hosts off ----

cold() {
	echo "CHECKS BEFORE AN IRON RUN OF PHASE 2, with the machines off"
	echo "date: $(date -u '+%Y-%m-%dT%H:%M:%SZ')"
	echo "machine: $(sysctl -n hw.model 2>/dev/null || uname -m), $(uname -sr)"
	echo "tree: ${REPO_DIR}"
	echo "None of these steps starts a machine or costs anything."

	step "The tree: nothing uncommitted, signed, and CI green"
	local dirty head signature
	dirty="$(cd "${REPO_DIR}" && git status --porcelain | wc -l | tr -d ' ')"
	head="$(cd "${REPO_DIR}" && git rev-parse HEAD)"
	signature="$(cd "${REPO_DIR}" && git log -1 --format='%G?')"
	info "HEAD ${head}"
	if [ "${dirty}" -eq 0 ]; then
		ok "nothing uncommitted"
	else
		local plural=s; [ "${dirty}" -eq 1 ] && plural=""
		bad "the tree has ${dirty} uncommitted path${plural}, so the run would come from no commit"
		( cd "${REPO_DIR}" && git status --porcelain | sed 's/^/          /' )
		info "commit them or take them out before the machines are started"
	fi
	[ "${signature}" = G ] && ok "the signature on HEAD verifies" || bad "git log -1 --format='%G?' returns [${signature}] and not G"
	# CI is asked through gh. Without gh, or without an answer, it is not known
	# whether it is green, and that is a failure of this step.
	if command -v gh >/dev/null 2>&1 || [ -x /opt/homebrew/bin/gh ]; then
		local GH conclusion
		GH="$(command -v gh || echo /opt/homebrew/bin/gh)"
		conclusion="$("${GH}" run list --limit 20 --json headSha,conclusion 2>/dev/null \
			| /usr/bin/python3 -c "import json,sys;d=json.load(sys.stdin);print(next((r['conclusion'] for r in d if r['headSha']=='${head}'),'no run'))" 2>/dev/null || echo 'could not be asked')"
		[ "${conclusion}" = success ] && ok "CI green for this HEAD" || bad "CI for this HEAD says [${conclusion}]"
	else
		bad "gh is not on this machine, so it is not known whether CI is green for this HEAD"
	fi

	step "The certificates"
	info "they last 24 hours, as engine/cluster/tlstest/tlstest.go makes them"
	if ! check_certificates; then
		info "it is fixed with:  cd ${REPO_DIR} && ./gate/build.sh"
		info "and then run this again; build.sh makes all of them again"
	fi

	step "The eight ports of this machine that the rehearsal uses"
	local busy
	if ! busy="$(busy_ports "${P2_NODE_PORTS[@]:1}" "${P2_CLIENT_PORT}" "${P2_MUT_PORTS[@]:1}" "${P2_MUT_CLIENT_PORT}")"; then
		bad "the ports could not be tried, so it is not known whether they are free"
	elif [ -n "${busy}" ]; then
		bad "these ports are in use: ${busy}"
	else
		ok "the eight are free"
	fi

	step "Nothing from the rehearsal alive from a previous run"
	local alive
	if ! alive="$(live_replicas)"; then
		bad "ps failed, so it is not known whether a replica is still running"
	elif [ -z "${alive}" ]; then
		ok "zero rehearsal replicas running"
	else
		bad "rehearsal replicas are still alive, pids: ${alive}"
		info "stop them one by one, by their pid, before going on"
	fi

	step "No snapshot left from an older session"
	# A run makes three snapshots and removes them at the end. One that is left
	# comes from a run that did not close, and it is still being paid for.
	if ! has_az; then
		bad "az is not there or its login has expired, so neither the snapshots nor the close can run"
		info "it is fixed with: az login"
	else
		local extra
		if ! extra="$(gate_snapshots | tr '\n' ' ')"; then
			bad "the snapshots could not be listed, so it is not known whether one is left"
		elif [ -z "${extra}" ]; then
			ok "no snapshot of this gate is left"
		else
			bad "snapshots of an older session are still there: ${extra}"
			info "remove them with: ./gate/p2-preflight.sh close"
		fi
	fi

	step "A rehearsal over this tree"
	info "running NAYLAMP_P2_LOCAL=1 ./gate/p2.sh all, about two minutes"
	# The output is a .txt so that `make clean` removes it. It keeps
	# the .log files.
	local log rc
	log="${OUT_DIR}/preflight-$(date -u '+%Y%m%dT%H%M%SZ').txt"
	mkdir -p "${OUT_DIR}"
	set +e
	( cd "${REPO_DIR}" && NAYLAMP_P2_LOCAL=1 ./gate/p2.sh all ) > "${log}" 2>&1
	rc=$?
	set -e
	info "output in $(basename "${log}")"
	if [ "${rc}" -eq 0 ] && grep -q 'all rehearsal checks passed' "${log}"; then
		ok "the rehearsal passes: $(grep -c 'gate: verdict .* = pass' "${log}") verdicts in pass and $(grep -c 'gate: NOT RUN' "${log}") declared NOT RUN"
	else
		# The message names the verdicts that failed.
		local reds
		reds="$(grep -oE 'gate: verdict [A-Za-z0-9.]+ = (fail|none)' "${log}" | awk '{print $3}' | tr '\n' ' ' || true)"
		bad "the rehearsal fails with status ${rc}; without a pass: ${reds:-none recorded}"
		info "the detail is in $(basename "${log}")"
	fi

	# The rehearsal starts its nodes and stops them, so the processes are looked
	# at again.
	step "Nothing left running by the rehearsal"
	if ! alive="$(live_replicas)"; then
		bad "ps failed, so it is not known whether a replica is still running"
	elif [ -z "${alive}" ]; then
		ok "no replica is running"
	else
		bad "replicas are still running, pids: ${alive}"
	fi

	# The summary counts steps and failures apart, because one step can record
	# several failures.
	echo
	echo "COLD HALF SUMMARY"
	echo "    steps: ${#STEP_NAMES[@]}, failed: ${STEPS_BAD}, reasons: ${FAILING}"
	if [ "${FAILING}" -eq 0 ]; then
		echo "    READY TO POWER ON."
		echo "    Next, by hand: az vm start for each machine, one at a time, and then"
		echo "    ./gate/p2-preflight.sh hot, which checks the hosts, takes the three snapshots"
		echo "    and starts the cluster."
	else
		echo "    Do not start the machines. What fails:"
		local k
		for k in "${!STEP_NAMES[@]}"; do
			[ "${STEP_FAILURES[$k]:-0}" -eq 1 ] && echo "      - ${STEP_NAMES[$k]}"
		done
	fi
	return "$(( FAILING > 0 ? 1 : 0 ))"
}

# ---- hot: with the three hosts on ----
#
# common.sh is read before this, so the hosts are asked with the same
# connection, and with the same three answers, as in gate/p2.sh. It stops by
# itself when a variable is missing or a list does not have three addresses.

# entries_on <n>: how many entries there are on that host in the folders of the
# data and of the logs, and among what a run leaves. find -mindepth 1 counts
# entries, and `ls -A` with several folders prints a line for each one even when
# they are empty.
entries_on() {
	read_on "$1" "0 1" "{ find naylamp/data naylamp/logs -mindepth 1; ls -d -- ${P2_LEFTOVERS}; } 2>/dev/null | grep -c ."
}

# The text that a daemon logs when it takes office. It is in a variable so that
# gate/p2-iron-test.sh can read it from here.
LEADER_TEXT='role=leader'
# How long to wait for a leader, in seconds.
LEADER_MAX=40
# How far the clock of a host may be from the one of this machine, in seconds.
CLOCK_MAX=60

hot() {
	echo "CHECKS BEFORE AN IRON RUN OF PHASE 2, with the machines on"
	echo "date: $(date -u '+%Y-%m-%dT%H:%M:%SZ')"
	echo "hosts: ${NAYLAMP_GATE_HOSTS}"
	echo "The three machines have to be on, and they cost money while they are."
	local n v rc

	step "The three hosts answer"
	for n in "${NODE_IDS[@]}"; do
		if ask_on "$n" true; then
			ok "host ${n} (${HOSTS[$n]}) answers"
		else
			bad "host ${n} (${HOSTS[$n]}) does not answer over ssh"
		fi
	done

	# The certificates are made on this machine, and to a host whose clock is far
	# behind they are not valid yet, so the nodes start and no leader appears. The
	# times in the logs of the three are also read side by side.
	step "The clocks of the three, against the one of this machine"
	local before after there
	for n in "${NODE_IDS[@]}"; do
		before="$(date +%s)"
		there="$(read_on "$n" "0" 'date +%s')" || there=""
		after="$(date +%s)"
		case "${there}" in
			''|*[!0-9]*) bad "host ${n}: its clock could not be read"; continue ;;
		esac
		if [ "${there}" -ge $((before - CLOCK_MAX)) ] && [ "${there}" -le $((after + CLOCK_MAX)) ]; then
			ok "host ${n}: its clock is less than ${CLOCK_MAX} s from this one"
		else
			bad "host ${n}: its clock is $((there - after)) s from this one"
		fi
	done

	step "The sysrq bit that allows the reboot, on the three"
	info "Ubuntu documents 176 as its default value"
	for n in "${NODE_IDS[@]}"; do
		v="$(read_on "$n" "0" 'cat /proc/sys/kernel/sysrq')" || v=""
		if sysrq_allows_reboot "${v}"; then
			ok "host ${n}: sysrq=${v}, which allows the reboot"
		else
			bad "host ${n}: sysrq=[${v}], which does not allow the reboot, so the cut would do nothing"
		fi
	done

	# The cut runs `sudo -n`. gate/p2.sh throws away the output and the status of
	# that command, because the machine dies while it answers, so a host where
	# sudo asks for a password would only be seen after the cut.
	step "sudo without a password, and /proc/sysrq-trigger writable, on the three"
	for n in "${NODE_IDS[@]}"; do
		if ask_on "$n" 'sudo -n test -w /proc/sysrq-trigger'; then
			ok "host ${n}: sudo -n works and /proc/sysrq-trigger is writable"
		else
			bad "host ${n}: sudo -n failed or /proc/sysrq-trigger is not writable, so the cut would do nothing"
		fi
	done

	# No shell command syncs a folder, so the canary is written with python3.
	step "python3 on the three, which the canary needs to sync its file and its folder"
	for n in "${NODE_IDS[@]}"; do
		if ask_on "$n" 'python3 -c "import os; os.fsync(os.open(\".\", os.O_RDONLY))"'; then
			ok "host ${n}: python3 is there and can sync a folder"
		else
			bad "host ${n}: python3 is missing or cannot sync a folder, and the canary needs it"
		fi
	done

	# The three snapshots are needed, because the cut hits the three machines at
	# once and none is left to look at the others from. The machines are on when
	# they are taken, so a snapshot is like the disk after a power cut and not
	# like one after a clean shutdown.
	step "A snapshot of the OS disk of each host, before the run"
	if ! has_az; then
		bad "az is not there or its login has expired, so the snapshots were not taken"
	else
		local vm disk snap done_n=0 snap_state snap_date snap_output
		for vm in "${VMS[@]}"; do
			snap="$(snap_name "${vm}")"
			# A snapshot that exists counts only if it finished well and is from
			# today. When it cannot be read it is taken for one that does not
			# exist, and then making it fails and says so.
			snap_state="$(az_lee snapshot show -g "${GROUP}" -n "${snap}" --query provisioningState -o tsv)" || snap_state=""
			snap_date="$(az_lee snapshot show -g "${GROUP}" -n "${snap}" --query timeCreated -o tsv)" || snap_date=""
			if [ -n "${snap_state}" ]; then
				if [ "${snap_state}" = Succeeded ] && [ "${snap_date%%T*}" = "$(date -u '+%Y-%m-%d')" ]; then
					ok "${snap} already exists, ${snap_state}, from ${snap_date%%T*}"
					done_n=$((done_n + 1))
				else
					bad "${snap} exists but is [${snap_state}] and is from [${snap_date%%T*}]; remove it with close and take it again"
				fi
				continue
			fi
			disk="$(az_lee vm show -g "${GROUP}" -n "${vm}" --query "storageProfile.osDisk.managedDisk.id" -o tsv)" || disk=""
			if [ -z "${disk}" ]; then
				bad "the OS disk of ${vm} could not be read"; continue
			fi
			if snap_output="$("${AZ}" snapshot create -g "${GROUP}" -n "${snap}" -l "${REGION}" \
				--source "${disk}" --sku Standard_LRS --incremental true \
				--query provisioningState -o tsv 2>/dev/null)" && grep -q '^Succeeded$' <<< "${snap_output}"; then
				ok "${snap} created in ${REGION}"
				done_n=$((done_n + 1))
			else
				bad "${snap} could not be created"
			fi
		done
		[ "${done_n}" -eq 3 ] || bad "there are ${done_n} snapshots and not 3"
	fi

	# gate/p2.sh compares the binary of the hosts byte for byte with the one it
	# builds. deploy.sh copies the file that is in gate/out and builds nothing,
	# so a file from before the last commit would fail the run with the machines
	# on. It is built again here, and with it the certificates, if they have
	# little time left.
	step "The binary of this commit and the certificates, built here"
	mkdir -p "${OUT_DIR}"
	if "${GATE_DIR}/build.sh" >"${OUT_DIR}/preflight-build.txt" 2>&1; then
		ok "build.sh built them"
	else
		bad "build.sh failed; its output is in gate/out/preflight-build.txt"
	fi
	check_certificates || info "build.sh makes all of them again when one has little time left"

	# A node of an earlier session that is still running would keep its port and
	# the binary that is about to be copied over, and would lose its folders
	# while it writes in them.
	step "No node of an earlier session running on the three"
	local file left
	for n in "${NODE_IDS[@]}"; do
		left=0
		for file in naylamp/naylampd.pid naylamp/naylampd-mutant.pid; do
			stop_on "$n" "${file}"
			rc=0; alive_on "$n" "${file}" || rc=$?
			[ "${rc}" -eq 1 ] || left=1
		done
		if [ "${left}" -eq 0 ]; then
			ok "host ${n}: none is running"
		else
			bad "host ${n}: one is still running, or the host could not be asked"
		fi
	done

	step "The binary and the certificates, copied to the three"
	if "${GATE_DIR}/deploy.sh" >"${OUT_DIR}/preflight-deploy.txt" 2>&1; then
		ok "deploy.sh left the binary and the certificates on the three hosts"
	else
		bad "deploy.sh failed; its output is in gate/out/preflight-deploy.txt"
	fi

	# An entry of an earlier run would read as an id nobody wrote, and data of the
	# mutant left behind would make it look as if it had lost nothing.
	step "Nothing of an earlier session left on the three"
	local before after
	for n in "${NODE_IDS[@]}"; do
		before="$(entries_on "$n")" || { bad "host ${n}: it did not answer when asked about its folders"; continue; }
		if [ "${before}" -ne 0 ]; then
			info "host ${n}: there were ${before} entries of an older session; removing them"
		fi
		ask_on "$n" "rm -rf -- naylamp/data naylamp/logs ${P2_LEFTOVERS} && mkdir -p naylamp/data naylamp/logs" || true
		after="$(entries_on "$n")" || { bad "host ${n}: it did not answer when asked again about its folders"; continue; }
		if [ "${after}" -eq 0 ]; then
			ok "host ${n}: its folders are empty"
		else
			bad "host ${n}: ${after} entries are still in its folders, and P2.recover.faithful would take an old one for a write that nobody made"
		fi
	done

	# And a leader. The daemons can start and never elect one, for example with
	# expired certificates.
	step "The cluster running on the three, with a leader"
	if NAYLAMP_GATE_NODE_FLAGS="${P2_NODE_FLAGS}" "${GATE_DIR}/cluster.sh" start >/dev/null 2>&1; then
		ok "cluster.sh start did not fail"
	else
		bad "cluster.sh start failed"
	fi
	local alive=0
	for n in "${NODE_IDS[@]}"; do
		if alive_on "$n" naylamp/naylampd.pid; then alive=$((alive + 1)); fi
	done
	if [ "${alive}" -eq 3 ]; then
		ok "the three daemons are running"
	else
		bad "${alive} daemons are running and not 3"
	fi
	# The three hosts are asked, up to a limit, because only the node that wins
	# writes that line. The logs were just emptied, so it is of this start.
	local deadline=$(( SECONDS + LEADER_MAX )) who=""
	while [ -z "${who}" ] && [ "${SECONDS}" -lt "${deadline}" ]; do
		for n in "${NODE_IDS[@]}"; do
			if ask_on "$n" "grep -q '${LEADER_TEXT}' naylamp/logs/node.log"; then who="${n}"; break; fi
		done
		[ -n "${who}" ] || sleep 0.5
	done
	if [ -n "${who}" ]; then
		ok "there is a leader, and host ${who} wrote it with ${LEADER_TEXT}"
	else
		bad "none of the three has written that it leads in ${LEADER_MAX} s, which happens when a certificate has expired or belongs to another node"
	fi

	echo
	echo "HOT HALF SUMMARY"
	echo "    steps: ${#STEP_NAMES[@]}, failed: ${STEPS_BAD}, reasons: ${FAILING}"
	if [ "${FAILING}" -eq 0 ]; then
		echo "    The hosts are ready for ./gate/p2.sh all."
		echo "    Not checked here: the size and the region of the machines, and that the"
		echo "    addresses are the ones of these machines. When the run ends, close the session"
		echo "    with ./gate/p2-preflight.sh close, or the machines go on costing money."
	else
		echo "    Correct what fails and run this again, or turn the machines off with"
		echo "    ./gate/p2-preflight.sh close. What fails:"
		local k
		for k in "${!STEP_NAMES[@]}"; do
			[ "${STEP_FAILURES[$k]:-0}" -eq 1 ] && echo "      - ${STEP_NAMES[$k]}"
		done
	fi
	return "$(( FAILING > 0 ? 1 : 0 ))"
}

# ---- close: at the end ----

closing() {
	echo "CLOSE OF AN IRON RUN OF PHASE 2"
	echo "date: $(date -u '+%Y-%m-%dT%H:%M:%SZ')"
	echo "It turns the three machines off, removes the three snapshots and checks that none is left."

	# Inside a step, so that the summary counts it.
	step "az, which the next steps need"
	if ! has_az; then
		bad "az is not there or its login has expired: nothing was turned off and nothing was removed, and the machines still cost money"
		info "it is fixed with: az login, and then run this again"
		echo
		echo "CLOSE SUMMARY"
		echo "    steps: ${#STEP_NAMES[@]}, failed: ${STEPS_BAD}, reasons: ${FAILING}"
		echo "    THE SESSION IS STILL OPEN. What fails:"
		echo "      - ${STEP_NAMES[0]}"
		return 1
	fi
	ok "az answers"

	step "Turning the three off with deallocate, which is what stops the cost"
	local v state
	for v in "${VMS[@]}"; do
		if "${AZ}" vm deallocate -g "${GROUP}" -n "${v}" >/dev/null 2>&1; then
			ok "${v} deallocated"
		else
			bad "${v} could not be deallocated; a machine that is only stopped still costs money"
		fi
	done

	# It is read, and not assumed.
	step "The three are deallocated"
	for v in "${VMS[@]}"; do
		state="$(az_lee vm show -d -g "${GROUP}" -n "${v}" --query powerState -o tsv)" || state="no answer"
		[ "${state}" = "VM deallocated" ] && ok "${v}: ${state}" \
			|| bad "${v} says [${state}] and not [VM deallocated]"
	done

	# The snapshots to remove are the ones that the count finds, and not a
	# list of names.
	step "Removing the snapshots of this gate"
	local snap listing
	if ! listing="$(gate_snapshots)"; then
		bad "the snapshots could not be listed, so none was removed"
	elif [ -z "${listing}" ]; then
		ok "there was none"
	else
		while IFS= read -r snap; do
			[ -n "${snap}" ] || continue
			# The name comes from az, so its form is checked before
			# anything is removed.
			case "${snap}" in
				*"${SNAP_FAMILY}"*) ;;
				*) bad "[${snap}] is not a name that this script gives"; continue ;;
			esac
			if "${AZ}" snapshot delete -g "${GROUP}" -n "${snap}" >/dev/null 2>&1; then
				ok "${snap} removed"
			else
				bad "${snap} could not be removed, and it still costs money"
			fi
		done <<< "${listing}"
	fi

	step "No snapshot is left"
	local left
	if ! left="$(gate_snapshots | tr '\n' ' ')"; then
		bad "the snapshots could not be listed, so it is not known whether one is left, and it would still cost money"
	elif [ -z "${left}" ]; then
		ok "no snapshot of this gate in ${GROUP}"
	else
		bad "still there: ${left}"
	fi

	echo
	echo "CLOSE SUMMARY"
	echo "    steps: ${#STEP_NAMES[@]}, failed: ${STEPS_BAD}, reasons: ${FAILING}"
	if [ "${FAILING}" -eq 0 ]; then
		echo "    THE SESSION IS CLOSED: the three machines are deallocated and no snapshot is left."
	else
		echo "    THE SESSION IS NOT CLOSED, and what is left still costs money. What fails:"
		local k
		for k in "${!STEP_NAMES[@]}"; do
			[ "${STEP_FAILURES[$k]:-0}" -eq 1 ] && echo "      - ${STEP_NAMES[$k]}"
		done
	fi
	return "$(( FAILING > 0 ? 1 : 0 ))"
}

case "${1:-}" in
	cold)   cold ;;
	hot)
		# shellcheck source=common.sh
		source "${GATE_DIR}/common.sh"
		hot ;;
	close|closing) closing ;;
	*)
		cat >&2 <<'USAGE'
usage: p2-preflight.sh <cold|hot|close>

  cold    with the machines off, and at no cost: nothing uncommitted, a signed
          commit with CI green, certificates that last long enough, the eight
          ports of the rehearsal free, no snapshot left from an older session,
          and a rehearsal over this tree that passes
  hot     with the three machines on: they answer over ssh, sysrq allows the
          reboot, sudo asks for no password, a snapshot of each disk is taken,
          the binary and the certificates are built and copied, what an earlier
          session left is stopped and removed, and the cluster starts and elects
          a leader. It needs the three variables of gate/common.sh, and it can
          be run again
  close   at the end: turns the three machines off, checks that they are
          deallocated, removes the snapshots and checks that none is left

The machines are started by hand, with az vm start, one at a time, and only
after cold exits 0.
USAGE
		exit 2
		;;
esac
