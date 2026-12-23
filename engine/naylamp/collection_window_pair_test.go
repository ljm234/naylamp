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
	pares := []struct{ fichero, debeNombrar string }{
		{"collection_window_test.go", "collection_concurrency_test.go"},
		{"collection_concurrency_test.go", "collection_window_test.go"},
	}
	for _, p := range pares {
		b, err := os.ReadFile(p.fichero)
		if err != nil {
			t.Fatalf("%s: %v", p.fichero, err)
		}
		if !strings.Contains(string(b), p.debeNombrar) {
			t.Errorf("%s no nombra a %s: los dos fijan extremos distintos de la misma ventana "+
				"y el que los separe tiene que leer por que", p.fichero, p.debeNombrar)
		}
	}
}
