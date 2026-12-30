// Command naylampd runs one process of a Naylamp deployment: a replicated node
// or a routing client. Unlike the demo in cmd/naylamp, it is built to be operated
// rather than explored: the TLS material comes only from the environment, so a
// deployment has exactly one channel for the secret, and the client runs the
// operation that its flags say and exits with a status code rather than dropping
// into an interactive REPL. Correctness itself lives in the seeded simulation,
// never here.
package main

import (
	"fmt"
	"os"
	"runtime"
	"runtime/debug"
	"strconv"
	"strings"

	"naylamp/engine/cluster"
)

func main() {
	if len(os.Args) < 2 {
		usage()
		os.Exit(2)
	}
	switch os.Args[1] {
	case "node":
		runNode(os.Args[2:])
	case "client":
		runClient(os.Args[2:])
	case "verify-log":
		runVerifyLog(os.Args[2:])
	case "state-hash":
		runStateHash(os.Args[2:])
	case "compare-logs":
		runCompareLogs(os.Args[2:])
	case "version":
		fmt.Println(version())
	default:
		usage()
		os.Exit(2)
	}
}

func usage() {
	fmt.Fprintln(os.Stderr, "usage: naylampd <command> [flags]")
	fmt.Fprintln(os.Stderr, "commands:")
	fmt.Fprintln(os.Stderr, "  node        run one replica of a shard group until a signal stops it")
	fmt.Fprintln(os.Stderr, "  client      run an operation, once or several times, and exit")
	fmt.Fprintln(os.Stderr, "  verify-log  audit a cold copy of a replica's committed log against a workload manifest")
	fmt.Fprintln(os.Stderr, "  state-hash  print the committed-data digest of a cold copy, to compare across replicas")
	fmt.Fprintln(os.Stderr, "  compare-logs  check that cold copies agree over the span they share")
	fmt.Fprintln(os.Stderr, "  version     print the commit and the toolchain this program was built from")
	fmt.Fprintln(os.Stderr, "the mutual TLS material is read from the environment, never from flags:")
	fmt.Fprintln(os.Stderr, "  NAYLAMP_TLS_CERT  this process's certificate PEM file")
	fmt.Fprintln(os.Stderr, "  NAYLAMP_TLS_KEY   this process's private key PEM file")
	fmt.Fprintln(os.Stderr, "  NAYLAMP_TLS_CA    the CA certificate PEM file to trust")
	fmt.Fprintln(os.Stderr, "run 'naylampd <command> -h' for a command's flags")
}

// version says what this program was built from: the commit, whether the tree had
// changes that were not committed, the toolchain and the platform. The commit is
// written in the binary by the build, and a build outside the repository does not
// have it.
func version() string {
	commit, changes := "unknown", ""
	if info, ok := debug.ReadBuildInfo(); ok {
		for _, s := range info.Settings {
			switch {
			case s.Key == "vcs.revision":
				commit = s.Value
			case s.Key == "vcs.modified" && s.Value == "true":
				changes = " with changes that are not committed"
			}
		}
	}
	return fmt.Sprintf("naylampd commit %s%s, %s, %s/%s", commit, changes, runtime.Version(), runtime.GOOS, runtime.GOARCH)
}

// nodeAddr binds a node id to the address it is dialed at, parsed from the
// id=addr entries a node's -peers or the client's -group flags carry.
type nodeAddr struct {
	id   cluster.NodeID
	addr string
}

// parseNodeList parses a comma-separated list of id=addr entries. An empty
// string is a valid empty list, which is how a single-node group is spelled.
func parseNodeList(s string) ([]nodeAddr, error) {
	var out []nodeAddr
	for part := range strings.SplitSeq(s, ",") {
		part = strings.TrimSpace(part)
		if part == "" {
			continue
		}
		kv := strings.SplitN(part, "=", 2)
		if len(kv) != 2 {
			return nil, fmt.Errorf("entry %q is not id=addr", part)
		}
		id, err := strconv.ParseUint(strings.TrimSpace(kv[0]), 10, 64)
		if err != nil {
			return nil, fmt.Errorf("entry %q has a bad id: %w", part, err)
		}
		if id == 0 {
			return nil, fmt.Errorf("entry %q uses the reserved node id 0", part)
		}
		addr := strings.TrimSpace(kv[1])
		if addr == "" {
			return nil, fmt.Errorf("entry %q has an empty address", part)
		}
		out = append(out, nodeAddr{id: cluster.NodeID(id), addr: addr})
	}
	return out, nil
}

// tlsMaterialFromEnv loads the transport TLS material from the three required
// environment variables, failing loudly and naming the first missing one. This
// is the only source of TLS material for naylampd: there are no TLS flags, so a
// deployment provides the certificate, key, and CA exactly one way. The demo in
// cmd/naylamp takes them as flags instead; this is the production boundary.
func tlsMaterialFromEnv() (cluster.TLSMaterial, error) {
	cert := os.Getenv("NAYLAMP_TLS_CERT")
	key := os.Getenv("NAYLAMP_TLS_KEY")
	ca := os.Getenv("NAYLAMP_TLS_CA")
	for _, v := range []struct{ name, val string }{
		{"NAYLAMP_TLS_CERT", cert},
		{"NAYLAMP_TLS_KEY", key},
		{"NAYLAMP_TLS_CA", ca},
	} {
		if v.val == "" {
			return cluster.TLSMaterial{}, fmt.Errorf("%s is required; naylampd reads its TLS material from the environment, not flags", v.name)
		}
	}
	return cluster.LoadTLSMaterial(cert, key, ca)
}
