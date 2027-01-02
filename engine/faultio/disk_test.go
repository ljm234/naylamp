package faultio

import (
	"errors"
	"math/rand/v2"
	"os"
	"path/filepath"
	"strings"
	"syscall"
	"testing"
)

// These tests pin the instrument itself. Every other durability test in the
// tree reads a verdict off this package, so a failure here has to point at the
// injector rather than at whatever engine was being measured with it.

// mustOpen opens path on the disk for appending and fails the test if it cannot.
func mustOpen(t *testing.T, d *Disk, path string) File {
	t.Helper()
	f, err := d.Opener()(path, os.O_CREATE|os.O_WRONLY|os.O_APPEND, 0o600)
	if err != nil {
		t.Fatalf("open %s: %v", path, err)
	}
	return f
}

func mustWrite(t *testing.T, f File, s string) {
	t.Helper()
	if _, err := f.Write([]byte(s)); err != nil {
		t.Fatalf("write %q: %v", s, err)
	}
}

func readFile(t *testing.T, path string) string {
	t.Helper()
	b, err := os.ReadFile(path) //nolint:gosec // path is a test temp dir
	if err != nil {
		t.Fatalf("read %s: %v", path, err)
	}
	return string(b)
}

// TestDisk_CrashKeepsExactlyWhatWasSynced is the assertion the whole package
// exists to support: after a crash the file holds the bytes that were fsynced
// and not one byte more.
func TestDisk_CrashKeepsExactlyWhatWasSynced(t *testing.T) {
	dir := t.TempDir()
	path := filepath.Join(dir, "log")
	d := NewDisk()

	f := mustOpen(t, d, path)
	mustWrite(t, f, "durable-")
	if err := f.Sync(); err != nil {
		t.Fatalf("sync: %v", err)
	}
	mustWrite(t, f, "lost-in-the-power-cut")

	// Before the crash the bytes are on the filesystem, exactly as they would
	// be in the page cache. The instrument does not hide them.
	if got := readFile(t, path); got != "durable-lost-in-the-power-cut" {
		t.Fatalf("write-through broken: file holds %q", got)
	}

	if err := d.Crash(LoseAllUnsynced()); err != nil {
		t.Fatalf("crash: %v", err)
	}
	if got := readFile(t, path); got != "durable-" {
		t.Fatalf("after crash: file holds %q, want %q", got, "durable-")
	}
}

// TestDisk_SecondSyncMovesTheBoundary checks the boundary tracks the last Sync
// and not the first, which is the difference between an instrument and a
// one-shot trick.
func TestDisk_SecondSyncMovesTheBoundary(t *testing.T) {
	dir := t.TempDir()
	path := filepath.Join(dir, "log")
	d := NewDisk()

	f := mustOpen(t, d, path)
	for _, chunk := range []string{"one.", "two.", "three."} {
		mustWrite(t, f, chunk)
		if err := f.Sync(); err != nil {
			t.Fatalf("sync: %v", err)
		}
	}
	mustWrite(t, f, "tail")
	if err := d.Crash(LoseAllUnsynced()); err != nil {
		t.Fatalf("crash: %v", err)
	}
	if got := readFile(t, path); got != "one.two.three." {
		t.Fatalf("after crash: file holds %q", got)
	}
}

// TestDisk_LoseSuffixNeverEatsSyncedBytes runs the seeded policy over many
// draws. The cut may land anywhere in the unsynced region, including inside a
// record, but it may never reach below the last fsync: that is the property
// that makes an acknowledged write safe under this instrument.
func TestDisk_LoseSuffixNeverEatsSyncedBytes(t *testing.T) {
	const synced = "0123456789"
	const unsynced = "abcdefghijklmnop"

	sawPartial := false
	for seed := uint64(1); seed <= 200; seed++ {
		dir := t.TempDir()
		path := filepath.Join(dir, "log")
		d := NewDisk()

		f := mustOpen(t, d, path)
		mustWrite(t, f, synced)
		if err := f.Sync(); err != nil {
			t.Fatalf("seed %d: sync: %v", seed, err)
		}
		mustWrite(t, f, unsynced)

		rng := rand.New(rand.NewPCG(seed, 0)) //nolint:gosec // deterministic draw for a reproducible cut, not security
		if err := d.Crash(LoseSuffixAt(rng)); err != nil {
			t.Fatalf("seed %d: crash: %v", seed, err)
		}

		got := readFile(t, path)
		if len(got) < len(synced) || len(got) > len(synced)+len(unsynced) {
			t.Fatalf("seed %d: survived %d bytes, outside [%d, %d]", seed, len(got), len(synced), len(synced)+len(unsynced))
		}
		if got[:len(synced)] != synced {
			t.Fatalf("seed %d: the fsynced prefix was damaged: %q", seed, got[:len(synced)])
		}
		if want := synced + unsynced[:len(got)-len(synced)]; got != want {
			t.Fatalf("seed %d: survivors are not a prefix: got %q want %q", seed, got, want)
		}
		if len(got) > len(synced) && len(got) < len(synced)+len(unsynced) {
			sawPartial = true
		}
	}
	// Without this the test would pass against a policy that always cut at
	// durable, which is the other policy wearing this one's name.
	if !sawPartial {
		t.Fatal("every seed survived whole or died whole: LoseSuffixAt is not drawing from the unsynced region")
	}
}

