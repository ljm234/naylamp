#!/bin/sh
# order-guard-test.sh: the red arms of the two tests that defend an order of
# steps, TestPowerCutSweep_EveryReplicaStillBoots in engine/naylamp and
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
#
# Rows 3, 4, 7 and 8 also look for the text of the error, because a shell script
# cannot ask for the identity of an error of Go. If a message is reworded, they
# fail; they do not pass by mistake.
#
# Nothing checks that the rows of this script still fail when they should, and
# the same is true of gate/clean-guard-test.sh. Whoever changes either one has
# to run the red rows by hand.
#
# Usage: ./gate/order-guard-test.sh    (from any folder)
# Exit:  0 if every row holds
#
# It works in a temporary folder that it makes and removes. It runs the
# first test three times and the second one twice; the canaries run nothing,
# since they do not compile.

set -eu

# The first line names the bench, which tells a saved run from a
# text that quotes its rows.
echo "BENCH: order-guard-test"

. "$(dirname "$0")/environment.sh"

GO=${GO:-go}
command -v "${GO}" >/dev/null 2>&1 || { echo "test: cannot find the go command (${GO})" >&2; exit 2; }

AQUI=$(cd "$(dirname "$0")" && pwd)
RAIZ=$(cd "${AQUI}/.." && pwd)
NODE_GO="${RAIZ}/engine/naylamp/node.go"
STORAGE_GO="${RAIZ}/engine/raft/storage.go"
CHECKPOINT_GO="${RAIZ}/engine/persist/checkpoint.go"
for f in "${NODE_GO}" "${STORAGE_GO}" "${CHECKPOINT_GO}"; do
	[ -f "${f}" ] || { echo "test: cannot find ${f}" >&2; exit 2; }
done

CAJON=$(mktemp -d "${TMPDIR:-/tmp}/order-guard-test.XXXXXX")
# Each row leaves a line in ROW_LOG, and the total at the end is counted from
# it. In bash 3.2 a script that stops under set -e or set -u exits through an
# EXIT trap with status 0, so COMPLETO says whether the run reached its total.
ROW_LOG="${CAJON}/bench-rows"
: > "${ROW_LOG}"
anota_fila() { printf '%s\n' "$1" >> "${ROW_LOG}"; }
COMPLETO=0
limpia_y_cierra() {
	if [ "${COMPLETO}" -ne 1 ]; then
		echo "test: stopped before its total, so the rows above are not a result" >&2
		rm -rf -- "$CAJON" 2>/dev/null || true
		exit 1
	fi
	rm -rf -- "$CAJON" 2>/dev/null || true
}
trap limpia_y_cierra EXIT

# The overlay is resolved from the current folder.
cd "${RAIZ}"

# sustituye <file> <file with the old text> <file with the new text> <output>
#
# Replaces a sequence of lines, found by its text, that has to appear
# exactly once. None means that the file has changed and the patch no
# longer describes it. Two mean that the patch could land in the wrong
# place. Both stop the script.
sustituye() {
	awk -v viejo="$2" -v nuevo="$3" '
		BEGIN {
			nv = 0
			while ((getline linea < viejo) > 0) { nv++; V[nv] = linea }
			close(viejo)
			nn = 0
			while ((getline linea < nuevo) > 0) { nn++; N[nn] = linea }
			close(nuevo)
			if (nv == 0) { print "test: the text to look for is empty" > "/dev/stderr"; exit 2 }
		}
		{ nl++; L[nl] = $0 }
		END {
			casos = 0
			for (i = 1; i <= nl - nv + 1; i++) {
				ok = 1
				for (j = 1; j <= nv; j++) if (L[i + j - 1] != V[j]) { ok = 0; break }
				if (ok) { casos++; donde = i }
			}
			if (casos != 1) {
				printf "test: the text of the mutation is there %d times and not once\n", casos > "/dev/stderr"
				exit 3
			}
			for (i = 1; i < donde; i++) print L[i]
			for (j = 1; j <= nn; j++) print N[j]
			for (i = donde + nv; i <= nl; i++) print L[i]
		}
	' "$1" > "$4"
}

