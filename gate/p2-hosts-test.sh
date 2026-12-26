#!/usr/bin/env bash
# p2-hosts-test.sh: runs the part of gate/p2.sh that needs three hosts, whole, on
# this machine.
#
# Each host is a folder. A stand-in for ssh runs the remote commands in it, with
# real nodes that listen on loopback, and plays what a machine does when its
# power goes: the processes end, what was not synced is gone, the connection
# stays open with nobody behind it, and some time later the host is back with
# another boot id. So every line of the script runs, and in its order. Only the
# machine is made up. gate/hosts-common.sh has the stand-ins and what each one
# can be told to do.
#
# It says nothing of the engine. The stand-in decides what a cut takes, which is
# the tail of the canary and the log of the mutant. A real cut is what a run on
# the hosts is for.
#
# The first row is a session as it has to be, from p2-preflight.sh hot to close.
# Each of the others has one mistake, in a script or in a host, and asks for the
# verdict that has to see it.
#
# It works on a copy of the tracked files in a temporary folder, which it
# removes.
#
# Usage: ./gate/p2-hosts-test.sh [row]...    every row, or the ones named
# Exit:  0 when every row gives what it has to
set -uo pipefail

# The first line names the bench, which tells a saved run from a text that
# quotes its rows.
BANCO=p2-hosts-test
echo "BENCH: ${BANCO}"

. "$(dirname "$0")/environment.sh"
. "$(dirname "$0")/hosts-common.sh"

# ---- what only this test needs ----

# az, with the snapshots in a folder. With estado/az-no-lista it cannot list
# them, as when the login has expired.
cat > "${TALLER}/bin/az" <<'AZ'
#!/bin/sh
d="$(cd "$(dirname "$0")/.." && pwd)"
orden="$1 $2"; nombre=""; consulta=""
while [ $# -gt 0 ]; do
	case "$1" in -n) nombre="$2"; shift ;; --query) consulta="$2"; shift ;; esac
	shift
done
case "${orden}" in
	'account show') ;;
	'snapshot list') [ ! -e "${d}/estado/az-no-lista" ] || exit 1; ls "${d}/azure" ;;
	'snapshot show') [ -e "${d}/azure/${nombre}" ] || exit 3
		case "${consulta}" in timeCreated) date -u '+%Y-%m-%dT%H:%M:%S' ;; *) echo Succeeded ;; esac ;;
	'snapshot create') : > "${d}/azure/${nombre}"; echo Succeeded ;;
	'snapshot delete') rm -f -- "${d}/azure/${nombre}" ;;
	'vm deallocate') : > "${d}/estado/${nombre}.apagada" ;;
	'vm show') case "${consulta}" in
		powerState) if [ -e "${d}/estado/${nombre}.apagada" ]; then echo 'VM deallocated'; else echo 'VM running'; fi ;;
		*) echo "disk of ${nombre}" ;; esac ;;
	*) exit 9 ;;
esac
AZ
chmod +x "${TALLER}/bin/az"

# The ports that the nodes and the clients of the two fleets get here.
. "${RAIZ}/gate/p2-common.sh"
ocupados="$(puertos_ocupados 21401 22401 23401 21490 21411 22411 23411 21500)" || exit 2
if [ -n "${ocupados}" ]; then
	echo "${BANCO}: these ports are in use: ${ocupados}" >&2; exit 2
fi

# Everything is built once here, so that the limits of time of the rows do not
# pay for a first compile.
mkdir -p "${TALLER}/nativo"
( cd "${ARBOL}" && ./gate/build.sh && go build -o "${TALLER}/nativo/naylampd" ./engine/cmd/naylampd ) > "${TALLER}/log-build" 2>&1 || {
	cat "${TALLER}/log-build" >&2
	echo "${BANCO}: the tree did not build" >&2; exit 2; }
cp "${TALLER}/nativo/naylampd" "${TALLER}/nativo/naylampd-mutante"

# ---- what the rows use ----

# hosts_de_p2: new hosts, and no snapshot.
hosts_de_p2() {
	hosts_nuevos
	rm -rf -- "${TALLER}/azure"; mkdir -p "${TALLER}/azure"
}

# caliente <log>: the hot half of the preflight, which leaves the nodes running.
caliente() { con_limite 180 "$1" ./gate/p2-preflight.sh hot; }

# manifiesto: the path of the manifest of the run.
manifiesto() { ls -d "${ARBOL}"/gate/out/p2-[0-9]*/manifest.txt | tail -1; }

