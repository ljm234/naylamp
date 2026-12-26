#!/usr/bin/env bash
# p1-hosts-test.sh: runs gate/p1.sh whole on this machine, in seconds.
#
# The hosts are folders behind the stand-in for ssh of gate/hosts-common.sh. The
# test binaries are stand-ins too: they print the lines that the real ones print,
# and for a mutant the ones of its failure. So every line of the script runs, and
# in its order. What the real tests say of the index is not seen here.
#
# The first row is a run as it has to be. In that one the real compiler has to
# accept the tree and each mutated copy, so a change of the engine that a
# mutation no longer fits is seen here and not on rented hosts. Each of the other
# rows has one mistake and asks for the verdict that has to see it.
#
# It works on a copy of the tracked files in a temporary folder, which it
# removes.
#
# Usage: ./gate/p1-hosts-test.sh [row]...    every row, or the ones named
# Exit:  0 when every row gives what it has to
set -uo pipefail

# The first line names the bench, which tells a saved run from a text that
# quotes its rows.
BANCO=p1-hosts-test
echo "BENCH: ${BANCO}"

. "$(dirname "$0")/environment.sh"
. "$(dirname "$0")/hosts-common.sh"

# ---- what only this test needs ----

# go, for `go test -c`. The file that it leaves runs prueba.py with the package
# and the mutation of the tree it was built from. With estado/compila the real
# compiler builds the package first, and has to accept it.
GO_DE_VERDAD="$(PATH="${PATH#*:}" command -v go)" || { echo "${BANCO}: go is not here" >&2; exit 2; }
cat > "${TALLER}/bin/go" <<GO
#!/bin/sh
[ "\$1 \$2 \$3" = 'test -c -o' ] && [ \$# -eq 5 ] || { echo "the stand-in of go does not know: \$*" >&2; exit 2; }
if [ -e '${TALLER}/estado/compila' ]; then '${GO_DE_VERDAD}' test -c -o /dev/null "\$5" || exit 1; fi
case "\$(basename "\$PWD")" in mut-*) mut="\$(basename "\$PWD")"; mut="\${mut#mut-}" ;; *) mut= ;; esac
printf '%s\n' '#!/bin/sh' "exec /usr/bin/python3 '${TALLER}/prueba.py' \$(basename "\$5") '\$mut' \"\\\$@\"" > "\$4" && chmod +x "\$4"
GO
chmod +x "${TALLER}/bin/go"

# What the test binaries print. Files of estado/ that change it:
#
#   N.otras-semillas   host N sweeps another number of seeds
#   N.falla-la-cuenta  the sweep of host N fails its count
#   N.poco-recall      the recall at 50,000 of host N is below the floor
#   ef18-aguanta       with the mutation ef18 the recall at 5,000 does not fall
#   ef18-de-mas        with it the sweep fails too
#   sobrevive          the mutation of the repair changes nothing
#   cortada            the output of the mutation of the store has no last line
cat > "${TALLER}/prueba.py" <<'PY'
import os, re, sys
TALLER = os.path.dirname(os.path.abspath(__file__))
paquete, mut, orden, sel = sys.argv[1:5]
yo = os.path.basename(os.environ.get('HOME', ''))
def hay(que): return os.path.exists(os.path.join(TALLER, 'estado', que))
def aqui(que): return hay(yo + '.' + que)
SEMILLA = 'seed 4 failed: step 600: '

def barrido():
    if mut == 'sinreparar' and not hay('sobrevive') or mut == 'ef18' and hay('ef18-de-mas'):
        return False, [SEMILLA + 'id 67 expected as closest match, got id 36']
    if mut == 'fuga' or aqui('falla-la-cuenta'): return False, [SEMILLA + 'count mismatch: engine has 74, oracle expects 55']
    if mut == 'fantasma': return False, [SEMILLA + 'index set mismatch: the index holds 1 ids the oracle does not expect ([3]), the oracle expects 0 ids the index does not hold ([])']
    n = 40 if aqui('otras-semillas') else 1000
    return True, ['all %d seeds passed (1000 steps each = %d total operations)' % (n, n * 1000)]

def punto():
    r = 0.47 if mut == 'ef18' else 0.99
    s = ['P1.point.exact: set compared, 0.10s', 'P1.point.reach: swept 50000 live ids, 20.95s',
         'P1.point.shape: 50/50 queries returned min(k, live) distinct live ids at k=10, 0.62s with the brute force inside']
    if mut == 'relleno': s.append('P1.point.shape: degenerate query at k=50001 over 50000 live: returned 50001 ids, want min(k, live) = 50000')
    s.append('P1.point.floor: recall@10 = %.4f over 50 queries at 50000 live, floor 0.95' % r)
    if r < 0.95: s.append('P1.point.floor: recall@10 = %.4f at 50000 live, want >= 0.95' % r)
    return mut not in ('relleno', 'ef18'), s

