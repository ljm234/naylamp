#!/usr/bin/env bash
# order-guard-test.sh: the red arms of the tests that defend an order of steps:
# TestPowerCutSweep_EveryReplicaStillBoots and
# TestPowerCutSweep_AGroupOfOneStillBoots in engine/naylamp, and
# TestCrashInsideCheckpoint_AckedWritesSurvive in engine/persist.
#
# Each test guards against steps of a write done in the wrong order. This script
# applies the mutations they are meant to catch and checks that they turn red,
# and that they are green on the tree as it is.
#
# The tree is not changed. `go test -overlay` replaces a file while it compiles,
# so the compiler sees another file and nothing on disk moves. It takes seconds
# and leaves nothing behind.
#
# An overlay that does not take effect gives no error: the tree compiles as
# always and the test is green, which would read as a mutation the test did not
# catch. Three things rule that out:
#   - each patch is found by its text, which has to appear exactly once in the
#     file. If it is missing or appears twice, the script stops;
#   - each mutant has to differ from its original;
#   - before the red rows, a canary replaces the same file with one that does
#     not compile. If the canary compiles, the overlay is not in use and the
#     script stops.
#
# The paths of an overlay are resolved from the current folder, and the workflow
# runs its steps from engine/. The script uses absolute paths and also moves to
# the root of the repository, since the path of the package is relative.
#
# The rows:
#   1  control: on the tree as it is, the test of engine/naylamp is green
#   2  canary: the overlay is in use, in engine/naylamp and in engine/raft
#   3  red A: processReady writes the entries after it frames the messages and
#      applies what is committed. The catching-up scenario turns red and
#      lockstep stays green. If both turned red, the mutation would break more
#      than the order
#   4  red B: Storage.SaveHardState renames the file before it syncs it. Both
#      scenarios turn red
#   5  control: on the tree as it is, the test of engine/persist is green
#   6  canary for engine/persist
#   7  red C: checkpointWith writes the snapshot after the manifest and the
#      truncation. The test of the checkpoint turns red
#   8  red D: checkpointWith deletes the segments before it writes the manifest.
#      The test of the checkpoint turns red
#   9  red E: processReady saves a new term after the entries of that term. The
#      test of a group of one is green on the tree as it is, and turns red
#
# Rows 3, 4, 7, 8 and 9 also look for the text of the error, because a shell
# script cannot ask for the identity of an error of Go. If a message is reworded,
# they fail; they do not pass by mistake.
#
# Nothing checks that the rows of this script still fail when they should, and
# the same is true of gate/clean-guard-test.sh. Whoever changes either one has
# to run the red rows by hand.
#
# Usage: ./gate/order-guard-test.sh    (from any folder)
# Exit:  0 if every row holds
#
# It works in a temporary folder that it makes and removes. It runs each test on
# the tree as it is and under its mutations; the canaries run nothing, since they
# do not compile.

set -euo pipefail
export LC_ALL=C

# The first line names the bench, which tells a saved run from a
# text that quotes its rows.
echo "BENCH: order-guard-test"

. "$(dirname "$0")/environment.sh"

GO=${GO:-go}
command -v "${GO}" >/dev/null 2>&1 || { echo "test: cannot find the go command (${GO})" >&2; exit 2; }

HERE=$(cd "$(dirname "$0")" && pwd)
ROOT=$(cd "${HERE}/.." && pwd)
NODE_GO="${ROOT}/engine/naylamp/node.go"
STORAGE_GO="${ROOT}/engine/raft/storage.go"
CHECKPOINT_GO="${ROOT}/engine/persist/checkpoint.go"
for f in "${NODE_GO}" "${STORAGE_GO}" "${CHECKPOINT_GO}"; do
	[ -f "${f}" ] || { echo "test: cannot find ${f}" >&2; exit 2; }
done

WORK=$(mktemp -d "${TMPDIR:-/tmp}/order-guard-test.XXXXXX")
# Each row leaves a line in ROW_LOG, and the total at the end is counted from
# it. In bash 3.2 a script that stops under set -e or set -u exits through an
# EXIT trap with status 0, so WHOLE says whether the run reached its total.
ROW_LOG="${WORK}/bench-rows"
: > "${ROW_LOG}"
log_row() { printf '%s\n' "$1" >> "${ROW_LOG}"; }
WHOLE=0
leave() {
	if [ "${WHOLE}" -ne 1 ]; then
		echo "test: stopped before its total, so the rows above are not a result" >&2
		rm -rf -- "$WORK" 2>/dev/null || true
		exit 1
	fi
	rm -rf -- "$WORK" 2>/dev/null || true
}
trap leave EXIT

