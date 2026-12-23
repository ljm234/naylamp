package dst

import (
	"encoding/binary"
	"fmt"
	"hash/crc64"
	"math"
	"math/rand/v2"
	"sort"
	"testing"
	"time"

	"naylamp/engine/naylamp"
	"naylamp/engine/vector"
)

// This file checks the central property of the index at the largest size it is
// claimed for, on a collection built through the public API.
//
// The property has three clauses. (i) The ids in the index are exactly the
// ones upserted and not deleted, in both directions. (ii) Every live id is
// reachable: a query with its own vector returns it first. (iii) A k-NN query
// returns min(k, live) distinct live ids, and they agree with brute force
// above a recall floor. It is claimed for gaussian data from a fixed seed,
// cosine distance, k=10, efSearch=300, dim between 32 and 64, and recall@10 >=
// 0.95 for n up to 50000.
//
// The seeded sweep of this package asserts the three clauses on every push,
// with dim=16 and a hundred ids. The recall tests of package hnsw reach 50000,
// but they build the index by hand, below Engine.CreateCollection. This file
// covers the full size and the API at once. It is in package dst because the
// invariant checks it uses are here.

// The sizes are constants and never come from the environment, because a size
// that can be overridden there is one a saved run cannot state.
// source, anchoring by function name rather than by line, does not exist yet.
const (
	// pointDim is 64, the top of the interval the point declares. The point says
	// dim from 32 to 64 and this samples one value; that is a sample and not
	// coverage, and the gate declares it as such.
	pointDim = 64

	// pointK is the k the point declares.
	pointK = 10

	// pointQueries is how many query vectors the recall floor averages over. It
	// matches the count the tree's own 50000 case uses, so the two numbers are
	// comparable.
	pointQueries = 50

	// pointFloor is the recall floor the property claims. It is the number
	// claimed and not the one measured, which any change would break.
	pointFloor = 0.95

	// The three seeds are the ones of the 50000 case in package hnsw, so a
	// difference in recall between the two does not come from the seeds. The
	// graphs are not the same. That case builds 50000 vectors, and this one
	// builds 60009 and deletes 10009, so its live vectors are other ones, in a
	// graph that has absorbed the deletions.
	pointCorpusSeed = 1
	pointIndexSeed  = 2
	pointQuerySeed  = 99

	// pointDeleteSeed drives the shuffle that picks which ids the campaign
	// deletes.
	pointDeleteSeed = 7

	// It builds more than it keeps, so that 50000 ids are still live after the
	// deletes. The deletes are needed: clause (i) also says that a deleted id
	// is not in the index, and clause (iii) that it is never returned.
	pointBuilt = 60009
	pointLive  = 50000

	// The short arm keeps the proportion and drops the size, the same shape the
	// seeded sweep in this package uses for its budget. Everything the campaign
	// asserts runs here too, including the degenerate rung, so what the push path
	// defends is the whole of both defenders and not a subset of them.
	pointShortBuilt = 1200

	// Digests of the corpus, taken from the output of makeRandomVectors
	// in package hnsw. They catch a change in pointCorpus below, which is
	// a copy of it. They do not catch a change in the original, which
	// cannot be called from here.
	pointDigestFull  = 0x660124a695c1d333
	pointDigestShort = 0x795ec92ac9aeb421

	// pointDefectSample caps how many shape failures print in full. A broken index
	// breaks every query in the stream, and fifty copies of one line say nothing the
	// first one did not; the count of how many failed goes in a line of its own, so
	// the cap hides no information.
	pointDefectSample = 5
)

