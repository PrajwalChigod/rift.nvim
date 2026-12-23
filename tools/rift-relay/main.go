// Command rift-relay is the one helper rift puts beside a debug adapter
// inside a tooling container. It is a static binary, so it runs in any image,
// distroless included.
//
//	rift-relay exec [--port-file F] [--signal-first PID:USR1] -- cmd args...
//	    Start an adapter that only speaks TCP (`dlv dap`, js-debug), read the
//	    port it announces, connect once and bridge that connection to stdio.
//	rift-relay connect [--wait D] (host:port | --port-file F)
//	    Bridge stdio to a port in this network namespace: a child session, or
//	    a debugger that is already listening.
//	rift-relay ps
//	    The processes in this pid namespace, as JSON.
//	rift-relay signal PID NAME
//	    Send USR1 or TERM to a process.
//
// Only DAP bytes ever reach stdout. Everything else goes to stderr.
package main

import (
	"bufio"
	"encoding/json"
	"errors"
	"flag"
	"fmt"
	"io"
	"net"
	"os"
	"os/exec"
	"path/filepath"
	"regexp"
	"strconv"
	"strings"
	"syscall"
	"time"
)

// "DAP server listening at: 127.0.0.1:41235", "Debug server listening at ::1:41235"
var announced = regexp.MustCompile(`listening at:?\s+(\S+):(\d+)`)

const (
	announceTimeout = 30 * time.Second
	// How long an adapter gets to exit by itself once its client is gone.
	exitGrace = 2 * time.Second
)

func main() {
	if len(os.Args) < 2 {
		fail(errors.New("usage: rift-relay exec|connect|ps|signal"))
	}
	var err error
	switch args := os.Args[2:]; os.Args[1] {
	case "exec":
		err = runExec(args)
	case "connect":
		err = runConnect(args)
	case "ps":
		err = json.NewEncoder(os.Stdout).Encode(processes("/proc"))
	case "signal":
		err = runSignal(args)
	default:
		err = fmt.Errorf("unknown command %q", os.Args[1])
	}
	if err != nil {
		fail(err)
	}
}

func fail(err error) {
	fmt.Fprintln(os.Stderr, "rift-relay:", err)
	os.Exit(1)
}

func runExec(args []string) error {
	fs := flag.NewFlagSet("exec", flag.ExitOnError)
	portFile := fs.String("port-file", "", "write the adapter's address here")
	first := fs.String("signal-first", "", "PID:NAME, sent before the adapter starts")
	fs.Parse(args)
	if pid, name, ok := strings.Cut(*first, ":"); ok {
		if err := runSignal([]string{pid, name}); err != nil {
			return fmt.Errorf("signal %s: %w", *first, err)
		}
	}
	argv := fs.Args()
	if len(argv) == 0 {
		return errors.New("exec: no command")
	}

	cmd := exec.Command(argv[0], argv[1:]...)
	stdout, err := cmd.StdoutPipe()
	if err != nil {
		return err
	}
	cmd.Stderr = os.Stderr
	if err := cmd.Start(); err != nil {
		return err
	}
	exited := make(chan error, 1)
	addr := make(chan string, 1)
	go func() {
		watch(stdout, addr)
		exited <- cmd.Wait()
	}()

	select {
	case a := <-addr:
		conn, err := net.Dial("tcp", a)
		if err != nil {
			cmd.Process.Kill()
			return err
		}
		if *portFile != "" {
			if err := writeAtomic(*portFile, a); err != nil {
				cmd.Process.Kill()
				return err
			}
			defer os.Remove(*portFile)
		}
		bridge(conn)
	case err := <-exited:
		return fmt.Errorf("%s exited before it was listening: %v", argv[0], err)
	case <-time.After(announceTimeout):
		cmd.Process.Kill()
		return fmt.Errorf("%s announced no port in %s", argv[0], announceTimeout)
	}

	select {
	case <-exited:
	case <-time.After(exitGrace):
		cmd.Process.Kill()
	}
	return nil
}

// watch passes the adapter's stdout on to stderr and sends the first address
// it announces.
func watch(r io.Reader, addr chan<- string) {
	sent := false
	in := bufio.NewReader(r)
	for {
		line, err := in.ReadString('\n')
		if line != "" {
			fmt.Fprint(os.Stderr, line)
			if !sent {
				if a, ok := parseAddr(line); ok {
					addr <- a
					sent = true
				}
			}
		}
		if err != nil {
			return
		}
	}
}

