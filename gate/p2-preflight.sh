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

GATE_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

# The margin that the TLS material must have left is in cert-margen.sh, because
# three scripts look at it. If they had different numbers, there would be a
# stretch in which this script refuses to start and building again, which is the
# remedy, leaves the certificates as they are. A missing file is a failure:
# without the margin there is nothing to check.
if [ ! -r "${GATE_DIR}/cert-margen.sh" ]; then
	echo "gate: ${GATE_DIR}/cert-margen.sh is missing, and the TLS material margin lives there" >&2
	exit 2
fi
. "${GATE_DIR}/cert-margen.sh"
case "${CERT_MARGEN_SEG:-}" in
	''|*[!0-9]*)
		echo "gate: CERT_MARGEN_SEG is not a number of seconds: '${CERT_MARGEN_SEG:-}'" >&2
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
GRUPO=NAYLAMP-GATE
REGION=centralus
VMS=(naylamp-1 naylamp-2 naylamp-3)
SNAP_SUFIJO=osdisk-antes-del-gate-p2
# The names of the snapshots are looked for by this shorter text, so that one
# made with another ending is found too.
SNAP_FAMILIA=osdisk-antes-de

FALLOS=0
PASOS_MAL=0
declare -a PASOS_NOMBRE=()
declare -a PASOS_FALLA=()