// TestPoint_TheThreeClausesTogetherByTheAPI drives one collection
// through the public API of the engine and asserts the three clauses
// on it, at the full size.
//
// They are asserted on one collection because the property speaks of any
// one collection. The shape of the answers on one and the recall on
// another would not show it.
//
// The order is fixed, because it decides which clause a failure is attributed
// to. The exact checks go before the threshold. The query for more ids than
// there are goes after the reachability sweep, because Search returns min(k,
// reachable), and that equals min(k, live) only while clause (ii) holds.
//
// The checks use t.Errorf and not t.Fatalf, so that a failure of one clause
// does not leave the others without a result.
func TestPoint_TheThreeClausesTogetherByTheAPI(t *testing.T) {
	built := pointBuilt
	wantDigest := uint64(pointDigestFull)
	if testing.Short() {
		built = pointShortBuilt
		wantDigest = uint64(pointDigestShort)
	}
	// The product goes through int64 because built*pointLive is 3,000,450,000 at
	// full size, which overflows a 32-bit int, and 386 is a target this module
	// still compiles for.
	live := int(int64(built) * pointLive / pointBuilt)

	// The progress lines are for a run at full size, which takes minutes. If it
	// goes wrong, the log has to show where before the timeout, because a
	// timeout prints only the goroutines. They need -v.
	//
	// CI runs this test with -short, at a smaller size. The full size is run by
	// hand.
	t.Logf("P1.point: building %d, deleting %d, leaving %d live, dim=%d k=%d", built, built-live, live, pointDim, pointK)

	// Every phase below prints the time it took. If the test times out, the
	// last line printed says which phase it was in.
	phase := time.Now()
	since := func() float64 {
		d := time.Since(phase).Seconds()
		phase = time.Now()
		return d
	}

	corpus := pointCorpus(built, pointDim, pointCorpusSeed)
	gotDigest := corpusDigest(corpus)
	if gotDigest != wantDigest {
		t.Fatalf("P1.point: corpus digest is %016x, want %016x: the generator here has drifted from the one in package hnsw, so this run would measure a different point under the same name", gotDigest, wantDigest)
	}
	t.Logf("P1.point: corpus digest %016x, matches the constant taken from the generator in package hnsw", gotDigest)

	eng := naylamp.New()
	col, err := eng.CreateCollection("point", pointDim, vector.CosineDistance, pointIndexSeed)
	if err != nil {
		t.Fatalf("P1.point: CreateCollection: %v", err)
	}

	// The oracle is the same one the seeded sweep keeps, so the three invariant
	// checkers below are the ones that already run on every push and not a second
	// implementation of them.
	orc := newOracle()
	for i, v := range corpus {
		if err := col.Upsert(v.ID, v.Data); err != nil {
			t.Fatalf("P1.point: Upsert(%d): %v", v.ID, err)
		}
		orc.upsert(v.ID, v.Data)
		if (i+1)%10000 == 0 {
			t.Logf("P1.point: upserted %d / %d", i+1, built)
		}
	}
	t.Logf("P1.point: build %.2fs", since())

	victims := pointVictims(corpus, built-live, pointDeleteSeed)
	for _, id := range victims {
		if err := col.Delete(id); err != nil {
			t.Fatalf("P1.point: Delete(%d): %v", id, err)
		}
		orc.delete(id)
	}
	t.Logf("P1.point: deleted %d, %d live, %.2fs", len(victims), orc.count(), since())

	// Clause (i). The number of vectors in the store goes first and with a
	// label of its own, because the count is about the store and clause
	// (i) is about the index.
	if err := checkStoreCount(col, orc); err != nil {
		t.Errorf("P1.point.ledger: %v", err)
	}
	if err := checkIndexSet(col, orc); err != nil {
		t.Errorf("P1.point.exact: %v", err)
	}
	t.Logf("P1.point.exact: set compared, %.2fs", since())

	// Clause (ii), over every live id and not over a sample, so that one id
	// that cannot be reached is enough to fail it.
	if err := checkReachability(col, orc); err != nil {
		t.Errorf("P1.point.reach: %v", err)
	}
	t.Logf("P1.point.reach: swept %d live ids, %.2fs", orc.count(), since())

	queries := pointQueryVectors(pointQueries, pointDim, pointQuerySeed)

	// Clause (iii), both halves over the same answers, so that they judge the
	// same results and the queries run once. The recall is added up here and
	// reported last, so that a missed threshold does not hide an exact check.
	shapeOK, hits, reported, failedQuery := 0, 0, 0, 0
	for qi, q := range queries {
		got, err := col.Query(q, pointK)
		if err != nil {
			// Unreachable through this test: Query fails only on a wrong dim or a
			// non-positive k, and both are constants here. It is reported rather
			// than swallowed because a silent skip would still count pointK toward
			// the recall denominator below and depress the floor for a reason that
			// is not recall.
			// Labelled as the query and not as the shape, because the shape check
			// did not run on it and an unrun check is not a failed one.
			t.Errorf("P1.point.query: query %d failed: %v", qi, err)
			failedQuery++
			continue
		}
		// The two halves judge the same answer, and neither one skips it when
		// the other fails. With a `continue` after a wrong shape, a defect in
		// the number of ids returned would also lower the recall, and one
		// defect would turn two clauses red.
		//
		// The hits are counted over the first k distinct ids. Without that a
		// defect could raise the recall: an id returned twice would count
		// twice, and an answer longer than k would have more chances, while the
		// denominator stays at k.
		truth := pointBruteForce(q, orc, pointK)
		counted := make(map[uint64]struct{}, pointK)
		for _, g := range got {
			if len(counted) == pointK {
				break
			}
			if _, dup := counted[g.ID]; dup {
				continue
			}
			counted[g.ID] = struct{}{}
			if truth[g.ID] {
				hits++
			}
		}

		if bad := pointShapeDefect(got, orc, pointK); bad != nil {
			// A broken index breaks every query in the stream, so the same line
			// would print fifty times and say nothing the first one did not. The
			// count of how many failed is what carries the information, and it goes
			// in the summary below.
			if reported < pointDefectSample {
				t.Errorf("P1.point.shape: query %d at k=%d over %d live: %v", qi, pointK, orc.count(), bad)
				reported++
			}
			continue
		}
		shapeOK++
	}
	if failed := len(queries) - shapeOK - failedQuery; failed > reported {
		t.Errorf("P1.point.shape: %d queries failed the shape check, %d of them printed above", failed, reported)
	}
	t.Logf("P1.point.shape: %d/%d queries returned min(k, live) distinct live ids at k=%d, %.2fs with the brute force inside", shapeOK, len(queries), pointK, since())

	// Clause (iii) with fewer live ids than k. Search raises its own efSearch
	// to k when k is larger, so asking for live+1 makes the walk of layer 0
	// exhaustive, and nothing has to be deleted to get there. It also says that
	// one query reaches every live node.
	degenK := orc.count() + 1
	degen, err := col.Query(queries[0], degenK)
	if err != nil {
		t.Errorf("P1.point.shape: degenerate query at k=%d failed: %v", degenK, err)
	} else if bad := pointShapeDefect(degen, orc, degenK); bad != nil {
		t.Errorf("P1.point.shape: degenerate query at k=%d over %d live: %v", degenK, orc.count(), bad)
	} else {
		t.Logf("P1.point.shape: degenerate query at k=%d returned %d distinct live ids, %.2fs", degenK, len(degen), since())
	}

	// Clause (iii), the recall. The true neighbors were computed over the live
	// set, inside the loop above. With the ones from before the deletes, a
	// neighbor that was deleted would count as a miss.
	recall := float64(hits) / float64(len(queries)*pointK)

	// The line below is what a gate would parse, so it prints on every run and not
	// only on failure. Without it a run that never happened and a run that passed
	// produce the same output, which is the shape of a green that means nothing.
	t.Logf("P1.point.floor: recall@%d = %.4f over %d queries at %d live, floor %.2f", pointK, recall, len(queries), orc.count(), pointFloor)
	if recall < pointFloor {
		t.Errorf("P1.point.floor: recall@%d = %.4f at %d live, want >= %.2f", pointK, recall, orc.count(), pointFloor)
	}
}

