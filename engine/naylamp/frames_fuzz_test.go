package naylamp

import (
	"bytes"
	"testing"

	"naylamp/engine/cluster"
	"naylamp/engine/faultio"
	"naylamp/engine/raft"
)

// The fuzz tests of this file look for a frame that stops a process, or that is
// taken for something it does not say. go test runs them over the frames given
// here, and go test -fuzz over any that it can think of.

// seedFrames gives a fuzz test one frame of each class, and some that are not one.
func seedFrames(f *testing.F, from, to cluster.NodeID) {
	f.Helper()
	add := func(data []byte, err error) {
		if err != nil {
			f.Fatalf("make a frame: %v", err)
		}
		f.Add(false, uint16(0), data)
		env, derr := cluster.DecodeMessage(data)
		if derr != nil {
			f.Fatalf("read it back: %v", derr)
		}
		f.Add(true, uint16(env.Kind), env.Payload)
	}
	for _, req := range []ClientRequest{
		{Op: ReqUpsert, ReqID: 1, ID: 7, Vec: []float32{1, 0, 0}},
		{Op: ReqDelete, ReqID: 2, ID: 7},
		{Op: ReqSearch, ReqID: 3, K: 2, Vec: []float32{1, 0, 0}},
		{Op: ReqUpsert, ReqID: 4, ID: 7, Vec: []float32{1, 0, 0}, Heard: true},
		{Op: ReqLeader, ID: 1},
	} {
		add(EncodeClientRequest(from, to, req))
	}
	for _, resp := range []ClientResponse{
		{ReqID: 1, Status: StatusOK, Index: 5},
		{ReqID: 1, Status: StatusOK},
		{ReqID: 2, Status: StatusNotLeader, Leader: 2},
		{ReqID: 3, Status: StatusInvalidArgument},
		{ReqID: 30, Status: StatusLeader, Leader: 1},
	} {
		add(EncodeClientResponse(from, to, resp))
	}
	add(raft.EncodeMsg(raft.Message{Kind: raft.MsgApp, From: from, To: to, Term: 9, Entries: []raft.Entry{{Index: 1, Term: 9, Data: encodeDelete(7)}}}))
	f.Add(false, uint16(0), []byte("hello"))
	f.Add(true, uint16(999), []byte{})
}

// theFrame is what a fuzz test sends: the bytes as they are, or as the body of a
// frame of that kind.
func theFrame(framed bool, kind uint16, data []byte, from, to cluster.NodeID) []byte {
	if !framed {
		return data
	}
	frame, err := cluster.EncodeMessage(cluster.Envelope{From: from, To: to, Kind: cluster.Kind(kind), Payload: data})
	if err != nil {
		return data
	}
	return frame
}

// FuzzHost_AFrameOfTheClient sends a node that leads a group of one whatever its
// client can send. It may refuse it or answer it, and has to go on.
func FuzzHost_AFrameOfTheClient(f *testing.F) {
	seedFrames(f, routerID, 1)
	f.Fuzz(func(t *testing.T, framed bool, kind uint16, data []byte) {
		disk := faultio.NewDisk()
		disk.SkipRealSync()
		node, err := OpenNode(t.TempDir(), 1, cluster.Config{Nodes: []cluster.NodeAddr{{ID: 1}}}, 3, testRNG(1), NodeOptions{ServiceHealth: true, Opener: disk.Opener()})
		if err != nil {
			t.Fatalf("open: %v", err)
		}
		var deliver cluster.Handler
		host, err := NewHost(node, func(h cluster.Handler) cluster.Transport {
			deliver = h
			return &sentFrames{}
		})
		if err != nil {
			t.Fatalf("host: %v", err)
		}
		defer func() { _ = host.Close() }()
		for host.Role() != raft.RoleLeader {
			if terr := host.Tick(); terr != nil {
				t.Fatalf("tick: %v", terr)
			}
		}
		term := host.Consensus().Term
		deliver(routerID, theFrame(framed, kind, data, routerID, 1))
		for range 3 {
			if terr := host.Tick(); terr != nil {
				t.Fatalf("one frame of the client stopped the node: %v", terr)
			}
		}
		if c := host.Consensus(); c.Role != raft.RoleLeader || c.Term != term {
			t.Fatalf("one frame of the client took the node out of office: %+v", c)
		}
	})
}

