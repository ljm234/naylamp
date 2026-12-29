package persist

import (
	"bufio"
	"fmt"
	"io"
	"maps"
	"math"
	"math/rand/v2"
	"os"
	"os/exec"
	"slices"
	"strconv"
	"strings"
	"testing"
	"time"

	"naylamp/engine/faultio"
	"naylamp/engine/vector"
)

// TestPower_Write and TestPower_Check are the two halves of a loss of power on a
// real machine. gate/persist.sh runs the first on a host, cuts the power while it
// writes, and runs the second once the host is back. Without these variables
// both are skipped.
//
// The operations come from a seed, so the second half knows every one of them.
// It asks the database how many it holds, and takes no other state than the one
// that so many leave. How many were acknowledged is told from outside the host,
// where each acknowledgement was read before the power went.
const (
	powerDirVar   = "NAYLAMP_POWER_DIR"   // the folder of the database
	powerSeedVar  = "NAYLAMP_POWER_SEED"  // the seed of the operations
	powerFsyncVar = "NAYLAMP_POWER_FSYNC" // always, or never for the red arm
	powerAckedVar = "NAYLAMP_POWER_ACKED" // the last operation seen acknowledged
)

const (
	powerIDs        = 300 // the ids that the operations use, so most writes replace a vector
	powerDim        = 32  // the dimension of the vectors
	powerCheckpoint = 25  // the operations between two checkpoints
)

// powerArm is how the database is opened and used in each arm.
type powerArm struct {
	policy      FsyncPolicy
	segment     int64  // the bytes of a log file
	checkpoints uint64 // the last operation that has a checkpoint after it
}

// A log file of the green arm has some 12 records, so a cut can fall between two
// files, or while a checkpoint deletes some. In the red arm nothing is synced
// after operation 100, so what a cut takes is everything since then.
var powerArms = map[string]powerArm{
	"always": {FsyncAlways, 2 << 10, math.MaxUint64},
	"never":  {FsyncNever, defaultSegmentBytes, 100},
}

// powerOps gives the operations of a seed one after another, and keeps the state
// that they leave: for each id that is there, the operation that wrote it. The ids
// go from 1 to ids.
type powerOps struct {
	seed, ids uint64
	n         uint64
	rng       *rand.Rand
	at        map[uint64]uint64
}

func newPowerOps(seed, ids uint64) *powerOps {
	return &powerOps{seed: seed, ids: ids, rng: rand.New(rand.NewPCG(seed, 0)), at: make(map[uint64]uint64)} //nolint:gosec // the operations have to be the same in both halves, not secret
}

// next gives the following operation: an upsert, or a delete when there is no
// vector. Only an id that is there is deleted.
func (o *powerOps) next() (id uint64, data []float32) {
	o.n++
	id = 1 + o.rng.Uint64N(o.ids)
	if _, there := o.at[id]; there && o.rng.IntN(4) == 0 {
		delete(o.at, id)
		return id, nil
	}
	o.at[id] = o.n
	return id, powerVector(o.seed, o.n)
}

// powerVector is the vector that operation n of a seed writes.
func powerVector(seed, n uint64) []float32 {
	return randData(rand.New(rand.NewPCG(seed, n)), powerDim) //nolint:gosec // as above
}

// powerWrite opens the database, runs the operations from the first one for as
// long as more says, and says each one after it is acknowledged. It does not
// close it, because a cut does not either.
func (a powerArm) powerWrite(dir string, seed uint64, open faultio.Opener, say func(what string, n uint64), more func(n uint64) bool) error {
	db, err := openWith(dir, vector.CosineDistance, a.policy, seed, DefaultCompactionPolicy, open)
	if err != nil {
		return err
	}
	db.wal.segmentBytes = a.segment
	ops := newPowerOps(seed, powerIDs)
	for more(ops.n) {
		id, data := ops.next()
		if data == nil {
			err = db.Delete(id)
		} else {
			err = db.Upsert(vector.Vector{ID: id, Data: data})
		}
		if err != nil {
			return fmt.Errorf("operation %d: %w", ops.n, err)
		}
		say("ack", ops.n)
		if ops.n%powerCheckpoint != 0 || ops.n > a.checkpoints {
			continue
		}
		say("checkpoint begins after", ops.n)
		if err := db.Checkpoint(); err != nil {
			return fmt.Errorf("checkpoint after operation %d: %w", ops.n, err)
		}
		say("checkpoint ends after", ops.n)
	}
	return nil
}

