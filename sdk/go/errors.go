// Package harness implements the Go interface adapter for the harness host
// service (sdk/CONTRACT.md). It is a thin, faithful HTTP + WebSocket JSON
// client: every method maps one service route and payloads stay JSON-native
// (map[string]any / []any / []byte).
package harness

// HarnessError is the adapter error type (sdk/CONTRACT.md §1). Every failure
// surfaced by Client and Stream is a *HarnessError.
type HarnessError struct {
	// Status is the HTTP status when the failure came from a completed
	// response; 0 for transport/WebSocket failures.
	Status int
	// Code is the envelope `error` code when the service answered with one.
	Code string
	// Message is the human-readable failure text.
	Message string
}

// Error implements the error interface with the failure message.
func (e *HarnessError) Error() string { return e.Message }
