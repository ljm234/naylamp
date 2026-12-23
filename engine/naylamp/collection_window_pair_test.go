package naylamp

import (
	"os"
	"strings"
	"testing"
)

// The two tests of the lock of a Collection need each other, and the table
// in collection_window_test.go says what each one catches. This file keeps
// them together in two ways.
//
// The two lines below name both test functions as values, so deleting either
// one stops the package from compiling.
//
// The test in this file reads the two source files and checks that each one
// names the other. It sees that the name is written, and not that the tests
// still do what the text says.
var (
	_ = TestCollection_UpsertAndDeleteAreAtomicAcrossTheWindow
	_ = TestCollection_NoReaderCanSeeTheStoreAheadOfTheIndex
)

func TestCollection_TheTwoWindowDefendersStillNameEachOther(t *testing.T) {
	pairs := []struct{ file, mustName string }{
		{"collection_window_test.go", "collection_concurrency_test.go"},
		{"collection_concurrency_test.go", "collection_window_test.go"},
	}
	for _, p := range pairs {
		b, err := os.ReadFile(p.file)
		if err != nil {
			t.Fatalf("%s: %v", p.file, err)
		}
		if !strings.Contains(string(b), p.mustName) {
			t.Errorf("%s does not name %s: each test sees a mistake the other does not, "+
				"so neither can be removed alone", p.file, p.mustName)
		}
	}
}
