package main

import "testing"

// TestParseNodeList reads lists as they are written after -peers and -group. Id 0
// is refused here, because it is the one that means no node.
func TestParseNodeList(t *testing.T) {
	for list, want := range map[string]int{
		"":                                 0,
		"1=a:1":                            1,
		" 1=a:1 , 2=b:2 ,":                 2,
		"0=a:1":                            -1,
		"1=a:1,0=b:2":                      -1,
		"1":                                -1,
		"1=":                               -1,
		"x=a:1":                            -1,
		"-1=a:1":                           -1,
		"18446744073709551616=a:1":         -1,
		"18446744073709551615=[::1]:65535": 1,
	} {
		nodes, err := parseNodeList(list)
		if got := len(nodes); (err != nil) != (want < 0) || err == nil && got != want {
			t.Errorf("%q gives %d nodes and %v, want %d", list, got, err, want)
		}
	}
}