// TestDisk_LeaveHoles crashes a file that has some bytes synced and more that
// are not, with one seed after another. What was synced is always there. Of the
// rest, each byte is there or reads as zero, with some before others that are
// there, and the Disk says how many are missing and whether there is a hole.
// The same seed leaves the same file.
func TestDisk_LeaveHoles(t *testing.T) {
	const synced, written = "synced ", 700
	crash := func(seed uint64, cut CutPolicy) (string, *Disk) {
		path := filepath.Join(t.TempDir(), "log")
		d := NewDisk()
		d.LeaveHoles(rand.New(rand.NewPCG(seed, 0))) //nolint:gosec // a seeded generator, for a crash that can be made again
		f := mustOpen(t, d, path)
		mustWrite(t, f, synced)
		if err := f.Sync(); err != nil {
			t.Fatalf("sync: %v", err)
		}
		mustWrite(t, f, strings.Repeat("x", written))
		if err := d.Crash(cut); err != nil {
			t.Fatalf("seed %d: crash: %v", seed, err)
		}
		return readFile(t, path), d
	}
	keepAll := func(_ string, _, size int64) int64 { return size }
	whole, holes, shortest := 0, 0, written
	for seed := uint64(1); seed <= 60; seed++ {
		left, d := crash(seed, keepAll)
		if again, _ := crash(seed, keepAll); again != left {
			t.Fatalf("seed %d leaves two different files", seed)
		}
		rest, ok := strings.CutPrefix(left, synced)
		missing := strings.Count(rest, "\x00")
		hole := missing > 0 && strings.Contains(rest[strings.IndexByte(rest, 0):], "x")
		if !ok || len(rest) != written || missing+strings.Count(rest, "x") != written || d.BytesCut() != int64(missing) || (d.Holes() == 1) != hole {
			t.Fatalf("seed %d: the crash leaves %q and says that it took %d bytes, with %d holes", seed, left, d.BytesCut(), d.Holes())
		}
		if missing == 0 {
			whole++
		}
		if hole {
			holes++
		}
		for _, there := range strings.FieldsFunc(rest, func(r rune) bool { return r == 'x' }) {
			shortest = min(shortest, len(there))
		}
		if left, d := crash(seed, LoseAllUnsynced()); left != synced || d.BytesCut() != written || d.Holes() != 0 {
			t.Fatalf("seed %d: with nothing left of the rest, the file is %q and the crash took %d bytes, with %d holes", seed, left, d.BytesCut(), d.Holes())
		}
	}
	if whole < 5 || holes < 20 || shortest != 1 {
		t.Errorf("of 60 crashes %d left everything and %d left a hole, the shortest of %d bytes; want 5, 20 and one of 1", whole, holes, shortest)
	}
}

// TestDisk_CrashVisitsFilesInSortedOrder is the guard for the sort in Crash.
// The policy records the order it is called in, and the assertion is that
// order. Comparing the bytes of two runs would not do: without the sort both
// would follow the order in which the files were opened, and agree.
func TestDisk_CrashVisitsFilesInSortedOrder(t *testing.T) {
	dir := t.TempDir()
	d := NewDisk()

	// Deliberately created in an order that is neither sorted nor its reverse.
	created := []string{"gamma", "alpha", "epsilon", "beta", "delta"}
	for _, name := range created {
		f := mustOpen(t, d, filepath.Join(dir, name))
		mustWrite(t, f, "synced")
		if err := f.Sync(); err != nil {
			t.Fatalf("sync %s: %v", name, err)
		}
		mustWrite(t, f, "unsynced tail")
	}

	var visited []string
	recording := func(path string, durable, _ int64) int64 {
		visited = append(visited, filepath.Base(path))
		return durable
	}
	if err := d.Crash(recording); err != nil {
		t.Fatalf("crash: %v", err)
	}

	want := []string{"alpha", "beta", "delta", "epsilon", "gamma"}
	if len(visited) != len(want) {
		t.Fatalf("the policy saw %d files, want %d: %v", len(visited), len(want), visited)
	}
	for i := range want {
		if visited[i] != want[i] {
			t.Fatalf("the policy was called in order %v, want %v", visited, want)
		}
	}
}