func parseAddr(line string) (string, bool) {
	m := announced.FindStringSubmatch(line)
	if m == nil {
		return "", false
	}
	return net.JoinHostPort(strings.Trim(m[1], "[]"), m[2]), true
}

func runConnect(args []string) error {
	fs := flag.NewFlagSet("connect", flag.ExitOnError)
	portFile := fs.String("port-file", "", "read the address from this file")
	wait := fs.Duration("wait", 5*time.Second, "how long to retry a refused connection")
	fs.Parse(args)

	deadline := time.Now().Add(*wait)
	for {
		addr := fs.Arg(0)
		var err error
		if *portFile != "" {
			var b []byte
			b, err = os.ReadFile(*portFile)
			addr = strings.TrimSpace(string(b))
		}
		if err == nil {
			var conn net.Conn
			// The first connection that succeeds is the session: `dlv dap`
			// serves exactly one, so nothing here may probe and hang up.
			if conn, err = net.Dial("tcp", addr); err == nil {
				bridge(conn)
				return nil
			}
		}
		if time.Now().After(deadline) {
			return err
		}
		time.Sleep(50 * time.Millisecond)
	}
}

// bridge copies stdio to conn and back until the adapter closes its side, or
// until exitGrace after stdin closes.
func bridge(conn net.Conn) {
	defer conn.Close()
	done := make(chan struct{})
	go func() {
		io.Copy(os.Stdout, conn)
		close(done)
	}()
	go func() {
		io.Copy(conn, os.Stdin)
		if c, ok := conn.(*net.TCPConn); ok {
			c.CloseWrite()
		}
		time.Sleep(exitGrace)
		conn.Close()
	}()
	<-done
}

func writeAtomic(path, content string) error {
	tmp := path + ".tmp"
	if err := os.WriteFile(tmp, []byte(content), 0o644); err != nil {
		return err
	}
	return os.Rename(tmp, path)
}

type process struct {
	Pid  int      `json:"pid"`
	Ppid int      `json:"ppid"`
	UID  int      `json:"uid"`
	Name string   `json:"name"`
	Exe  string   `json:"exe,omitempty"`
	Args []string `json:"args"`
}

// processes lists what /proc shows, without this process itself.
func processes(root string) []process {
	out := []process{}
	entries, _ := os.ReadDir(root)
	for _, e := range entries {
		pid, err := strconv.Atoi(e.Name())
		if err != nil || pid == os.Getpid() {
			continue
		}
		dir := filepath.Join(root, e.Name())
		status, err := os.ReadFile(filepath.Join(dir, "status"))
		if err != nil {
			continue
		}
		p := process{Pid: pid, Args: []string{}}
		for _, line := range strings.Split(string(status), "\n") {
			f := strings.Fields(line)
			if len(f) < 2 {
				continue
			}
			switch f[0] {
			case "Name:":
				p.Name = strings.Join(f[1:], " ")
			case "PPid:":
				p.Ppid, _ = strconv.Atoi(f[1])
			case "Uid:":
				p.UID, _ = strconv.Atoi(f[1])
			}
		}
		cmdline, _ := os.ReadFile(filepath.Join(dir, "cmdline"))
		if s := strings.TrimRight(string(cmdline), "\x00"); s != "" {
			p.Args = strings.Split(s, "\x00")
		}
		p.Exe, _ = os.Readlink(filepath.Join(dir, "exe"))
		out = append(out, p)
	}
	return out
}

func runSignal(args []string) error {
	if len(args) != 2 {
		return errors.New("usage: rift-relay signal PID USR1|TERM")
	}
	pid, err := strconv.Atoi(args[0])
	if err != nil || pid <= 0 {
		return fmt.Errorf("bad pid %q", args[0])
	}
	sig, ok := map[string]syscall.Signal{"USR1": syscall.SIGUSR1, "TERM": syscall.SIGTERM}[args[1]]
	if !ok {
		return fmt.Errorf("unsupported signal %q", args[1])
	}
	return syscall.Kill(pid, sig)
}