# fases <seconds> <log> <phase>...: those phases of p2.sh and not the others, so
# that a row does not run the whole gate for one verdict. A word with an = is a
# variable that is set, and one with a / is a file of estado/ that is made, both
# in the place where they come.
fases() {
	local tope="$1" log="$2"
	shift 2
	con_limite "${tope}" "${log}" env NAYLAMP_P2_SOURCE_ONLY=1 P2_HOSTS_ESTADO="${TALLER}/estado" bash -c '
		set -euo pipefail
		source gate/p2.sh
		mkdir -p "${OUT_LOCAL}" "${FLEET}"
		trap al_salir EXIT
		RUN_STARTED=1; SUBCOMANDO=test; BAJADA_MAX=5
		for f in "$@"; do
			case "${f}" in
				*=*) eval "${f}" ;;
				/*) : > "${P2_HOSTS_ESTADO}${f}" ;;
				*) "${f}" ;;
			esac
		done
		COMPLETED=1
		EXPECTED="P2.pre.fleet P2.workload.acked P2.cut.fired P2.cut.bytes P2.cut.envuelo P2.recover.acked P2.recover.faithful P2.red.daemon P2.red.barrier P2.red.fires P2.hygiene"
		emit_final_verdict
	' fases "$@"
}

# ---- the rows ----

L="${TALLER}/log"

fila_session() {
	hosts_de_p2
	caliente "${L}-hot"; local r1=$?
	con_limite 600 "${L}-all" ./gate/p2.sh all; local r2=$? sello repetidos restos=0 n
	sello="$(ls -d "${ARBOL}"/gate/out/p2-[0-9]*/SEALED 2>/dev/null | tail -1)"
	[ ! -e "${sello%/SEALED}/RUNNING" ] || restos=1
	repetidos="$(sed -n 's/^verdicts: *//p' "${sello}" | tr ' ' '\n' | sed 's/=.*//' | grep . | sort | uniq -d | tr '\n' ' ')"
	for n in 1 2 3; do
		( cd "${TALLER}/casa/${n}/naylamp" && ls -d data-mutante bin/naylampd-mutante naylampd-mutante.pid logs/mutante.log testigo-corte.bin 2>/dev/null ) | grep -q . && restos=$((restos + 1))
	done
	fila session "0|0|yes||0" "${r1}|${r2}|$(dice "${L}-all" 'gate: all IRON checks passed')|${repetidos}|${restos}" \
		"after p2-preflight.sh hot, p2.sh all passes every check, its seal has each verdict once, and it leaves nothing on the hosts and no mark of a live run" "${L}-all"
	con_limite 60 "${L}-close" ./gate/p2-preflight.sh close; r1=$?
	fila close "0|yes" "${r1}|$(dice "${L}-close" 'THE SESSION IS CLOSED')" "and p2-preflight.sh close turns the machines off and leaves no snapshot" "${L}-close"
}

fila_again() {
	hosts_de_p2
	caliente "${L}-hot"
	local antes despues r1
	antes="$(cat "${TALLER}"/casa/[123]/naylamp/naylampd.pid | tr '\n' ' ')"
	mkdir -p "${TALLER}/casa/2/naylamp/data-mutante"; echo x > "${TALLER}/casa/2/naylamp/data-mutante/x"
	caliente "${L}-hot2"; r1=$?
	despues=0; local p; for p in ${antes}; do kill -0 "${p}" 2>/dev/null && despues=$((despues + 1)); done
	fila again "0|0|no" "${r1}|${despues}|$([ -e "${TALLER}/casa/2/naylamp/data-mutante" ] && echo yes || echo no)" \
		"p2-preflight.sh hot can be run again: it stops the nodes it finds and removes what an older session left" "${L}-hot2"
}

fila_twice() {
	hosts_de_p2
	caliente "${L}-hot"
	local antes r1 r2
	antes="$(cat "${TALLER}/casa/2/naylamp/naylampd.pid")"
	con_limite 60 "${L}-twice" ./gate/cluster.sh start; r1=$?
	r2="$(cat "${TALLER}/casa/2/naylamp/naylampd.pid")"
	: > "${TALLER}/casa/3/naylamp/logs/node.log"
	con_limite 60 "${L}-status" ./gate/cluster.sh status
	con_limite 60 "${L}-stop" ./gate/cluster.sh stop
	fila twice "1|3|${antes}|1|3|0" "${r1}|$(grep -c 'is already running' "${L}-twice")|${r2}|$(grep -c '^node 3 .*: no role line yet$' "${L}-status")|$(grep -c '^node stopped' "${L}-stop")|$(ps -ww -Ao args= | grep -c "^${TALLER}/nativo/")" \
		"cluster.sh start over running nodes leaves them and their pid files alone, so stop still finds the three" "${L}-twice"
}

