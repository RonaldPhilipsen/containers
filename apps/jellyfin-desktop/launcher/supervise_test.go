package main

import (
	"context"
	"os"
	"path/filepath"
	"strings"
	"sync"
	"syscall"
	"testing"
	"time"
)

// One supervisor for all tests: each one reaps every child of the process.
var testSupervisor = sync.OnceValue(newSupervisor)

func fastRestarts(t *testing.T) {
	t.Helper()
	oldMin, oldMax := restartMin, restartMax
	restartMin, restartMax = 10*time.Millisecond, 40*time.Millisecond
	t.Cleanup(func() { restartMin, restartMax = oldMin, oldMax })
}

func TestSuperviseRestartsUntilCleanExit(t *testing.T) {
	fastRestarts(t)
	count := filepath.Join(t.TempDir(), "count")
	// Exits with 1, then is killed by SIGKILL, then exits with 0.
	script := `n=$(cat "$1" 2>/dev/null || echo 0); n=$((n+1)); echo $n > "$1"
case $n in 1) exit 1;; 2) kill -KILL $$;; *) exit 0;; esac`
	prepared := 0
	code := supervise(testSupervisor(), []string{"/bin/sh", "-c", script, "sh", count}, func(context.Context) { prepared++ })
	if code != 0 {
		t.Errorf("supervise() = %d; want 0", code)
	}
	if prepared != 3 {
		t.Errorf("prepare ran %d times; want 3, once before every start", prepared)
	}
}

func TestSuperviseStartError(t *testing.T) {
	if code := supervise(testSupervisor(), []string{"/nonexistent"}, func(context.Context) {}); code != 1 {
		t.Errorf("supervise() = %d; want 1", code)
	}
}

func TestSuperviseForwardsSIGTERM(t *testing.T) {
	s := testSupervisor()
	t.Cleanup(func() {
		s.mu.Lock()
		s.stopping = false
		s.mu.Unlock()
	})
	done := make(chan int)
	go func() {
		// Exits with 3 on SIGTERM, so the code shows that the signal
		// reached the child and that its exit code comes back.
		done <- supervise(s, []string{"/bin/sh", "-c", `trap 'exit 3' TERM; while :; do sleep 0.05; done`}, func(context.Context) {})
	}()
	deadline := time.Now().Add(5 * time.Second)
	for {
		s.mu.Lock()
		running := s.child != 0
		s.mu.Unlock()
		if running {
			break
		}
		if time.Now().After(deadline) {
			t.Fatal("the child did not start")
		}
		time.Sleep(10 * time.Millisecond)
	}
	time.Sleep(100 * time.Millisecond) // let the shell set its trap
	s.stop(syscall.SIGTERM)
	select {
	case code := <-done:
		if code != 3 {
			t.Errorf("supervise() = %d; want 3, the child's exit code", code)
		}
	case <-time.After(5 * time.Second):
		t.Fatal("supervise() did not return after SIGTERM")
	}
}

func TestSuperviseReapsOrphans(t *testing.T) {
	// The child leaves a grandchild behind. In the container the launcher
	// is PID 1 and inherits it; here, the test process becomes its
	// subreaper, as PID 1 would.
	if err := setChildSubreaper(); err != nil {
		t.Skip(err)
	}
	pidFile := filepath.Join(t.TempDir(), "pid")
	code := supervise(testSupervisor(), []string{"/bin/sh", "-c", `sleep 0.1 & echo $! > "$1"; exit 0`, "sh", pidFile}, func(context.Context) {})
	if code != 0 {
		t.Fatalf("supervise() = %d; want 0", code)
	}
	b, err := os.ReadFile(pidFile)
	if err != nil {
		t.Fatal(err)
	}
	stat := filepath.Join("/proc", strings.TrimSpace(string(b)), "stat")
	deadline := time.Now().Add(5 * time.Second)
	for {
		if _, err := os.Stat(stat); os.IsNotExist(err) {
			return // reaped
		}
		if time.Now().After(deadline) {
			s, _ := os.ReadFile(stat)
			t.Fatalf("the orphan was not reaped: %s", s)
		}
		time.Sleep(20 * time.Millisecond)
	}
}

func setChildSubreaper() error {
	const prSetChildSubreaper = 36
	_, _, errno := syscall.RawSyscall(syscall.SYS_PRCTL, prSetChildSubreaper, 1, 0)
	if errno != 0 {
		return errno
	}
	return nil
}

func TestExitCode(t *testing.T) {
	tests := []struct {
		ws   syscall.WaitStatus
		want int
	}{
		{0 << 8, 0},                   // exited 0
		{3 << 8, 3},                   // exited 3
		{syscall.WaitStatus(15), 0},   // SIGTERM
		{syscall.WaitStatus(2), 0},    // SIGINT
		{syscall.WaitStatus(9), 137},  // SIGKILL
		{syscall.WaitStatus(11), 139}, // SIGSEGV
	}
	for _, tt := range tests {
		if got := exitCode(tt.ws); got != tt.want {
			t.Errorf("exitCode(%#x) = %d; want %d", uint32(tt.ws), got, tt.want)
		}
	}
}
