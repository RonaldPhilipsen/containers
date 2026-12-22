// Command grayjay-plugins makes sure that a list of Grayjay plugins
// (sources) is installed and enabled in a running Grayjay Desktop.
//
// Grayjay has no file or flag for this. Its local web server installs a
// plugin on request, but it accepts requests only from its own window: the
// window adds a token that never leaves the process. So this program asks
// the window to send the requests. It connects to the DevTools port of
// Grayjay's Chromium (--remote-debugging-port) and runs a script in the
// page of the interface. Grayjay then installs a plugin as it does for the
// "Install from URL" button: it checks the signature, tests the script and
// stores it encrypted.
//
// The kiosk launcher runs this program after every start of Grayjay
// (KIOSK_POST_START). A plugin that is installed already is left alone, so
// it keeps its login and its settings. The program enables a plugin only
// when it installs it: a plugin that the user switched off stays off.
//
// Environment:
//
//	GRAYJAY_PLUGINS     addresses of plugin configurations, separated by
//	                    spaces or line ends. Empty: do nothing
//	GRAYJAY_DEBUG_PORT  the DevTools port (default 9222)
package main

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"log"
	"net/http"
	"os"
	"strings"
	"time"

	"github.com/coder/websocket"
)

var (
	// startTimeout is how long Grayjay gets to show its interface.
	startTimeout = 5 * time.Minute
	// callTimeout is the limit for one pass over the list. Grayjay
	// downloads and tests every plugin that it installs.
	callTimeout = 5 * time.Minute
	// A plugin host can be out of reach just after the node starts, so a
	// failed install is tried again.
	attempts   = 5
	retryDelay = time.Minute
)

// result is what the page script reports for one plugin address.
type result struct {
	URL    string `json:"url"`
	Name   string `json:"name"`
	Action string `json:"action"` // "installed", "present" or "failed"
	Error  string `json:"error"`
}

// pageScript runs in the page of the Grayjay interface. It installs every
// address in the list that no installed plugin has as its source, and
// enables the plugins that it installed.
const pageScript = `(async (urls) => {
  const get = async (path) => {
    const r = await fetch(path);
    const text = await r.text();
    let body = null;
    try { body = JSON.parse(text); } catch (e) {}
    if (!r.ok) throw new Error((body && body.message) || ("HTTP " + r.status));
    return body;
  };
  const installed = await get("/sources/Sources");
  const out = [];
  for (const url of urls) {
    const have = installed.find((s) => s.sourceUrl === url);
    if (have) { out.push({url, name: have.name, action: "present"}); continue; }
    try {
      const s = await get("/sources/SourceInstall?url=" + encodeURIComponent(url));
      await get("/sources/SourceEnable?id=" + encodeURIComponent(s.id));
      out.push({url, name: s.name, action: "installed"});
    } catch (e) {
      out.push({url, action: "failed", error: String(e.message || e)});
    }
  }
  return JSON.stringify(out);
})(%s)`

func main() {
	log.SetFlags(0)
	log.SetPrefix("grayjay-plugins: ")
	urls := strings.Fields(os.Getenv("GRAYJAY_PLUGINS"))
	if len(urls) == 0 {
		return
	}
	port := os.Getenv("GRAYJAY_DEBUG_PORT")
	if port == "" {
		port = "9222"
	}
	if err := run(context.Background(), "http://127.0.0.1:"+port, urls); err != nil {
		log.Fatal(err)
	}
}

// run installs the plugins, and tries the failed ones again a few times.
func run(ctx context.Context, devtools string, urls []string) error {
	for attempt := 1; ; attempt++ {
		results, err := ensure(ctx, devtools, urls)
		if err != nil {
			return err
		}
		var failed []string
		changed := false
		for _, r := range results {
			switch r.Action {
			case "installed":
				changed = true
				log.Printf("installed and enabled %s (%s)", r.Name, r.URL)
			case "present":
				if attempt == 1 {
					log.Printf("%s is installed (%s)", r.Name, r.URL)
				}
			default:
				failed = append(failed, r.URL)
				log.Printf("could not install %s: %s", r.URL, r.Error)
			}
		}
		if changed {
			// The interface loaded its list of sources before the install.
			if err := reload(ctx, devtools); err != nil {
				log.Printf("reload the interface: %v", err)
			}
		}
		if len(failed) == 0 {
			return nil
		}
		if attempt == attempts {
			return fmt.Errorf("%d of %d plugins are not installed", len(failed), len(urls))
		}
		urls = failed
		time.Sleep(retryDelay)
	}
}

