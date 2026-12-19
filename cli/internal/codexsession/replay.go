package codexsession

import (
	"bufio"
	"context"
	"encoding/json"
	"os"
	"strings"

	"github.com/LaLanMo/muxagent/cli/internal/appwire"
	"github.com/google/uuid"
)

// FillMissingMessages handles Codex rollouts where ACP replays tools but
// omits the newer item_completed chat messages. Only call after ACP has
// successfully loaded this exact thread. A native transcript takes priority.
func FillMissingMessages(ctx context.Context, sessionID string, events []appwire.Event) []appwire.Event {
	id, err := uuid.Parse(sessionID)
	if err != nil || id.String() != sessionID {
		return events
	}
	tools := make(map[string]int)
	for i, event := range events {
		if event.Type == appwire.EventMessageDelta && event.MessagePart != nil && event.MessagePart.App.Delta != "" {
			return events
		}
		if event.Tool != nil {
			key := event.Tool.App.CallID
			if _, ok := tools[key]; !ok && key != "" {
				tools[key] = i
			}
		}
	}
	path, err := transcriptPath(sessionID)
	if err != nil || path == "" {
		return events
	}
	f, err := os.Open(path)
	if err != nil {
		return events
	}
	defer f.Close()

	// Insert pending chat lines before the next corresponding tool. Preserve
	// the original order and payload of all ACP events, including tool updates.
	var merged, pending []appwire.Event
	seen := make(map[string]bool)
	offset := 0
	verified := false
	scanner := bufio.NewScanner(f)
	scanner.Buffer(make([]byte, 64*1024), 8*1024*1024)
	for scanner.Scan() {
		var line transcriptLine
		if ctx.Err() != nil || json.Unmarshal(scanner.Bytes(), &line) != nil {
			return events
		}
		if line.Type == "session_meta" {
			var meta sessionMetaPayload
			if json.Unmarshal(line.Payload, &meta) != nil || meta.ID != sessionID {
				return events
			}
			verified = true
			continue
		}
		if !verified {
			return events
		}
		switch line.Type {
		case "response_item":
			// Only use the tool identifier as a position marker. Model inputs
			// may include private instructions and must never become chat text.
			var call struct {
				ID string `json:"call_id"`
			}
			if len(pending) == 0 || json.Unmarshal(line.Payload, &call) != nil {
				continue
			}
			if i, ok := tools[call.ID]; ok && i >= offset {
				merged = append(merged, events[offset:i]...)
				merged = append(merged, pending...)
				pending = nil
				offset = i
			}
		case "event_msg":
			var msg struct {
				Type string          `json:"type"`
				Item json.RawMessage `json:"item"`
			}
			if json.Unmarshal(line.Payload, &msg) != nil || msg.Type == "thread_rolled_back" {
				return events
			}
			if msg.Type != "item_completed" {
				continue
			}
			part := visibleMessage(msg.Item)
			if part == nil || seen[part.App.MessageID] {
				continue
			}
			seen[part.App.MessageID] = true
			pending = append(pending, appwire.Event{
				Type:        appwire.EventMessageDelta,
				SessionID:   sessionID,
				At:          parseCodexTime(line.Timestamp),
				MessagePart: part,
			})
		}
	}
	if scanner.Err() != nil || len(seen) == 0 {
		return events
	}
	merged = append(merged, events[offset:]...)
	return append(merged, pending...)
}

func visibleMessage(raw json.RawMessage) *appwire.MessagePartEvent {
	var item struct {
		ID      string `json:"id"`
		Type    string `json:"type"`
		Content []struct {
			Type string `json:"type"`
			Text string `json:"text"`
		} `json:"content"`
	}
	if json.Unmarshal(raw, &item) != nil || item.ID == "" {
		return nil
	}
	var role appwire.MessageRole
	switch item.Type {
	case "UserMessage":
		role = appwire.MessageRoleUser
	case "AgentMessage":
		role = appwire.MessageRoleAgent
	default:
		return nil
	}
	var text strings.Builder
	for _, part := range item.Content {
		if strings.EqualFold(part.Type, "text") {
			text.WriteString(part.Text)
		}
	}
	if text.Len() == 0 {
		return nil
	}
	return &appwire.MessagePartEvent{App: appwire.MessagePartEventApp{
		MessageID: item.ID,
		PartID:    item.ID + "-text",
		Role:      role,
		PartType:  "text",
		Delta:     text.String(),
	}}
}
