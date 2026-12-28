package vector

import (
	"fmt"
	"math"
	"math/rand/v2"
	"testing"
)

// floatEqual reports whether two float32 values are within a small tolerance.
// Floating-point math is not exact, so we never compare with ==.
func floatEqual(a, b float32) bool {
	const tolerance = 1e-6
	return math.Abs(float64(a)-float64(b)) < tolerance
}

func TestDotProduct(t *testing.T) {
	// [1,2,3] . [4,5,6] = 4 + 10 + 18 = 32
	a := []float32{1, 2, 3}
	b := []float32{4, 5, 6}
	if got := DotProduct(a, b); !floatEqual(got, 32) {
		t.Errorf("DotProduct = %v, want 32", got)
	}
}

func TestL2Distance(t *testing.T) {
	// [0,0] -> [3,4]: sqrt(9 + 16) = sqrt(25) = 5
	a := []float32{0, 0}
	b := []float32{3, 4}
	if got := L2Distance(a, b); !floatEqual(got, 5) {
		t.Errorf("L2Distance = %v, want 5", got)
	}
	// distance from a vector to itself is 0
	if got := L2Distance(a, a); !floatEqual(got, 0) {
		t.Errorf("L2Distance(a,a) = %v, want 0", got)
	}
}

func TestCosineDistance(t *testing.T) {
	// identical direction -> distance 0
	a := []float32{1, 2, 3}
	if got := CosineDistance(a, a); !floatEqual(got, 0) {
		t.Errorf("CosineDistance(a,a) = %v, want 0", got)
	}
	// orthogonal vectors -> similarity 0 -> distance 1
	x := []float32{1, 0}
	y := []float32{0, 1}
	if got := CosineDistance(x, y); !floatEqual(got, 1) {
		t.Errorf("CosineDistance(orthogonal) = %v, want 1", got)
	}
	// zero vector -> guard returns 1
	zero := []float32{0, 0}
	if got := CosineDistance(zero, y); !floatEqual(got, 1) {
		t.Errorf("CosineDistance(zero) = %v, want 1", got)
	}
}

// TestDistances_OverRandomVectors checks what the distances have to be for any two
// vectors: the same in both directions, never below zero, and zero from a vector
// to itself.
func TestDistances_OverRandomVectors(t *testing.T) {
	rng := rand.New(rand.NewPCG(1, 0)) //nolint:gosec // a fixed seed gives the same vectors in every run
	random := func(dim int) []float32 {
		v := make([]float32, dim)
		for i := range v {
			v[i] = float32(rng.NormFloat64())
		}
		return v
	}
	for _, m := range []struct {
		name     string
		distance MetricFunc
		most     float32
	}{
		{"L2", L2Distance, math.MaxFloat32},
		{"cosine", CosineDistance, 2},
	} {
		for _, dim := range []int{1, 2, 16, 128, 768} {
			for i := range 200 {
				a, b := random(dim), random(dim)
				if i%2 == 1 { // the two that are farthest apart by their direction
					for j := range b {
						b[j] = -a[j]
					}
				}
				there, back, self := m.distance(a, b), m.distance(b, a), m.distance(a, a)
				if there != back {
					t.Fatalf("%s, dim %d: %v in one direction and %v in the other", m.name, dim, there, back)
				}
				if there < 0 || there > m.most {
					t.Fatalf("%s, dim %d: the distance is %v, want one from 0 to %v", m.name, dim, there, m.most)
				}
				if self < 0 || !floatEqual(self, 0) {
					t.Fatalf("%s, dim %d: from a vector to itself it is %v, want 0", m.name, dim, self)
				}
			}
		}
	}
}

// BenchmarkDistances measures one distance between two vectors, at a small width
// and at the one of a common model of embeddings.
func BenchmarkDistances(b *testing.B) {
	rng := rand.New(rand.NewPCG(1, 0)) //nolint:gosec // a fixed seed gives the same vectors in every run
	for _, dim := range []int{64, 768} {
		x, y := make([]float32, dim), make([]float32, dim)
		for i := range x {
			x[i], y[i] = float32(rng.NormFloat64()), float32(rng.NormFloat64())
		}
		for _, m := range []struct {
			name     string
			distance MetricFunc
		}{{"L2", L2Distance}, {"cosine", CosineDistance}} {
			b.Run(fmt.Sprintf("%s/%d", m.name, dim), func(b *testing.B) {
				for b.Loop() {
					_ = m.distance(x, y)
				}
			})
		}
	}
}