// pointShapeDefect reports what is wrong with the shape of a query result, and
// nil when nothing is. It checks that the length is min(k, live), that the ids
// are distinct, and that every one of them is live.
//
// After the check of the index set the last one cannot fail, because Search
// returns only ids the index holds. It stays because it costs one lookup per id
// and does not depend on that other check.
func pointShapeDefect(got []vector.Neighbor, orc *oracle, k int) error {
	want := k
	if orc.count() < k {
		want = orc.count()
	}
	if len(got) != want {
		return fmt.Errorf("returned %d ids, want min(k, live) = %d", len(got), want)
	}
	seen := make(map[uint64]struct{}, len(got))
	for _, n := range got {
		if _, dup := seen[n.ID]; dup {
			return fmt.Errorf("id %d returned more than once", n.ID)
		}
		seen[n.ID] = struct{}{}
		if !orc.has(n.ID) {
			return fmt.Errorf("id %d was returned but is not live", n.ID)
		}
	}
	return nil
}

// pointCorpus generates the vectors. It is a copy of makeRandomVectors in
// package hnsw, a test helper that another package cannot import. The digests
// above catch a difference between the two.
func pointCorpus(n, dim int, seed uint64) []vector.Vector {
	rng := rand.New(rand.NewPCG(seed, 0)) //nolint:gosec // deterministic RNG for test data
	vecs := make([]vector.Vector, n)
	for i := range vecs {
		data := make([]float32, dim)
		for j := range data {
			data[j] = float32(rng.NormFloat64())
		}
		vecs[i] = vector.Vector{ID: uint64(i + 1), Data: data} //nolint:gosec // i is a loop index over a slice, so i+1 is positive and fits
	}
	return vecs
}