// FuzzRouterHost_AFrameOfAnybody is the same of a client that waits for the
// answer to a write and to a search. The frame comes from the replica that was
// asked, and again when the client asks who leads.
func FuzzRouterHost_AFrameOfAnybody(f *testing.F) {
	seedFrames(f, 1, routerID)
	f.Fuzz(func(t *testing.T, framed bool, kind uint16, data []byte) {
		router, err := NewRouterWithOptions(routerID, cluster.ShardMap{Groups: []cluster.Config{{Nodes: []cluster.NodeAddr{{ID: 1}, {ID: 2}}}}}, RouterOptions{ServiceHealth: true})
		if err != nil {
			t.Fatalf("new router: %v", err)
		}
		var deliver cluster.Handler
		rh, err := NewRouterHost(router, func(h cluster.Handler) cluster.Transport {
			deliver = h
			return &sentFrames{}
		})
		if err != nil {
			t.Fatalf("router host: %v", err)
		}
		if _, err = rh.Upsert(7, []float32{1, 0, 0}); err != nil {
			t.Fatalf("upsert: %v", err)
		}
		if _, err = rh.Search([]float32{1, 0, 0}, 3); err != nil {
			t.Fatalf("search: %v", err)
		}
		frame := theFrame(framed, kind, data, 1, routerID)
		deliver(1, frame)
		for now := range cluster.Tick(200) {
			if now == 31 {
				deliver(1, frame)
			}
			if terr := rh.Tick(now); terr != nil {
				t.Fatalf("one frame stopped the client: %v", terr)
			}
		}
	})
}

// FuzzClientMessages checks that what is read as a request or as a response is
// what would be written for it, so no two readings of one frame can differ.
func FuzzClientMessages(f *testing.F) {
	seedFrames(f, routerID, 1)
	f.Fuzz(func(t *testing.T, _ bool, _ uint16, data []byte) {
		if req, err := DecodeClientRequest(cluster.Envelope{From: routerID, To: 1, Kind: ClientKind, Payload: data}); err == nil {
			frame, eerr := EncodeClientRequest(routerID, 1, req)
			same(t, frame, eerr, ClientKind, data)
		}
		if resp, err := DecodeClientResponse(cluster.Envelope{From: routerID, To: 1, Kind: ClientRespKind, Payload: data}); err == nil {
			frame, eerr := EncodeClientResponse(routerID, 1, resp)
			same(t, frame, eerr, ClientRespKind, data)
		}
	})
}

func same(t *testing.T, frame []byte, err error, kind cluster.Kind, payload []byte) {
	t.Helper()
	if err != nil {
		t.Fatalf("%x is read, and cannot be written: %v", payload, err)
	}
	if env, derr := cluster.DecodeMessage(frame); derr != nil || env.Kind != kind || !bytes.Equal(env.Payload, payload) {
		t.Fatalf("%x is read, and is written as %x (%v)", payload, env.Payload, derr)
	}
}

// FuzzDecodeCommand is the same of the commands that a leader sends in its entries.
func FuzzDecodeCommand(f *testing.F) {
	f.Add(encodeUpsert(7, []float32{1, 0, 0}))
	f.Add(encodeDelete(7))
	f.Add([]byte("x"))
	f.Fuzz(func(t *testing.T, data []byte) {
		cmd, err := decodeCommand(data)
		if err != nil {
			return
		}
		again := encodeDelete(cmd.ID)
		if cmd.Op == opUpsert {
			again = encodeUpsert(cmd.ID, cmd.Vec)
		}
		if !bytes.Equal(again, data) {
			t.Fatalf("%x is read, and is written as %x", data, again)
		}
	})
}

// FuzzDecodeImage reads the state that a leader sends to a member that is far
// behind. An image that is not whole has to give an error and nothing else.
func FuzzDecodeImage(f *testing.F) {
	node, err := OpenNode(f.TempDir(), 1, cluster.Config{Nodes: []cluster.NodeAddr{{ID: 1}}}, 3, testRNG(1), NodeOptions{})
	if err != nil {
		f.Fatalf("open: %v", err)
	}
	defer func() { _ = node.Close() }()
	for node.Role() != raft.RoleLeader {
		if _, terr := node.Tick(); terr != nil {
			f.Fatalf("tick: %v", terr)
		}
	}
	for id := range uint64(3) {
		if _, _, uerr := node.Upsert(id+1, []float32{1, float32(id), 0}); uerr != nil {
			f.Fatalf("upsert: %v", uerr)
		}
	}
	image, err := node.buildImage()
	if err != nil {
		f.Fatalf("image: %v", err)
	}
	f.Add(image)
	f.Add(image[:len(image)/2])
	f.Fuzz(func(_ *testing.T, data []byte) { _, _, _ = decodeImage(data, 3) })
}
