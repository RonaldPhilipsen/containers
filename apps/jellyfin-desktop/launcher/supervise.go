package main

import (
	"fmt"
	"log"
	"os"
	"os/signal"
	"sync"
	"syscall"
	"time"
)

// Restart delays: the first restart waits restartMin, every quick crash
// doubles the wait up to restartMax, and a run of stableAfter resets it.
var (
	restartMin  = time.Second
	restartMax  = 30 * time.Second
	stableAfter = time.Minute
)

// supervisor runs one child at a time and reaps every process that ends
// up under it. As PID 1 it inherits the orphans of the client, such as
// QtWebEngine helpers, and must reap them.
type supervisor struct {
	mu       sync.Mutex
	child    int // pid of the running child, 0 if none
	exited   chan syscall.WaitStatus
	stopping bool
}

func newSupervisor() *supervisor {
	s := &supervisor{exited: make(chan syscall.WaitStatus, 1)}
	sigs := make(chan os.Signal, 8)
	signal.Notify(sigs, syscall.SIGCHLD, syscall.SIGTERM, syscall.SIGINT)
	go func() {
		for sig := range sigs {
			if sig == syscall.SIGCHLD {
				s.reap()
			} else {
				s.stop(sig.(syscall.Signal))
			}
		}
	}()
	return s
}

// reap collects every child that has exited, and reports the client's
// status.
func (s *supervisor) reap() {
	s.mu.Lock()
	defer s.mu.Unlock()
	for {
		var ws syscall.WaitStatus
		pid, err := syscall.Wait4(-1, &ws, syscall.WNOHANG, nil)
		if pid <= 0 || err != nil {
			return
		}
		if pid == s.child {
			s.child = 0
			s.exited <- ws
		}
	}
}

// stop forwards the signal to the child. Without a child, for example
// during the wait for the Wayland socket or a restart delay, the launcher
// exits at once.
func (s *supervisor) stop(sig syscall.Signal) {
	s.mu.Lock()
	defer s.mu.Unlock()
	s.stopping = true
	if s.child == 0 {
		os.Exit(0)
	}
	_ = syscall.Kill(s.child, sig)
}

// run starts argv and waits until it exits.
func (s *supervisor) run(argv []string) (syscall.WaitStatus, error) {
	s.mu.Lock()
	p, err := os.StartProcess(argv[0], argv, &os.ProcAttr{
		Env:   os.Environ(),
		Files: []*os.File{os.Stdin, os.Stdout, os.Stderr},
	})
	if err != nil {
		s.mu.Unlock()
		return 0, err
	}
	s.child = p.Pid
	s.mu.Unlock()
	ws := <-s.exited
	_ = p.Release()
	return ws, nil
}

// supervise runs prepare and then argv, again and again, until argv exits
// with code 0 or the supervisor gets SIGTERM or SIGINT. It returns the
// exit code for the launcher. A crash, or a client that loses its Wayland
// display (Qt exits with code 1), leads to a restart after a delay.
func supervise(s *supervisor, argv []string, prepare func()) int {
	delay := restartMin
	for {
		prepare()
		start := time.Now()
		ws, err := s.run(argv)
		switch {
		case err != nil:
			log.Printf("start %s: %v", argv[0], err)
			return 1
		case s.isStopping():
			return exitCode(ws)
		case ws.Exited() && ws.ExitStatus() == 0:
			return 0
		}
		if time.Since(start) >= stableAfter {
			delay = restartMin
		}
		log.Printf("%s %s, restarting in %s", argv[0], describe(ws), delay)
		time.Sleep(delay)
		delay = min(2*delay, restartMax)
	}
}

func (s *supervisor) isStopping() bool {
	s.mu.Lock()
	defer s.mu.Unlock()
	return s.stopping
}

// exitCode is the shell convention: the exit status, or 128 + signal.
// SIGTERM and SIGINT count as a clean stop.
func exitCode(ws syscall.WaitStatus) int {
	switch {
	case ws.Exited():
		return ws.ExitStatus()
	case ws.Signaled() && (ws.Signal() == syscall.SIGTERM || ws.Signal() == syscall.SIGINT):
		return 0
	case ws.Signaled():
		return 128 + int(ws.Signal())
	}
	return 1
}

func describe(ws syscall.WaitStatus) string {
	if ws.Signaled() {
		return fmt.Sprintf("stopped by signal %d (%s)", ws.Signal(), ws.Signal())
	}
	return fmt.Sprintf("exited with code %d", ws.ExitStatus())
}