fila_bad-hosts() {
	hosts_de_p2
	echo 16 > "${TALLER}/casa/1/proc/sys/kernel/sysrq"
	: > "${TALLER}/estado/2.sudo-pide"
	: > "${TALLER}/estado/3.sin-python3"
	caliente "${L}-hot"
	fila bad-hosts "1|yes|yes|yes|3" "$?|$(dice "${L}-hot" 'FAIL  host 1: sysrq=[16]')|$(dice "${L}-hot" 'FAIL  host 2: sudo -n failed')|$(dice "${L}-hot" 'FAIL  host 3: python3 is missing')|$(grep -c '^    FAIL' "${L}-hot")" \
		"p2-preflight.sh hot names a host that would not restart, one where sudo asks for a password and one without python3, and nothing else" "${L}-hot"
}

fila_clock() {
	hosts_de_p2
	echo -7200 > "${TALLER}/estado/2.clock"
	echo 30 > "${TALLER}/estado/3.clock"
	caliente "${L}-hot"
	fila clock "1|1|2|1" "$?|$(grep -cE 'FAIL  host 2: its clock is -720[0-9] s from this one' "${L}-hot")|$(grep -c 'its clock is less than' "${L}-hot")|$(grep -c '^    FAIL' "${L}-hot")" \
		"p2-preflight.sh hot names a host whose clock is two hours behind, and lets one that is half a minute ahead pass" "${L}-hot"
}

fila_not-listed() {
	hosts_de_p2
	: > "${TALLER}/estado/az-no-lista"
	con_limite 60 "${L}-close" ./gate/p2-preflight.sh close
	fila not-listed "1|yes" "$?|$(dice "${L}-close" 'THE SESSION IS NOT CLOSED')" "when the snapshots cannot be listed, close does not say that none is left" "${L}-close"
}

fila_width() {
	hosts_de_p2
	cambia cluster.sh '-tick 10ms${extra} >>' '-tick 10ms >>'
	caliente "${L}-hot"
	fases 120 "${L}-width" phase_build phase_pre
	fila width "fail|yes" "$(veredicto "${L}-width" P2.pre.fleet)|$(dice "${L}-width" 'invalid-argument')" \
		"nodes of another width are seen before anything is written, with what the client said" "${L}-width"
	restaura
}

fila_no-answer() {
	hosts_de_p2
	caliente "${L}-hot"
	printf '%s\n' '-op put -id 14 ' '-op del -id 3 ' '-op search -vec 1,0,1,0,0,0,0,0 ' > "${TALLER}/estado/1.pierde"
	fases 240 "${L}-no-answer" phase_build phase_pre phase_workload phase_cut phase_recover
	fila no-answer "pass|pass|pass|2|" "$(veredicto "${L}-no-answer" P2.workload.acked P2.recover.acked P2.recover.faithful)|$(grep -cE '^(put 14|del 3) .*uncertain$' "$(manifiesto)")|$(cat "${TALLER}/estado/1.pierde")" \
		"a write, a delete and a search that get no answer are sent again, and the manifest says it" "${L}-no-answer"
}

fila_never() {
	hosts_de_p2
	caliente "${L}-hot"
	printf '%s\n' '-op put -id 14 ' > "${TALLER}/estado/1.pierde"
	fases 240 "${L}-never" phase_build phase_pre LIDER_MAX=0 phase_workload LIDER_MAX=30 phase_cut phase_recover
	fila never "fail|pass|pass" "$(veredicto "${L}-never" P2.workload.acked P2.recover.acked P2.recover.faithful)" \
		"a write that ran and never got its answer fails the workload, and does not read as one that was lost or that nobody made" "${L}-never"
}

fila_input() {
	hosts_de_p2
	cambia common.sh '	ssh -n "${SSH_OPTS[@]}"' '	ssh "${SSH_OPTS[@]}"'
	caliente "${L}-hot"
	fases 240 "${L}-input" phase_build phase_pre phase_workload phase_cut phase_recover
	fila input "fail|yes" "$(veredicto "${L}-input" P2.recover.acked)|$(dice "${L}-input" 'and only 1 were looked for')" \
		"a check that asks for only some of the acknowledged writes fails" "${L}-input"
	restaura
}