paso() {
	PASOS_NOMBRE+=("$*")
	PASOS_FALLA+=(0)
	printf '\n[%d] %s\n' "${#PASOS_NOMBRE[@]}" "$*"
}
ok()   { printf '    OK    %s\n' "$*"; }
mal()  {
	FALLOS=$((FALLOS + 1))
	local i=$(( ${#PASOS_NOMBRE[@]} - 1 ))
	if [ "${i}" -ge 0 ] && [ "${PASOS_FALLA[$i]}" -eq 0 ]; then
		PASOS_FALLA[$i]=1
		PASOS_MAL=$((PASOS_MAL + 1))
	fi
	printf '    FAIL  %s\n' "$*"
}
dato() { printf '          %s\n' "$*"; }

# az_lee runs an az command that only reads, and returns its status. An az that
# failed prints nothing, and an empty answer would read as an empty list, so
# whoever asks for a list looks at the status too. Every call is in a condition
# or ends in `||`: with set -e, a session that expired half way would stop
# `close` after turning the machines off and before removing the snapshots,
# without a word.
az_lee() { "${AZ}" "$@" 2>/dev/null; }

# snapshots_del_gate: the names of the snapshots of this gate, one per line. It
# returns 1 when they could not be listed.
snapshots_del_gate() {
	az_lee snapshot list -g "${GRUPO}" --query "[?contains(name,'${SNAP_FAMILIA}')].name" -o tsv
}

AZ=""
hay_az() {
	if [ -n "${AZ}" ]; then return 0; fi
	if command -v az >/dev/null 2>&1; then AZ="$(command -v az)"
	elif [ -x /opt/homebrew/bin/az ]; then AZ=/opt/homebrew/bin/az
	else return 1; fi
	"${AZ}" account show >/dev/null 2>&1 || { AZ=""; return 1; }
	return 0
}
nombre_snap() { printf '%s-%s' "$1" "${SNAP_SUFIJO}"; }

# revisa_certificados: that the CA and the certificate and the key of every id
# are there and have time left. It returns 1 when something is missing.
revisa_certificados() {
	local id falta=0
	for id in "${NODE_IDS[@]}" "${CLIENT_ID}"; do
		[ -f "${CERT_DIR}/node-${id}.pem" ] || { mal "there is no certificate for id ${id}"; falta=1; continue; }
		[ -f "${CERT_DIR}/node-${id}-key.pem" ] || { mal "there is no private key for id ${id}"; falta=1; continue; }
		if ! openssl x509 -in "${CERT_DIR}/node-${id}.pem" -noout -checkend "${CERT_MARGEN_SEG}" >/dev/null 2>&1; then
			mal "the certificate for id ${id} is expired or has fewer than $((CERT_MARGEN_SEG/3600)) hours left"; falta=1
		fi
	done
	if [ ! -f "${CERT_DIR}/ca.pem" ]; then
		mal "there is no CA"; falta=1
	elif ! openssl x509 -in "${CERT_DIR}/ca.pem" -noout -checkend "${CERT_MARGEN_SEG}" >/dev/null 2>&1; then
		mal "the CA is expired or has fewer than $((CERT_MARGEN_SEG/3600)) hours left"; falta=1
	fi
	[ "${falta}" -eq 0 ] || return 1
	ok "all the certificates are there and last at least $((CERT_MARGEN_SEG/3600)) hours more"
	dato "CA valid until $(openssl x509 -in "${CERT_DIR}/ca.pem" -noout -enddate | cut -d= -f2)"
}

# ---- cold: with the hosts off ----

frio() {
	echo "CHECKS BEFORE AN IRON RUN OF PHASE 2, with the machines off"
	echo "date: $(date -u '+%Y-%m-%dT%H:%M:%SZ')"
	echo "machine: $(sysctl -n hw.model 2>/dev/null || uname -m), $(uname -sr)"
	echo "tree: ${REPO_DIR}"
	echo "None of these steps starts a machine or costs anything."

	paso "The tree: nothing uncommitted, signed, and CI green"
	local sucio head firma
	sucio="$(cd "${REPO_DIR}" && git status --porcelain | wc -l | tr -d ' ')"
	head="$(cd "${REPO_DIR}" && git rev-parse HEAD)"
	firma="$(cd "${REPO_DIR}" && git log -1 --format='%G?')"
	dato "HEAD ${head}"
	if [ "${sucio}" -eq 0 ]; then
		ok "nothing uncommitted"
	else
		local plural=s; [ "${sucio}" -eq 1 ] && plural=""
		mal "the tree has ${sucio} uncommitted path${plural}, so the run would come from no commit"
		( cd "${REPO_DIR}" && git status --porcelain | sed 's/^/          /' )
		dato "commit them or take them out before the machines are started"
	fi
	[ "${firma}" = G ] && ok "the signature on HEAD verifies" || mal "git log -1 --format='%G?' returns [${firma}] and not G"
	# CI is asked through gh. Without gh, or without an answer, it is not known
	# whether it is green, and that is a failure of this step.
	if command -v gh >/dev/null 2>&1 || [ -x /opt/homebrew/bin/gh ]; then
		local GH concl
		GH="$(command -v gh || echo /opt/homebrew/bin/gh)"
		concl="$("${GH}" run list --limit 20 --json headSha,conclusion 2>/dev/null \
			| /usr/bin/python3 -c "import json,sys;d=json.load(sys.stdin);print(next((r['conclusion'] for r in d if r['headSha']=='${head}'),'no run'))" 2>/dev/null || echo 'could not be asked')"
		[ "${concl}" = success ] && ok "CI green for this HEAD" || mal "CI for this HEAD says [${concl}]"
	else
		mal "gh is not on this machine, so it is not known whether CI is green for this HEAD"
	fi

	paso "The certificates"
	dato "they last 24 hours, as engine/cluster/tlstest/tlstest.go makes them"
	if ! revisa_certificados; then
		dato "it is fixed with:  cd ${REPO_DIR} && ./gate/build.sh"
		dato "and then run this again; build.sh makes all of them again"
	fi

	paso "The eight ports of this machine that the rehearsal uses"
	local ocupados
	if ! ocupados="$(puertos_ocupados "${P2_NODE_PORTS[@]:1}" "${P2_CLIENT_PORT}" "${P2_MUT_PORTS[@]:1}" "${P2_MUT_CLIENT_PORT}")"; then
		mal "the ports could not be tried, so it is not known whether they are free"
	elif [ -n "${ocupados}" ]; then
		mal "these ports are in use: ${ocupados}"
	else
		ok "the eight are free"
	fi

	paso "Nothing from the rehearsal alive from a previous run"
	local vivos
	if ! vivos="$(replicas_vivas)"; then
		mal "ps failed, so it is not known whether a replica is still running"
	elif [ -z "${vivos}" ]; then
		ok "zero rehearsal replicas running"
	else
		mal "rehearsal replicas are still alive, pids: ${vivos}"
		dato "stop them one by one, by their pid, before going on"
	fi

	paso "No snapshot left from an older session"
	# A run makes three snapshots and removes them at the end. One that is left
	# comes from a run that did not close, and it is still being paid for.
	if ! hay_az; then
		mal "az is not there or its login has expired, so neither the snapshots nor the close can run"
		dato "it is fixed with: az login"
	else
		local sobran
		if ! sobran="$(snapshots_del_gate | tr '\n' ' ')"; then
			mal "the snapshots could not be listed, so it is not known whether one is left"
		elif [ -z "${sobran}" ]; then
			ok "no snapshot of this gate is left"
		else
			mal "snapshots of an older session are still there: ${sobran}"
			dato "remove them with: ./gate/p2-preflight.sh close"
		fi
	fi

	paso "A rehearsal over this tree"
	dato "running NAYLAMP_P2_LOCAL=1 ./gate/p2.sh all, about two minutes"
	# The output is a .txt so that `make clean` removes it. It keeps
	# the .log files.
	local log rc
	log="${OUT_DIR}/preflight-$(date -u '+%Y%m%dT%H%M%SZ').txt"
	mkdir -p "${OUT_DIR}"
	set +e
	( cd "${REPO_DIR}" && NAYLAMP_P2_LOCAL=1 ./gate/p2.sh all ) > "${log}" 2>&1
	rc=$?
	set -e
	dato "output in $(basename "${log}")"
	if [ "${rc}" -eq 0 ] && grep -q 'all rehearsal checks passed' "${log}"; then
		ok "the rehearsal passes: $(grep -c 'gate: verdict .* = pass' "${log}") verdicts in pass and $(grep -c 'gate: NOT RUN' "${log}") declared NOT RUN"
	else
		# The message names the verdicts that failed.
		local rojos
		rojos="$(grep -oE 'gate: verdict [A-Za-z0-9.]+ = (fail|none)' "${log}" | awk '{print $3}' | tr '\n' ' ' || true)"
		mal "the rehearsal fails with status ${rc}; without a pass: ${rojos:-none recorded}"
		dato "the detail is in $(basename "${log}")"
	fi

	# The rehearsal starts its nodes and stops them, so the processes are looked
	# at again.
	paso "Nothing left running by the rehearsal"
	if ! vivos="$(replicas_vivas)"; then
		mal "ps failed, so it is not known whether a replica is still running"
	elif [ -z "${vivos}" ]; then
		ok "no replica is running"
	else
		mal "replicas are still running, pids: ${vivos}"
	fi

	# The summary counts steps and failures apart, because one step can record
	# several failures.
	echo
	echo "COLD HALF SUMMARY"
	echo "    steps: ${#PASOS_NOMBRE[@]}, failed: ${PASOS_MAL}, reasons: ${FALLOS}"
	if [ "${FALLOS}" -eq 0 ]; then
		echo "    READY TO POWER ON."
		echo "    Next, by hand: az vm start for each machine, one at a time, and then"
		echo "    ./gate/p2-preflight.sh hot, which checks the hosts, takes the three snapshots"
		echo "    and starts the cluster."
	else
		echo "    Do not start the machines. What fails:"
		local k
		for k in "${!PASOS_NOMBRE[@]}"; do
			[ "${PASOS_FALLA[$k]:-0}" -eq 1 ] && echo "      - ${PASOS_NOMBRE[$k]}"
		done
	fi
	return "$(( FALLOS > 0 ? 1 : 0 ))"
}

# ---- hot: with the three hosts on ----
#
# common.sh is read before this, so the hosts are asked with the same
# connection, and with the same three answers, as in gate/p2.sh. It stops by
# itself when a variable is missing or a list does not have three addresses.

# entradas_en <n>: how many entries there are on that host in the folders of the
# data and of the logs, and among what a run leaves. find -mindepth 1 counts
# entries, and `ls -A` with several folders prints a line for each one even when
# they are empty.
entradas_en() {
	read_on "$1" "0 1" "{ find naylamp/data naylamp/logs -mindepth 1; ls -d -- ${P2_RESTOS}; } 2>/dev/null | grep -c ."
}

# The text that a daemon logs when it takes office. It is in a variable so that
# gate/p2-iron-test.sh can read it from here.
LITERAL_LIDER='role=leader'
# How long to wait for a leader, in seconds.
LIDER_MAX=40
# How far the clock of a host may be from the one of this machine, in seconds.
CLOCK_MAX=60

caliente() {
	echo "CHECKS BEFORE AN IRON RUN OF PHASE 2, with the machines on"
	echo "date: $(date -u '+%Y-%m-%dT%H:%M:%SZ')"
	echo "hosts: ${NAYLAMP_GATE_HOSTS}"
	echo "The three machines have to be on, and they cost money while they are."
	local n v rc

	paso "The three hosts answer"
	for n in "${NODE_IDS[@]}"; do
		if ask_on "$n" true; then
			ok "host ${n} (${HOSTS[$n]}) answers"
		else
			mal "host ${n} (${HOSTS[$n]}) does not answer over ssh"
		fi
	done

	# The certificates are made on this machine, and to a host whose clock is far
	# behind they are not valid yet, so the nodes start and no leader appears. The
	# times in the logs of the three are also read side by side.
	paso "The clocks of the three, against the one of this machine"
	local before after there
	for n in "${NODE_IDS[@]}"; do
		before="$(date +%s)"
		there="$(read_on "$n" "0" 'date +%s')" || there=""
		after="$(date +%s)"
		case "${there}" in
			''|*[!0-9]*) mal "host ${n}: its clock could not be read"; continue ;;
		esac
		if [ "${there}" -ge $((before - CLOCK_MAX)) ] && [ "${there}" -le $((after + CLOCK_MAX)) ]; then
			ok "host ${n}: its clock is less than ${CLOCK_MAX} s from this one"
		else
			mal "host ${n}: its clock is $((there - after)) s from this one"
		fi
	done

	paso "The sysrq bit that allows the reboot, on the three"
	dato "Ubuntu documents 176 as its default value"
	for n in "${NODE_IDS[@]}"; do
		v="$(read_on "$n" "0" 'cat /proc/sys/kernel/sysrq')" || v=""
		if sysrq_permite_reinicio "${v}"; then
			ok "host ${n}: sysrq=${v}, which allows the reboot"
		else
			mal "host ${n}: sysrq=[${v}], which does not allow the reboot, so the cut would do nothing"
		fi
	done

	# The cut runs `sudo -n`. gate/p2.sh throws away the output and the status of
	# that command, because the machine dies while it answers, so a host where
	# sudo asks for a password would only be seen after the cut.
	paso "sudo without a password, and /proc/sysrq-trigger writable, on the three"
	for n in "${NODE_IDS[@]}"; do
		if ask_on "$n" 'sudo -n test -w /proc/sysrq-trigger'; then
			ok "host ${n}: sudo -n works and /proc/sysrq-trigger is writable"
		else
			mal "host ${n}: sudo -n failed or /proc/sysrq-trigger is not writable, so the cut would do nothing"
		fi
	done

	# No shell command syncs a folder, so the canary is written with python3.
	paso "python3 on the three, which the canary needs to sync its file and its folder"
	for n in "${NODE_IDS[@]}"; do
		if ask_on "$n" 'python3 -c "import os; os.fsync(os.open(\".\", os.O_RDONLY))"'; then
			ok "host ${n}: python3 is there and can sync a folder"
		else
			mal "host ${n}: python3 is missing or cannot sync a folder, and the canary needs it"
		fi
	done

	# The three snapshots are needed, because the cut hits the three machines at
	# once and none is left to look at the others from. The machines are on when
	# they are taken, so a snapshot is like the disk after a power cut and not
	# like one after a clean shutdown.
	paso "A snapshot of the OS disk of each host, before the run"
	if ! hay_az; then
		mal "az is not there or its login has expired, so the snapshots were not taken"
	else
		local vm disco snap hechos=0 estado_snap fecha_snap salida_snap
		for vm in "${VMS[@]}"; do
			snap="$(nombre_snap "${vm}")"
			# A snapshot that exists counts only if it finished well and is from
			# today. When it cannot be read it is taken for one that does not
			# exist, and then making it fails and says so.
			estado_snap="$(az_lee snapshot show -g "${GRUPO}" -n "${snap}" --query provisioningState -o tsv)" || estado_snap=""
			fecha_snap="$(az_lee snapshot show -g "${GRUPO}" -n "${snap}" --query timeCreated -o tsv)" || fecha_snap=""
			if [ -n "${estado_snap}" ]; then
				if [ "${estado_snap}" = Succeeded ] && [ "${fecha_snap%%T*}" = "$(date -u '+%Y-%m-%d')" ]; then
					ok "${snap} already exists, ${estado_snap}, from ${fecha_snap%%T*}"
					hechos=$((hechos + 1))
				else
					mal "${snap} exists but is [${estado_snap}] and is from [${fecha_snap%%T*}]; remove it with close and take it again"
				fi
				continue
			fi
			disco="$(az_lee vm show -g "${GRUPO}" -n "${vm}" --query "storageProfile.osDisk.managedDisk.id" -o tsv)" || disco=""
			if [ -z "${disco}" ]; then
				mal "the OS disk of ${vm} could not be read"; continue
			fi
			if salida_snap="$("${AZ}" snapshot create -g "${GRUPO}" -n "${snap}" -l "${REGION}" \
				--source "${disco}" --sku Standard_LRS --incremental true \
				--query provisioningState -o tsv 2>/dev/null)" && grep -q '^Succeeded$' <<< "${salida_snap}"; then
				ok "${snap} created in ${REGION}"
				hechos=$((hechos + 1))
			else
				mal "${snap} could not be created"
			fi
		done
		[ "${hechos}" -eq 3 ] || mal "there are ${hechos} snapshots and not 3"
	fi

	# gate/p2.sh compares the binary of the hosts byte for byte with the one it
	# builds. deploy.sh copies the file that is in gate/out and builds nothing,
	# so a file from before the last commit would fail the run with the machines
	# on. It is built again here, and with it the certificates, if they have
	# little time left.
	paso "The binary of this commit and the certificates, built here"
	mkdir -p "${OUT_DIR}"
	if "${GATE_DIR}/build.sh" >"${OUT_DIR}/preflight-build.txt" 2>&1; then
		ok "build.sh built them"
	else
		mal "build.sh failed; its output is in gate/out/preflight-build.txt"
	fi
	revisa_certificados || dato "build.sh makes all of them again when one has little time left"

	# A node of an earlier session that is still running would keep its port and
	# the binary that is about to be copied over, and would lose its folders
	# while it writes in them.
	paso "No node of an earlier session running on the three"
	local archivo quedan
	for n in "${NODE_IDS[@]}"; do
		quedan=0
		for archivo in naylamp/naylampd.pid naylamp/naylampd-mutante.pid; do
			para_en "$n" "${archivo}"
			rc=0; vivo_en "$n" "${archivo}" || rc=$?
			[ "${rc}" -eq 1 ] || quedan=1
		done
		if [ "${quedan}" -eq 0 ]; then
			ok "host ${n}: none is running"
		else
			mal "host ${n}: one is still running, or the host could not be asked"
		fi
	done

	paso "The binary and the certificates, copied to the three"
	if "${GATE_DIR}/deploy.sh" >/dev/null 2>&1; then
		ok "deploy.sh left the binary and the certificates on the three hosts"
	else
		mal "deploy.sh failed"
	fi

	# An entry of an earlier run would read as an id nobody wrote, and data of the
	# mutant left behind would make it look as if it had lost nothing.
	paso "Nothing of an earlier session left on the three"
	local antes despues
	for n in "${NODE_IDS[@]}"; do
		antes="$(entradas_en "$n")" || { mal "host ${n}: it did not answer when asked about its folders"; continue; }
		if [ "${antes}" -ne 0 ]; then
			dato "host ${n}: there were ${antes} entries of an older session; removing them"
		fi
		ask_on "$n" "rm -rf -- naylamp/data naylamp/logs ${P2_RESTOS} && mkdir -p naylamp/data naylamp/logs" || true
		despues="$(entradas_en "$n")" || { mal "host ${n}: it did not answer when asked again about its folders"; continue; }
		if [ "${despues}" -eq 0 ]; then
			ok "host ${n}: its folders are empty"
		else
			mal "host ${n}: ${despues} entries are still in its folders, and P2.recover.faithful would take an old one for a write that nobody made"
		fi
	done

	# And a leader. The daemons can start and never elect one, for example with
	# expired certificates.
	paso "The cluster running on the three, with a leader"
	if NAYLAMP_GATE_NODE_FLAGS="${P2_NODE_FLAGS}" "${GATE_DIR}/cluster.sh" start >/dev/null 2>&1; then
		ok "cluster.sh start did not fail"
	else
		mal "cluster.sh start failed"
	fi
	local vivos=0
	for n in "${NODE_IDS[@]}"; do
		if vivo_en "$n" naylamp/naylampd.pid; then vivos=$((vivos + 1)); fi
	done
	if [ "${vivos}" -eq 3 ]; then
		ok "the three daemons are running"
	else
		mal "${vivos} daemons are running and not 3"
	fi
	# The three hosts are asked, up to a limit, because only the node that wins
	# writes that line. The logs were just emptied, so it is of this start.
	local fin=$(( SECONDS + LIDER_MAX )) quien=""
	while [ -z "${quien}" ] && [ "${SECONDS}" -lt "${fin}" ]; do
		for n in "${NODE_IDS[@]}"; do
			if ask_on "$n" "grep -q '${LITERAL_LIDER}' naylamp/logs/node.log"; then quien="${n}"; break; fi
		done
		[ -n "${quien}" ] || sleep 0.5
	done
	if [ -n "${quien}" ]; then
		ok "there is a leader, and host ${quien} wrote it with ${LITERAL_LIDER}"
	else
		mal "none of the three has written that it leads in ${LIDER_MAX} s, which happens when a certificate has expired or belongs to another node"
	fi

	echo
	echo "HOT HALF SUMMARY"
	echo "    steps: ${#PASOS_NOMBRE[@]}, failed: ${PASOS_MAL}, reasons: ${FALLOS}"
	if [ "${FALLOS}" -eq 0 ]; then
		echo "    The hosts are ready for ./gate/p2.sh all."
		echo "    Not checked here: the size and the region of the machines, and that the"
		echo "    addresses are the ones of these machines. When the run ends, close the session"
		echo "    with ./gate/p2-preflight.sh close, or the machines go on costing money."
	else
		echo "    Correct what fails and run this again, or turn the machines off with"
		echo "    ./gate/p2-preflight.sh close. What fails:"
		local k
		for k in "${!PASOS_NOMBRE[@]}"; do
			[ "${PASOS_FALLA[$k]:-0}" -eq 1 ] && echo "      - ${PASOS_NOMBRE[$k]}"
		done
	fi
	return "$(( FALLOS > 0 ? 1 : 0 ))"
}

# ---- close: at the end ----

cierre() {
	echo "CLOSE OF AN IRON RUN OF PHASE 2"
	echo "date: $(date -u '+%Y-%m-%dT%H:%M:%SZ')"
	echo "It turns the three machines off, removes the three snapshots and checks that none is left."

	# Inside a step, so that the summary counts it.
	paso "az, which the next steps need"
	if ! hay_az; then
		mal "az is not there or its login has expired: nothing was turned off and nothing was removed, and the machines still cost money"
		dato "it is fixed with: az login, and then run this again"
		echo
		echo "CLOSE SUMMARY"
		echo "    steps: ${#PASOS_NOMBRE[@]}, failed: ${PASOS_MAL}, reasons: ${FALLOS}"
		echo "    THE SESSION IS STILL OPEN. What fails:"
		echo "      - ${PASOS_NOMBRE[0]}"
		return 1
	fi
	ok "az answers"

	paso "Turning the three off with deallocate, which is what stops the cost"
	local v estado
	for v in "${VMS[@]}"; do
		if "${AZ}" vm deallocate -g "${GRUPO}" -n "${v}" >/dev/null 2>&1; then
			ok "${v} deallocated"
		else
			mal "${v} could not be deallocated; a machine that is only stopped still costs money"
		fi
	done

	# It is read, and not assumed.
	paso "The three are deallocated"
	for v in "${VMS[@]}"; do
		estado="$(az_lee vm show -d -g "${GRUPO}" -n "${v}" --query powerState -o tsv)" || estado="no answer"
		[ "${estado}" = "VM deallocated" ] && ok "${v}: ${estado}" \
			|| mal "${v} says [${estado}] and not [VM deallocated]"
	done

	# The snapshots to remove are the ones that the count finds, and not a
	# list of names.
	paso "Removing the snapshots of this gate"
	local snap listado
	if ! listado="$(snapshots_del_gate)"; then
		mal "the snapshots could not be listed, so none was removed"
	elif [ -z "${listado}" ]; then
		ok "there was none"
	else
		while IFS= read -r snap; do
			[ -n "${snap}" ] || continue
			# The name comes from az, so its form is checked before
			# anything is removed.
			case "${snap}" in
				*"${SNAP_FAMILIA}"*) ;;
				*) mal "[${snap}] is not a name that this script gives"; continue ;;
			esac
			if "${AZ}" snapshot delete -g "${GRUPO}" -n "${snap}" >/dev/null 2>&1; then
				ok "${snap} removed"
			else
				mal "${snap} could not be removed, and it still costs money"
			fi
		done <<< "${listado}"
	fi

	paso "No snapshot is left"
	local quedan
	if ! quedan="$(snapshots_del_gate | tr '\n' ' ')"; then
		mal "the snapshots could not be listed, so it is not known whether one is left, and it would still cost money"
	elif [ -z "${quedan}" ]; then
		ok "no snapshot of this gate in ${GRUPO}"
	else
		mal "still there: ${quedan}"
	fi

	echo
	echo "CLOSE SUMMARY"
	echo "    steps: ${#PASOS_NOMBRE[@]}, failed: ${PASOS_MAL}, reasons: ${FALLOS}"
	if [ "${FALLOS}" -eq 0 ]; then
		echo "    THE SESSION IS CLOSED: the three machines are deallocated and no snapshot is left."
	else
		echo "    THE SESSION IS NOT CLOSED, and what is left still costs money. What fails:"
		local k
		for k in "${!PASOS_NOMBRE[@]}"; do
			[ "${PASOS_FALLA[$k]:-0}" -eq 1 ] && echo "      - ${PASOS_NOMBRE[$k]}"
		done
	fi
	return "$(( FALLOS > 0 ? 1 : 0 ))"
}

case "${1:-}" in
	cold)   frio ;;
	hot)
		# shellcheck source=common.sh
		source "${GATE_DIR}/common.sh"
		caliente ;;
	close|cierre) cierre ;;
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