// TestDisk_SameSeedSameCuts is the end-to-end half: one seed, one set of bytes,
// every time. Both runs open their files in the same order, so the guard for the
// sort is the test above and not this one.
func TestDisk_SameSeedSameCuts(t *testing.T) {
	run := func(seed uint64) []string {
		dir := t.TempDir()
		d := NewDisk()
		names := []string{"alpha", "beta", "gamma", "delta", "epsilon"}
		for _, name := range names {
			f := mustOpen(t, d, filepath.Join(dir, name))
			mustWrite(t, f, "synced-part")
			if err := f.Sync(); err != nil {
				t.Fatalf("sync %s: %v", name, err)
			}
			mustWrite(t, f, "unsynced-tail-of-some-length")
		}
		rng := rand.New(rand.NewPCG(seed, 0)) //nolint:gosec // deterministic draw for a reproducible cut, not security
		if err := d.Crash(LoseSuffixAt(rng)); err != nil {
			t.Fatalf("crash: %v", err)
		}
		out := make([]string, 0, len(names))
		for _, name := range names {
			out = append(out, readFile(t, filepath.Join(dir, name)))
		}
		return out
	}

	first, second := run(7), run(7)
	for i := range first {
		if first[i] != second[i] {
			t.Fatalf("file %d differs between runs of the same seed: %q vs %q", i, first[i], second[i])
		}
	}
	if run(7)[0] == run(8)[0] && run(7)[1] == run(8)[1] && run(7)[2] == run(8)[2] {
		t.Fatal("seeds 7 and 8 produced the same cuts on three files: the seed is not reaching the policy")
	}
}

// TestDisk_RefusesWorkAfterTheCrash keeps a test from carrying on inside a
// machine that is gone.
func TestDisk_RefusesWorkAfterTheCrash(t *testing.T) {
	dir := t.TempDir()
	path := filepath.Join(dir, "log")
	d := NewDisk()

	f := mustOpen(t, d, path)
	mustWrite(t, f, "before")
	if err := d.Crash(LoseAllUnsynced()); err != nil {
		t.Fatalf("crash: %v", err)
	}
	if !d.Crashed() {
		t.Fatal("Crashed reports false after a crash")
	}
	if _, err := f.Write([]byte("after")); !errors.Is(err, ErrPowerLost) {
		t.Fatalf("write after crash returned %v, want ErrPowerLost", err)
	}
	if err := f.Sync(); !errors.Is(err, ErrPowerLost) {
		t.Fatalf("sync after crash returned %v, want ErrPowerLost", err)
	}
	if _, err := d.Opener()(filepath.Join(dir, "another"), os.O_CREATE|os.O_WRONLY, 0o600); !errors.Is(err, ErrPowerLost) {
		t.Fatalf("open after crash returned %v, want ErrPowerLost", err)
	}
	if err := d.Crash(LoseAllUnsynced()); !errors.Is(err, ErrPowerLost) {
		t.Fatalf("second crash returned %v, want ErrPowerLost", err)
	}
	if err := f.Close(); err != nil {
		t.Fatalf("close after crash returned %v, want nil", err)
	}
}

// TestDisk_ArmedCrashFiresMidStream covers the window that matters. The write
// that trips the crash succeeds, because it did reach the page cache. The fsync
// that would have made it durable is the first thing to fail.
func TestDisk_ArmedCrashFiresMidStream(t *testing.T) {
	dir := t.TempDir()
	path := filepath.Join(dir, "log")
	d := NewDisk()

	f := mustOpen(t, d, path)
	mustWrite(t, f, "first.")
	if err := f.Sync(); err != nil {
		t.Fatalf("sync: %v", err)
	}
	if err := d.ArmCrashAfter(1, LoseAllUnsynced()); err != nil {
		t.Fatalf("arm: %v", err)
	}

	n, err := f.Write([]byte("second."))
	if err != nil {
		t.Fatalf("the write that trips the crash reported %v, want success", err)
	}
	if n != len("second.") {
		t.Fatalf("the tripping write reported %d bytes, want %d", n, len("second."))
	}
	if !d.Crashed() {
		t.Fatal("the armed crash did not fire")
	}
	if err := f.Sync(); !errors.Is(err, ErrPowerLost) {
		t.Fatalf("the fsync after the crash returned %v, want ErrPowerLost", err)
	}
	if got := readFile(t, path); got != "first." {
		t.Fatalf("after the armed crash: file holds %q, want %q", got, "first.")
	}
	if d.Writes() != 2 {
		t.Fatalf("Writes reports %d, want 2", d.Writes())
	}
}

// TestDisk_ArmingRejectsANonPositiveCount keeps a caller from arming a crash
// that silently never fires, which would turn a durability test green by
// removing the fault rather than surviving it.
func TestDisk_ArmingRejectsANonPositiveCount(t *testing.T) {
	d := NewDisk()
	if err := d.ArmCrashAfter(0, LoseAllUnsynced()); err == nil {
		t.Fatal("arming with a count of zero was accepted")
	}
	if d.Crashed() {
		t.Fatal("a rejected arming crashed the disk")
	}
}

