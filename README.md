# Naylamp

Naylamp is a distributed vector database written in Go. It stores vectors by id
and answers nearest-neighbor queries, by cosine distance, with an HNSW index.
Each shard is a Raft group of replicas, a router sends each write to its shard's
leader and merges searches from every shard into one top-k, and nodes talk over
TCP with mutual TLS 1.3. The engine uses only the Go standard library.

A write is acknowledged once a majority of its shard's replicas have it on disk,
in the Raft log, and the leader has applied it. A replica that restarts rebuilds
its vectors and its index from that log. Folding a long log into a snapshot is
implemented and tested, but no command turns it on yet, so the log of a running
node only grows. A damaged entry in the last file of that log, which holds up to 64
MiB, is taken for one that the power cut short, also when it had been synced: the
replica drops it with all the ones after it, and does not say so yet. A client that
waits too long for an answer sends the write again, and the nodes do not tell a
repeated write from a new one yet: when the copy arrives after a newer write of the
same id, it replaces that vector.

The cluster is tested in deterministic simulation. One seed fixes every message
delay, drop and duplicate, every partition, every crash and restart and the speed
of every clock, so any run can be replayed exactly. Kills and losses of power are
tested the same way, on a simulated disk that loses what was not fsynced.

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
| Clocks | the clock of each node runs at a speed of its own, from a fifth slower to a quarter faster than the network's | `engine/naylamp/cluster_dst_test.go` |
| Power loss | all three replicas of a group lose power, the followers in the middle of their own writes; every file is cut back to its size at the last fsync, and one that was created, renamed or removed since the last fsync of its directory is as it was then | `engine/faultio/disk.go`, `engine/naylamp/quorum_powerloss_test.go` |
| Kills and power loss at random moments | a process ends when it asks for a sync, while it writes or while it starts: it is killed, or its machine loses the power; and now and then the three machines of a group lose it at once. Of what was not synced, any part can be missing, and not only the end | `engine/naylamp/power_dst_test.go`, `engine/persist/power_dst_test.go` |
| Power loss under a file system | a disk that the kernel takes for a real one loses its power: of what was written since its last flush any part can be there, sector by sector; ext4, XFS and Btrfs are mounted again over what is left, and the databases in them are opened | `engine/faultio/drive`, `engine/naylamp/drive_linux_test.go`, `engine/persist/drive_linux_test.go` |
| Torn and corrupted log tails | in the Raft log, a record cut short by a power loss and a byte that fails its checksum; in the log of `engine/persist`, garbage bytes and a cut at every byte; in both, zeros from every byte of a record on | `engine/raft/persisted_test.go`, `engine/raft/storage_test.go`, `engine/persist/crash_inject_test.go`, `engine/persist/wal_test.go` |

The cluster sweep, `TestClusterDST_Seeded`, runs two shards of three replicas
under delay, loss, duplication, partitions, crashes, restarts and clocks of
different speeds, and checks that:

- once the cluster heals, a search finds every vector that was acknowledged and
  not deleted since;
- the replicas of each shard hold identical state, compared by hash;
- each shard holds exactly the ids that an in-memory oracle expects;
- while faults are active, every read that completes right after a write or a
  delete reflects it;
- a search across both shards returns the oracle's nearest neighbors, in order;
- the sweep injected at least a set number of partitions, crashes and dropped
  messages for its seed count, so a quiet run cannot pass.

The sweep sends writes only to a shard whose three replicas are up and connected,
which keeps the oracle exact, and up to four of them at once. Partitions and
crashes hit the other shard or fall between writes; delay, loss and duplication
never stop. Two seeds of three fold the log into snapshots every few entries, so
a replica that was away takes one from its leader. The client is also started
again while it waits for answers, and the new one must not take them for its own.

The power sweep, `TestPowerDST_Seeded`, runs one group of three on the simulated
disk, with messages that are late, lost or duplicated and a node that is cut off
now and then, and ends its processes at random moments of their writes. No node
may refuse to start, no term may have two leaders, and at the end the three
replicas agree and have every write that was acknowledged and every one that any
of them had applied. `engine/persist` has a sweep of the same name for the
database of one node.

