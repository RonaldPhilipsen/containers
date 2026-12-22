package main

import (
	"context"
	"encoding/json"
	"net/http"
	"net/http/httptest"
	"strings"
	"sync"
	"testing"
	"time"

	"github.com/coder/websocket"
)

// fakeDevTools is a DevTools endpoint with one page. It answers every
// Runtime.evaluate with the next reply, and records the expressions.
type fakeDevTools struct {
	t       *testing.T
	server  *httptest.Server
	mu      sync.Mutex
	replies []string
	seen    []string
}

func newFakeDevTools(t *testing.T, replies ...string) *fakeDevTools {
	f := &fakeDevTools{t: t, replies: replies}
	mux := http.NewServeMux()
	mux.HandleFunc("/json/list", func(w http.ResponseWriter, r *http.Request) {
		ws := "ws" + strings.TrimPrefix(f.server.URL, "http") + "/devtools/page/1"
		_ = json.NewEncoder(w).Encode([]target{
			{Type: "other", URL: "http://127.0.0.1:1/web/index.html", WS: "ws://127.0.0.1:1/x"},
			{Type: "page", URL: "http://127.0.0.1:1/web/index.html", WS: ws},
		})
	})
	mux.HandleFunc("/devtools/page/1", func(w http.ResponseWriter, r *http.Request) {
		if r.Header.Get("Origin") != "" {
			t.Errorf("the client sent an Origin header: %q", r.Header.Get("Origin"))
		}
		conn, err := websocket.Accept(w, r, nil)
		if err != nil {
			t.Error(err)
			return
		}
		defer conn.CloseNow()
		_, data, err := conn.Read(r.Context())
		if err != nil {
			return
		}
		var req struct {
			ID     int `json:"id"`
			Params struct {
				Expression   string `json:"expression"`
				AwaitPromise bool   `json:"awaitPromise"`
			} `json:"params"`
		}
		if err := json.Unmarshal(data, &req); err != nil {
			t.Error(err)
			return
		}
		f.mu.Lock()
		f.seen = append(f.seen, req.Params.Expression)
		reply := `{"result":{"result":{"value":""}}}`
		if len(f.replies) > 0 {
			reply, f.replies = f.replies[0], f.replies[1:]
		}
		f.mu.Unlock()
		// An event first: the client must skip it.
		_ = conn.Write(r.Context(), websocket.MessageText, []byte(`{"method":"Runtime.consoleAPICalled"}`))
		_ = conn.Write(r.Context(), websocket.MessageText, []byte(`{"id":1,`+reply[1:]))
		conn.Close(websocket.StatusNormalClosure, "")
	})
	f.server = httptest.NewServer(mux)
	t.Cleanup(f.server.Close)
	return f
}

// value wraps a report of the page script in a DevTools reply.
func value(t *testing.T, results []result) string {
	report, _ := json.Marshal(results)
	v, _ := json.Marshal(string(report))
	return `{"result":{"result":{"value":` + string(v) + `}}}`
}

func TestRunInstallsAndReloads(t *testing.T) {
	f := newFakeDevTools(t, value(t, []result{
		{URL: "https://a.example/A.json", Name: "A", Action: "present"},
		{URL: "https://b.example/B.json?server=x", Name: "B", Action: "installed"},
	}))
	urls := []string{"https://a.example/A.json", "https://b.example/B.json?server=x"}
	if err := run(context.Background(), f.server.URL, urls); err != nil {
		t.Fatal(err)
	}
	if len(f.seen) != 2 {
		t.Fatalf("expected the page script and a reload, got %d calls", len(f.seen))
	}
	if !strings.Contains(f.seen[0], `(["https://a.example/A.json","https://b.example/B.json?server=x"])`) {
		t.Errorf("the page script does not get the list: %s", f.seen[0][len(f.seen[0])-120:])
	}
	if !strings.Contains(f.seen[1], "location.reload()") {
		t.Errorf("expected a reload, got %s", f.seen[1])
	}
}

func TestRunNoReloadWithoutChange(t *testing.T) {
	f := newFakeDevTools(t, value(t, []result{{URL: "https://a.example/A.json", Name: "A", Action: "present"}}))
	if err := run(context.Background(), f.server.URL, []string{"https://a.example/A.json"}); err != nil {
		t.Fatal(err)
	}
	if len(f.seen) != 1 {
		t.Fatalf("expected one call, got %d", len(f.seen))
	}
}

func TestRunRetriesOnlyFailed(t *testing.T) {
	retryDelay = time.Millisecond
	f := newFakeDevTools(t,
		value(t, []result{
			{URL: "https://a.example/A.json", Name: "A", Action: "present"},
			{URL: "https://b.example/B.json", Action: "failed", Error: "no route"},
		}),
		value(t, []result{{URL: "https://b.example/B.json", Name: "B", Action: "installed"}}),
	)
	if err := run(context.Background(), f.server.URL, []string{"https://a.example/A.json", "https://b.example/B.json"}); err != nil {
		t.Fatal(err)
	}
	if len(f.seen) != 3 { // two passes and a reload
		t.Fatalf("expected three calls, got %d", len(f.seen))
	}
	if strings.Contains(f.seen[1], "a.example") || !strings.Contains(f.seen[1], "b.example") {
		t.Errorf("the second pass must have only the failed address")
	}
}

func TestRunGivesUp(t *testing.T) {
	retryDelay = time.Millisecond
	attempts = 2
	failed := value(t, []result{{URL: "https://b.example/B.json", Action: "failed", Error: "tampered"}})
	f := newFakeDevTools(t, failed, failed)
	err := run(context.Background(), f.server.URL, []string{"https://b.example/B.json"})
	if err == nil || !strings.Contains(err.Error(), "1 of 1 plugins are not installed") {
		t.Fatalf("expected an error, got %v", err)
	}
}

func TestEvaluateReportsPageException(t *testing.T) {
	f := newFakeDevTools(t, `{"result":{"result":{},"exceptionDetails":{"text":"Uncaught","exception":{"description":"TypeError: x"}}}}`)
	_, err := evaluate(context.Background(), f.server.URL, "x")
	if err == nil || !strings.Contains(err.Error(), "TypeError: x") {
		t.Fatalf("expected the page exception, got %v", err)
	}
}
