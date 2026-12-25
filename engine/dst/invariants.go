package dst

import (
	"fmt"
	"sort"

	"naylamp/engine/naylamp"
)

// idSample caps how many ids a set mismatch prints per direction. The two
// counts in the message are always exact, so the cap hides nothing: it only
// keeps a failure readable when the two sets differ by thousands of ids, which
// is reachable the moment this checker is pointed at a collection the size of
// the recall tests rather than at the simulation's hundred.
const idSample = 10

// checkInvariants verifies the engine agrees with the oracle. These are the
// properties that must always hold, no matter what random sequence of
// operations ran. A violation means a bug in the engine.
//
// Run stops at the first violation, so the order decides which check names the
// defect. The set of ids goes before reachability, because an id the index does
// not hold is a failure of the set and not of the graph. The count goes before
// the set by choice. Tests pin both orders. The ids of the store go last: only a
// store that lost one id and kept another, with a sound index, gets that far.
func checkInvariants(col *naylamp.Collection, orc *oracle) error {
	if err := checkStoreCount(col, orc); err != nil {
		return err
	}
	if err := checkIndexSet(col, orc); err != nil {
		return err
	}
	if err := checkReachability(col, orc); err != nil {
		return err
	}
	return checkStoreSet(col, orc)
}

// The checks are functions of their own, so that a caller can run all of them
// and report each one. The sweep stops at the first failure. The test in
// point_test.go has one collection and needs a result for every clause.

// checkStoreCount is invariant 1: the engine holds exactly as many vectors as
// the oracle expects. Collection.Len reads the store, so this is the count of
// the store and not of the index.
func checkStoreCount(col *naylamp.Collection, orc *oracle) error {
	if col.Len() != orc.count() {
		return fmt.Errorf("count mismatch: engine has %d, oracle expects %d", col.Len(), orc.count())
	}
	return nil
}

// checkIndexSet is invariant 2: the index holds exactly the ids the oracle
// expects, as a set and in both directions. The count cannot see one id lost
// plus one that should have gone, because the total is the same, and it is
// about the store and not about the index.
func checkIndexSet(col *naylamp.Collection, orc *oracle) error {
	return compareIDSets("index", col.IndexIDs(), orc.ids())
}

// checkReachability is invariant 3: every id the oracle expects must be
// findable. We query with each expected vector's own data and confirm its id
// comes back as the closest match (a vector is always nearest to itself).
//
// It returns on the first id that fails. ids() is sorted, so the same state
// gives the same message on every run.
func checkReachability(col *naylamp.Collection, orc *oracle) error {
	for _, id := range orc.ids() {
		data := orc.vectors[id]

		results, err := col.Query(data, 1)
		if err != nil {
			return fmt.Errorf("query for id %d failed: %w", id, err)
		}
		if len(results) == 0 {
			return fmt.Errorf("id %d expected to exist but query returned nothing", id)
		}
		if results[0].ID != id {
			return fmt.Errorf("id %d expected as closest match, got id %d", id, results[0].ID)
		}
	}
	return nil
}

// checkStoreSet is invariant 4: the store holds exactly the ids the oracle
// expects, as a set and in both directions, as invariant 2 asks of the index. The
// index keeps a copy of each vector, so a query finds an id that the store lost.
func checkStoreSet(col *naylamp.Collection, orc *oracle) error {
	return compareIDSets("store", col.StoreIDs(), orc.ids())
}

// compareIDSets reports whether the ids that one part of the engine holds, which
// what names, are exactly the oracle's, in both directions, and its message names
// each side with its own count. It takes plain slices and no engine handle, so it
// can be tested on its own.
//
// The message depends only on the two sets, and not on the order or the
// repetitions of the ids in an argument. Both sides go through a map before
// anything is counted, and both lists of differences are sorted before they are
// printed. TestDST_Reproducible compares the errors of two runs as strings, so
// an unsorted message would make it fail on a healthy engine.
func compareIDSets(what string, ids, oracle []uint64) error {
	expected := make(map[uint64]struct{}, len(oracle))
	for _, id := range oracle {
		expected[id] = struct{}{}
	}

	held := make(map[uint64]struct{}, len(ids))
	for _, id := range ids {
		held[id] = struct{}{}
	}

	var extra []uint64
	for id := range held {
		if _, ok := expected[id]; !ok {
			extra = append(extra, id)
		}
	}

	var missing []uint64
	for id := range expected {
		if _, ok := held[id]; !ok {
			missing = append(missing, id)
		}
	}

	if len(extra) == 0 && len(missing) == 0 {
		return nil
	}

	sortIDs(extra)
	sortIDs(missing)
	return fmt.Errorf("%[1]s set mismatch: the %[1]s holds %[2]d ids the oracle does not expect (%[3]s), the oracle expects %[4]d ids the %[1]s does not hold (%[5]s)",
		what, len(extra), formatIDs(extra), len(missing), formatIDs(missing))
}

// formatIDs renders a list of ids for a failure message, capped at idSample and
// saying how many it left out. An empty list prints as [], so the message reads
// the same whether a direction is clean or the whole mismatch is on one side.
func formatIDs(ids []uint64) string {
	if len(ids) <= idSample {
		return fmt.Sprintf("%v", ids)
	}
	return fmt.Sprintf("%v plus %d more", ids[:idSample], len(ids)-idSample)
}

// sortIDs sorts ascending in place, for the two lists compareIDSets prints.
func sortIDs(ids []uint64) {
	sort.Slice(ids, func(i, j int) bool { return ids[i] < ids[j] })
}
