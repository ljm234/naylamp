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
export LC_ALL=C

# The first line names the bench, which tells a saved run from a text that
# quotes its rows.
BENCH=p1-hosts-test
echo "BENCH: ${BENCH}"

. "$(dirname "$0")/environment.sh"
. "$(dirname "$0")/hosts-common.sh"

# ---- what only this test needs ----

# go, for `go test -c`. The file that it leaves runs test.py with the package
# and the mutation of the tree it was built from. With state/compiles the real
# compiler builds the package first, and has to accept it.
REAL_GO="$(PATH="${PATH#*:}" command -v go)" || { echo "${BENCH}: go is not here" >&2; exit 2; }
cat > "${WORK}/bin/go" <<GO
#!/bin/sh
[ "\$1 \$2 \$3" = 'test -c -o' ] && [ \$# -eq 5 ] || { echo "the stand-in of go does not know: \$*" >&2; exit 2; }
if [ -e '${WORK}/state/compiles' ]; then '${REAL_GO}' test -c -o /dev/null "\$5" || exit 1; fi
case "\$(basename "\$PWD")" in mut-*) mut="\$(basename "\$PWD")"; mut="\${mut#mut-}" ;; *) mut= ;; esac
printf '%s\n' '#!/bin/sh' "exec /usr/bin/python3 '${WORK}/test.py' \$(basename "\$5") '\$mut' \"\\\$@\"" > "\$4" && chmod +x "\$4"
GO
chmod +x "${WORK}/bin/go"

# What the test binaries print. Files of state/ that change it:
#
#   N.other-seeds  host N sweeps another number of seeds
#   N.count-fails  the sweep of host N fails its count
#   N.low-recall   the recall at 50,000 of host N is below the floor
#   ef18-holds     with the mutation ef18 the recall at 5,000 does not fall
#   ef18-sweep     with it the sweep fails too
#   survives       the mutation of the repair changes nothing
#   cut-short      the output of the mutation of the store has no last line
cat > "${WORK}/test.py" <<'PY'
import os, re, sys
WORK = os.path.dirname(os.path.abspath(__file__))
package, mut, command, sel = sys.argv[1:5]
me = os.path.basename(os.environ.get('HOME', ''))
def there_is(what): return os.path.exists(os.path.join(WORK, 'state', what))
def here(what): return there_is(me + '.' + what)
SEED = 'seed 4 failed: step 600: '

def sweep():
    if mut == 'norepair' and not there_is('survives') or mut == 'ef18' and there_is('ef18-sweep'):
        return False, [SEED + 'id 67 expected as closest match, got id 36']
    if mut == 'leak' or here('count-fails'): return False, [SEED + 'count mismatch: engine has 74, oracle expects 55']
    if mut == 'ghost': return False, [SEED + 'index set mismatch: the index holds 1 ids the oracle does not expect ([3]), the oracle expects 0 ids the index does not hold ([])']
    n = 40 if here('other-seeds') else 1000
    return True, ['all %d seeds passed (1000 steps each = %d total operations)' % (n, n * 1000)]

def point():
    r = 0.47 if mut == 'ef18' else 0.99
    s = ['P1.point.exact: set compared, 0.10s', 'P1.point.reach: swept 50000 live ids, 20.95s',
         'P1.point.shape: 50/50 queries returned min(k, live) distinct live ids at k=10, 0.62s with the brute force inside']
    if mut == 'padding': s.append('P1.point.shape: degenerate query at k=50001 over 50000 live: returned 50001 ids, want min(k, live) = 50000')
    s.append('P1.point.floor: recall@10 = %.4f over 50 queries at 50000 live, floor 0.95' % r)
    if r < 0.95: s.append('P1.point.floor: recall@10 = %.4f at 50000 live, want >= 0.95' % r)
    return mut not in ('padding', 'ef18'), s

def recall(text, good, with_ef18):
    v = with_ef18 if mut == 'ef18' else good
    return v >= 0.95, [text % v] + (['recall at scale = %.3f, want >= 0.95' % v] if v < 0.95 else [])