def recall(texto, bien, con_ef18):
    v = con_ef18 if mut == 'ef18' else bien
    return v >= 0.95, [texto % v] + (['recall at scale = %.3f, want >= 0.95' % v] if v < 0.95 else [])

PRUEBAS = {
    'dst': {'TestDST_ManySeeds': barrido, 'TestPoint_TheThreeClausesTogetherByTheAPI': punto},
    'hnsw': {
        'TestHNSW_RecallVsBruteForce': lambda: recall('recall@10 over 50 queries = %.3f', 1.0, 0.945),
        'TestHNSW_RecallAtScale': lambda: recall('recall@10 at scale (n=5000, dim=32, 50 queries) = %.3f', 1.0, 0.97 if hay('ef18-aguanta') else 0.746),
        'TestHNSW_RecallLargeScale': lambda: recall('recall@10 at LARGE scale (n=50000, dim=64, 50 queries) = %.3f', 0.93 if aqui('poco-recall') else 0.994, 0.498)}}
elegidas = [t for t in PRUEBAS[paquete] if re.search(sel, t)]
if orden == '-test.list':
    print('\n'.join(elegidas)); sys.exit(0)
todas = True
for t in elegidas:
    bien, lineas = PRUEBAS[paquete][t]()
    todas = todas and bien
    print('=== RUN   ' + t)
    for l in lineas: print('    x_test.go:1: ' + l)
    if not (mut == 'fuga' and hay('cortada')): print('--- %s: %s (0.00s)' % ('PASS' if bien else 'FAIL', t))
if not (mut == 'fuga' and hay('cortada')): print('PASS' if todas else 'FAIL')
sys.exit(0 if todas else 1)
PY

# ---- what the rows use ----

L="${TALLER}/log"
pon() { local f; for f in "$@"; do : > "${TALLER}/estado/${f}"; done; }
p1() { con_limite 120 "${L}" ./gate/p1.sh "$@"; }
# quedan: how many hosts have something of a run.
quedan() { ls -d "${TALLER}"/casa/[123]/naylamp-p1-* 2>/dev/null | grep -c . || true; }
sello() { ls "${ARBOL}"/gate/out/p1-[0-9]*/SEALED 2>/dev/null | tail -1; }
ROJOS="P1.red.reach P1.red.ledger P1.red.ghost P1.red.floor P1.red.shape"
# sellada <run id> <verdicts>: a run of two checks that ended with those verdicts.
sellada() {
	mkdir -p "${ARBOL}/gate/out/p1-$1"
	printf 'expected:    P1.a P1.b\nverdicts:    %s\nclosed:      2026-01-01T00:00:00Z\n' "$2" > "${ARBOL}/gate/out/p1-$1/SEALED"
}

# ---- the rows ----

fila_all() {
	hosts_nuevos; pon compila
	con_limite 600 "${L}" ./gate/p1.sh all; local rc=$? s
	s="$(sello)"
	fila all "0|yes|19|19|1|0|no" "${rc}|$(dice "${L}" 'gate: all checks passed')|$(sed -n 's/^expected: *//p' "${s}" | wc -w | tr -d ' ')|$(sed -n 's/^verdicts: *//p' "${s}" | tr ' ' '\n' | sed -n 's/=pass$//p' | sort -u | grep -c .)|$(grep -c '^closed: ' "${s}")|$(quedan)|$([ -e "${s%/SEALED}/RUNNING" ] && echo yes || echo no)" \
		"every check passes, the seal has each verdict and is closed, and nothing is left on the hosts" "${L}"
}

fila_recall-holds() {
	hosts_nuevos; pon ef18-aguanta
	p1 red
	fila recall-holds "pass|pass|pass|fail|pass" "$(veredicto "${L}" ${ROJOS})" "a recall that does not fall under the mutation of row 4 fails P1.red.floor" "${L}"
}

fila_sweep-falls() {
	hosts_nuevos; pon ef18-de-mas
	p1 red
	fila sweep-falls "pass|pass|pass|fail|pass" "$(veredicto "${L}" ${ROJOS})" "and so does a sweep that fails with that mutation" "${L}"
}

fila_survives() {
	hosts_nuevos; pon sobrevive
	p1 red
	fila survives "fail|yes" "$(veredicto "${L}" P1.red.reach)|$(dice "${L}" 'P1.red.reach: SURVIVED')" "a mutation that no check sees fails its row" "${L}"
}

