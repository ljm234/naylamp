package main

import (
	"bufio"
	"errors"
	"io"
	"os"
	"strings"
	"testing"
	"testing/synctest"
	"time"

	"naylamp/engine/cluster"
	"naylamp/engine/naylamp"
)

// newStdin swaps os.Stdin for a file holding exactly the given bytes, and puts it
// back when the test ends. The file is created rather than opened, so the
// test hands the scanner a descriptor it made itself and no path is ever read
// from a variable, which is what gosec's G304 is about.
func newStdin(t *testing.T, input string) {
	t.Helper()
	f, err := os.CreateTemp(t.TempDir(), "stdin")
	if err != nil {
		t.Fatalf("create the input: %v", err)
	}
	if _, werr := f.WriteString(input); werr != nil {
		t.Fatalf("write the input: %v", werr)
	}
	if _, serr := f.Seek(0, 0); serr != nil {
		t.Fatalf("rewind the input: %v", serr)
	}
	old := os.Stdin
	os.Stdin = f
	t.Cleanup(func() {
		os.Stdin = old
		_ = f.Close()
	})
}

// A stream that dies mid-read and a stream the operator ended look identical at
// the prompt: the Scan loop stops and the function returns. Only the exit
// status and the message can tell them apart.
//
// A line past the scanner's ceiling gets there, which is what pasting a large
// vector at the prompt produces. The input below is two such lines' worth, so
// Scan stops with its own error before it hands a single field to dispatch, and
// the test asserts that the error comes back. It exercises no command, so the
// zero client is enough.
func TestClientReplReportsAReadFailureInsteadOfEndingSilently(t *testing.T) {
	newStdin(t, strings.Repeat("a", 2*bufio.MaxScanTokenSize)+"\n")

	err := (&client{}).repl()
	if err == nil {
		t.Fatal("a read that died at the scanner's ceiling ended the REPL as if end of input had been typed: the session closes with no message and the process exits zero")
	}
	if !errors.Is(err, bufio.ErrTooLong) {
		t.Fatalf("the REPL reported %v, which does not name the scanner's own error", err)
	}
}

// The control, and it is the half that keeps the row above honest: a stream that
// ends is not a failure, so the ordinary path must still answer nil. Without
// this, a REPL that reported every ending as an error would pass the row above.
func TestClientReplAcceptsEndOfInput(t *testing.T) {
	newStdin(t, "")

	if err := (&client{}).repl(); err != nil {
		t.Fatalf("an empty stream is end of input, not a failure, and it came back as %v", err)
	}
}

// framesSent is a transport that keeps what a view sends.
type framesSent [][]byte

func (f *framesSent) Send(_ cluster.NodeID, data []byte) error {
	*f = append(*f, data)
	return nil
}

func (f *framesSent) Close() error { return nil }

// TestMakeRouterHostNumbersEachViewApart checks that no view uses the request id
// of another. The session goes on from one operation to the next through several
// views, and with ids that repeat, a late reply to an operation that was given
// up would pass for the reply to the one that is waiting.
func TestMakeRouterHostNumbersEachViewApart(t *testing.T) {
	groups := [][]nodeAddr{{{id: 1}, {id: 2}, {id: 3}}}
	seen := map[uint64]int{}
	for gen := range 9 {
		var sent framesSent
		rh := makeRouterHost(groups, gen, &handlerSwap{}, &sent)
		if _, err := rh.Upsert(7, []float32{1, 0, 0}); err != nil || len(sent) != 1 {
			t.Fatalf("view %d: %d frames and %v, want one frame", gen, len(sent), err)
		}
		env, err := cluster.DecodeMessage(sent[0])
		if err != nil {
			t.Fatalf("view %d: %v", gen, err)
		}
		req, err := naylamp.DecodeClientRequest(env)
		if err != nil {
			t.Fatalf("view %d: %v", gen, err)
		}
		if before, ok := seen[req.ReqID]; ok {
			t.Errorf("views %d and %d both use the request id %d", before, gen, req.ReqID)
		}
		seen[req.ReqID] = gen
	}
}

// electing is a transport over a group whose members know no leader until they
// have been asked that many times. Then the one that is asked answers.
type electing struct {
	swap  *handlerSwap
	until int
	asked int
}

func (e *electing) Send(to cluster.NodeID, data []byte) error {
	env, err := cluster.DecodeMessage(data)
	if err != nil {
		return err
	}
	req, err := naylamp.DecodeClientRequest(env)
	if err != nil {
		return err
	}
	resp := naylamp.ClientResponse{ReqID: req.ReqID, Status: naylamp.StatusNotLeader}
	if e.asked++; e.asked > e.until {
		resp.Status, resp.Index = naylamp.StatusOK, 5
	}
	frame, err := naylamp.EncodeClientResponse(to, clientID, resp)
	if err != nil {
		return err
	}
	e.swap.deliver(to, frame)
	return nil
}

func (e *electing) Close() error { return nil }

// TestClientExecuteGoesOnAfterAViewThatGaveUp runs an operation over a group that
// has no leader for as long as one view goes on asking. The next view has to be
// asked, and it is served.
func TestClientExecuteGoesOnAfterAViewThatGaveUp(t *testing.T) {
	synctest.Test(t, func(t *testing.T) {
		swap := &handlerSwap{}
		c := &client{groups: [][]nodeAddr{{{id: 1}, {id: 2}, {id: 3}}}, swap: swap, tr: &electing{swap: swap, until: 9}, dim: 3, deadline: time.Minute, maxRot: 3}
		c.look()
		defer func() { c.stop() }()
		r, w, err := os.Pipe()
		if err != nil {
			t.Fatalf("pipe: %v", err)
		}
		stdout := os.Stdout
		os.Stdout = w
		c.execute(func(rh *naylamp.RouterHost) (uint64, error) { return rh.Upsert(7, []float32{1, 0, 0}) }, describeWrite)
		os.Stdout = stdout
		_ = w.Close()
		out, err := io.ReadAll(r)
		if want := "last status not-leader on view 0; rotating view\nok index=5\n"; err != nil || string(out) != want {
			t.Fatalf("the client says %q (%v), want %q", out, err, want)
		}
	})
}