// TestDisk_RejectsACutBelowTheFsync guards the one thing a policy must never
// do. Eating fsynced bytes would model a filesystem that loses acknowledged
// data, and a green obtained that way would be about a different claim.
func TestDisk_RejectsACutBelowTheFsync(t *testing.T) {
	dir := t.TempDir()
	path := filepath.Join(dir, "log")
	d := NewDisk()

	f := mustOpen(t, d, path)
	mustWrite(t, f, "0123456789")
	if err := f.Sync(); err != nil {
		t.Fatalf("sync: %v", err)
	}
	rogue := func(_ string, durable, _ int64) int64 { return durable - 1 }
	if err := d.Crash(rogue); err == nil {
		t.Fatal("a cut below the fsync boundary was accepted")
	}
	if got := readFile(t, path); got != "0123456789" {
		t.Fatalf("the rejected cut still damaged the file: %q", got)
	}
}

// TestDisk_TruncatingOpenIsNotDurable covers the temp files in the snapshot,
// manifest and hard state paths: a truncation nobody fsynced is worth as much
// as a write nobody fsynced.
func TestDisk_TruncatingOpenIsNotDurable(t *testing.T) {
	dir := t.TempDir()
	path := filepath.Join(dir, "temp")
	if err := os.WriteFile(path, []byte("stale content from a previous life"), 0o600); err != nil {
		t.Fatalf("seed the file: %v", err)
	}
	d := NewDisk()
	f, err := d.Opener()(path, os.O_CREATE|os.O_WRONLY|os.O_TRUNC, 0o600)
	if err != nil {
		t.Fatalf("open: %v", err)
	}
	mustWrite(t, f, "fresh")
	if err := d.Crash(LoseAllUnsynced()); err != nil {
		t.Fatalf("crash: %v", err)
	}
	if got := readFile(t, path); got != "" {
		t.Fatalf("after crash: temp file holds %q, want empty", got)
	}
}

// TestDisk_ReplacingAFileTwiceIsNotDurable replaces a file the way the hard state
// is replaced, by writing a temporary file, syncing it and renaming it into
// place, and then writes the temporary file once more without syncing it. The
// second replacement frees the inode of the first file, and the file system can
// give it to the next temporary file. That one still has nothing synced.
func TestDisk_ReplacingAFileTwiceIsNotDurable(t *testing.T) {
	dir := t.TempDir()
	path, tmp := filepath.Join(dir, "state"), filepath.Join(dir, "state.tmp")
	d := NewDisk()
	write := func(content string) File {
		f, err := d.Opener()(tmp, os.O_CREATE|os.O_WRONLY|os.O_TRUNC, 0o600)
		if err != nil {
			t.Fatalf("open: %v", err)
		}
		mustWrite(t, f, content)
		return f
	}
	for _, content := range []string{"first", "second", "third!"} {
		f := write(content)
		if err := f.Sync(); err != nil {
			t.Fatalf("sync: %v", err)
		}
		if err := f.Close(); err != nil {
			t.Fatalf("close: %v", err)
		}
		if err := os.Rename(tmp, path); err != nil {
			t.Fatalf("rename: %v", err)
		}
	}
	write("fourth")
	if err := d.Crash(LoseAllUnsynced()); err != nil {
		t.Fatalf("crash: %v", err)
	}
	if got := readFile(t, tmp); got != "" {
		t.Fatalf("after the crash the temporary file holds %q, and nobody synced it", got)
	}
	if got := readFile(t, path); got != "third!" {
		t.Fatalf("after the crash the file holds %q, want the last content that was synced", got)
	}
}

// TestDisk_TruncatingAKnownFileIsNotDurable opens with O_TRUNC a file that the
// Disk already synced, and writes it again without syncing it.
func TestDisk_TruncatingAKnownFileIsNotDurable(t *testing.T) {
	path := filepath.Join(t.TempDir(), "file")
	d := NewDisk()
	f := mustOpen(t, d, path)
	mustWrite(t, f, "synced")
	if err := f.Sync(); err != nil {
		t.Fatalf("sync: %v", err)
	}
	again, err := d.Opener()(path, os.O_CREATE|os.O_WRONLY|os.O_TRUNC, 0o600)
	if err != nil {
		t.Fatalf("open: %v", err)
	}
	mustWrite(t, again, "not synced")
	if err := d.Crash(LoseAllUnsynced()); err != nil {
		t.Fatalf("crash: %v", err)
	}
	if got := readFile(t, path); got != "" {
		t.Fatalf("after the crash the file holds %q, and nobody synced it", got)
	}
}

