#!/usr/bin/env bash
# p2-preflight.sh: what has to be checked before and after a run of gate/p2.sh
# on the hosts, so that a run does not stop on something that could have been
# seen before renting them.
#
#   cold    with the hosts off. The tree is clean and signed, CI is green, the
#           TLS material has time left, the ports are free, nothing of an
#           earlier run is alive, no snapshot is left, and the rehearsal of
#           p2.sh passes
#   hot     with the three hosts on. They answer, they allow the restart by
#           sysrq, their disks have a snapshot from today, the binary is
#           deployed, the data is empty, and the cluster has a leader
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
REPO_DIR="$(cd "${GATE_DIR}/.." && pwd)"
OUT_DIR="${GATE_DIR}/out"
CERT_DIR="${OUT_DIR}/certs"

NODE_IDS=(1 2 3)
CLIENT_ID=90
# The eight loopback ports of the rehearsal, four for the real nodes and four
# for the mutant. They are the ones gate/p2.sh uses.
PUERTOS=(19401 19402 19403 19490 19411 19412 19413 19500)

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

# az_lee runs an az command that only reads. It never ends the script: with set
# -e, a session that expired half way would stop `close` after turning the
# machines off and before removing the snapshots, without a word. What it
# printed is what is judged.
az_lee() { "${AZ}" "$@" 2>/dev/null || true; }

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
	# CI is looked at when gh is there and the network answers. If not, the step
	# says that it was not checked, which is not a pass.
	if command -v gh >/dev/null 2>&1 || [ -x /opt/homebrew/bin/gh ]; then
		local GH concl
		GH="$(command -v gh || echo /opt/homebrew/bin/gh)"
		concl="$("${GH}" run list --limit 20 --json headSha,conclusion 2>/dev/null \
			| /usr/bin/python3 -c "import json,sys;d=json.load(sys.stdin);print(next((r['conclusion'] for r in d if r['headSha']=='${head}'),'no run'))" 2>/dev/null || echo 'could not be asked')"
		[ "${concl}" = success ] && ok "CI green for this HEAD" || mal "CI for this HEAD says [${concl}]"
	else
		dato "gh is not on this machine, so CI was not checked"
	fi

	paso "The certificates"
	dato "they last 24 hours, as engine/cluster/tlstest/tlstest.go makes them"
	local id falta=0
	for id in "${NODE_IDS[@]}" "${CLIENT_ID}"; do
		[ -f "${CERT_DIR}/node-${id}.pem" ] || { mal "there is no certificate for id ${id}"; falta=1; continue; }
		[ -f "${CERT_DIR}/node-${id}-key.pem" ] || { mal "there is no private key for id ${id}"; falta=1; continue; }
		if ! openssl x509 -in "${CERT_DIR}/node-${id}.pem" -noout -checkend "${CERT_MARGEN_SEG}" >/dev/null 2>&1; then
			mal "the certificate for id ${id} is expired or has fewer than $((CERT_MARGEN_SEG/3600)) hours left"; falta=1
		fi
	done
	if [ -f "${CERT_DIR}/ca.pem" ]; then
		dato "CA valid until $(openssl x509 -in "${CERT_DIR}/ca.pem" -noout -enddate | cut -d= -f2)"
		openssl x509 -in "${CERT_DIR}/ca.pem" -noout -checkend "${CERT_MARGEN_SEG}" >/dev/null 2>&1 \
			|| { mal "the CA is expired or has fewer than $((CERT_MARGEN_SEG/3600)) hours left"; falta=1; }
	else
		mal "there is no CA"; falta=1
	fi
	if [ "${falta}" -eq 1 ]; then
		dato "it is fixed with:  cd ${REPO_DIR} && ./gate/build.sh"
		dato "and then run this again; build.sh makes all of them again"
	else
		ok "all the certificates are there and last at least $((CERT_MARGEN_SEG/3600)) hours more"
	fi

	paso "The eight ports of this machine that the rehearsal uses"
	# lsof exits 1 when a port is free, and 127 when it is not installed, so
	# whether it is there is asked first.
	if ! command -v lsof >/dev/null 2>&1; then
		mal "lsof is not on this machine, so the ports were not checked"
	else
		local p ocupados=0 quien
		for p in "${PUERTOS[@]}"; do
			quien="$(lsof -nP -iTCP:"${p}" -sTCP:LISTEN -Fcp 2>/dev/null | tr '\n' ' ' || true)"
			if [ -n "${quien}" ]; then
				mal "port ${p} is already listening: ${quien}"; ocupados=1
			fi
		done
		[ "${ocupados}" -eq 0 ] && ok "the eight are free"
	fi

	paso "Nothing from the rehearsal alive from a previous run"
	# The list of processes goes to a file and is filtered afterwards, so that
	# the filter does not find itself. It looks for the path of the binary, so a
	# daemon started by its bare name would not be seen. The pids are read
	# before the file is removed.
	local instantanea vivos quienes
	instantanea="$(mktemp -t naylamp-p2-pre)"
	ps -Ao pid,args > "${instantanea}"
	vivos="$(grep -cE '^ *[0-9]+ [^ ]*/(p2-naylampd|naylampd-mutante) node -id ' "${instantanea}" || true)"
	quienes="$(grep -E '^ *[0-9]+ [^ ]*/(p2-naylampd|naylampd-mutante) node -id ' "${instantanea}" | awk '{print $1}' | tr '\n' ' ' || true)"
	rm -f -- "${instantanea}"
	if [ "${vivos}" -eq 0 ]; then
		ok "zero rehearsal replicas running"
	else
		mal "${vivos} rehearsal replicas are still alive, pids: ${quienes}"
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
		sobran="$(az_lee snapshot list -g "${GRUPO}" --query "[?contains(name,'${SNAP_FAMILIA}')].name" -o tsv | tr '\n' ' ')"
		if [ -z "${sobran}" ]; then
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

	# The rehearsal starts eight replicas and stops them, so the processes are
	# looked at again.
	paso "Nothing left running by the rehearsal"
	local ins2 v2 q2
	ins2="$(mktemp -t naylamp-p2-pre)"
	ps -Ao pid,args > "${ins2}"
	v2="$(grep -cE '^ *[0-9]+ [^ ]*/(p2-naylampd|naylampd-mutante) node -id ' "${ins2}" || true)"
	q2="$(grep -E '^ *[0-9]+ [^ ]*/(p2-naylampd|naylampd-mutante) node -id ' "${ins2}" | awk '{print $1}' | tr '\n' ' ' || true)"
	rm -f -- "${ins2}"
	[ "${v2}" -eq 0 ] && ok "no replica is running" || mal "${v2} replicas are still running, pids: ${q2}"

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

