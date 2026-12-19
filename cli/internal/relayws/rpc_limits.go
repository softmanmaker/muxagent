package relayws

import (
	"sync"

	"golang.org/x/time/rate"
)

const (
	maxRPCs        = 16
	maxControlRPCs = 2
)

// A Client survives transport changes and reconnects. Count outstanding
// work here so reconnecting cannot reset the budget for long-running calls.
type rpcBudget struct {
	once            sync.Once
	normal, control rpcPool
}

type rpcPool struct {
	slots   chan struct{}
	limiter *rate.Limiter
}

func (b *rpcBudget) acquire(method string) (release func(), ok bool) {
	b.once.Do(func() {
		b.normal = rpcPool{make(chan struct{}, maxRPCs), rate.NewLimiter(20, 40)}
		b.control = rpcPool{make(chan struct{}, maxControlRPCs), rate.NewLimiter(5, 10)}
	})
	pool := &b.normal
	switch method {
	case "session.cancel", "approval.reply":
		pool = &b.control
	}
	if !pool.limiter.Allow() {
		return nil, false
	}
	select {
	case pool.slots <- struct{}{}:
		return func() { <-pool.slots }, true
	default:
		return nil, false
	}
}