// TestDisk_ReopenDoesNotLaunderUnsyncedBytes stops the boundary from being
// reset upward by the act of reopening: bytes an earlier handle never made
// durable do not become durable because a later handle found them on disk.
func TestDisk_ReopenDoesNotLaunderUnsyncedBytes(t *testing.T) {
	dir := t.TempDir()
	path := filepath.Join(dir, "log")
	d := NewDisk()

	f := mustOpen(t, d, path)
	mustWrite(t, f, "synced")
	if err := f.Sync(); err != nil {
		t.Fatalf("sync: %v", err)
	}
	mustWrite(t, f, "never-synced")
	if err := f.Close(); err != nil {
		t.Fatalf("close: %v", err)
	}

	f2 := mustOpen(t, d, path)
	mustWrite(t, f2, "-more")
	if err := d.Crash(LoseAllUnsynced()); err != nil {
		t.Fatalf("crash: %v", err)
	}
	if got := readFile(t, path); got != "synced" {
		t.Fatalf("after crash: file holds %q, want %q", got, "synced")
	}
}

// TestDisk_RenamedAwayFileIsNotAnError covers the atomic-write pattern the tree
// uses for snapshots, manifests and hard state: write to a temp path, fsync it,
// rename it into place. The temp path is gone by crash time, which is the
// pattern working rather than a fault.
func TestDisk_RenamedAwayFileIsNotAnError(t *testing.T) {
	dir := t.TempDir()
	tmp := filepath.Join(dir, "MANIFEST.tmp")
	final := filepath.Join(dir, "MANIFEST")
	d := NewDisk()

	f, err := d.Opener()(tmp, os.O_CREATE|os.O_WRONLY|os.O_TRUNC, 0o600)
	if err != nil {
		t.Fatalf("open: %v", err)
	}
	mustWrite(t, f, "committed")
	if err := f.Sync(); err != nil {
		t.Fatalf("sync: %v", err)
	}
	if err := f.Close(); err != nil {
		t.Fatalf("close: %v", err)
	}
	if err := os.Rename(tmp, final); err != nil {
		t.Fatalf("rename: %v", err)
	}

	if err := d.Crash(LoseAllUnsynced()); err != nil {
		t.Fatalf("crash over a renamed-away temp: %v", err)
	}
	if got := readFile(t, final); got != "committed" {
		t.Fatalf("the renamed file holds %q, want %q", got, "committed")
	}
}

// TestDisk_FollowsAFileThroughARename checks that a file is found at crash time
// after it was renamed. The hard state, the snapshots and the manifest are
// replaced by writing a temporary file, syncing it and renaming it into place.
// A Disk that went by the first name would skip them, and a missing fsync in
// raft.SaveHardState would not show.
func TestDisk_FollowsAFileThroughARename(t *testing.T) {
	for _, tc := range []struct {
		name  string
		sync  bool
		final string
	}{
		{"fsynced before the rename survives", true, "committed"},
		{"not fsynced before the rename does not", false, ""},
	} {
		t.Run(tc.name, func(t *testing.T) {
			dir := t.TempDir()
			tmp := filepath.Join(dir, "state.tmp")
			final := filepath.Join(dir, "state")
			d := NewDisk()

			f, err := d.Opener()(tmp, os.O_CREATE|os.O_WRONLY|os.O_TRUNC, 0o600)
			if err != nil {
				t.Fatalf("open: %v", err)
			}
			mustWrite(t, f, "committed")
			if tc.sync {
				if serr := f.Sync(); serr != nil {
					t.Fatalf("sync: %v", serr)
				}
			}
			if cerr := f.Close(); cerr != nil {
				t.Fatalf("close: %v", cerr)
			}
			if rerr := os.Rename(tmp, final); rerr != nil {
				t.Fatalf("rename: %v", rerr)
			}

			if cerr := d.Crash(LoseAllUnsynced()); cerr != nil {
				t.Fatalf("crash: %v", cerr)
			}
			if got := readFile(t, final); got != tc.final {
				t.Fatalf("after the crash the renamed file holds %q, want %q", got, tc.final)
			}
		})
	}
}

// TestDisk_CutPathsNamesOnlyWhatItCut checks the accessor that tells a
// cluster test where its fault landed. A file that was visited and not
// cut must not be in it.
func TestDisk_CutPathsNamesOnlyWhatItCut(t *testing.T) {
	dir := t.TempDir()
	clean := filepath.Join(dir, "aaa-fully-synced")
	dirty := filepath.Join(dir, "zzz-has-a-tail")
	d := NewDisk()

	cf := mustOpen(t, d, clean)
	mustWrite(t, cf, "all of this crossed the barrier")
	if err := cf.Sync(); err != nil {
		t.Fatalf("sync: %v", err)
	}

	df := mustOpen(t, d, dirty)
	mustWrite(t, df, "synced")
	if err := df.Sync(); err != nil {
		t.Fatalf("sync: %v", err)
	}
	mustWrite(t, df, "and this did not")

	if err := d.Crash(LoseAllUnsynced()); err != nil {
		t.Fatalf("crash: %v", err)
	}

	got := d.CutPaths()
	if len(got) != 1 || filepath.Base(got[0]) != "zzz-has-a-tail" {
		t.Fatalf("CutPaths reports %v, want only the file that lost bytes", got)
	}
	if n := d.BytesCut(); n != int64(len("and this did not")) {
		t.Fatalf("BytesCut reports %d, want %d", n, len("and this did not"))
	}
}