# The overlay is resolved from the current folder.
cd "${ROOT}"

# substitute <file> <file with the old text> <file with the new text> <output>
#
# Replaces a sequence of lines, found by its text, that has to appear
# exactly once. None means that the file has changed and the patch no
# longer describes it. Two mean that the patch could land in the wrong
# place. Both stop the script.
substitute() {
	awk -v old="$2" -v new="$3" '
		BEGIN {
			nv = 0
			while ((getline line < old) > 0) { nv++; V[nv] = line }
			close(old)
			nn = 0
			while ((getline line < new) > 0) { nn++; N[nn] = line }
			close(new)
			if (nv == 0) { print "test: the text to look for is empty" > "/dev/stderr"; exit 2 }
		}
		{ nl++; L[nl] = $0 }
		END {
			cases = 0
			for (i = 1; i <= nl - nv + 1; i++) {
				ok = 1
				for (j = 1; j <= nv; j++) if (L[i + j - 1] != V[j]) { ok = 0; break }
				if (ok) { cases++; where = i }
			}
			if (cases != 1) {
				printf "test: the text of the mutation is there %d times and not once\n", cases > "/dev/stderr"
				exit 3
			}
			for (i = 1; i < where; i++) print L[i]
			for (j = 1; j <= nn; j++) print N[j]
			for (i = where + nv; i <= nl; i++) print L[i]
		}
	' "$1" > "$4"
}

# The block that mutation A moves, and the two places it goes between.
cat > "${WORK}/a-block.txt" <<'END'
	if len(rd.Entries) > 0 {
		if err := n.storage.AppendEntries(rd.Entries); err != nil {
			return nil, err
		}
	}