fila_cut() {
	hosts_nuevos; pon cortada
	p1 red
	fila cut "fail|yes" "$(veredicto "${L}" P1.red.ledger)|$(dice "${L}" 'P1.red.ledger: NOT RUN')" "the output of a mutant that was cut short shows nothing, although it has the failure" "${L}"
}

fila_seeds() {
	hosts_nuevos; pon 2.otras-semillas
	p1 sweep
	fila seeds "fail|fail|fail" "$(veredicto "${L}" P1.exact P1.ledger P1.reach)" "a host that sweeps another number of seeds fails the three checks of the sweep" "${L}"
}

fila_first-failure() {
	hosts_nuevos; pon 3.falla-la-cuenta
	p1 sweep
	fila first-failure "none|fail|none" "$(veredicto "${L}" P1.exact P1.ledger P1.reach)" "the sweep stops at its first failure, so the other two checks did not run" "${L}"
}

fila_variable() {
	hosts_nuevos; echo NAYLAMP_DST_SEEDS=1 > "${TALLER}/estado/1.variable"
	p1 sweep
	fila variable "none|none|none" "$(veredicto "${L}" P1.exact P1.ledger P1.reach)" "a host with a variable that changes the sweep does not run it" "${L}"
}

fila_low-recall() {
	hosts_nuevos; pon 2.poco-recall
	p1 recall
	fila low-recall "pass|pass|fail" "$(veredicto "${L}" P1.recall.500 P1.recall.5k P1.recall.50k)" "a recall below the floor on one host fails its own check and no other" "${L}"
}

fila_uncommitted() {
	hosts_nuevos; echo >> "${ARBOL}/README.md"
	p1 provenance
	fila uncommitted "fail|yes" "$(veredicto "${L}" P1.provenance)|$(dice "${L}" 'come from no commit')" "a tree with changes that are not committed is refused" "${L}"
	git_aqui checkout -q -- README.md
}

fila_unreachable() {
	hosts_nuevos; pon 3.no-responde
	p1 all
	fila unreachable "1|yes|0" "$?|$(dice "${L}" 'unreachable host(s): 3(')|$(quedan)" "with a host that does not answer nothing is uploaded" "${L}"
}

fila_no-id() {
	hosts_nuevos
	p1 hygiene
	fila no-id "2|yes|" "$?|$(dice "${L}" 'needs the id of the run')|$(ls "${ARBOL}/gate/out" 2>/dev/null | grep '^p1-[0-9]')" "hygiene without the id of a run is refused and writes nothing" "${L}"
}

fila_other-run() {
	hosts_nuevos
	p1 sweep
	local s id antes
	s="$(sello)"; id="$(basename "${s%/SEALED}")"; antes="$(cat "${s}")"
	local habia; habia="$(quedan)"
	p1 hygiene "${id#p1-}"
	fila other-run "3|0|pass|yes" "${habia}|$(quedan)|$(veredicto "${L}" P1.hygiene)|$([ "$(cat "${s}")" = "${antes}" ] && echo yes || echo no)" "hygiene with the id of a run removes what it left on the hosts, and does not touch its seal" "${L}"
}

fila_removal() {
	hosts_nuevos
	p1 sweep
	local id; id="$(basename "$(dirname "$(sello)")")"
	echo 'rm -rf ~/naylamp-p1-' > "${TALLER}/estado/1.falla"
	p1 hygiene "${id#p1-}"
	fila removal "1|fail|no" "$?|$(veredicto "${L}" P1.hygiene)|$(dice "${L}" 'PASS P1.hygiene')" "a removal that fails on a host is not reported as a pass, even when its folder is gone" "${L}"
}

fila_seals() {
	hosts_nuevos
	sellada 20260101T000000Z-1 'P1.a=pass P1.b=pass '
	sellada 20260102T000000Z-1 'P1.a=pass P1.b=fail '
	sellada 20260103T000000Z-1 'P1.a=pass '
	p1 seals
	local antes; antes="$(grep -c 'replaced by' "${L}")"
	sellada 20260104T000000Z-1 'P1.a=pass P1.b=pass '
	p1 seals
	fila seals "0|3|3" "${antes}|$(grep -c 'replaced by' "${L}")|$(grep -c 'replaced by p1-20260104T000000Z-1' "${L}")" "a run that failed or was cut short does not replace an older one, and one that passed does" "${L}"
}

corre_filas "all recall-holds sweep-falls survives cut seeds first-failure variable low-recall uncommitted unreachable no-id other-run removal seals" "$@"
