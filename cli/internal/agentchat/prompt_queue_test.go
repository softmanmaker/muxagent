package agentchat

import (
	"context"
	"errors"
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
	pending chan bool
}

func (r *queueRuntime) Prompt(ctx context.Context, id string, content []domain.ContentBlock) (string, *domain.PromptUsage, error) {
	r.starts <- id + ":" + content[0].Text
	select {
	case <-ctx.Done():
		return "", nil, ctx.Err()
	case <-r.finish:
		if r.pending != nil {
			r.pending <- domain.HasPendingPrompt(ctx)
		}
		return "end_turn", nil, nil
	}
}
func (r *queueRuntime) Cancel(_ context.Context, id string) error { r.cancels <- id; return nil }

type steerRuntime struct {
	queueRuntime
	err   error
	input string
}

func (r *steerRuntime) Steer(_ context.Context, id string, content []domain.ContentBlock) error {
	r.input = id + ":" + content[0].Text
	return r.err
}

func TestSteerDoesNotCancelOrSchedule(t *testing.T) {
	rt := &steerRuntime{}
	s := New(Config{Runtime: rt, Transport: noopTransport{}})
	defer s.Close(context.Background())
	p := appwire.PromptParams{SessionID: "abc", Text: "more", Delivery: "steer"}
	result, msg := s.Prompt(t.Context(), p)
	require.Empty(t, msg)
	require.Equal(t, appwire.AcceptedResult{Accepted: true}, result)
	require.Equal(t, "abc:more", rt.input)
	rt.err = errors.New("turn changed")
	_, msg = s.Prompt(t.Context(), p)
	require.Equal(t, "turn changed", msg)
	require.Empty(t, s.prompts)
}

func TestPromptQueueWaitsForTurnCompletion(t *testing.T) {
	rt := &queueRuntime{starts: make(chan string, 5), finish: make(chan struct{}, 5), cancels: make(chan string, 5)}
	rt.pending = make(chan bool, 4)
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
		require.True(t, <-rt.pending)
	}
	rt.finish <- struct{}{}
	select {
	case pending := <-rt.pending:
		require.False(t, pending)
	case <-time.After(time.Second):
		t.Fatal("queue did not drain")
	}
}

type rejectedInterruptRuntime struct{ *queueRuntime }

func (r *rejectedInterruptRuntime) Cancel(context.Context, string) error {
	// Finish the old turn while the interrupt is still provisional.
	r.finish <- struct{}{}
	return errors.New("interrupt rejected")
}

func TestRejectedInterruptReleasesIdleThread(t *testing.T) {
	rt := &rejectedInterruptRuntime{&queueRuntime{
		starts: make(chan string, 2), finish: make(chan struct{}), pending: make(chan bool, 1),
	}}
	s := New(Config{Runtime: rt, Transport: noopTransport{}})
	defer s.Close(context.Background())
	ctx, cancel := context.WithTimeout(context.Background(), 3*time.Second)
	defer cancel()
	_, msg := s.Prompt(ctx, appwire.PromptParams{SessionID: "a", Text: "first"})
	require.Empty(t, msg)
	select {
	case <-rt.starts:
	case <-ctx.Done():
		t.Fatal("first prompt did not start")
	}
	_, msg = s.Prompt(ctx, appwire.PromptParams{SessionID: "a", Text: "replacement", Delivery: "interrupt"})
	require.Equal(t, "interrupt rejected", msg)
	select {
	case pending := <-rt.pending:
		require.False(t, pending)
	case <-ctx.Done():
		t.Fatal("turn did not settle")
	}
	require.Empty(t, rt.starts)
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