// pointQueryVectors generates the query stream, in the same order and from the
// same generator the tree's 50000 case uses, so the recall figures compare.
func pointQueryVectors(n, dim int, seed uint64) [][]float32 {
	rng := rand.New(rand.NewPCG(seed, 0)) //nolint:gosec // deterministic RNG for test data
	out := make([][]float32, n)
	for i := range out {
		q := make([]float32, dim)
		for j := range q {
			q[j] = float32(rng.NormFloat64())
		}
		out[i] = q
	}
	return out
}

// pointVictims picks which ids the campaign deletes: a seeded shuffle of every
// id, cut to the count wanted. A shuffle rather than a per-id coin toss because
// the count has to come out exact, and the whole shape of the campaign is that
// the live set lands on the declared bound and not near it.
func pointVictims(corpus []vector.Vector, n int, seed uint64) []uint64 {
	ids := make([]uint64, 0, len(corpus))
	for _, v := range corpus {
		ids = append(ids, v.ID)
	}
	rng := rand.New(rand.NewPCG(seed, 0)) //nolint:gosec // deterministic RNG for test data
	rng.Shuffle(len(ids), func(i, j int) { ids[i], ids[j] = ids[j], ids[i] })
	return ids[:n]
}

// pointBruteForce returns the exact top-k over the live set, as a set of
// ids. It walks the oracle and not the store of the collection, which
// the API does not expose.
func pointBruteForce(q []float32, orc *oracle, k int) map[uint64]bool {
	type scored struct {
		id uint64
		d  float32
	}
	all := make([]scored, 0, orc.count())
	for id, data := range orc.vectors {
		all = append(all, scored{id, vector.CosineDistance(q, data)})
	}
	// Ties break by id so the top-k does not depend on map order. The gaussian
	// corpus makes an exact tie between two distinct vectors practically
	// impossible, which is why nothing here has needed it; it costs one comparison
	// and removes the dependency rather than relying on that.
	sort.Slice(all, func(i, j int) bool {
		if all[i].d != all[j].d {
			return all[i].d < all[j].d
		}
		return all[i].id < all[j].id
	})
	if k < len(all) {
		all = all[:k]
	}
	out := make(map[uint64]bool, len(all))
	for _, s := range all {
		out[s.id] = true
	}
	return out
}

// corpusDigest hashes a corpus so the generator above can be compared against the
// one in package hnsw byte for byte. Ids and float bits both go in, so a
// generator that produced the right values in the wrong order would not match.
func corpusDigest(vecs []vector.Vector) uint64 {
	tab := crc64.MakeTable(crc64.ECMA)
	var h uint64
	buf := make([]byte, 0, 8+4*pointDim)
	for _, v := range vecs {
		buf = binary.LittleEndian.AppendUint64(buf[:0], v.ID)
		for _, f := range v.Data {
			buf = binary.LittleEndian.AppendUint32(buf, math.Float32bits(f))
		}
		h = crc64.Update(h, tab, buf)
	}
	return h
}