TESTS = {
    'dst': {'TestDST_ManySeeds': sweep, 'TestPoint_TheThreeClausesTogetherByTheAPI': point},
    'hnsw': {
        'TestHNSW_RecallVsBruteForce': lambda: recall('recall@10 over 50 queries = %.3f', 1.0, 0.945),
        'TestHNSW_RecallAtScale': lambda: recall('recall@10 at scale (n=5000, dim=32, 50 queries) = %.3f', 1.0, 0.97 if there_is('ef18-holds') else 0.746),
        'TestHNSW_RecallLargeScale': lambda: recall('recall@10 at LARGE scale (n=50000, dim=64, 50 queries) = %.3f', 0.93 if here('low-recall') else 0.994, 0.498)}}
chosen = [t for t in TESTS[package] if re.search(sel, t)]
if command == '-test.list':
    print('\n'.join(chosen)); sys.exit(0)
all_good = True
for t in chosen:
    good, lines = TESTS[package][t]()
    all_good = all_good and good
    print('=== RUN   ' + t)
    for l in lines: print('    x_test.go:1: ' + l)
    if not (mut == 'leak' and there_is('cut-short')): print('--- %s: %s (0.00s)' % ('PASS' if good else 'FAIL', t))
if not (mut == 'leak' and there_is('cut-short')): print('PASS' if all_good else 'FAIL')
sys.exit(0 if all_good else 1)
PY

# ---- what the rows use ----

L="${WORK}/log"
put() { local f; for f in "$@"; do : > "${WORK}/state/${f}"; done; }
p1() { with_limit 120 "${L}" ./gate/p1.sh "$@"; }
# left: how many hosts have something of a run.
left() { find "${WORK}"/home/[123] -maxdepth 1 -name 'naylamp-p1-*' | grep -c . || true; }
seal() { ls "${TREE}"/gate/out/p1-[0-9]*/SEALED 2>/dev/null | tail -1; }
REDS="P1.red.reach P1.red.ledger P1.red.ghost P1.red.floor P1.red.shape"
# sealed <run id> <verdicts>: a run of two checks that ended with those
# verdicts.
sealed() {
	mkdir -p "${TREE}/gate/out/p1-$1"
	printf 'expected:    P1.a P1.b\nverdicts:    %s\nclosed:      2026-01-01T00:00:00Z\n' "$2" > "${TREE}/gate/out/p1-$1/SEALED"
}

# ---- the rows ----

row_all() {
	new_hosts; put compiles
	with_limit 600 "${L}" ./gate/p1.sh all; local rc=$? s
	s="$(seal)"
	row all "0|yes|19|19|1|0|no" "${rc}|$(says "${L}" 'gate: all checks passed')|$(sed -n 's/^expected: *//p' "${s}" | wc -w | tr -d ' ')|$(sed -n 's/^verdicts: *//p' "${s}" | tr ' ' '\n' | sed -n 's/=pass$//p' | sort -u | grep -c .)|$(grep -c '^closed: ' "${s}")|$(left)|$([ -e "${s%/SEALED}/RUNNING" ] && echo yes || echo no)" \
		"every check passes, the seal has each verdict and is closed, and nothing is left on the hosts" "${L}"
	row says-hosts 6 "$(grep -cE '^host [123]:      .*(processors|mounted with)' "${s}")" "the seal says what each host is and what disk it has" "${s}"
}

row_recall-holds() {
	new_hosts; put ef18-holds
	p1 red
	row recall-holds "pass|pass|pass|fail|pass" "$(verdict "${L}" ${REDS})" "a recall that does not fall under the mutation of row 4 fails P1.red.floor" "${L}"
}

row_sweep-falls() {
	new_hosts; put ef18-sweep
	p1 red
	row sweep-falls "pass|pass|pass|fail|pass" "$(verdict "${L}" ${REDS})" "and so does a sweep that fails with that mutation" "${L}"
}

row_survives() {
	new_hosts; put survives
	p1 red
	row survives "fail|yes" "$(verdict "${L}" P1.red.reach)|$(says "${L}" 'P1.red.reach: SURVIVED')" "a mutation that no check sees fails its row" "${L}"
}

