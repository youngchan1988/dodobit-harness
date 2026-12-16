package harness

import "fmt"

// Error is a harness ABI failure ({ok:false,error}) or a runtime failure.
// The envelope error string doubles as the code, like the TypeScript backend.
type Error struct {
	Message string
}

func (e *Error) Error() string { return e.Message }

// Code returns the envelope error string.
func (e *Error) Code() string { return e.Message }

func newError(format string, args ...any) *Error {
	return &Error{Message: fmt.Sprintf(format, args...)}
}
