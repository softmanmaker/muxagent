package domain

import "context"

type pendingPromptKey struct{}

// WithPendingPrompt lets a runtime check for a successor at turn completion.
// Only the worker draining this session's queue should use this context.
func WithPendingPrompt(ctx context.Context, pending func() bool) context.Context {
	return context.WithValue(ctx, pendingPromptKey{}, pending)
}

func HasPendingPrompt(ctx context.Context) bool {
	pending, _ := ctx.Value(pendingPromptKey{}).(func() bool)
	return pending != nil && ctx.Err() == nil && pending()
}
