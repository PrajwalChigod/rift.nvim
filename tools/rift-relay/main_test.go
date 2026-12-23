package main

import (
	"os"
	"path/filepath"
	"testing"
)

func TestParseAddr(t *testing.T) {
	for line, want := range map[string]string{
		"DAP server listening at: 127.0.0.1:41235\n": "127.0.0.1:41235",
		"Debug server listening at ::1:41235\n":      "[::1]:41235",
		"Debug server listening at 127.0.0.1:8123\n": "127.0.0.1:8123",
	} {
		if got, ok := parseAddr(line); !ok || got != want {
			t.Errorf("parseAddr(%q) = %q, %v; want %q", line, got, ok, want)
		}
	}
	if _, ok := parseAddr("Type 'dlv help' for list of commands.\n"); ok {
		t.Error("took a line without an address")
	}
}

func TestProcesses(t *testing.T) {
	root := t.TempDir()
	dir := filepath.Join(root, "42")
	if err := os.Mkdir(dir, 0o755); err != nil {
		t.Fatal(err)
	}
	write := func(name, body string) {
		if err := os.WriteFile(filepath.Join(dir, name), []byte(body), 0o644); err != nil {
			t.Fatal(err)
		}
	}
	write("status", "Name:\tnode\nPPid:\t1\nUid:\t1000\t1000\t1000\t1000\n")
	write("cmdline", "node\x00src/server.js\x00")
	got := processes(root)
	if len(got) != 1 || got[0].Pid != 42 || got[0].UID != 1000 || len(got[0].Args) != 2 {
		t.Errorf("processes = %+v", got)
	}
}
