package agentchat

import (
	"context"
	"testing"
	"time"

	"github.com/LaLanMo/muxagent/cli/internal/appwire"
	"github.com/LaLanMo/muxagent/cli/internal/domain"
	"github.com/stretchr/testify/require"
)

type queueRuntime struct {
	blockingPromptRuntime
	starts  chan string
	finish  chan struct{}
	cancels chan string
}

func (r *queueRuntime) Prompt(ctx context.Context, id string, content []domain.ContentBlock) (string, *domain.PromptUsage, error) {
	r.starts <- id + ":" + content[0].Text
	select {
	case <-ctx.Done():
		return "", nil, ctx.Err()
	case <-r.finish:
		return "end_turn", nil, nil
	}
}
func (r *queueRuntime) Cancel(_ context.Context, id string) error { r.cancels <- id; return nil }

func TestPromptQueueWaitsForTurnCompletion(t *testing.T) {
	rt := &queueRuntime{starts: make(chan string, 5), finish: make(chan struct{}, 5), cancels: make(chan string, 5)}
	s := New(Config{Runtime: rt, Transport: noopTransport{}})
	defer s.Close(context.Background())
	send := func(text, delivery string) {
		_, msg := s.Prompt(context.Background(), appwire.PromptParams{SessionID: "a", Text: text, Delivery: delivery})
		require.Empty(t, msg)
	}
	next := func(expected string) {
		select {
		case v := <-rt.starts:
			require.Equal(t, "a:"+expected, v)
		case <-time.After(time.Second):
			t.Fatal("missing turn", expected)
		}
	}
	send("first", "")
	next("first")
	send("second", "queue")
	send("third", "queue")
	require.Empty(t, rt.cancels)
	send("urgent", "interrupt")
	require.Len(t, rt.cancels, 1)
	require.Empty(t, rt.starts)
	for _, expected := range []string{"urgent", "second", "third"} {
		rt.finish <- struct{}{}
		next(expected)
	}
	rt.finish <- struct{}{}
}

type desktopQueueRuntime struct {
	*queueRuntime
	desktop chan struct{}
	waiting chan struct{}
}

func (r *desktopQueueRuntime) WaitDesktop(ctx context.Context, _ string, _ bool) error {
	select {
	case r.waiting <- struct{}{}:
	default:
	}
	select {
	case <-r.desktop:
		return nil
	case <-ctx.Done():
		return ctx.Err()
	}
}
func TestPromptQueueInterruptBeforeDesktopCompletion(t *testing.T) {
	rt := &desktopQueueRuntime{queueRuntime: &queueRuntime{starts: make(chan string, 3), finish: make(chan struct{}, 3), cancels: make(chan string, 1)}, waiting: make(chan struct{}, 1), desktop: make(chan struct{})}
	s := New(Config{Runtime: rt, Transport: noopTransport{}})
	defer s.Close(context.Background())
	_, msg := s.Prompt(context.Background(), appwire.PromptParams{SessionID: "s", Text: "later", Delivery: "queue"})
	require.Empty(t, msg)
	select {
	case <-rt.waiting:
	case <-time.After(time.Second):
		t.Fatal("worker did not wait")
	}
	_, msg = s.Prompt(context.Background(), appwire.PromptParams{SessionID: "s", Text: "now", Delivery: "interrupt"})
	require.Empty(t, msg)
	require.Empty(t, rt.starts)
	close(rt.desktop)
	for _, want := range []string{"s:now", "s:later"} {
		select {
		case got := <-rt.starts:
			require.Equal(t, want, got)
		case <-time.After(time.Second):
			t.Fatal("missing turn")
		}
		rt.finish <- struct{}{}
	}
}