// TestDisk_AFailedBarrierDoesNotMoveTheMark pins what the comment of
// diskFile.Sync promises. A mark that advanced on a failed fsync would call
// unsynced bytes durable, on exactly the EIO or ENOSPC the promise is about.
//
// It substitutes the Disk's barrier and does not break the descriptor. With the
// file closed from under the handle the Stat fails too, and Sync returns before
// it reaches the line under test.
func TestDisk_AFailedBarrierDoesNotMoveTheMark(t *testing.T) {
	dir := t.TempDir()
	path := filepath.Join(dir, "log")
	d := NewDisk()

	f := mustOpen(t, d, path)
	mustWrite(t, f, "this much crossed")
	if err := f.Sync(); err != nil {
		t.Fatalf("sync: %v", err)
	}
	mustWrite(t, f, " and this much did not")

	// From here the medium refuses. The file is otherwise healthy, so Stat keeps
	// answering and the only thing that fails is the barrier itself.
	sick := errors.New("the medium refused the barrier")
	d.barrier = func(*os.File) error { return sick }

	if err := f.Sync(); !errors.Is(err, sick) {
		t.Fatalf("sync returned %v, want the barrier's own failure", err)
	}

	if err := d.Crash(LoseAllUnsynced()); err != nil {
		t.Fatalf("crash: %v", err)
	}
	if got := readFile(t, path); got != "this much crossed" {
		t.Fatalf("a failed barrier moved the durable mark: the file kept %q", got)
	}
}

// TestDisk_UnlinkedFileIsSkipped covers the branch that decides what a crash
// does about a file which is no longer there. A checkpoint reclaiming a covered
// segment leaves nothing to cut, and treating that as a fault would turn routine
// space reclamation into a failed crash.
//
// It exists because the branch had no test and the mutation that claimed to
// cover it did not compile, so the harness scored a build failure as a red. A
// red that any test name produces is not evidence about any of them.
//
// Remove the guard and this fails as a panic rather than as an assertion, since
// resolve returns a nil FileInfo for a file that is gone and the size read below
// it dereferences that nil. The panic names disk.go, so it points where it
// should, and saying it here is cheaper than leaving the next reader to wonder
// whether a crashing test counts.
func TestDisk_UnlinkedFileIsSkipped(t *testing.T) {
	dir := t.TempDir()
	gone := filepath.Join(dir, "reclaimed")
	kept := filepath.Join(dir, "still-here")
	d := NewDisk()

	gf := mustOpen(t, d, gone)
	mustWrite(t, gf, "synced")
	if err := gf.Sync(); err != nil {
		t.Fatalf("sync: %v", err)
	}
	mustWrite(t, gf, "a tail nobody will ever read")
	if err := gf.Close(); err != nil {
		t.Fatalf("close: %v", err)
	}
	if err := os.Remove(gone); err != nil {
		t.Fatalf("reclaim: %v", err)
	}

	kf := mustOpen(t, d, kept)
	mustWrite(t, kf, "synced")
	if err := kf.Sync(); err != nil {
		t.Fatalf("sync: %v", err)
	}
	mustWrite(t, kf, "and this did not")

	if err := d.Crash(LoseAllUnsynced()); err != nil {
		t.Fatalf("a crash over a reclaimed file reported %v, want success", err)
	}
	if _, err := os.Stat(gone); !os.IsNotExist(err) {
		t.Fatalf("the reclaimed file came back: %v", err)
	}
	if got := readFile(t, kept); got != "synced" {
		t.Fatalf("the surviving file was not cut: it holds %q", got)
	}
	for _, p := range d.CutPaths() {
		if filepath.Base(p) == "reclaimed" {
			t.Fatalf("CutPaths names a file that no longer exists: %v", d.CutPaths())
		}
	}
}