# The block that mutation A moves, and the two places it goes between.
cat > "${CAJON}/a-bloque.txt" <<'FIN'
	if len(rd.Entries) > 0 {
		if err := n.storage.AppendEntries(rd.Entries); err != nil {
			return nil, err
		}
	}

FIN
: > "${CAJON}/vacio.txt"
cat > "${CAJON}/a-ancla.txt" <<'FIN'
	for _, rs := range rd.ReadStates {
FIN
cat > "${CAJON}/a-ancla-con-bloque.txt" <<'FIN'
	if len(rd.Entries) > 0 {
		if err := n.storage.AppendEntries(rd.Entries); err != nil {
			return nil, err
		}
	}

	for _, rs := range rd.ReadStates {
FIN

# Mutation B changes the order inside SaveHardState. The whole block is
# written here because the line `if err := f.Sync(); err != nil {`
# appears twice in that file.
cat > "${CAJON}/b-viejo.txt" <<'FIN'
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
FIN
cat > "${CAJON}/b-nuevo.txt" <<'FIN'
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
FIN

# Mutation C moves step 1 of checkpointWith after steps 2 and 3. The whole block
# is written here because its error messages make it unique in the file.
cat > "${CAJON}/c-viejo.txt" <<'FIN'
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
FIN
cat > "${CAJON}/c-nuevo.txt" <<'FIN'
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
FIN

# Mutation D changes the order of the last two steps of the same function.
cat > "${CAJON}/d-nuevo.txt" <<'FIN'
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
FIN

# Mutant A, in two steps: the block is taken out and then put
# before the other place.
sustituye "${NODE_GO}" "${CAJON}/a-bloque.txt" "${CAJON}/vacio.txt" "${CAJON}/paso1.go"
sustituye "${CAJON}/paso1.go" "${CAJON}/a-ancla.txt" "${CAJON}/a-ancla-con-bloque.txt" "${CAJON}/node_a.go"

# Mutant B, in one step.
sustituye "${STORAGE_GO}" "${CAJON}/b-viejo.txt" "${CAJON}/b-nuevo.txt" "${CAJON}/storage_b.go"

# Mutant C, in one step.
sustituye "${CHECKPOINT_GO}" "${CAJON}/c-viejo.txt" "${CAJON}/c-nuevo.txt" "${CAJON}/checkpoint_c.go"

# Mutant D, in one step, from the same text.
sustituye "${CHECKPOINT_GO}" "${CAJON}/c-viejo.txt" "${CAJON}/d-nuevo.txt" "${CAJON}/checkpoint_d.go"

# One canary for each file that is mutated, because an overlay is declared by
# file.
printf 'package naylamp\n\nthis is not Go\n' > "${CAJON}/node_canario.go"
printf 'package raft\n\nthis is not Go\n' > "${CAJON}/storage_canario.go"
printf 'package persist\n\nthis is not Go\n' > "${CAJON}/checkpoint_canario.go"

# Each mutant has to differ from its original.
cmp -s "${NODE_GO}" "${CAJON}/node_a.go" && { echo "test: mutant A came out the same as node.go" >&2; exit 1; }
cmp -s "${STORAGE_GO}" "${CAJON}/storage_b.go" && { echo "test: mutant B came out the same as storage.go" >&2; exit 1; }
cmp -s "${CHECKPOINT_GO}" "${CAJON}/checkpoint_c.go" && { echo "test: mutant C came out the same as checkpoint.go" >&2; exit 1; }
cmp -s "${CHECKPOINT_GO}" "${CAJON}/checkpoint_d.go" && { echo "test: mutant D came out the same as checkpoint.go" >&2; exit 1; }

overlay() { printf '{"Replace":{"%s":"%s"}}\n' "$1" "$2" > "$3"; }
overlay "${NODE_GO}"       "${CAJON}/node_a.go"             "${CAJON}/ov_a.json"
overlay "${STORAGE_GO}"    "${CAJON}/storage_b.go"          "${CAJON}/ov_b.json"
overlay "${CHECKPOINT_GO}" "${CAJON}/checkpoint_c.go"       "${CAJON}/ov_c.json"
overlay "${CHECKPOINT_GO}" "${CAJON}/checkpoint_d.go"       "${CAJON}/ov_d.json"
overlay "${NODE_GO}"       "${CAJON}/node_canario.go"       "${CAJON}/ov_canario_a.json"
overlay "${STORAGE_GO}"    "${CAJON}/storage_canario.go"    "${CAJON}/ov_canario_b.json"
overlay "${CHECKPOINT_GO}" "${CAJON}/checkpoint_canario.go" "${CAJON}/ov_canario_c.json"

PAQUETE=./engine/naylamp/
SELECTOR=TestPowerCutSweep_EveryReplicaStillBoots
PAQUETE_CP=./engine/persist/
SELECTOR_CP=TestCrashInsideCheckpoint_AckedWritesSurvive
PLAZO=900s

# corre_en <overlay or empty> <output> <package> <test>: runs it and prints its
# status
corre_en() {
	rc=0
	if [ -n "$1" ]; then
		"${GO}" test -overlay "$1" "$3" -run "$4" -count=1 -timeout "${PLAZO}" -v > "$2" 2>&1 || rc=$?
	else
		"${GO}" test "$3" -run "$4" -count=1 -timeout "${PLAZO}" -v > "$2" 2>&1 || rc=$?
	fi
	echo "${rc}"
}

# corre <overlay or empty> <output>: the same, for the test of engine/naylamp
corre() { corre_en "$1" "$2" "${PAQUETE}" "${SELECTOR}"; }
# The name of a subtest is followed by its time in parentheses, so the pattern
# ends in a space and not at the end of the line.
paso()  { grep -q "^ *--- PASS: ${SELECTOR}/$1 " "$2"; }
falla() { grep -q "^ *--- FAIL: ${SELECTOR}/$1 " "$2"; }

fallos=0
mal() { echo "$1" >&2; fallos=$((fallos + 1)); }

# ---- 1. control: the tree as it is leaves the test green ----
rc=$(corre "" "${CAJON}/control.txt")
if [ "${rc}" -eq 0 ] && paso lockstep "${CAJON}/control.txt" && paso catching-up "${CAJON}/control.txt"; then
	anota_fila OK; echo "1 control: OK, both scenarios are green on the tree as it is"
else
	anota_fila FAILING; mal "1 control: FAILING, the test is not green on the tree as it is"
	echo "test: stopping here, because the red rows need this one" >&2
	exit 1
fi

# ---- 2. canary: the overlay is in use, in both packages ----
for lado in a b; do
	rc=$(corre "${CAJON}/ov_canario_${lado}.json" "${CAJON}/canario_${lado}.txt")
	if [ "${rc}" -ne 0 ] && ! grep -q "^ok " "${CAJON}/canario_${lado}.txt"; then
		anota_fila OK; echo "2 canary(${lado}): OK, the overlay is in use: a file that is not Go breaks the build"
	else
		anota_fila FAILING; mal "2 canary(${lado}): FAILING, the overlay is not in use in that package"
		echo "test: stopping here, because without the overlay the red rows say nothing" >&2
		exit 1
	fi
done

# ---- 3. red A: the order inside processReady ----
rc=$(corre "${CAJON}/ov_a.json" "${CAJON}/rojo_a.txt")
if [ "${rc}" -ne 0 ] && falla catching-up "${CAJON}/rojo_a.txt" && paso lockstep "${CAJON}/rojo_a.txt" \
	&& grep -q "restored commit exceeds restored log" "${CAJON}/rojo_a.txt"; then
	anota_fila OK; echo "3 red(A): OK, with the entries written last, catching-up fails and lockstep stays green"
else
	anota_fila FAILING; mal "3 red(A): FAILING, with the entries written last, catching-up has to fail and lockstep has to stay green"
fi

# ---- 4. red B: the hard state is renamed before it is synced ----
rc=$(corre "${CAJON}/ov_b.json" "${CAJON}/rojo_b.txt")
if [ "${rc}" -ne 0 ] && falla lockstep "${CAJON}/rojo_b.txt" && falla catching-up "${CAJON}/rojo_b.txt" \
	&& grep -q "corrupt hard state file" "${CAJON}/rojo_b.txt"; then
	anota_fila OK; echo "4 red(B): OK, with the hard state renamed before it is synced, both scenarios fail"
else
	anota_fila FAILING; mal "4 red(B): FAILING, with the hard state renamed before it is synced, both scenarios have to fail"
fi

# ---- 5. control of the checkpoint, and 6. its canary ----
rc=$(corre_en "" "${CAJON}/control_cp.txt" "${PAQUETE_CP}" "${SELECTOR_CP}")
if [ "${rc}" -eq 0 ] && grep -q "^--- PASS: ${SELECTOR_CP} " "${CAJON}/control_cp.txt"; then
	anota_fila OK; echo "5 control(cp): OK, the test of the checkpoint is green on the tree as it is"
else
	anota_fila FAILING; mal "5 control(cp): FAILING, the test of the checkpoint is not green on the tree as it is"
	echo "test: stopping here, because the red rows need this one" >&2
	exit 1
fi

rc=$(corre_en "${CAJON}/ov_canario_c.json" "${CAJON}/canario_c.txt" "${PAQUETE_CP}" "${SELECTOR_CP}")
if [ "${rc}" -ne 0 ] && ! grep -q "^ok " "${CAJON}/canario_c.txt"; then
	anota_fila OK; echo "6 canary(c): OK, the overlay is in use in engine/persist"
else
	anota_fila FAILING; mal "6 canary(c): FAILING, the overlay is not in use in engine/persist"
	echo "test: stopping here, because without the overlay the red row says nothing" >&2
	exit 1
fi

# ---- 7. red C: the order of the three steps of checkpointWith ----
#
# A crash then leaves a manifest without its snapshot, and Recover does not open
# the database.
rc=$(corre_en "${CAJON}/ov_c.json" "${CAJON}/rojo_c.txt" "${PAQUETE_CP}" "${SELECTOR_CP}")
if [ "${rc}" -ne 0 ] && grep -q "^--- FAIL: ${SELECTOR_CP} " "${CAJON}/rojo_c.txt" \
	&& grep -q "recovery refused to open a directory the engine wrote" "${CAJON}/rojo_c.txt"; then
	anota_fila OK; echo "7 red(C): OK, with the manifest written before its snapshot, the test of the checkpoint fails"
else
	anota_fila FAILING; mal "7 red(C): FAILING, with the manifest written before its snapshot, the test of the checkpoint has to fail"
fi

# ---- 8. red D: the segments go before the manifest ----
#
# A crash then leaves a log that begins after the last manifest, and Recover does
# not open the database.
rc=$(corre_en "${CAJON}/ov_d.json" "${CAJON}/rojo_d.txt" "${PAQUETE_CP}" "${SELECTOR_CP}")
if [ "${rc}" -ne 0 ] && grep -q "^--- FAIL: ${SELECTOR_CP} " "${CAJON}/rojo_d.txt" \
	&& grep -q "recovery refused to open a directory the engine wrote" "${CAJON}/rojo_d.txt"; then
	anota_fila OK; echo "8 red(D): OK, with the segments deleted before the manifest is written, the test of the checkpoint fails"
else
	anota_fila FAILING; mal "8 red(D): FAILING, with the segments deleted before the manifest is written, the test of the checkpoint has to fail"
fi

n_filas=$(grep -c . "${ROW_LOG}" || true)
n_falla=$(grep -c '^FAILING$' "${ROW_LOG}" || true)
echo "RESULT: ${n_filas} rows, ${n_falla} failing"
# The run is complete once its total is printed. What fails after this line is a
# failure and not an interrupted run.
COMPLETO=1
if [ "${n_filas}" -eq 0 ]; then
	echo "test: no row ran, so nothing was tested" >&2
	exit 1
fi
if [ "${n_falla}" -ne "${fallos}" ]; then
	echo "test: the log has ${n_falla} failures and the counter ${fallos}" >&2
	exit 1
fi
[ "${fallos}" -eq 0 ] || { echo "test: ${fallos} failed" >&2; exit 1; }
echo "test: both tests are green on the tree as it is and fail under their mutations"