// powerHeld opens the database, says what powerState does, and closes it.
func powerHeld(dir string, seed uint64) (held uint64, err error) {
	db, err := Open(dir, vector.CosineDistance, FsyncAlways, seed)
	if err != nil {
		return 0, err
	}
	defer func() {
		if cerr := db.Close(); err == nil {
			err = cerr
		}
	}()
	return powerState(db, seed, powerIDs)
}

// powerState returns how many operations the database holds. It is an error when
// its store or its index are not as so many operations leave them.
func powerState(db *DB, seed, ids uint64) (held uint64, err error) {
	held = db.wal.LastLSN()
	want := newPowerOps(seed, ids)
	for want.n < held {
		want.next()
	}
	indexed := make(map[uint64]bool)
	for _, n := range db.index.Export().Nodes {
		indexed[n.ID] = true
	}
	if db.Len() != len(want.at) || len(indexed) != len(want.at) {
		return held, fmt.Errorf("%d operations leave %d vectors, and there are %d in the store and %d in the index", held, len(want.at), db.Len(), len(indexed))
	}
	for _, id := range slices.Sorted(maps.Keys(want.at)) {
		got, gerr := db.store.Get(id)
		if gerr != nil || !indexed[id] {
			return held, fmt.Errorf("id %d is missing, and operation %d wrote it", id, want.at[id])
		}
		if !slices.Equal(got.Data, powerVector(seed, want.at[id])) {
			return held, fmt.Errorf("id %d does not have the vector of operation %d", id, want.at[id])
		}
		if near := db.Search(got.Data, 1); len(near) != 1 || near[0].ID != id {
			return held, fmt.Errorf("a search for the vector of id %d does not find it", id)
		}
	}
	return held, nil
}

// powerSettings gives the folder and the seed of a half, or skips it.
func powerSettings(t *testing.T) (dir string, seed uint64) {
	t.Helper()
	dir = os.Getenv(powerDirVar)
	if dir == "" {
		t.Skipf("%s is not set; gate/persist.sh runs this on a host", powerDirVar)
	}
	seed, err := strconv.ParseUint(os.Getenv(powerSeedVar), 10, 64)
	if err != nil {
		t.Fatalf("power: %s is not a number: %v", powerSeedVar, err)
	}
	return dir, seed
}

// TestPower_Write writes until something stops it. Each line goes out by itself,
// so what was read outside the host was acknowledged in it.
func TestPower_Write(t *testing.T) {
	dir, seed := powerSettings(t)
	arm, ok := powerArms[os.Getenv(powerFsyncVar)]
	if !ok {
		t.Fatalf("power: %s is %q, and it can be always or never", powerFsyncVar, os.Getenv(powerFsyncVar))
	}
	stop := time.Now().Add(10 * time.Minute)
	err := arm.powerWrite(dir, seed, faultio.OSOpener,
		func(what string, n uint64) { _, _ = fmt.Fprintln(os.Stdout, what, n) },
		func(uint64) bool { return time.Now().Before(stop) })
	t.Fatalf("power: nothing stopped the writes: %v", err)
}

// TestPower_Check opens what is left, twice.
func TestPower_Check(t *testing.T) {
	dir, seed := powerSettings(t)
	acked, err := strconv.ParseUint(os.Getenv(powerAckedVar), 10, 64)
	if err != nil {
		t.Fatalf("power: %s is not a number: %v", powerAckedVar, err)
	}
	held, err := powerHeld(dir, seed)
	if err != nil {
		t.Fatalf("power: the state is not the one of its operations: %v", err)
	}
	t.Logf("power: it holds the first %d operations, and %d were acknowledged", held, acked)
	if held < acked {
		t.Errorf("power: %d acknowledged operations are gone", acked-held)
	}
	again, err := powerHeld(dir, seed)
	if err != nil || again != held {
		t.Fatalf("power: opened a second time it holds %d operations and not %d: %v", again, held, err)
	}
	t.Logf("power: opened a second time it holds the same %d operations", again)
}

