package codexbridge

import (
	"encoding/json"
	"github.com/google/uuid"
)

// A steer can be accepted without any item notifications until the next
// model step. Keep just the input until its matching response arrives.
type steerInput struct {
	ThreadID            string
	ClientUserMessageID string
	Input               []json.RawMessage
}

func (b *bridge) rememberSteer(id string, line []byte) {
	var request struct{ Params steerInput }
	if json.Unmarshal(line, &request) != nil || len(request.Params.Input) == 0 || request.Params.ThreadID == "" {
		return
	}
	if b.steers == nil {
		b.steers = map[string]steerInput{}
	}
	b.steers[id] = request.Params
}

func (b *bridge) acknowledgeSteer(id string, line []byte) {
	s, ok := b.steers[id]
	if !ok {
		return
	}
	delete(b.steers, id)
	var response struct{ Result struct{ TurnID string } }
	if json.Unmarshal(line, &response) != nil || response.Result.TurnID == "" {
		return
	}
	if s.ClientUserMessageID == "" {
		s.ClientUserMessageID = uuid.NewString()
	}
	event, _ := json.Marshal(map[string]any{"method": "item/completed", "params": map[string]any{
		"threadId": s.ThreadID, "turnId": response.Result.TurnID,
		"item": map[string]any{"type": "steeringUserMessage", "id": s.ClientUserMessageID, "content": s.Input},
	}})
	b.send(append(event, '\n'))
}