// ensure runs the page script for the addresses and returns its report.
func ensure(ctx context.Context, devtools string, urls []string) ([]result, error) {
	list, err := json.Marshal(urls)
	if err != nil {
		return nil, err
	}
	ctx, cancel := context.WithTimeout(ctx, startTimeout+callTimeout)
	defer cancel()
	value, err := evaluate(ctx, devtools, fmt.Sprintf(pageScript, list))
	if err != nil {
		return nil, err
	}
	var results []result
	if err := json.Unmarshal([]byte(value), &results); err != nil {
		return nil, fmt.Errorf("the report of the page script: %w", err)
	}
	return results, nil
}

func reload(ctx context.Context, devtools string) error {
	ctx, cancel := context.WithTimeout(ctx, time.Minute)
	defer cancel()
	_, err := evaluate(ctx, devtools, `(location.reload(), "")`)
	return err
}

// target is a DevTools target, as /json/list returns it.
type target struct {
	Type string `json:"type"`
	URL  string `json:"url"`
	WS   string `json:"webSocketDebuggerUrl"`
}

// interfacePage waits for the page of the Grayjay interface and returns
// the address of its DevTools socket.
func interfacePage(ctx context.Context, devtools string) (string, error) {
	deadline := time.Now().Add(startTimeout)
	for {
		targets, err := targets(ctx, devtools)
		for _, t := range targets {
			if t.Type == "page" && strings.Contains(t.URL, "/web/") && t.WS != "" {
				return t.WS, nil
			}
		}
		if time.Now().After(deadline) {
			if err == nil {
				err = errors.New("no page of the Grayjay interface")
			}
			return "", fmt.Errorf("DevTools at %s: %w", devtools, err)
		}
		select {
		case <-ctx.Done():
			return "", ctx.Err()
		case <-time.After(2 * time.Second):
		}
	}
}

func targets(ctx context.Context, devtools string) ([]target, error) {
	req, err := http.NewRequestWithContext(ctx, http.MethodGet, devtools+"/json/list", nil)
	if err != nil {
		return nil, err
	}
	resp, err := http.DefaultClient.Do(req)
	if err != nil {
		return nil, err
	}
	defer resp.Body.Close()
	if resp.StatusCode != http.StatusOK {
		return nil, fmt.Errorf("status %s", resp.Status)
	}
	var list []target
	return list, json.NewDecoder(resp.Body).Decode(&list)
}

// evaluate runs a JavaScript expression in the interface page, waits for
// its promise and returns the string that it gives.
func evaluate(ctx context.Context, devtools, expression string) (string, error) {
	ws, err := interfacePage(ctx, devtools)
	if err != nil {
		return "", err
	}
	// No Origin header: Chromium refuses DevTools connections from a web
	// page origin unless --remote-allow-origins permits it.
	conn, _, err := websocket.Dial(ctx, ws, nil)
	if err != nil {
		return "", fmt.Errorf("connect to the page: %w", err)
	}
	defer conn.CloseNow()
	conn.SetReadLimit(16 << 20)

	request, err := json.Marshal(map[string]any{
		"id":     1,
		"method": "Runtime.evaluate",
		"params": map[string]any{
			"expression":    expression,
			"awaitPromise":  true,
			"returnByValue": true,
		},
	})
	if err != nil {
		return "", err
	}
	if err := conn.Write(ctx, websocket.MessageText, request); err != nil {
		return "", err
	}
	for {
		_, data, err := conn.Read(ctx)
		if err != nil {
			return "", fmt.Errorf("read from the page: %w", err)
		}
		var reply struct {
			ID    int `json:"id"`
			Error *struct {
				Message string `json:"message"`
			} `json:"error"`
			Result struct {
				Result struct {
					Value any `json:"value"`
				} `json:"result"`
				ExceptionDetails *struct {
					Text      string `json:"text"`
					Exception struct {
						Description string `json:"description"`
					} `json:"exception"`
				} `json:"exceptionDetails"`
			} `json:"result"`
		}
		if err := json.Unmarshal(data, &reply); err != nil || reply.ID != 1 {
			continue // an event, not the reply
		}
		if reply.Error != nil {
			return "", errors.New(reply.Error.Message)
		}
		if d := reply.Result.ExceptionDetails; d != nil {
			return "", fmt.Errorf("page script: %s %s", d.Text, d.Exception.Description)
		}
		s, _ := reply.Result.Result.Value.(string)
		return s, nil
	}
}
