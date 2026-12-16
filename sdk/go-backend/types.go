package harness

import "encoding/json"

// Config is the harness configuration record (mode, provider, model, baseUrl,
// apiKey, headers, compactionThreshold, plugins, mcp). It stays dynamic so
// fields this package does not know about survive a round trip.
type Config map[string]any

// Clone returns a shallow copy.
func (c Config) Clone() Config {
	out := make(Config, len(c))
	for key, value := range c {
		out[key] = value
	}
	return out
}

func (c Config) Mode() string {
	value, _ := c["mode"].(string)
	return value
}

func (c Config) Model() string {
	value, _ := c["model"].(string)
	return value
}

func (c Config) isOpenAI() bool { return c.Mode() == "openai" }

// StatusInfo is the abi_status snapshot.
type StatusInfo struct {
	Initialized          bool     `json:"initialized"`
	Sessions             int      `json:"sessions"`
	Provider             string   `json:"provider"`
	Model                string   `json:"model"`
	PluginTools          []string `json:"pluginTools"`
	PluginPromptSections []string `json:"pluginPromptSections"`
	MCPTools             []string `json:"mcpTools"`
}

// SessionMeta is one entry of abi_list_sessions.
type SessionMeta struct {
	ID         string `json:"id"`
	Cwd        string `json:"cwd,omitempty"`
	Title      string `json:"title,omitempty"`
	CreatedAt  int64  `json:"createdAt,omitempty"`
	UpdatedAt  int64  `json:"updatedAt,omitempty"`
	Events     int    `json:"events,omitempty"`
	ForkedFrom string `json:"forkedFrom,omitempty"`
}

// Event is one durable session event. Raw keeps the original JSON so callers
// can round-trip fields this struct does not name.
type Event struct {
	Type      string          `json:"type"`
	Seq       int64           `json:"seq"`
	Time      int64           `json:"time"`
	Data      json.RawMessage `json:"data,omitempty"`
	SurfaceOp string          `json:"surfaceOp,omitempty"`
	Raw       json.RawMessage `json:"-"`
}

func (e *Event) UnmarshalJSON(data []byte) error {
	e.Raw = append(e.Raw[:0], data...)
	var known struct {
		Type      string          `json:"type"`
		Seq       int64           `json:"seq"`
		Time      int64           `json:"time"`
		Data      json.RawMessage `json:"data"`
		SurfaceOp string          `json:"surfaceOp"`
	}
	if err := json.Unmarshal(data, &known); err != nil {
		return err
	}
	e.Type, e.Seq, e.Time, e.Data, e.SurfaceOp = known.Type, known.Seq, known.Time, known.Data, known.SurfaceOp
	return nil
}

// Notification is one agent notification; Raw keeps the full JSON.
type Notification struct {
	Name string          `json:"name"`
	Raw  json.RawMessage `json:"-"`
}

func (n *Notification) UnmarshalJSON(data []byte) error {
	n.Raw = append(n.Raw[:0], data...)
	var known struct {
		Name string `json:"name"`
	}
	if err := json.Unmarshal(data, &known); err != nil {
		return err
	}
	n.Name = known.Name
	return nil
}

// EmitFrame is one frame from the emit host seam.
type EmitFrame struct {
	Type         string        `json:"type"`
	SessionID    string        `json:"sessionId,omitempty"`
	Event        *Event        `json:"event,omitempty"`
	Notification *Notification `json:"notification,omitempty"`
	Warning      string        `json:"text,omitempty"`
}

// DecisionBody carries the approval/question payload.
type DecisionBody struct {
	ToolName  string          `json:"toolName,omitempty"`
	CallID    string          `json:"callId,omitempty"`
	Reason    string          `json:"reason,omitempty"`
	Questions json.RawMessage `json:"questions,omitempty"`
}

// DecisionRequest is one blocking approval or question request.
type DecisionRequest struct {
	ID        int64        `json:"id"`
	Kind      string       `json:"kind"`
	SessionID string       `json:"sessionId"`
	Body      DecisionBody `json:"body"`
}

// DecisionAnswer is the JSON answer to a DecisionRequest.
type DecisionAnswer any

// Allow approves a tool call.
func Allow() DecisionAnswer { return map[string]any{"action": "allow"} }

// Reject rejects a tool call.
func Reject() DecisionAnswer { return map[string]any{"action": "reject"} }

// Cancel abandons the request.
func Cancel() DecisionAnswer { return map[string]any{"action": "cancel"} }

// Answers answers user questions.
func Answers(answers any) DecisionAnswer { return map[string]any{"answers": answers} }

// Part is one entry of a multi-part message.
type Part struct {
	Type      string `json:"type"`
	Text      string `json:"text,omitempty"`
	ReceiptID string `json:"receiptId,omitempty"`
}

// AttachmentRef is a durable attachment reference.
type AttachmentRef struct {
	AttachmentID string `json:"attachmentId"`
	MediaType    string `json:"mediaType,omitempty"`
	Bytes        int64  `json:"bytes"`
	Width        int64  `json:"width,omitempty"`
	Height       int64  `json:"height,omitempty"`
	Name         string `json:"name,omitempty"`
}

// UploadResult pairs the in-memory receipt with the durable ref.
type UploadResult struct {
	ReceiptID  string        `json:"receiptId"`
	Attachment AttachmentRef `json:"attachment"`
}

// ForkResult is the abi_fork_session result.
type ForkResult struct {
	SessionID       string `json:"sessionId"`
	Title           string `json:"title"`
	ForkedFrom      string `json:"forkedFrom"`
	InheritedEvents int    `json:"inheritedEvents"`
}

// SkillEntry is one user-invocable skill.
type SkillEntry struct {
	Name           string `json:"name"`
	Description    string `json:"description"`
	WhenToUse      string `json:"whenToUse,omitempty"`
	ModelInvocable bool   `json:"modelInvocable"`
	Path           string `json:"path,omitempty"`
}

// ReferenceCandidate is one `@` menu entry.
type ReferenceCandidate struct {
	Path string `json:"path"`
	Kind string `json:"kind"`
}

// TurnResult is the abi_send_message result (settles after turn/end).
type TurnResult struct {
	Status string `json:"status"`
}

// CreateSessionResult is the abi_create_session result.
type CreateSessionResult struct {
	SessionID string `json:"sessionId"`
	CreatedAt int64  `json:"createdAt"`
}
