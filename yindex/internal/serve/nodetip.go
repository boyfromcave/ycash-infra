package serve

import (
	"context"
	"log"
	"sync"
	"time"
)

// NodeTip follows the node's height for Server.NodeTip and keeps the last one while the node is away.
type NodeTip struct {
	mu       sync.Mutex
	height   int64
	answered time.Time
}

// Get returns the node's last height and when the node said it; the zero time if it never did. An answer
// with the same height counts too, so a chain without new blocks does not make it old.
func (n *NodeTip) Get() (int64, time.Time) {
	n.mu.Lock()
	defer n.mu.Unlock()
	return n.height, n.answered
}

func (n *NodeTip) read(ctx context.Context, blockCount func(context.Context) (int64, error)) error {
	ctx, cancel := context.WithTimeout(ctx, 10*time.Second)
	defer cancel()
	h, err := blockCount(ctx)
	if err != nil {
		return err
	}
	n.mu.Lock()
	defer n.mu.Unlock()
	n.height, n.answered = h, time.Now()
	return nil
}

// Follow asks the node every poll until ctx ends, and logs when it goes away and comes back.
func (n *NodeTip) Follow(ctx context.Context, poll time.Duration, blockCount func(context.Context) (int64, error)) {
	away := false
	for {
		err := n.read(ctx, blockCount)
		if ctx.Err() != nil {
			return
		}
		if (err != nil) != away {
			away = err != nil
			if away {
				log.Printf("serve: the node does not answer, going on with its last height for up to %v: %v", maxNodeSilence, err)
			} else {
				log.Printf("serve: the node answers again")
			}
		}
		select {
		case <-ctx.Done():
			return
		case <-time.After(poll):
		}
	}
}
