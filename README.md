# Naylamp

Naylamp is a distributed vector database written in Go. It stores vectors in
collections and answers nearest-neighbor queries with an HNSW index. Writes go
to a write-ahead log before they are applied, with checkpoints and recovery
after a crash. Each shard is a Raft group of replicas, a router sends each write
to its shard's leader and merges searches from every shard into one top-k, and
nodes talk over TCP with mutual TLS 1.3. The engine uses only the Go standard
library.

The cluster is tested in deterministic simulation. One seed fixes every message
delay, drop and duplicate, every partition and every crash and restart, so any
run can be replayed exactly. Power loss is tested the same way, on a simulated
disk that cuts each file back to its last fsynced size.

Status: in active development. Author: Luis Jordan Montenegro-Calla.

## How it is tested

The Raft core, the replicated node, its host and the router own no goroutines,
timers or clock: time and messages reach them through function calls. The same
code runs over TCP in `naylampd` and over a simulated network in the tests, where
a seeded generator decides every delivery and every fault. One seed run twice
ends with the same state hash on every shard (`TestClusterDST_DeterministicReplay`).

| Fault | How it is injected | Where |
|---|---|---|
| Delay and reordering | each message waits 1 to 6 ticks of simulated time, so later messages can arrive first | `engine/cluster/simnet.go`, `engine/naylamp/cluster_dst_test.go`, `engine/raft/raft_test.go` |
| Loss and duplication | 2 to 5 percent of messages dropped and 2 to 5 percent of the rest duplicated (12 percent each in the Raft sweep) | `engine/naylamp/cluster_dst_test.go`, `engine/raft/raft_test.go` |
| Network partitions | a node cut off from its shard in both directions or in one, then healed | `engine/naylamp/cluster_dst_test.go` |
| Crashes and restarts | any node, or a shard's current leader, stopped and reopened from its own directory | `engine/naylamp/cluster_dst_test.go` |
| Power loss | all three replicas of a group lose power, the followers in the middle of their own writes; every file is cut back to its size at the last fsync | `engine/faultio/disk.go`, `engine/naylamp/quorum_powerloss_test.go` |
| Torn and corrupted log tails | garbage bytes, a cut in the middle of a record, a flipped checksum | `engine/persist/crash_inject_test.go`, `engine/raft/persisted_test.go` |

The cluster sweep, `TestClusterDST_Seeded`, runs two shards of three replicas
under delay, loss, duplication, partitions, crashes and restarts, and checks that:

- every write the router acknowledged is present, with its last value, once the
  cluster heals;
- the replicas of each shard hold identical state, compared by hash;
- each shard holds as many records as an in-memory oracle expects;
- while faults are active, a read right after a write or a delete reflects it;
- a search across both shards returns the oracle's nearest neighbors, in order;
- the sweep injected at least a set number of partitions, crashes and dropped
  messages for its seed count, so a quiet run cannot pass.

The Raft sweep, `TestRaft_SafetyInvariants_Seeded`, checks four safety properties
from the Raft paper (election safety, log matching, leader completeness and
state machine safety) on groups of three and five. The single-engine sweep,
`TestDST_ManySeeds`, checks the store count, the set of indexed ids and the
reachability of every vector through the graph against an oracle
(`engine/dst/invariants.go`). In the power-loss test, a write the group
acknowledged is still there after the cut; the same scenario with fsync turned
into a no-op brings the write back on none of the three replicas.

## Build and run

Requires Go 1.26.10, the toolchain named in `go.work`.

    make build       # build every package under engine/
    make test        # run the tests with -short, the three sweeps at 40 seeds
    make test-race   # the same under the race detector