The Raft sweep, `TestRaft_SafetyInvariants_Seeded`, checks four safety properties
from the Raft paper (election safety, log matching, leader completeness and
state machine safety) on groups of three and five. The single-engine sweep,
`TestDST_ManySeeds`, drives one collection in memory and checks the ids in the
store, the ids in the index and the reachability of every vector through the
graph against an oracle (`engine/dst/invariants.go`).
`TestDST_QueriesAnswerExactly` puts queries for random points among the writes,
and each answer has to be the exact one. In the power-loss test, a write the
group acknowledged is still there after the cut; the same scenario with fsync
turned into a no-op brings the write back on none of the three replicas.

Seven fuzz tests put arbitrary bytes in the place of what comes over the
network. Whatever a client sends, a node refuses it or answers it, and goes on. A
client also goes on after anything that comes to it. Bytes that are read as a
message come out the same when that message is written again. The nodes of a group
trust each other, as in Raft, but none of them writes to its disk a command or an
image that it cannot read.

## Build and run

Requires Go 1.27.5, the toolchain named in `go.work`.

    make build       # build every package under engine/
    make test        # run the tests with -short, each sweep at 40 seeds
    make test-race   # the same under the race detector

The commands from here on run in `engine/`. The full sweeps:

    go test ./naylamp/ -run '^TestClusterDST_Seeded$' -count=1 -v -timeout 60m
    go test ./raft/ -run '^TestRaft_SafetyInvariants_Seeded$' -count=1 -v -timeout 60m
    go test ./dst/ -run '^TestDST_ManySeeds$' -count=1 -v -timeout 60m
    go test ./naylamp/ ./persist/ -run '^TestPowerDST_Seeded$' -count=1 -v -timeout 60m
    go test ./naylamp/ -run '^TestQuorumPowerLoss_' -count=1 -v
    go test ./hnsw/ -run '^TestHNSW_RecallLargeScale$' -count=1 -v -timeout 30m

`NAYLAMP_CLUSTER_SEEDS`, `NAYLAMP_RAFT_SEEDS`, `NAYLAMP_DST_SEEDS` and, for the
power sweep of a group, `NAYLAMP_CUT_SEEDS` set the number of seeds (defaults 500,
300, 1,000 and 300). With fewer than 40, a sweep can fail because too few faults
came up in it. To replay one seed of the cluster sweep or of the power sweep, here
seed 17:

    NAYLAMP_CLUSTER_SEED=17 go test ./naylamp/ -run '^TestClusterDST_SeededReplay$' -count=1 -v
    NAYLAMP_CUT_SEED=17 go test ./naylamp/ -run '^TestPowerDST_SeededReplay$' -count=1 -v

The disks that lose their power under a file system need Linux, root, `xfsprogs` and
`btrfs-progs`:

    go test -exec 'sudo NAYLAMP_DRIVES=ext4,xfs,btrfs unshare -m' ./faultio/drive ./naylamp ./persist -run '^Test(Left|Drive)_' -count=1 -v