// TestDisk_LoseNames creates three files, syncs what is inside them, and syncs the
// folder after the first two. On a disk that loses names, a crash takes the third
// one whole, and on any other it keeps it.
func TestDisk_LoseNames(t *testing.T) {
	for _, loses := range []bool{true, false} {
		dir := t.TempDir()
		d := NewDisk()
		if loses {
			d.LoseNames()
		}
		write := func(name string) {
			f := mustOpen(t, d, filepath.Join(dir, name))
			mustWrite(t, f, name)
			if err := f.Sync(); err != nil {
				t.Fatalf("sync %s: %v", name, err)
			}
		}
		write("before.tmp")
		if err := os.Rename(filepath.Join(dir, "before.tmp"), filepath.Join(dir, "before")); err != nil {
			t.Fatalf("rename: %v", err)
		}
		write("before2")
		folder, err := d.Opener()(dir, os.O_RDONLY, 0)
		if err != nil {
			t.Fatalf("open the folder: %v", err)
		}
		if err := folder.Sync(); err != nil {
			t.Fatalf("sync the folder: %v", err)
		}
		if err := folder.Close(); err != nil {
			t.Fatalf("close the folder: %v", err)
		}
		write("after")
		if got := d.Writes(); got != 3 {
			t.Fatalf("%d writes, want 3: the folder counts as none", got)
		}
		if err := d.Crash(LoseAllUnsynced()); err != nil {
			t.Fatalf("crash: %v", err)
		}
		for _, name := range []string{"before", "before2"} {
			if got := readFile(t, filepath.Join(dir, name)); got == "" {
				t.Fatalf("%s came back empty", name)
			}
		}
		_, err = os.Stat(filepath.Join(dir, "after"))
		if gone := errors.Is(err, os.ErrNotExist); gone != loses {
			t.Fatalf("the file whose folder was not synced is gone: %v, want %v", gone, loses)
		}
		if named := len(d.CutPaths()) == 1; named != loses {
			t.Fatalf("CutPaths is %v", d.CutPaths())
		}
	}
}

// TestOSOpener_ReturnsTheFileItself asks what the value is and not what it is not,
// so that any wrapper in the production path is noticed.
func TestOSOpener_ReturnsTheFileItself(t *testing.T) {
	f, err := OSOpener(filepath.Join(t.TempDir(), "file"), os.O_CREATE|os.O_WRONLY, 0o600)
	if err != nil {
		t.Fatalf("open: %v", err)
	}
	defer func() { _ = f.Close() }()
	if _, plain := f.(*os.File); !plain {
		t.Fatalf("OSOpener gave a %T and not the *os.File itself", f)
	}
}

// TestDisk_LoseNamesUndoesWhatWasNotSynced replaces a file and removes another,
// both there before the Disk. The policy says whether each name stays or goes back,
// and after a sync of the folder it is not asked.
func TestDisk_LoseNamesUndoesWhatWasNotSynced(t *testing.T) {
	keepNames := func(_ string, _, size int64) int64 { return size }
	for _, c := range []struct {
		name     string
		synced   bool
		cut      CutPolicy
		replaced string // what is in the file that was replaced
		removed  bool   // the other one is gone
	}{
		{"undone", false, LoseAllUnsynced(), "old", false},
		{"kept", false, keepNames, "new", true},
		{"synced", true, LoseAllUnsynced(), "new", true},
	} {
		dir := t.TempDir()
		replaced, removed, tmp := filepath.Join(dir, "replaced"), filepath.Join(dir, "removed"), filepath.Join(dir, "tmp")
		for _, path := range []string{replaced, removed} {
			if err := os.WriteFile(path, []byte("old"), 0o600); err != nil {
				t.Fatalf("%s: write %s: %v", c.name, path, err)
			}
		}
		d := NewDisk()
		d.LoseNames()
		f := mustOpen(t, d, tmp)
		mustWrite(t, f, "new")
		if err := errors.Join(f.Sync(), f.Close(), os.Rename(tmp, replaced), os.Remove(removed)); err != nil {
			t.Fatalf("%s: %v", c.name, err)
		}
		if c.synced {
			folder, err := d.Opener()(dir, os.O_RDONLY, 0)
			if err != nil {
				t.Fatalf("%s: open the folder: %v", c.name, err)
			}
			if err := errors.Join(folder.Sync(), folder.Close()); err != nil {
				t.Fatalf("%s: sync the folder: %v", c.name, err)
			}
		}
		if err := d.Crash(c.cut); err != nil {
			t.Fatalf("%s: crash: %v", c.name, err)
		}
		if got := readFile(t, replaced); got != c.replaced {
			t.Errorf("%s: the file that was replaced has %q, want %q", c.name, got, c.replaced)
		}
		if _, err := os.Stat(removed); errors.Is(err, os.ErrNotExist) != c.removed {
			t.Errorf("%s: the file that was removed: %v", c.name, err)
		}
		if _, err := os.Stat(tmp); !errors.Is(err, os.ErrNotExist) {
			t.Errorf("%s: the temporary name is there: %v", c.name, err)
		}
	}
}

