// HarnessStream — websocket stream client for the harness service
// (sdk/CONTRACT.md §3), built on github.com/gorilla/websocket.

package harness

import (
	"encoding/json"
	"fmt"
	"sync"
	"time"

	"github.com/gorilla/websocket"
)

// Frame is a websocket frame: a JSON object discriminated by its "type" field.
type Frame = map[string]any

// FrameType returns the frame's "type" discriminator ("" when absent).
func FrameType(frame Frame) string {
	t, _ := frame["type"].(string)
	return t
}

type waiter struct {
	predicate func(Frame) bool
	ch        chan Frame
}

// Stream subscribes to the service's live JSON frames.
type Stream struct {
	// URL is the websocket URL the stream connected to.
	URL string

	conn     *websocket.Conn
	writeMu  sync.Mutex
	mu       sync.Mutex
	frames   []Frame
	subs     map[int]func(Frame)
	nextSub  int
	waiters  map[*waiter]struct{}
	closedCh chan struct{}
	closed   bool
	closeAll sync.Once
}

// Connect dials wsURL and starts the background reader, failing after timeout
// (default 10s).
func Connect(wsURL string, timeout time.Duration) (*Stream, error) {
	if timeout <= 0 {
		timeout = 10 * time.Second
	}
	dialer := websocket.Dialer{HandshakeTimeout: timeout}
	conn, _, err := dialer.Dial(wsURL, nil)
	if err != nil {
		return nil, &HarnessError{Message: fmt.Sprintf("websocket connect failed: %v", err)}
	}
	s := &Stream{
		URL:      wsURL,
		conn:     conn,
		subs:     map[int]func(Frame){},
		waiters:  map[*waiter]struct{}{},
		closedCh: make(chan struct{}),
	}
	go s.read()
	return s, nil
}

// read pumps frames off the socket. It never swallows a close: when the
// connection dies, pending waiters fail with a "websocket closed" error.
// Malformed JSON frames are ignored, mirroring the host.
func (s *Stream) read() {
	for {
		_, payload, err := s.conn.ReadMessage()
		if err != nil {
			s.markClosed()
			return
		}
		var frame Frame
		if err := json.Unmarshal(payload, &frame); err != nil || frame == nil {
			continue
		}
		s.dispatch(frame)
	}
}

func (s *Stream) markClosed() {
	s.mu.Lock()
	s.closed = true
	s.mu.Unlock()
	s.closeAll.Do(func() { close(s.closedCh) })
}

// dispatch appends the frame to the buffered history, resolves matching
// waiters, then notifies subscribers outside the lock (history is not
// replayed to subscribers).
func (s *Stream) dispatch(frame Frame) {
	s.mu.Lock()
	s.frames = append(s.frames, frame)
	subs := make([]func(Frame), 0, len(s.subs))
	for _, sub := range s.subs {
		subs = append(subs, sub)
	}
	for w := range s.waiters {
		if w.predicate(frame) {
			delete(s.waiters, w)
			w.ch <- frame // buffered(1); only dispatch sends, after removal
		}
	}
	s.mu.Unlock()
	for _, sub := range subs {
		sub(frame)
	}
}

// Frames returns a snapshot of every frame received so far (re-read after
// awaits to see newly buffered frames).
func (s *Stream) Frames() []Frame {
	s.mu.Lock()
	defer s.mu.Unlock()
	out := make([]Frame, len(s.frames))
	copy(out, s.frames)
	return out
}

// OnFrame subscribes to every live frame (buffered history is NOT replayed).
// The returned function unsubscribes.
func (s *Stream) OnFrame(subscriber func(Frame)) (unsubscribe func()) {
	s.mu.Lock()
	id := s.nextSub
	s.nextSub++
	s.subs[id] = subscriber
	s.mu.Unlock()
	return func() {
		s.mu.Lock()
		delete(s.subs, id)
		s.mu.Unlock()
	}
}

// WaitFor resolves with the first buffered or live frame matching predicate,
// or fails on timeout.
func (s *Stream) WaitFor(predicate func(Frame) bool, timeout time.Duration) (Frame, error) {
	return s.WaitForFrom(predicate, timeout, 0)
}

// WaitForFrom is WaitFor restricted to frames from fromIndex onwards (used to
// skip past frames already observed).
func (s *Stream) WaitForFrom(predicate func(Frame) bool, timeout time.Duration, fromIndex int) (Frame, error) {
	return s.waitForFrom(predicate, timeout, fromIndex)
}

// waitForFrom is the internal implementation shared by WaitFor/WaitForFrom.
func (s *Stream) waitForFrom(predicate func(Frame) bool, timeout time.Duration, fromIndex int) (Frame, error) {
	if timeout <= 0 {
		timeout = 10 * time.Second
	}
	s.mu.Lock()
	for i := fromIndex; i < len(s.frames); i++ {
		if predicate(s.frames[i]) {
			frame := s.frames[i]
			s.mu.Unlock()
			return frame, nil
		}
	}
	w := &waiter{predicate: predicate, ch: make(chan Frame, 1)}
	s.waiters[w] = struct{}{}
	s.mu.Unlock()
	timer := time.NewTimer(timeout)
	defer timer.Stop()
	select {
	case frame := <-w.ch:
		return frame, nil
	case <-s.closedCh:
		s.mu.Lock()
		delete(s.waiters, w)
		s.mu.Unlock()
		return nil, &HarnessError{Message: "websocket closed"}
	case <-timer.C:
		s.mu.Lock()
		delete(s.waiters, w)
		s.mu.Unlock()
		return nil, &HarnessError{Message: fmt.Sprintf("waitFor timeout after %s", timeout)}
	}
}

// Ping sends {"type":"ping"} and waits for the pong AFTER the send (the pong
// index cursor is captured before writing), resolving on the matching pong.
func (s *Stream) Ping(timeout time.Duration) error {
	s.mu.Lock()
	fromIndex := len(s.frames)
	s.mu.Unlock()
	payload, err := json.Marshal(map[string]any{"type": "ping"})
	if err != nil {
		return &HarnessError{Message: fmt.Sprintf("transport error: encode ping: %v", err)}
	}
	s.writeMu.Lock()
	writeErr := s.conn.WriteMessage(websocket.TextMessage, payload)
	s.writeMu.Unlock()
	if writeErr != nil {
		return &HarnessError{Message: fmt.Sprintf("websocket send failed: %v", writeErr)}
	}
	_, err = s.waitForFrom(func(frame Frame) bool { return FrameType(frame) == "pong" }, timeout, fromIndex)
	return err
}

// Close shuts the stream down; pending waiters fail with "websocket closed".
func (s *Stream) Close() {
	s.markClosed()
	_ = s.conn.WriteControl(
		websocket.CloseMessage,
		websocket.FormatCloseMessage(websocket.CloseNormalClosure, ""),
		time.Now().Add(time.Second),
	)
	_ = s.conn.Close()
}
