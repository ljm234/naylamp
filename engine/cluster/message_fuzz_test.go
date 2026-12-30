package cluster

import (
	"bytes"
	"testing"
)

// FuzzDecodeMessage checks that what is read as a frame is what would be written
// for it.
func FuzzDecodeMessage(f *testing.F) {
	frame, err := EncodeMessage(Envelope{From: 2, To: 1, Kind: 1, Payload: []byte("hello")})
	if err != nil {
		f.Fatalf("encode: %v", err)
	}
	f.Add(frame)
	f.Add(frame[:len(frame)-1])
	f.Add([]byte("hello"))
	f.Fuzz(func(t *testing.T, data []byte) {
		env, err := DecodeMessage(data)
		if err != nil {
			return
		}
		again, err := EncodeMessage(env)
		if err != nil || !bytes.Equal(again, data) {
			t.Fatalf("%x is read as %+v, which is written as %x (%v)", data, env, again, err)
		}
	})
}
