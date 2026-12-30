package raft

import (
	"bytes"
	"testing"

	"naylamp/engine/cluster"
)

// FuzzDecodeMsg checks that what is read as a message is what would be written for
// it, so no two readings of one frame can differ, and that nothing else is read.
func FuzzDecodeMsg(f *testing.F) {
	for _, m := range []Message{
		{Kind: MsgApp, From: 2, To: 1, Term: 9, LogIndex: 3, LogTerm: 8, Commit: 3, Entries: []Entry{{Index: 4, Term: 9, Data: []byte("a")}, {Index: 5, Term: 9}}},
		{Kind: MsgAppResp, From: 2, To: 1, Term: 9, LastIndex: 5, ReadCtx: 7, Granted: true, Reached: true},
		{Kind: MsgSnap, From: 2, To: 1, Term: 9, LogIndex: 5, LogTerm: 9, Offset: 4, Chunk: []byte("state"), Done: true},
	} {
		frame, err := EncodeMsg(m)
		if err != nil {
			f.Fatalf("encode: %v", err)
		}
		env, err := cluster.DecodeMessage(frame)
		if err != nil {
			f.Fatalf("decode: %v", err)
		}
		f.Add(env.Payload)
	}
	f.Fuzz(func(t *testing.T, body []byte) {
		m, err := DecodeMsgEnvelope(cluster.Envelope{From: 2, To: 1, Kind: EnvelopeKind, Payload: body})
		if err != nil {
			return
		}
		frame, err := EncodeMsg(m)
		if err != nil {
			t.Fatalf("%x is read as %+v, which cannot be written: %v", body, m, err)
		}
		env, err := cluster.DecodeMessage(frame)
		if err != nil || !bytes.Equal(env.Payload, body) {
			t.Fatalf("%x is read as %+v, which is written as %x (%v)", body, m, env.Payload, err)
		}
	})
}
