package naylamp

import (
	"testing"

	"naylamp/engine/cluster"
	"naylamp/engine/raft"
)

// farBehindDim gives vectors of 256 KiB, so that a few dozen writes are more
// than one message can carry (16 MiB).
const farBehindDim = 1 << 16

// TestHost_AFollowerFarBehindDoesNotStopTheGroup cuts one of three nodes off and
// writes more than fits in one message. The other two have to go on, and the
// third has to catch up when it comes back.
func TestHost_AFollowerFarBehindDoesNotStopTheGroup(t *testing.T) {
	ids := []cluster.NodeID{1, 2, 3}
	cfg := cluster.Config{Nodes: []cluster.NodeAddr{{ID: 1}, {ID: 2}, {ID: 3}}}
	net := cluster.NewSimNet(7, cluster.SimConfig{MinLatency: 1, MaxLatency: 1})
	defer net.Close()
	hosts := map[cluster.NodeID]*Host{}
	for _, id := range ids {
		node, err := OpenNode(t.TempDir(), id, cfg, farBehindDim, testRNG(uint64(id)+5), NodeOptions{})
		if err != nil {
			t.Fatalf("open %d: %v", id, err)
		}
		host, err := NewHost(node, func(h cluster.Handler) cluster.Transport {
			tr, terr := net.Endpoint(id, h)
			if terr != nil {
				t.Fatalf("endpoint %d: %v", id, terr)
			}
			return tr
		})
		if err != nil {
			t.Fatalf("host %d: %v", id, err)
		}
		hosts[id] = host
	}
	defer func() {
		for _, h := range hosts {
			_ = h.Close()
		}
	}()

	lead := driveHostsUntilLeader(t, net, hosts, ids, 400)
	away := cluster.None
	for _, id := range ids {
		if id != lead {
			away = id
		}
	}
	for _, id := range ids {
		if id != away {
			net.Partition(away, id)
			net.Partition(id, away)
		}
	}

	const writes = 80 // 20 MiB
	vec := make([]float32, farBehindDim)
	for i := 1; i <= writes; i++ {
		vec[i] = 1
		if _, err := hosts[lead].Upsert(uint64(i), vec); err != nil {
			t.Fatalf("write %d of %d with node %d away: %v", i, writes, away, err)
		}
		driveHosts(t, net, hosts, ids, 4)
	}
	if got := hosts[lead].Role(); got != raft.RoleLeader {
		t.Fatalf("node %d is a %v after the writes, want leader", lead, got)
	}

	net.HealAll()
	for i := 0; i < 400 && hosts[away].LastIndex() < hosts[lead].LastIndex(); i++ {
		driveHosts(t, net, hosts, ids, 1)
	}
	driveHosts(t, net, hosts, ids, 20)
	if hosts[away].StateHash() != hosts[lead].StateHash() {
		t.Fatalf("node %d is at entry %d of %d, or holds other data", away, hosts[away].LastIndex(), hosts[lead].LastIndex())
	}
}