SIFT1M is the ANN_SIFT1M set of the TEXMEX corpus (http://corpus-texmex.irisa.fr/).
With `sift_base.fvecs`, `sift_query.fvecs` and `sift_groundtruth.ivecs` in one directory:

    NAYLAMP_SIFT_DIR=/path/to/sift go test ./hnsw/ -run '^TestHNSW_SIFTScale$' -count=1 -v -timeout 720m

## Results

Measured on 31 December 2026 (UTC) at commit 1ca38de, go1.27.5, Apple M1 Max, 10 cores, 64 GB:

| Test | Seeds | Result | From the log |
|---|---|---|---|
| Cluster sweep | 500 | passed in 677 s | 269 partitions, 478 crashes, 1,369 elections, 300 snapshots installed, 440 restarts of the client, 5,128 acknowledged writes, 1,367 reads checked, 28,592 of 787,955 messages dropped, 26,823 duplicated |
| Power sweep, a group of three | 300 | passed in 23 s | 6,518 acknowledged writes, 2,428 processes killed, 2,428 power cuts of one machine and 1,204 of the three at once, which took unsynced data from a machine 1,714 times, 1,670 terms, 461 snapshots installed |
| Power sweep, the engine of one node | 100 | passed in 22 s | 46,060 operations, 2,999 processes killed, 3,001 power cuts, 1,982 of which took unsynced data, 4,142 checkpoints |
| Raft sweep | 300 | passed in 0.4 s | 443 elections, 18,351 entries committed, 43,749 of 364,159 messages dropped, 38,308 duplicated |
| Single-engine sweep | 1,000 | passed in 195 s | 2,000,000 operations, 2,000 per seed |
| Power loss | | 3 of 3 tests passed | the cut removed 24 unsynced bytes from the entry logs of 2 of the 3 replicas; the write came back on 3 of 3, and with fsync a no-op all 3 refused to start |
| Recall at 50,000 vectors | | recall@10 = 0.994 | random vectors of 64 dimensions, 50 queries, floor 0.95, passed in 174 s |
| SIFT1M | | recall@10 = 0.9942 at efSearch 100, 0.9990 at 300, 0.9993 at 600 to 2,400 | 1,000,000 vectors of 128 dimensions, 10,000 queries, passed in 5,821 s |
| `make test`, `make test-race` | 40 per sweep | all 10 packages with tests passed | in 296 s and 337 s |

The two recall rows measure the index alone, in one process: cosine distance for
the random vectors, L2 distance for SIFT1M.

[Run 5](https://github.com/ljm234/naylamp/actions/runs/53026820086) of the
workflow Power passed every gate of `gate/` over three virtual machines, on 31
December 2026 (UTC) at the same commit. Two of the gates cut the power of the
machines while they write, in five rounds each:

| Gate | Acknowledged when the power went | Found afterwards | Without fsync |
|---|---|---|---|
| `p2.sh`, the log of a group of three | 178 writes | all of them, on the three machines | acknowledged writes were lost on the three in every round |
| `persist.sh`, the engine of one node | 7,742 operations | all of them | acknowledged operations were lost on the three in every round |

A cut is a restart of the kernel without a sync: it takes what a machine had
only in its memory, and not what its disk holds in its cache. The disks of
`engine/faultio/drive` lose that too. On the three machines a write of a client
that stays connected took 13.8 ms, the median of 199, with no real network in
it, because they share one computer.

Every push to main and every pull request to it runs `.github/workflows/ci.yml`:
build, vet, the tests with `-short` under the race detector, the recall floor at
50,000 vectors, govulncheck, golangci-lint, ShellCheck, and the tests of the
scripts in `gate/`, which [its README](gate/README.md) lists. In one of them, real
nodes run on three network namespaces with a firewall each, and lose their leader
by a kill and by a cut of the network. Another job takes the power of the disks
under ext4, XFS and Btrfs. Once a week, `.github/workflows/weekly.yml` runs the
tests without `-short`, but for two that build an index of 1,500,000 vectors and the
one of SIFT1M, which needs its files. It also runs the cluster, power and Raft
sweeps, the tests of `-service-health` and the ones of those disks with many more
seeds, and the fuzz tests for ten minutes each. Also once a week,
`.github/workflows/power.yml` makes three virtual machines, runs every gate on
them, and cuts their power while they write.

## Repository layout

| Path | Contents |
|---|---|
| `engine/vector` | vector store, L2 and cosine distance, brute-force search used as ground truth |
| `engine/hnsw` | HNSW index: insert, delete, search |
| `engine/persist` | the block format and the index encoding the cluster uses, and a single-node engine with its own write-ahead log, checkpoints and crash recovery, which no command starts |
| `engine/raft` | Raft core: election with pre-vote, log replication, snapshot transfer, read index; its log, vote and snapshot on disk |
| `engine/cluster` | simulated network, TCP transport with mutual TLS that ties each frame to its sender's certificate, shard map |
| `engine/naylamp` | replicated nodes, router, client protocol, in-memory collections, cluster tests |
| `engine/faultio` | file layer, the fsync-boundary disk used in the power-loss tests, and a disk for the kernel of Linux that can lose its power |
| `engine/dst` | simulation of one in-memory collection against an oracle |
| `engine/cmd` | `naylampd`, a node or routing client process, and `naylamp`, an interactive demo |
| `gate` | scripts that run the cluster on three Linux hosts with real failures, and the tests of those scripts; its [README](gate/README.md) is a guide |

## License

MIT. See `LICENSE`.