END
: > "${WORK}/empty.txt"
cat > "${WORK}/a-anchor.txt" <<'END'
	for _, rs := range rd.ReadStates {
END
cat > "${WORK}/a-anchor-with-block.txt" <<'END'
	if len(rd.Entries) > 0 {
		if err := n.storage.AppendEntries(rd.Entries); err != nil {
			return nil, err
		}
	}

	for _, rs := range rd.ReadStates {
END

# Mutation E takes the first step of processReady to the end of the ones that
# write.
cat > "${WORK}/e-block.txt" <<'END'
	if rd.First != nil {
		if err := n.storage.SaveHardState(*rd.First); err != nil {
			return nil, err
		}
	}
END
cat > "${WORK}/e-late.txt" <<'END'
	rd.Dirty = rd.Dirty || rd.First != nil
END

# Mutation B changes the order inside SaveHardState. The whole block is
# written here because the line `if err := f.Sync(); err != nil {`
# appears twice in that file.
cat > "${WORK}/b-old.txt" <<'END'
	if err := f.Sync(); err != nil {
		_ = f.Close()
		return fmt.Errorf("raft: fsync hard state: %w", err)
	}
	if err := f.Close(); err != nil {
		return fmt.Errorf("raft: close hard state temp: %w", err)
	}
	if err := os.Rename(tmp, filepath.Join(s.dir, hardStateFile)); err != nil {
		return fmt.Errorf("raft: replace hard state: %w", err)
	}
	return fsyncDir(s.open, s.dir)
END
cat > "${WORK}/b-new.txt" <<'END'
	if err := os.Rename(tmp, filepath.Join(s.dir, hardStateFile)); err != nil {
		_ = f.Close()
		return fmt.Errorf("raft: replace hard state: %w", err)
	}
	if err := f.Sync(); err != nil {
		_ = f.Close()
		return fmt.Errorf("raft: fsync hard state: %w", err)
	}
	if err := f.Close(); err != nil {
		return fmt.Errorf("raft: close hard state temp: %w", err)
	}
	return fsyncDir(s.open, s.dir)
END

# Mutation C moves step 1 of checkpointWith after steps 2 and 3. The whole block
# is written here because its error messages make it unique in the file.
cat > "${WORK}/c-old.txt" <<'END'
	// Step 1: snapshot to disk, atomically.
	if err := writeSnapshotWith(dir, snap, open); err != nil {
		return fmt.Errorf("persist: checkpoint snapshot: %w", err)
	}

	// Step 2: point the manifest at the snapshot's watermark, atomically.
	if err := writeManifestWith(dir, Manifest{SnapshotLSN: snapshotLSN}, open); err != nil {
		return fmt.Errorf("persist: checkpoint manifest: %w", err)
	}

	// Step 3: reclaim space by deleting fully-covered WAL segments.
	if err := truncateWALSegments(dir, snapshotLSN, open); err != nil {
		return fmt.Errorf("persist: checkpoint wal truncation: %w", err)
	}
END
cat > "${WORK}/c-new.txt" <<'END'
	// Step 2: point the manifest at the snapshot's watermark, atomically.
	if err := writeManifestWith(dir, Manifest{SnapshotLSN: snapshotLSN}, open); err != nil {
		return fmt.Errorf("persist: checkpoint manifest: %w", err)
	}

	// Step 3: reclaim space by deleting fully-covered WAL segments.
	if err := truncateWALSegments(dir, snapshotLSN, open); err != nil {
		return fmt.Errorf("persist: checkpoint wal truncation: %w", err)
	}

	// Step 1: snapshot to disk, atomically.
	if err := writeSnapshotWith(dir, snap, open); err != nil {
		return fmt.Errorf("persist: checkpoint snapshot: %w", err)
	}
END

# Mutation D changes the order of the last two steps of the same function.
cat > "${WORK}/d-new.txt" <<'END'
	// Step 1: snapshot to disk, atomically.
	if err := writeSnapshotWith(dir, snap, open); err != nil {
		return fmt.Errorf("persist: checkpoint snapshot: %w", err)
	}

	// Step 3: reclaim space by deleting fully-covered WAL segments.
	if err := truncateWALSegments(dir, snapshotLSN, open); err != nil {
		return fmt.Errorf("persist: checkpoint wal truncation: %w", err)
	}

	// Step 2: point the manifest at the snapshot's watermark, atomically.
	if err := writeManifestWith(dir, Manifest{SnapshotLSN: snapshotLSN}, open); err != nil {
		return fmt.Errorf("persist: checkpoint manifest: %w", err)
	}
END

# Mutant A, in two steps: the block is taken out and then put
# before the other place.
substitute "${NODE_GO}" "${WORK}/a-block.txt" "${WORK}/empty.txt" "${WORK}/step1.go"
substitute "${WORK}/step1.go" "${WORK}/a-anchor.txt" "${WORK}/a-anchor-with-block.txt" "${WORK}/node_a.go"

# Mutant B, in one step.
substitute "${STORAGE_GO}" "${WORK}/b-old.txt" "${WORK}/b-new.txt" "${WORK}/storage_b.go"

# Mutant C, in one step.
substitute "${CHECKPOINT_GO}" "${WORK}/c-old.txt" "${WORK}/c-new.txt" "${WORK}/checkpoint_c.go"

# Mutant D, in one step, from the same text.
substitute "${CHECKPOINT_GO}" "${WORK}/c-old.txt" "${WORK}/d-new.txt" "${WORK}/checkpoint_d.go"

# Mutant E, in one step.
substitute "${NODE_GO}" "${WORK}/e-block.txt" "${WORK}/e-late.txt" "${WORK}/node_e.go"

# One canary for each file that is mutated, because an overlay is declared by
# file.
printf 'package naylamp\n\nthis is not Go\n' > "${WORK}/node_canary.go"
printf 'package raft\n\nthis is not Go\n' > "${WORK}/storage_canary.go"
printf 'package persist\n\nthis is not Go\n' > "${WORK}/checkpoint_canary.go"

# Each mutant has to differ from its original.
cmp -s "${NODE_GO}" "${WORK}/node_a.go" && { echo "test: mutant A came out the same as node.go" >&2; exit 1; }
cmp -s "${STORAGE_GO}" "${WORK}/storage_b.go" && { echo "test: mutant B came out the same as storage.go" >&2; exit 1; }
cmp -s "${CHECKPOINT_GO}" "${WORK}/checkpoint_c.go" && { echo "test: mutant C came out the same as checkpoint.go" >&2; exit 1; }
cmp -s "${CHECKPOINT_GO}" "${WORK}/checkpoint_d.go" && { echo "test: mutant D came out the same as checkpoint.go" >&2; exit 1; }
cmp -s "${NODE_GO}" "${WORK}/node_e.go" && { echo "test: mutant E came out the same as node.go" >&2; exit 1; }

overlay() { printf '{"Replace":{"%s":"%s"}}\n' "$1" "$2" > "$3"; }
overlay "${NODE_GO}"       "${WORK}/node_a.go"             "${WORK}/ov_a.json"
overlay "${STORAGE_GO}"    "${WORK}/storage_b.go"          "${WORK}/ov_b.json"
overlay "${CHECKPOINT_GO}" "${WORK}/checkpoint_c.go"       "${WORK}/ov_c.json"
overlay "${CHECKPOINT_GO}" "${WORK}/checkpoint_d.go"       "${WORK}/ov_d.json"
overlay "${NODE_GO}"       "${WORK}/node_e.go"             "${WORK}/ov_e.json"
overlay "${NODE_GO}"       "${WORK}/node_canary.go"       "${WORK}/ov_canary_a.json"
overlay "${STORAGE_GO}"    "${WORK}/storage_canary.go"    "${WORK}/ov_canary_b.json"
overlay "${CHECKPOINT_GO}" "${WORK}/checkpoint_canary.go" "${WORK}/ov_canary_c.json"

PACKAGE=./engine/naylamp/
SELECTOR=TestPowerCutSweep_EveryReplicaStillBoots
SELECTOR_ONE=TestPowerCutSweep_AGroupOfOneStillBoots
PACKAGE_CP=./engine/persist/
SELECTOR_CP=TestCrashInsideCheckpoint_AckedWritesSurvive
LIMIT=900s

# run_in <overlay or empty> <output> <package> <test>: runs it and prints its
# status
run_in() {
	rc=0
	if [ -n "$1" ]; then
		"${GO}" test -overlay "$1" "$3" -run "$4" -count=1 -timeout "${LIMIT}" -v > "$2" 2>&1 || rc=$?
	else
		"${GO}" test "$3" -run "$4" -count=1 -timeout "${LIMIT}" -v > "$2" 2>&1 || rc=$?
	fi
	echo "${rc}"
}

# run_one <overlay or empty> <output>: the same, for the test of engine/naylamp
run_one() { run_in "$1" "$2" "${PACKAGE}" "${SELECTOR}"; }
# The name of a subtest is followed by its time in parentheses, so the pattern
# ends in a space and not at the end of the line.
passes()  { grep -q "^ *--- PASS: ${SELECTOR}/$1 " "$2"; }
fails() { grep -q "^ *--- FAIL: ${SELECTOR}/$1 " "$2"; }

failing=0
row_fails() { echo "$1" >&2; failing=$((failing + 1)); }

# ---- 1. control: the tree as it is leaves the test green ----
rc=$(run_one "" "${WORK}/control.txt")
if [ "${rc}" -eq 0 ] && passes lockstep "${WORK}/control.txt" && passes catching-up "${WORK}/control.txt"; then
	log_row OK; echo "1 control: OK, both scenarios are green on the tree as it is"
else
	log_row FAILING; row_fails "1 control: FAILING, the test is not green on the tree as it is"
	echo "test: stopping here, because the red rows need this one" >&2
	exit 1
fi

# ---- 2. canary: the overlay is in use, in both packages ----
for side in a b; do
	rc=$(run_one "${WORK}/ov_canary_${side}.json" "${WORK}/canary_${side}.txt")
	if [ "${rc}" -ne 0 ] && ! grep -q "^ok " "${WORK}/canary_${side}.txt"; then
		log_row OK; echo "2 canary(${side}): OK, the overlay is in use: a file that is not Go breaks the build"
	else
		log_row FAILING; row_fails "2 canary(${side}): FAILING, the overlay is not in use in that package"
		echo "test: stopping here, because without the overlay the red rows say nothing" >&2
		exit 1
	fi
done

# ---- 3. red A: the order inside processReady ----
rc=$(run_one "${WORK}/ov_a.json" "${WORK}/red_a.txt")
if [ "${rc}" -ne 0 ] && fails catching-up "${WORK}/red_a.txt" && passes lockstep "${WORK}/red_a.txt" \
	&& grep -q "restored commit exceeds restored log" "${WORK}/red_a.txt"; then
	log_row OK; echo "3 red(A): OK, with the entries written last, catching-up fails and lockstep stays green"
else
	log_row FAILING; row_fails "3 red(A): FAILING, with the entries written last, catching-up has to fail and lockstep has to stay green"
fi

# ---- 4. red B: the hard state is renamed before it is synced ----
rc=$(run_one "${WORK}/ov_b.json" "${WORK}/red_b.txt")
if [ "${rc}" -ne 0 ] && fails lockstep "${WORK}/red_b.txt" && fails catching-up "${WORK}/red_b.txt" \
	&& grep -q "corrupt hard state file" "${WORK}/red_b.txt"; then
	log_row OK; echo "4 red(B): OK, with the hard state renamed before it is synced, both scenarios fail"
else
	log_row FAILING; row_fails "4 red(B): FAILING, with the hard state renamed before it is synced, both scenarios have to fail"
fi

# ---- 5. control of the checkpoint, and 6. its canary ----
rc=$(run_in "" "${WORK}/control_cp.txt" "${PACKAGE_CP}" "${SELECTOR_CP}")
if [ "${rc}" -eq 0 ] && grep -q "^--- PASS: ${SELECTOR_CP} " "${WORK}/control_cp.txt"; then
	log_row OK; echo "5 control(cp): OK, the test of the checkpoint is green on the tree as it is"
else
	log_row FAILING; row_fails "5 control(cp): FAILING, the test of the checkpoint is not green on the tree as it is"
	echo "test: stopping here, because the red rows need this one" >&2
	exit 1
fi

rc=$(run_in "${WORK}/ov_canary_c.json" "${WORK}/canary_c.txt" "${PACKAGE_CP}" "${SELECTOR_CP}")
if [ "${rc}" -ne 0 ] && ! grep -q "^ok " "${WORK}/canary_c.txt"; then
	log_row OK; echo "6 canary(c): OK, the overlay is in use in engine/persist"
else
	log_row FAILING; row_fails "6 canary(c): FAILING, the overlay is not in use in engine/persist"
	echo "test: stopping here, because without the overlay the red row says nothing" >&2
	exit 1
fi

# ---- 7. red C: the order of the three steps of checkpointWith ----
#
# A crash then leaves a manifest without its snapshot, and Recover does not open
# the database.
rc=$(run_in "${WORK}/ov_c.json" "${WORK}/red_c.txt" "${PACKAGE_CP}" "${SELECTOR_CP}")
if [ "${rc}" -ne 0 ] && grep -q "^--- FAIL: ${SELECTOR_CP} " "${WORK}/red_c.txt" \
	&& grep -q "recovery refused to open a directory the engine wrote" "${WORK}/red_c.txt"; then
	log_row OK; echo "7 red(C): OK, with the manifest written before its snapshot, the test of the checkpoint fails"
else
	log_row FAILING; row_fails "7 red(C): FAILING, with the manifest written before its snapshot, the test of the checkpoint has to fail"
fi

# ---- 8. red D: the segments go before the manifest ----
#
# A crash then leaves a log that begins after the last manifest, and Recover does
# not open the database.
rc=$(run_in "${WORK}/ov_d.json" "${WORK}/red_d.txt" "${PACKAGE_CP}" "${SELECTOR_CP}")
if [ "${rc}" -ne 0 ] && grep -q "^--- FAIL: ${SELECTOR_CP} " "${WORK}/red_d.txt" \
	&& grep -q "recovery refused to open a directory the engine wrote" "${WORK}/red_d.txt"; then
	log_row OK; echo "8 red(D): OK, with the segments deleted before the manifest is written, the test of the checkpoint fails"
else
	log_row FAILING; row_fails "8 red(D): FAILING, with the segments deleted before the manifest is written, the test of the checkpoint has to fail"
fi

# ---- 9. red E: a new term is saved after its entries ----
#
# A crash between the two leaves a log that is ahead of the hard state, and the
# node does not open.
rc=$(run_in "" "${WORK}/control_one.txt" "${PACKAGE}" "${SELECTOR_ONE}")
rc_e=$(run_in "${WORK}/ov_e.json" "${WORK}/red_e.txt" "${PACKAGE}" "${SELECTOR_ONE}")
if [ "${rc}" -eq 0 ] && grep -q "^--- PASS: ${SELECTOR_ONE} " "${WORK}/control_one.txt" \
	&& [ "${rc_e}" -ne 0 ] && grep -q "^--- FAIL: ${SELECTOR_ONE} " "${WORK}/red_e.txt" \
	&& grep -q "restored log term exceeds hard state term" "${WORK}/red_e.txt"; then
	log_row OK; echo "9 red(E): OK, the test of a group of one is green on the tree as it is, and fails with a new term saved after its entries"
else
	log_row FAILING; row_fails "9 red(E): FAILING, the test of a group of one has to be green on the tree as it is, and to fail with a new term saved after its entries"
fi

n_rows=$(grep -c . "${ROW_LOG}" || true)
n_failing=$(grep -c '^FAILING$' "${ROW_LOG}" || true)
echo "RESULT: ${n_rows} rows, ${n_failing} failing"
# The run is complete once its total is printed. What fails after this line is a
# failure and not an interrupted run.
WHOLE=1
if [ "${n_rows}" -eq 0 ]; then
	echo "test: no row ran, so nothing was tested" >&2
	exit 1
fi
if [ "${n_failing}" -ne "${failing}" ]; then
	echo "test: the log has ${n_failing} failures and the counter ${failing}" >&2
	exit 1
fi
[ "${failing}" -eq 0 ] || { echo "test: ${failing} failed" >&2; exit 1; }
echo "test: the tests are green on the tree as it is and fail under their mutations"