// TestKilledAtSync kills a process at its second sync. The next one reads all that
// was written, and a crash of the machine takes what was not synced.
func TestKilledAtSync(t *testing.T) {
	path := filepath.Join(t.TempDir(), "log")
	d := NewDisk()
	syncs := 0
	open := KilledAtSync(d.Opener(), func() bool { syncs++; return syncs > 1 })
	f, err := open(path, os.O_CREATE|os.O_WRONLY, 0o600)
	if err != nil {
		t.Fatalf("open: %v", err)
	}
	mustWrite(t, f, "synced")
	if err := f.Sync(); err != nil {
		t.Fatalf("first sync: %v", err)
	}
	mustWrite(t, f, " and not")
	if err := f.Sync(); !errors.Is(err, ErrKilled) {
		t.Fatalf("second sync: %v, want ErrKilled", err)
	}
	if got := readFile(t, path); got != "synced and not" {
		t.Fatalf("the next process reads %q", got)
	}
	if err := d.Crash(LoseAllUnsynced()); err != nil {
		t.Fatalf("crash: %v", err)
	}
	if got := readFile(t, path); got != "synced" {
		t.Fatalf("after the crash there is %q", got)
	}
}

// TestMakeDir_ANewFolderIsNotLost makes a folder inside another new one, syncs a
// file there, and cuts the power. With os.MkdirAll in the place of MakeDir the two
// folders are gone, and the file with them.
func TestMakeDir_ANewFolderIsNotLost(t *testing.T) {
	for _, durable := range []bool{true, false} {
		outer := filepath.Join(t.TempDir(), "outer")
		inner := filepath.Join(outer, "inner")
		d := NewDisk()
		d.LoseNames(outer, inner)
		mkdir := os.MkdirAll
		if durable {
			mkdir = func(dir string, perm os.FileMode) error { return MakeDir(d.Opener(), dir, perm) }
		}
		if err := mkdir(inner, 0o700); err != nil {
			t.Fatalf("make %s: %v", inner, err)
		}
		f := mustOpen(t, d, filepath.Join(inner, "file"))
		mustWrite(t, f, "synced")
		if err := f.Sync(); err != nil {
			t.Fatalf("sync the file: %v", err)
		}
		if err := SyncDir(d.Opener(), inner); err != nil {
			t.Fatalf("sync its folder: %v", err)
		}
		if err := d.Crash(LoseAllUnsynced()); err != nil {
			t.Fatalf("crash: %v", err)
		}
		_, err := os.Stat(outer)
		if there := err == nil; there != durable {
			t.Fatalf("the new folder is there: %v, want %v", there, durable)
		}
		if durable && readFile(t, filepath.Join(inner, "file")) != "synced" {
			t.Fatal("the file came back without what was synced")
		}
	}
}

// TestMakeDir_GoesOnWhereAnotherEnded ends a first call at each of its syncs, as
// a process that is killed there, and makes the same folder again. The names
// that the first one did not sync have to be durable after the second.
func TestMakeDir_GoesOnWhereAnotherEnded(t *testing.T) {
	const folders = 3
	for ends := range folders {
		dir := t.TempDir()
		var fresh []string
		for range folders {
			dir = filepath.Join(dir, "new")
			fresh = append(fresh, dir)
		}
		d := NewDisk()
		d.LoseNames(fresh...)
		syncs := 0
		err := MakeDir(KilledAtSync(d.Opener(), func() bool { syncs++; return syncs > ends }), dir, 0o700)
		if !errors.Is(err, ErrKilled) {
			t.Fatalf("the first call did not end at sync %d: %v", ends+1, err)
		}
		if err := MakeDir(d.Opener(), dir, 0o700); err != nil {
			t.Fatalf("the second call: %v", err)
		}
		if err := d.Crash(LoseAllUnsynced()); err != nil {
			t.Fatalf("crash: %v", err)
		}
		if _, err := os.Stat(dir); err != nil {
			t.Fatalf("the first call ended at sync %d, and a folder is lost: %v", ends+1, err)
		}
	}
}

// badSync is a file whose sync fails.
type badSync struct {
	File
	err error
}

func (f badSync) Sync() error { return f.err }

// TestMakeDir_AHolderThatCannotBeSynced gives a folder that is there and whose
// holder answers with an error. The ones that say that it cannot be synced here
// are let go, and the one of a disk that fails is not.
func TestMakeDir_AHolderThatCannotBeSynced(t *testing.T) {
	for _, c := range []struct {
		opened, synced error
		fails          bool
	}{
		{opened: syscall.EACCES},
		{synced: syscall.EINVAL},
		{synced: syscall.ENOTSUP},
		{synced: syscall.EIO, fails: true},
	} {
		err := MakeDir(func(path string, flag int, perm os.FileMode) (File, error) {
			if c.opened != nil {
				return nil, &os.PathError{Op: "open", Path: path, Err: c.opened}
			}
			f, err := OSOpener(path, flag, perm)
			return badSync{f, &os.PathError{Op: "sync", Path: path, Err: c.synced}}, err
		}, t.TempDir(), 0o700)
		if fails := err != nil; fails != c.fails {
			t.Errorf("open says %v and sync %v: MakeDir gives %v", c.opened, c.synced, err)
		}
	}
}