The commands from here on run in `engine/`. The full sweeps:

    go test ./naylamp/ -run '^TestClusterDST_Seeded$' -count=1 -v -timeout 60m
    go test ./raft/ -run '^TestRaft_SafetyInvariants_Seeded$' -count=1 -v -timeout 60m
    go test ./dst/ -run '^TestDST_ManySeeds$' -count=1 -v -timeout 60m
    go test ./naylamp/ -run '^TestQuorumPowerLoss_' -count=1 -v
    go test ./hnsw/ -run '^TestHNSW_RecallLargeScale$' -count=1 -v -timeout 30m

`NAYLAMP_CLUSTER_SEEDS`, `NAYLAMP_RAFT_SEEDS` and `NAYLAMP_DST_SEEDS` set the
number of seeds (defaults 500, 300 and 1,000). To replay one seed of the cluster
sweep, here seed 17:

    NAYLAMP_CLUSTER_SEED=17 go test ./naylamp/ -run '^TestClusterDST_SeededReplay$' -count=1 -v

SIFT1M is the ANN_SIFT1M set of the TEXMEX corpus (http://corpus-texmex.irisa.fr/).
With `sift_base.fvecs`, `sift_query.fvecs` and `sift_groundtruth.ivecs` in one directory:

    NAYLAMP_SIFT_DIR=/path/to/sift go test ./hnsw/ -run '^TestHNSW_SIFTScale$' -count=1 -v -timeout 720m

## Results

Measured on 6 and 7 December 2026 (UTC) at commit 69d5be1, go1.26.10, Apple M1 Max, 10 cores, 64 GB:

| Test | Seeds | Result | From the log |
|---|---|---|---|
| Cluster sweep | 500 | passed in 484 s | 269 partitions, 477 crashes, 1,373 elections, 2,846 acknowledged writes, 968 reads checked, 27,303 of 752,711 messages dropped, 25,646 duplicated |
| Raft sweep | 300 | passed in 1.2 s | 449 elections, 18,358 entries committed, 146,627 of 1,220,324 messages dropped, 128,947 duplicated |
| Single-engine sweep | 1,000 | passed in 181 s | 2,000,000 operations, 2,000 per seed |
| Power loss | | 2 of 2 tests passed | the cut removed 24 unsynced bytes from the entry logs of 2 of the 3 replicas; the write came back on 3 of 3, and with fsync a no-op all 3 refused to start |
| Recall at 50,000 vectors | | recall@10 = 0.994 | random vectors of 64 dimensions, 50 queries, floor 0.95, passed in 134 s |
| SIFT1M | | recall@10 = 0.9942 at efSearch 100, 0.9990 at 300, 0.9993 at 600 to 2,400 | 1,000,000 vectors of 128 dimensions, 10,000 queries, passed in 4,928 s |
| `make test`, `make test-race` | 40 per sweep | all 10 packages with tests passed | in 215 s and 234 s |

Every push to main runs `.github/workflows/ci.yml`: build, vet, the tests with
`-short` under the race detector, the recall floor at 50,000 vectors, govulncheck,
golangci-lint, five guard scripts in `gate/` that test the project's own
safeguards, and the tests of `gate/hygiene`.

## Repository layout

| Path | Contents |
|---|---|
| `engine/vector` | vector store, L2 and cosine distance, brute-force search used as ground truth |
| `engine/hnsw` | HNSW index: insert, delete, search |
| `engine/persist` | write-ahead log, checkpoints, snapshots, compaction, crash recovery |
| `engine/raft` | Raft core: election with pre-vote, log replication, snapshot transfer, read index |
| `engine/cluster` | simulated network, TCP transport with mutual TLS that ties each frame to its sender's certificate, shard map |
| `engine/naylamp` | collections, replicated nodes, router, client protocol, cluster tests |
| `engine/faultio` | file layer and the fsync-boundary disk used in the power-loss tests |
| `engine/dst` | single-engine simulation against an oracle |
| `engine/cmd` | `naylampd`, a node or routing client process, and `naylamp`, an interactive demo |
| `gate` | scripts that run the cluster on three Linux hosts with real failures |

## License

MIT. See `LICENSE`.