row_cut() {
	new_hosts; put cut-short
	p1 red
	row cut "fail|yes" "$(verdict "${L}" P1.red.ledger)|$(says "${L}" 'P1.red.ledger: NOT RUN')" "the output of a mutant that was cut short shows nothing, although it has the failure" "${L}"
}

row_seeds() {
	new_hosts; put 2.other-seeds
	p1 sweep
	row seeds "fail|fail|fail" "$(verdict "${L}" P1.exact P1.ledger P1.reach)" "a host that sweeps another number of seeds fails the three checks of the sweep" "${L}"
}

row_first-failure() {
	new_hosts; put 3.count-fails
	p1 sweep
	row first-failure "none|fail|none" "$(verdict "${L}" P1.exact P1.ledger P1.reach)" "the sweep stops at its first failure, so the other two checks did not run" "${L}"
}

row_variable() {
	new_hosts; echo NAYLAMP_DST_SEEDS=1 > "${WORK}/state/1.variable"
	p1 sweep
	row variable "none|none|none" "$(verdict "${L}" P1.exact P1.ledger P1.reach)" "a host with a variable that changes the sweep does not run it" "${L}"
}

row_low-recall() {
	new_hosts; put 2.low-recall
	p1 recall
	row low-recall "pass|pass|fail" "$(verdict "${L}" P1.recall.500 P1.recall.5k P1.recall.50k)" "a recall below the floor on one host fails its own check and no other" "${L}"
}

row_uncommitted() {
	new_hosts; echo >> "${TREE}/README.md"
	p1 provenance
	row uncommitted "fail|yes" "$(verdict "${L}" P1.provenance)|$(says "${L}" 'come from no commit')" "a tree with changes that are not committed is refused" "${L}"
	git_here checkout -q -- README.md
}

row_unreachable() {
	new_hosts; put 3.silent
	p1 all
	row unreachable "1|yes|0" "$?|$(says "${L}" 'unreachable host(s): 3(')|$(left)" "with a host that does not answer nothing is uploaded" "${L}"
}

row_no-id() {
	new_hosts
	p1 hygiene
	row no-id "2|yes|" "$?|$(says "${L}" 'needs the id of the run')|$(find "${TREE}/gate/out" -maxdepth 1 -name 'p1-[0-9]*' 2>/dev/null)" "hygiene without the id of a run is refused and writes nothing" "${L}"
}

row_other-run() {
	new_hosts
	p1 sweep
	local s id before
	s="$(seal)"; id="$(basename "${s%/SEALED}")"; before="$(cat "${s}")"
	local had; had="$(left)"
	p1 hygiene "${id#p1-}"
	row other-run "3|0|pass|yes" "${had}|$(left)|$(verdict "${L}" P1.hygiene)|$([ "$(cat "${s}")" = "${before}" ] && echo yes || echo no)" "hygiene with the id of a run removes what it left on the hosts, and does not touch its seal" "${L}"
}

row_removal() {
	new_hosts
	p1 sweep
	local id; id="$(basename "$(dirname "$(seal)")")"
	echo 'rm -rf ~/naylamp-p1-' > "${WORK}/state/1.fails"
	p1 hygiene "${id#p1-}"
	row removal "1|fail|no" "$?|$(verdict "${L}" P1.hygiene)|$(says "${L}" 'PASS P1.hygiene')" "a removal that fails on a host is not reported as a pass, even when its folder is gone" "${L}"
}

row_seals() {
	new_hosts
	sealed 20260101T000000Z-1 'P1.a=pass P1.b=pass '
	sealed 20260102T000000Z-1 'P1.a=pass P1.b=fail '
	sealed 20260103T000000Z-1 'P1.a=pass '
	p1 seals
	local before; before="$(grep -c 'replaced by' "${L}")"
	sealed 20260104T000000Z-1 'P1.a=pass P1.b=pass '
	p1 seals
	row seals "0|3|3" "${before}|$(grep -c 'replaced by' "${L}")|$(grep -c 'replaced by p1-20260104T000000Z-1' "${L}")" "a run that failed or was cut short does not replace an older one, and one that passed does" "${L}"
}

run_rows "all recall-holds sweep-falls survives cut seeds first-failure variable low-recall uncommitted unreachable no-id other-run removal seals" "$@"