// TestPower_TheCheckSeesWhatIsGone cuts the power of a simulated disk after 190
// operations. With the barrier all of them are there, and in the red arm the ones
// after the last checkpoint are gone.
func TestPower_TheCheckSeesWhatIsGone(t *testing.T) {
	for name, want := range map[string]uint64{"always": 190, "never": 100} {
		dir := t.TempDir()
		disk := faultio.NewDisk()
		disk.LoseNames()
		if err := powerArms[name].powerWrite(dir, 1, disk.Opener(), sayNothing, until(190)); err != nil {
			t.Fatalf("%s: %v", name, err)
		}
		if err := disk.Crash(faultio.LoseAllUnsynced()); err != nil {
			t.Fatalf("%s: crash: %v", name, err)
		}
		if held, err := powerHeld(dir, 1); err != nil || held != want {
			t.Errorf("%s: it holds %d operations and not %d: %v", name, held, want, err)
		}
	}
}

func sayNothing(string, uint64) {}

func until(last uint64) func(uint64) bool { return func(n uint64) bool { return n < last } }

// TestPower_TheCheckSeesAnotherState gives the check a database with the vectors
// of another seed, and one where an id was removed.
func TestPower_TheCheckSeesAnotherState(t *testing.T) {
	dir := t.TempDir()
	if err := powerArms["always"].powerWrite(dir, 1, faultio.OSOpener, sayNothing, until(60)); err != nil {
		t.Fatal(err)
	}
	if held, err := powerHeld(dir, 1); err != nil || held != 60 {
		t.Fatalf("it holds %d operations and not 60: %v", held, err)
	}
	if _, err := powerHeld(dir, 2); err == nil {
		t.Error("the operations of another seed were taken for these")
	}
	db, err := Open(dir, vector.CosineDistance, FsyncAlways, 1)
	if err != nil {
		t.Fatal(err)
	}
	ids := db.index.Export().Nodes
	if err := db.Delete(ids[0].ID); err != nil {
		t.Fatal(err)
	}
	if err := db.Close(); err != nil {
		t.Fatal(err)
	}
	if _, err := powerHeld(dir, 1); err == nil {
		t.Error("an id that was removed was not missed")
	}
}

// TestPower_TheTwoHalves runs them as the gate does, in processes of their own. A
// process that is killed leaves what it wrote, so nothing is gone, and then the
// check is told of more operations than there are.
func TestPower_TheTwoHalves(t *testing.T) {
	dir := t.TempDir()
	half := func(name string, more ...string) *exec.Cmd {
		cmd := exec.Command(os.Args[0], "-test.run", "^"+name+"$", "-test.v") //nolint:gosec // this same test binary
		cmd.Env = append(os.Environ(), append(more, powerDirVar+"="+dir, powerSeedVar+"=3")...)
		return cmd
	}
	writer := half("TestPower_Write", powerFsyncVar+"=always")
	out, err := writer.StdoutPipe()
	if err != nil {
		t.Fatal(err)
	}
	if err := writer.Start(); err != nil {
		t.Fatal(err)
	}
	lines, acked := bufio.NewScanner(out), 0
	for acked < 110 && lines.Scan() {
		if n, ok := strings.CutPrefix(lines.Text(), "ack "); ok {
			if acked, err = strconv.Atoi(n); err != nil {
				t.Fatal(err)
			}
		}
	}
	if err := writer.Process.Kill(); err != nil {
		t.Fatal(err)
	}
	_, _ = io.Copy(io.Discard, out)
	_ = writer.Wait()
	if acked != 110 {
		t.Fatalf("the writer said %d operations and not 110", acked)
	}

	said, err := half("TestPower_Check", powerAckedVar+"=110").CombinedOutput()
	if err != nil || !strings.Contains(string(said), "power: opened a second time it holds the same") {
		t.Fatalf("the check of what the writer left: %v\n%s", err, said)
	}
	said, err = half("TestPower_Check", powerAckedVar+"=1000000").CombinedOutput()
	if err == nil || !strings.Contains(string(said), "acknowledged operations are gone") {
		t.Fatalf("the check with more operations than there are: %v\n%s", err, said)
	}
}
