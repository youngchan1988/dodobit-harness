// Stream unit tests: hello buffering, ping/pong cursor behavior, malformed
// frame tolerance, unsubscribe, waitFor timeout, and close semantics.

package harness

import (
	"encoding/json"
	"net/http"
	"net/http/httptest"
	"strings"
	"sync"
	"testing"
	"time"

	"github.com/gorilla/websocket"
)

// startStreamMock serves a websocket that greets with `hello`, sends one
// malformed frame, answers every {"type":"ping"} with {"type":"pong"}, and
// records what the client sent.
func startStreamMock(t *testing.T) *httptest.Server {
	t.Helper()
	upgrader := websocket.Upgrader{}
	received := &[]string{}
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		conn, err := upgrader.Upgrade(w, r, nil)
		if err != nil {
			return
		}
		defer conn.Close()
		_ = conn.WriteMessage(websocket.TextMessage, []byte(`{"type":"hello","mode":"mock"}`))
		_ = conn.WriteMessage(websocket.TextMessage, []byte(`not-json at all`))
		for {
			_, data, err := conn.ReadMessage()
			if err != nil {
				return
			}
			var frame map[string]any
			if json.Unmarshal(data, &frame) != nil {
				continue
			}
			*received = append(*received, string(data))
			if frame["type"] == "ping" {
				_ = conn.WriteMessage(websocket.TextMessage, []byte(`{"type":"pong"}`))
			}
		}
	}))
	t.Cleanup(srv.Close)
	return srv
}

func newStreamForTest(t *testing.T) *Stream {
	t.Helper()
	srv := startStreamMock(t)
	wsURL := "ws" + strings.TrimPrefix(srv.URL, "http")
	stream, err := Connect(wsURL, 5*time.Second)
	if err != nil {
		t.Fatalf("connect: %v", err)
	}
	t.Cleanup(stream.Close)
	return stream
}

func frameTypes(frames []Frame) []string {
	out := make([]string, len(frames))
	for i, f := range frames {
		out[i] = FrameType(f)
	}
	return out
}

func TestStreamHelloBufferingMalformedFramesAndPingPong(t *testing.T) {
	stream := newStreamForTest(t)

	hello, err := stream.WaitFor(func(f Frame) bool { return FrameType(f) == "hello" }, 2*time.Second)
	if err != nil {
		t.Fatalf("waitFor hello: %v", err)
	}
	if got, want := hello["mode"], "mock"; got != want {
		t.Fatalf("hello mode = %v, want %v", got, want)
	}

	// hello + malformed: the malformed frame must be ignored.
	frames := stream.Frames()
	if len(frames) != 1 {
		t.Fatalf("buffered frames = %d, want 1 (malformed frames ignored)", len(frames))
	}

	if err := stream.Ping(2 * time.Second); err != nil {
		t.Fatalf("ping: %v", err)
	}

	// hello + pong buffered after the ping round-trip.
	frames = stream.Frames()
	if len(frames) != 2 || FrameType(frames[1]) != "pong" {
		t.Fatalf("buffered frames after ping = %v, want [hello pong]", frameTypes(frames))
	}
}

func TestStreamOnFrameAndUnsubscribe(t *testing.T) {
	stream := newStreamForTest(t)

	var mu sync.Mutex
	delivered, pongs := 0, 0
	unsubscribe := stream.OnFrame(func(f Frame) {
		mu.Lock()
		delivered++
		if FrameType(f) == "pong" {
			pongs++
		}
		mu.Unlock()
	})

	if err := stream.Ping(2 * time.Second); err != nil {
		t.Fatalf("ping: %v", err)
	}
	// The live stream may deliver hello after the subscription; the pong must
	// be among the delivered frames.
	waitFor(t, func() bool {
		mu.Lock()
		defer mu.Unlock()
		return pongs >= 1
	}, 2*time.Second, "subscriber never saw the pong")

	unsubscribe()
	if err := stream.Ping(2 * time.Second); err != nil {
		t.Fatalf("second ping: %v", err)
	}
	// Only the first ping's pong may have reached the subscriber: hello (maybe)
	// + pong before the unsubscribe, nothing afterwards.
	mu.Lock()
	defer mu.Unlock()
	if pongs != 1 || delivered > 2 {
		t.Fatalf("after unsubscribe: delivered=%d pongs=%d, want delivered<=2 pongs=1", delivered, pongs)
	}
}

func waitFor(t *testing.T, condition func() bool, timeout time.Duration, message string) {
	t.Helper()
	deadline := time.Now().Add(timeout)
	for time.Now().Before(deadline) {
		if condition() {
			return
		}
		time.Sleep(10 * time.Millisecond)
	}
	t.Fatal(message)
}

func TestStreamWaitForTimesOut(t *testing.T) {
	stream := newStreamForTest(t)

	_, err := stream.WaitFor(func(f Frame) bool { return false }, 100*time.Millisecond)
	hErr := harnessErr(t, err)
	if !strings.Contains(hErr.Message, "waitFor timeout") {
		t.Fatalf("error = %v, want a waitFor timeout", hErr)
	}
}

func TestStreamCloseFailsPendingWaiters(t *testing.T) {
	stream := newStreamForTest(t)

	done := make(chan error, 1)
	go func() {
		_, err := stream.WaitFor(func(f Frame) bool { return FrameType(f) == "never" }, 10*time.Second)
		done <- err
	}()
	time.Sleep(100 * time.Millisecond) // let the waiter register
	stream.Close()
	select {
	case err := <-done:
		if err == nil || !strings.Contains(err.Error(), "websocket closed") {
			t.Fatalf("waiter error = %v, want websocket closed", err)
		}
	case <-time.After(2 * time.Second):
		t.Fatal("pending waiter was not released on close")
	}
}
