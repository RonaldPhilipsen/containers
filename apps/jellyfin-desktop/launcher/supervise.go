package main

import (
	"context"
	"fmt"
	"log"
	"os"
	"os/signal"
	"sync"
	"syscall"
	"time"

	"go.opentelemetry.io/otel/attribute"
	"go.opentelemetry.io/otel/trace"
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
		exit(0)
	}
	_ = syscall.Kill(s.child, sig)
}

// start starts argv as the child.
func (s *supervisor) start(argv []string) (*os.Process, error) {
	s.mu.Lock()
	defer s.mu.Unlock()
	p, err := os.StartProcess(argv[0], argv, &os.ProcAttr{
		Env:   os.Environ(),
		Files: []*os.File{os.Stdin, os.Stdout, os.Stderr},
	})
	if err != nil {
		return nil, err
	}
	s.child = p.Pid
	return p, nil
}

// wait waits until the child exits.
func (s *supervisor) wait(p *os.Process) syscall.WaitStatus {
	ws := <-s.exited
	_ = p.Release()
	return ws
}

// supervise runs prepare and then argv, again and again, until argv exits
// with code 0 or the supervisor gets SIGTERM or SIGINT. It returns the
// exit code for the launcher. A crash, or a client that loses its Wayland
// display (Qt exits with code 1), leads to a restart after a delay.
//
// Every start is a trace: the span "client.start" covers the restart
// delay, prepare and the start of the client, and ends once it runs.
func supervise(s *supervisor, argv []string, prepare func(context.Context)) int {
	delay := time.Duration(0)
	for attempt := 1; ; attempt++ {
		ctx, span := tracer.Start(context.Background(), "client.start",
			trace.WithAttributes(attribute.Int("client.start.attempt", attempt)))
		if delay > 0 {
			_, wait := tracer.Start(ctx, "restart.delay")
			time.Sleep(delay)
			wait.End()
		}
		prepare(ctx)
		p, err := s.start(argv)
		if err != nil {
			spanError(span, err)
			span.End()
			log.Printf("start %s: %v", argv[0], err)
			return 1
		}
		span.End()
		recordStart(ctx)
		start := time.Now()
		ws := s.wait(p)
		recordExit(ctx, ws)
		switch {
		case s.isStopping():
			return exitCode(ws)
		case ws.Exited() && ws.ExitStatus() == 0:
			return 0
		}
		switch {
		case delay == 0 || time.Since(start) >= stableAfter:
			delay = restartMin
		default:
			delay = min(2*delay, restartMax)
		}
		log.Printf("%s %s, restarting in %s", argv[0], describe(ws), delay)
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