fila_no-end() {
	hosts_de_p2
	cambia common.sh ' -o ServerAliveInterval=10 -o ServerAliveCountMax=6' ''
	caliente "${L}-hot"
	fases 60 "${L}-no-end" phase_build phase_pre phase_cut
	fila no-end "124|yes" "$?|$(ls "${ARBOL}"/gate/out/p2-[0-9]*/RUNNING >/dev/null 2>&1 && echo yes || echo no)" \
		"without the ServerAlive options the run waits for a host that is gone, as with a real one, and what is killed then keeps the mark of a live run" "${L}-no-end"
	restaura
}

fila_clean-restart() {
	hosts_de_p2
	caliente "${L}-hot"
	fases 120 "${L}-clean" phase_build phase_pre /3.reinicio-limpio phase_cut
	fila clean-restart "pass|none" "$(veredicto "${L}-clean" P2.cut.fired P2.cut.bytes)" \
		"a host that restarted without losing power has another boot id and keeps its canary, and P2.cut.bytes has no verdict" "${L}-clean"
}

fila_not-cut() {
	hosts_de_p2
	caliente "${L}-hot"
	fases 120 "${L}-not-cut" phase_build phase_pre /2.no-se-corta phase_cut
	fila not-cut "fail|none" "$(veredicto "${L}-not-cut" P2.cut.fired P2.cut.bytes)" \
		"a host that did not restart fails the cut" "${L}-not-cut"
}

fila_not-armed() {
	hosts_de_p2
	caliente "${L}-hot"
	fases 120 "${L}-not-armed" phase_build phase_pre /2.no-arma phase_cut
	fila not-armed "fail|none|yes" "$(veredicto "${L}-not-armed" P2.cut.fired P2.cut.bytes)|$(dice "${L}-not-armed" 'node 2 did not arm its canary')" \
		"a host that cannot arm its canary is not cut, and fails the cut" "${L}-not-armed"
}

fila_none-armed() {
	hosts_de_p2
	caliente "${L}-hot"
	fases 120 "${L}-none-armed" phase_build phase_pre phase_workload /1.no-arma /2.no-arma /3.no-arma phase_cut phase_recover
	fila none-armed "1|fail|none|none|fail" "$?|$(veredicto "${L}-none-armed" P2.cut.fired P2.cut.bytes P2.cut.envuelo P2.recover.faithful)" \
		"when none of them is cut the run goes on, and the data of nodes that never stopped does not pass for what a cut left" "${L}-none-armed"
}

fila_not-back() {
	hosts_de_p2
	caliente "${L}-hot"
	fases 60 "${L}-not-back" phase_build phase_pre VUELTA_MAX=6 /1.no-vuelve phase_cut
	fila not-back "1|fail|none" "$?|$(veredicto "${L}-not-back" P2.cut.fired P2.cut.bytes)" \
		"a host that does not come back ends the wait when its time runs out" "${L}-not-back"
}

fila_mutant-keeps() {
	hosts_de_p2
	caliente "${L}-hot"
	fases 240 "${L}-keeps" phase_build phase_pre phase_red_mutation /1.el-mutante-no-pierde /2.el-mutante-no-pierde phase_red_fierro
	fila mutant-keeps "pass|pass|fail" "$(veredicto "${L}-keeps" P2.red.daemon P2.red.fires P2.red.barrier)" \
		"a mutant that loses its write on one host of three would pass P2.recover.faithful, so P2.red.barrier fails" "${L}-keeps"
}

fila_not-the-mutant() {
	hosts_de_p2
	caliente "${L}-hot"
	fases 240 "${L}-not-mut" phase_build phase_pre phase_red_mutation /2.corre-el-real phase_red_fierro
	fila not-the-mutant "fail|none|none" "$(veredicto "${L}-not-mut" P2.red.daemon P2.red.barrier P2.red.fires)" \
		"a host that runs the real build in place of the mutant is seen, and nothing is cut" "${L}-not-mut"
}

fila_unreadable() {
	hosts_de_p2
	caliente "${L}-hot"
	fases 120 "${L}-unread" phase_build phase_pre /3.no-responde phase_hygiene
	fila unreadable "fail|yes" "$(veredicto "${L}-unread" P2.hygiene)|$(dice "${L}-unread" 'node 3 could not be asked what is left there')" \
		"a host that does not answer is not a clean host" "${L}-unread"
}

corre_filas "session again twice bad-hosts clock not-listed width no-answer never input no-end clean-restart not-cut not-armed none-armed not-back mutant-keeps not-the-mutant unreadable" "$@"
