package agentchat

import (
	"context"

	"github.com/LaLanMo/muxagent/cli/internal/appwire"
	"github.com/LaLanMo/muxagent/cli/internal/domain"
)

type promptQueue struct {
	pending   [][]domain.ContentBlock
	interrupt chan struct{}
}

// One worker owns each session. Never start the next turn merely because
// cancel was acknowledged: the old turn may still be streaming or cleaning up.
func (s *Service) schedulePrompt(ctx context.Context, id string, content []domain.ContentBlock, delivery string) (any, string) {
	if delivery != "" && delivery != "queue" && delivery != "interrupt" {
		return nil, "invalid delivery"
	}
	ack := appwire.AcceptedResult{Accepted: true}
	s.promptMu.Lock()
	if s.deleting[id] {
		s.promptMu.Unlock()
		return nil, "session deletion in progress"
	}
	q := s.prompts[id]
	if q == nil {
		q = &promptQueue{pending: [][]domain.ContentBlock{content}}
		s.prompts[id] = q
		ok := s.startBackground(func(ctx context.Context) { s.drainPrompts(ctx, id, q, delivery == "interrupt") })
		if !ok {
			delete(s.prompts, id)
		}
		s.promptMu.Unlock()
		if !ok {
			return nil, "agentchat closed"
		}
		return ack, ""
	}
	if delivery == "" || len(q.pending) >= 16 {
		s.promptMu.Unlock()
		return nil, "session busy or queue full"
	}
	if delivery == "queue" {
		q.pending = append(q.pending, content)
		s.promptMu.Unlock()
		return ack, ""
	}
	if q.interrupt != nil {
		s.promptMu.Unlock()
		return nil, "interrupt already requested"
	}
	q.interrupt = make(chan struct{})
	q.pending = append([][]domain.ContentBlock{content}, q.pending...)
	s.promptMu.Unlock()
	err := s.runtime.Cancel(ctx, id)
	s.promptMu.Lock()
	defer s.promptMu.Unlock()
	close(q.interrupt)
	if err != nil {
		q.pending = q.pending[1:]
		q.interrupt = nil
		return nil, err.Error()
	}
	return ack, ""
}

// Keep the head in the queue until the desktop is idle. An interrupt
// submitted while waiting must take precedence over older queued input.
func (s *Service) drainPrompts(ctx context.Context, id string, q *promptQueue, interrupt bool) {
	defer func() {
		s.promptMu.Lock()
		if s.prompts[id] == q {
			delete(s.prompts, id)
		}
		s.promptMu.Unlock()
	}()
	for ctx.Err() == nil {
		var err error
		if w, ok := s.runtime.(interface {
			WaitDesktop(context.Context, string, bool) error
		}); ok {
			err = w.WaitDesktop(ctx, id, interrupt)
		}
		interrupt = false
		s.promptMu.Lock()
		if stopping := q.interrupt; stopping != nil {
			s.promptMu.Unlock()
			select {
			case <-ctx.Done():
				return
			case <-stopping:
			}
			s.promptMu.Lock()
		}
		q.interrupt = nil
		if len(q.pending) == 0 {
			delete(s.prompts, id)
			s.promptMu.Unlock()
			return
		}
		content := q.pending[0]
		q.pending[0] = nil
		q.pending = q.pending[1:]
		s.promptMu.Unlock()
		s.runPrompt(ctx, id, content, err)
		s.promptMu.Lock()
		empty := len(q.pending) == 0
		if empty {
			delete(s.prompts, id)
		}
		s.promptMu.Unlock()
		if empty {
			return
		}
	}
}
