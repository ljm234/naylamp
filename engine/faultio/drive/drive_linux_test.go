package drive

import (
	"bytes"
	"errors"
	"math/rand/v2"
	"os"
	"path/filepath"
	"strings"
	"testing"
)

// TestLeft_KeepsWhatWasFlushed takes the power of a drive that has some sectors
// flushed and some others in its cache. The first ones are always there. Each
// of the others is as it was before or as one of the writes left it, and over
// many seeds every way to lose them comes up. What happens to another drive
// changes nothing.
func TestLeft_KeepsWhatWasFlushed(t *testing.T) {
	log := &Log{}
	d, other := &Drive{log: log, flushed: image{}}, &Drive{log: log, flushed: image{}}
	sectors := func(of byte, n int) []byte { return bytes.Repeat([]byte{of}, n*sectorSize) }
	write := func(d *Drive, at int64, data []byte) {
		log.add(event{drive: d, at: at * sectorSize, size: len(data), data: data})
	}
	write(d, 0, sectors('a', 20))
	log.add(event{drive: d})
	write(other, 0, sectors('z', 20))
	flushed := log.Now()
	write(d, 5, sectors('b', 6)) // over a part of the first ones
	log.add(event{drive: other})
	write(d, 8, sectors('c', 6)) // and over a part of those
	end := log.Now()

	// left is the sectors after a cut, each one as a letter.
	left := func(seed uint64, moment int) string {
		got := make([]byte, 20*sectorSize)
		d.left(moment, rand.New(rand.NewPCG(seed, 0))).read(got, 0) //nolint:gosec // a seeded generator, for a cut that can be made again
		letters := make([]byte, 20)
		for n := range letters {
			letters[n] = got[n*sectorSize]
			if !bytes.Equal(got[n*sectorSize:(n+1)*sectorSize], sectors(letters[n], 1)) {
				t.Fatalf("seed %d: sector %d is not whole", seed, n)
			}
		}
		return string(letters)
	}
	none := strings.Repeat("a", 20)
	seen := map[string]int{}
	for seed := range uint64(300) {
		if got := left(seed, flushed); got != none {
			t.Fatalf("seed %d: nothing was written after the flush, and the sectors are %s", seed, got)
		}
		got := left(seed, end)
		for n, can := range []string{5: "ab", 6: "ab", 7: "ab", 8: "abc", 9: "abc", 10: "abc", 11: "ac", 12: "ac", 13: "ac", 19: ""} {
			if can == "" {
				can = "a"
			}
			if !strings.Contains(can, got[n:n+1]) {
				t.Fatalf("seed %d: sector %d of %s can only be one of %s", seed, n, got, can)
			}
		}
		if left(seed, end) != got {
			t.Fatalf("seed %d leaves two different disks", seed)
		}
		seen[got]++
	}
	for _, way := range []string{none, "aaaaabbbbbbaaaaaaaaa", "aaaaaaaaccccccaaaaaa", "aaaaabbbccccccaaaaaa"} {
		if seen[way] < 5 {
			t.Errorf("%s came up %d times in 300, want 5 or more", way, seen[way])
		}
		delete(seen, way)
	}
	if len(seen) < 30 {
		t.Errorf("the cache was lost by sectors in %d ways, want 30 or more", len(seen))
	}
}

// TestDrive_UnderAFileSystem writes in a file of a real file system, and syncs
// it now and then. A few times it is the whole file system, as the kernel does
// by itself every few seconds. Whenever the power goes, the file system has to
// mount again, and the file to begin with all that was synced by then. What was
// not synced is there some times and is not some others.
func TestDrive_UnderAFileSystem(t *testing.T) {
	Each(t, 1, func(t *testing.T, kind string, seeds uint64) {
		for seed := range seeds {
			log := &Log{}
			d := New(t, log, kind)
			f, err := os.Create(filepath.Join(d.Dir(), "file"))
			if err != nil {
				t.Fatal(err)
			}
			var written []byte
			write := func(n int) {
				part := bytes.Repeat([]byte{byte('a' + n%26)}, 100+37*n)
				if _, err := f.Write(part); err != nil {
					t.Fatal(err)
				}
				written = append(written, part...)
			}
			syncs := [][2]int{{log.Now(), 0}} // the moment when each one ended, and how long the file was
			for n := range 150 {
				if write(n); n%3 == 0 {
					if err := f.Sync(); err != nil {
						t.Fatal(err)
					}
					syncs = append(syncs, [2]int{log.Now(), len(written)})
				}
				if n%25 == 24 {
					if err := run("sync", "-f", d.Dir()); err != nil {
						t.Fatal(err)
					}
				}
			}
			end := log.Now()
			if err := f.Close(); err != nil {
				t.Fatal(err)
			}
			d.Close()

			rng := rand.New(rand.NewPCG(seed, 1)) //nolint:gosec // as above
			moments, cached, more, last := 0, 0, 0, 0
			for moment := syncs[0][0]; moment <= end; moment += 1 + rng.IntN(8) {
				for last+1 < len(syncs) && syncs[last+1][0] <= moment {
					last++
				}
				synced := syncs[last][1]
				moments++
				if d.Left(moment, rng, func(dir string) {
					got, err := os.ReadFile(filepath.Join(dir, "file")) //nolint:gosec // a file of this test
					if synced > 0 && err != nil || err != nil && !errors.Is(err, os.ErrNotExist) {
						t.Fatalf("seed %d, moment %d: %v", seed, moment, err)
					}
					if len(got) < synced || len(got) > len(written) || !bytes.Equal(got[:synced], written[:synced]) {
						t.Errorf("seed %d, moment %d: the file has %d bytes, and does not begin with the %d that were synced", seed, moment, len(got), synced)
					}
					if len(got) > synced {
						more++
					}
				}) {
					cached++
				}
			}
			t.Logf("drive: %s, %d moments, %d with something in the cache; %d times the file had more than what was synced", kind, moments, cached, more)
			if cached < moments/8 || more == 0 || more == moments {
				t.Errorf("seed %d: in %d moments the cache had something %d times, and the file more than what was synced %d times", seed, moments, cached, more)
			}
		}
	})
}