caliente() {
	echo "CHECKS BEFORE AN IRON RUN OF PHASE 2, with the machines on"
	echo "date: $(date -u '+%Y-%m-%dT%H:%M:%SZ')"
	echo "The three machines have to be on, and they cost money while they are."
	: "${NAYLAMP_GATE_HOSTS:?the hot half needs NAYLAMP_GATE_HOSTS}"
	: "${NAYLAMP_GATE_KEY:?the hot half needs NAYLAMP_GATE_KEY}"
	: "${NAYLAMP_GATE_USER:=ubuntu}"

	local hosts h i=0
	IFS=',' read -r -a hosts <<< "${NAYLAMP_GATE_HOSTS}"

	# The number of hosts is counted. With one address in the variable the rest
	# of this half would pass.
	paso "NAYLAMP_GATE_HOSTS has three hosts"
	if [ "${#hosts[@]}" -eq 3 ]; then
		ok "three hosts: ${hosts[*]}"
	else
		mal "NAYLAMP_GATE_HOSTS has ${#hosts[@]} hosts and not 3"
	fi

	paso "The three hosts answer"
	for h in "${hosts[@]}"; do
		i=$((i + 1))
		# ConnectTimeout limits only the connection. The other two options end a
		# session that accepts it and then hangs.
		if ssh -i "${NAYLAMP_GATE_KEY}" -o BatchMode=yes -o ConnectTimeout=10 \
			-o ServerAliveInterval=5 -o ServerAliveCountMax=3 \
			-o StrictHostKeyChecking=accept-new "${NAYLAMP_GATE_USER}@${h}" true 2>/dev/null; then
			ok "host ${i} (${h}) answers"
		else
			mal "host ${i} (${h}) does not answer over ssh"
		fi
	done

	paso "The sysrq bit that allows the reboot, on the three"
	dato "Ubuntu documents 176 as its default value"
	# The value is not a plain mask: 0 allows nothing, 1 allows
	# everything, and above 1 it is a mask whose bit 128 is the restart.
	# So 1 is looked at first.
	i=0
	for h in "${hosts[@]}"; do
		i=$((i + 1))
		local v
		v="$(ssh -i "${NAYLAMP_GATE_KEY}" -o BatchMode=yes -o ConnectTimeout=10 \
			-o ServerAliveInterval=5 -o ServerAliveCountMax=3 \
			-o StrictHostKeyChecking=accept-new "${NAYLAMP_GATE_USER}@${h}" \
			'cat /proc/sys/kernel/sysrq 2>/dev/null' 2>/dev/null || true)"
		case "${v}" in
			''|*[!0-9]*)
				mal "host ${i}: /proc/sys/kernel/sysrq could not be read or did not return a number, it gave [${v}]" ;;
			0)
				mal "host ${i}: sysrq=0, so it is disabled and the cut would do nothing" ;;
			1)
				ok "host ${i}: sysrq=1, which allows every function" ;;
			*)
				if [ $(( v & 128 )) -ne 0 ]; then
					ok "host ${i}: sysrq=${v}, which allows the reboot"
				else
					mal "host ${i}: sysrq=${v}, which does not allow the reboot, so the cut would do nothing"
				fi ;;
		esac
	done

	# The three snapshots are needed, because the cut hits the three machines at
	# once and none is left to look at the others from. The machines are on when
	# they are taken, so a snapshot is like the disk after a power cut and not
	# like one after a clean shutdown.
	paso "A snapshot of the OS disk of each host, before the run"
	if ! hay_az; then
		mal "az is not there or its login has expired, so the snapshots were not taken"
	else
		local v disco snap hechos=0
		for v in "${VMS[@]}"; do
			snap="$(nombre_snap "${v}")"
			# A snapshot that exists counts only if it finished well and
			# is from today.
			local estado_snap fecha_snap salida_snap
			estado_snap="$(az_lee snapshot show -g "${GRUPO}" -n "${snap}" --query provisioningState -o tsv)"
			fecha_snap="$(az_lee snapshot show -g "${GRUPO}" -n "${snap}" --query timeCreated -o tsv)"
			if [ -n "${estado_snap}" ]; then
				if [ "${estado_snap}" = Succeeded ] && [ "${fecha_snap%%T*}" = "$(date -u '+%Y-%m-%d')" ]; then
					ok "${snap} already exists, ${estado_snap}, from ${fecha_snap%%T*}"
					hechos=$((hechos + 1))
				else
					mal "${snap} exists but is [${estado_snap}] and is from [${fecha_snap%%T*}]; remove it with close and take it again"
				fi
				continue
			fi
			disco="$(az_lee vm show -g "${GRUPO}" -n "${v}" --query "storageProfile.osDisk.managedDisk.id" -o tsv)"
			if [ -z "${disco}" ]; then
				mal "the OS disk of ${v} could not be read"; continue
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

	# Time has passed since the certificates were made, so they are
	# looked at again.
	paso "The certificates again, now that the machines are on"
	local id2 caduca=0
	for id2 in "${NODE_IDS[@]}" "${CLIENT_ID}"; do
		openssl x509 -in "${CERT_DIR}/node-${id2}.pem" -noout -checkend "${CERT_MARGEN_SEG}" >/dev/null 2>&1 \
			|| { mal "the certificate for id ${id2} expires within $((CERT_MARGEN_SEG/3600)) hours or has already expired"; caduca=1; }
	done
	openssl x509 -in "${CERT_DIR}/ca.pem" -noout -checkend "${CERT_MARGEN_SEG}" >/dev/null 2>&1 \
		|| { mal "the CA expires within $((CERT_MARGEN_SEG/3600)) hours or has already expired"; caduca=1; }
	if [ "${caduca}" -eq 0 ]; then
		ok "the certificates are still valid: CA until $(openssl x509 -in "${CERT_DIR}/ca.pem" -noout -enddate | cut -d= -f2)"
		dato "that has to be later than the end of the run"
	fi

	# ---- what a run needs on the hosts ----
	#
	# gate/p2.sh compares the binary of the hosts byte for byte with the one it
	# builds, and the certificates last a day, so both are deployed again here.
	#
	# python3 is needed because the canary has to sync a file and its folder,
	# and no shell command syncs a folder.
	paso "python3 on the three, which the canary needs to sync its file and its folder"
	i=0
	for h in "${hosts[@]}"; do
		i=$((i + 1))
		if ssh -i "${NAYLAMP_GATE_KEY}" -o BatchMode=yes -o ConnectTimeout=10 \
			-o ServerAliveInterval=5 -o ServerAliveCountMax=3 \
			-o StrictHostKeyChecking=accept-new "${NAYLAMP_GATE_USER}@${h}" \
			'python3 -c "import os; os.fsync(os.open(\".\", os.O_RDONLY))"' >/dev/null 2>&1; then
			ok "host ${i}: python3 is there and can sync a folder"
		else
			mal "host ${i}: python3 is missing or cannot sync a folder, and the canary needs it"
		fi
	done

	# The cut runs `sudo -n`. gate/p2.sh throws away the output and the
	# status of that command, because the machine dies while it answers, so a
	# host where sudo asks for a password would only be seen after the cut.
	# It is tried here.
	paso "sudo without a password, and /proc/sysrq-trigger writable, on the three"
	i=0
	for h in "${hosts[@]}"; do
		i=$((i + 1))
		if ssh -i "${NAYLAMP_GATE_KEY}" -o BatchMode=yes -o ConnectTimeout=10 \
			-o ServerAliveInterval=5 -o ServerAliveCountMax=3 \
			-o StrictHostKeyChecking=accept-new "${NAYLAMP_GATE_USER}@${h}" \
			'sudo -n test -w /proc/sysrq-trigger' >/dev/null 2>&1; then
			ok "host ${i}: sudo -n works and /proc/sysrq-trigger is writable"
		else
			mal "host ${i}: sudo -n failed or /proc/sysrq-trigger is not writable, so the cut would do nothing"
		fi
	done

	paso "The binary and the certificates, copied to the three"
	if "${GATE_DIR}/deploy.sh" >/dev/null 2>&1; then
		ok "deploy.sh left the binary and the certificates on the three hosts"
	else
		mal "deploy.sh failed"
	fi

	# The folders have to be empty. An entry of an earlier run would read as an
	# id nobody wrote, and a data-mutante left behind would make it look as if
	# the mutant had lost nothing. They are counted, cleaned and counted again.
	#
	# find -mindepth 1 counts entries. `ls -A` with several folders prints a
	# line for each one even when they are empty.
	#
	# The binary, the pid file and the canary of the mutant go too.
	paso "naylamp/data, naylamp/logs and naylamp/data-mutante empty on the three"
	i=0
	for h in "${hosts[@]}"; do
		i=$((i + 1))
		local antes despues
		antes="$(ssh -i "${NAYLAMP_GATE_KEY}" -o BatchMode=yes -o ConnectTimeout=10 \
			-o ServerAliveInterval=5 -o ServerAliveCountMax=3 \
			-o StrictHostKeyChecking=accept-new "${NAYLAMP_GATE_USER}@${h}" \
			'find naylamp/data naylamp/logs naylamp/data-mutante -mindepth 1 2>/dev/null | grep -c . ; echo __FIN__' 2>/dev/null || true)"
		case "${antes}" in
			*__FIN__*) antes="${antes%%__FIN__*}" ;;
			*) mal "host ${i}: it did not answer when asked about its folders"; continue ;;
		esac
		antes="$(printf '%s' "${antes}" | tr -d '[:space:]')"
		[ -n "${antes}" ] || antes=0
		if [ "${antes}" -eq 0 ]; then
			ok "host ${i}: its folders were already empty"
			continue
		fi
		dato "host ${i}: there were ${antes} entries of an older session in its folders; removing them"
		ssh -i "${NAYLAMP_GATE_KEY}" -o BatchMode=yes -o ConnectTimeout=10 \
			-o ServerAliveInterval=5 -o ServerAliveCountMax=3 \
			-o StrictHostKeyChecking=accept-new "${NAYLAMP_GATE_USER}@${h}" \
			'cd naylamp && rm -rf data logs data-mutante && rm -f bin/naylampd-mutante naylampd-mutante.pid testigo-corte.bin && mkdir -p data logs' >/dev/null 2>&1 || true
		despues="$(ssh -i "${NAYLAMP_GATE_KEY}" -o BatchMode=yes -o ConnectTimeout=10 \
			-o ServerAliveInterval=5 -o ServerAliveCountMax=3 \
			-o StrictHostKeyChecking=accept-new "${NAYLAMP_GATE_USER}@${h}" \
			'find naylamp/data naylamp/logs naylamp/data-mutante -mindepth 1 2>/dev/null | grep -c . ; echo __FIN__' 2>/dev/null || true)"
		case "${despues}" in
			*__FIN__*) despues="${despues%%__FIN__*}" ;;
			*) mal "host ${i}: it did not answer when asked again about its folders"; continue ;;
		esac
		despues="$(printf '%s' "${despues}" | tr -d '[:space:]')"
		[ -n "${despues}" ] || despues=0
		if [ "${despues}" -eq 0 ]; then
			ok "host ${i}: its folders are empty now"
		else
			mal "host ${i}: ${despues} entries are still in its folders, and P2.recover.faithful would take an old one for a write that nobody made"
		fi
	done

	# And a leader. The daemons can start and never elect one, for example with
	# expired certificates.
	paso "The cluster running on the three, with a leader"
	if "${GATE_DIR}/cluster.sh" start >/dev/null 2>&1; then
		ok "cluster.sh start did not fail"
	else
		mal "cluster.sh start failed"
	fi
	local vivos=0 lider=""
	i=0
	for h in "${hosts[@]}"; do
		i=$((i + 1))
		if ssh -i "${NAYLAMP_GATE_KEY}" -o BatchMode=yes -o ConnectTimeout=10 \
			-o ServerAliveInterval=5 -o ServerAliveCountMax=3 \
			-o StrictHostKeyChecking=accept-new "${NAYLAMP_GATE_USER}@${h}" \
			'pid=$(cat naylamp/naylampd.pid 2>/dev/null); [ -n "${pid}" ] && kill -0 "${pid}"' 2>/dev/null; then
			vivos=$((vivos + 1))
		fi
	done
	if [ "${vivos}" -eq 3 ]; then
		ok "the three daemons are running"
	else
		mal "${vivos} daemons are running and not 3"
	fi
	# The three hosts are asked, up to a limit, because only the node that wins
	# writes that line. The text is the one the daemon logs. It is in a
	# variable so that gate/p2-iron-test.sh can read it from here and look for
	# it in engine/.
	local LITERAL_LIDER='role=leader'
	local espera=0 quien=""
	while [ "${espera}" -lt 40 ]; do
		i=0
		for h in "${hosts[@]}"; do
			i=$((i + 1))
			lider="$(ssh -i "${NAYLAMP_GATE_KEY}" -o BatchMode=yes -o ConnectTimeout=10 \
				-o ServerAliveInterval=5 -o ServerAliveCountMax=3 \
				-o StrictHostKeyChecking=accept-new "${NAYLAMP_GATE_USER}@${h}" \
				"grep -h -o '${LITERAL_LIDER}' naylamp/logs/node.log 2>/dev/null | head -1; echo __FIN__" 2>/dev/null || true)"
			case "${lider}" in
				*"${LITERAL_LIDER}"*) quien="${i}"; break ;;
			esac
		done
		[ -n "${quien}" ] && break
		sleep 0.5
		espera=$((espera + 1))
	done
	if [ -n "${quien}" ]; then
		ok "there is a leader, and host ${quien} wrote it with ${LITERAL_LIDER}"
	else
		mal "none of the three has written that it leads in 20 s, which happens when a certificate has expired or belongs to another node"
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
		estado="$(az_lee vm show -d -g "${GRUPO}" -n "${v}" --query powerState -o tsv)"
		[ "${estado}" = "VM deallocated" ] && ok "${v}: ${estado}" \
			|| mal "${v} says [${estado}] and not [VM deallocated]"
	done

	# The snapshots to remove are the ones that the count finds, and not a
	# list of names.
	paso "Removing the snapshots of this gate"
	local snap listado
	listado="$(az_lee snapshot list -g "${GRUPO}" --query "[?contains(name,'${SNAP_FAMILIA}')].name" -o tsv)"
	if [ -z "${listado}" ]; then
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
	quedan="$(az_lee snapshot list -g "${GRUPO}" --query "[?contains(name,'${SNAP_FAMILIA}')].name" -o tsv | tr '\n' ' ')"
	[ -z "${quedan}" ] && ok "no snapshot of this gate in ${GRUPO}" \
		|| mal "still there: ${quedan}"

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
	hot)    caliente ;;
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
          the binary and the certificates are copied, the folders of the data
          are emptied, and the cluster starts and elects a leader
  close   at the end: turns the three machines off, checks that they are
          deallocated, removes the snapshots and checks that none is left

The machines are started by hand, with az vm start, one at a time, and only
after cold exits 0.
USAGE
		exit 2
		;;
esac
