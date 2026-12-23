// Package ingest follows the node's best chain into the store: one block per transaction,
// a reorg detected by the previous-hash link and undone by rewinding to the fork point. One
// instance runs at a time (the chart's ingest Deployment is Recreate, replicas 1).
package ingest

import (
	"context"
	"errors"
	"log"
	"sync"
	"time"

	"github.com/boyfromcave/ycash-infra/yindex/internal/rpc"
	"github.com/boyfromcave/ycash-infra/yindex/internal/store"
)

const maxRewind = 100 // deeper than any reorg the light clients tolerate (they rewind 10)

// Node is what the ingester asks the node: the three read-only RPCs of rpc.Client.
type Node interface {
	BlockCount(ctx context.Context) (int64, error)
	BlockHash(ctx context.Context, h int64) (string, error)
	Block(ctx context.Context, hash string) (*rpc.Block, error)
}

// Index is what the ingester does to the store (store.Store; a fake in the tests).
type Index interface {
	Tip(ctx context.Context) (int64, string, error)
	HashAt(ctx context.Context, h int64) (string, error)
	Apply(ctx context.Context, b *rpc.Block) error
	Rewind(ctx context.Context, h int64) error
	NextRescan(ctx context.Context) (int64, error)
	Rescan(ctx context.Context, blocks []*rpc.Block) error
}

// Reading older blocks again (rescan) shares the node with everything else. It works for at most
// rescanSlice, then rests in proportion to the time the work took: a node that is idle answers fast, so
// more blocks fit in a slice; a busy one slows it down by itself. A new block never waits longer than
// one slice and one batch.
const (
	rescanBatch          = 32 // blocks per transaction
	rescanSlice          = time.Second
	DefaultRescanDuty    = 75 // percent of the time spent reading
	DefaultRescanFetches = 4  // blocks fetched from the node at once
)

var (
	_ Node  = (*rpc.Client)(nil)
	_ Index = (*store.Store)(nil)
)

type Ingester struct {
	RPC   Node
	Store Index
	Poll  time.Duration
	// Height the index is at, for /ready and metrics.
	Height int64
	// RescanDuty (percent, 1..100) and RescanFetches set the pace of rescan; 0 = the default.
	RescanDuty, RescanFetches int
	pause                     time.Duration // after a slice of rescan with more to do, instead of Poll
}

func (g *Ingester) Run(ctx context.Context) error {
	for {
		if err := g.step(ctx); err != nil {
			log.Printf("ingest: %v", err)
			select {
			case <-ctx.Done():
				return ctx.Err()
			case <-time.After(5 * time.Second):
			}
			continue
		}
		select {
		case <-ctx.Done():
			return ctx.Err()
		case <-time.After(g.wait()):
		}
	}
}

// step brings the index to the node's tip, or returns early when nothing changed.
func (g *Ingester) step(ctx context.Context) error {
	tipH, tipHash, err := g.Store.Tip(ctx)
	if err != nil {
		return err
	}
	nodeH, err := g.RPC.BlockCount(ctx)
	if err != nil {
		return err
	}
	g.pause = 0
	// Reorg check: the node's hash at our tip must be ours. A node shorter than the index
	// (invalidateblock, or a pool member still catching up) is checked at its own tip: the
	// same hash there means our extra blocks are not yet contradicted (nothing to do until the
	// node passes us), a different one is a reorg whose fork point lies below.
	if tipH >= 0 {
		check := min(tipH, nodeH)
		ours := tipHash
		if check < tipH {
			if ours, err = g.Store.HashAt(ctx, check); err != nil {
				return err
			}
		}
		theirs, err := g.RPC.BlockHash(ctx, check)
		if err != nil {
			return err
		}
		if theirs != ours {
			fork, err := g.forkPoint(ctx, check)
			if err != nil {
				return err
			}
			log.Printf("ingest: reorg at %d (ours %s, node %s), rewinding %d -> %d", check, ours, theirs, tipH, fork)
			if err := g.Store.Rewind(ctx, fork); err != nil {
				return err
			}
			tipH = fork
		}
	}
	for h := tipH + 1; h <= nodeH; h++ {
		hash, err := g.RPC.BlockHash(ctx, h)
		if err != nil {
			return err
		}
		b, err := g.RPC.Block(ctx, hash)
		if err != nil {
			return err
		}
		if h > 0 {
			prev, err := g.Store.HashAt(ctx, h-1)
			if err != nil {
				return err
			}
			if prev != "" && prev != b.PreviousBlockHash {
				return nil // the chain moved under us; the next step rewinds
			}
		}
		if err := g.Store.Apply(ctx, b); err != nil {
			return err
		}
		g.Height = h
		if h%1000 == 0 || h == nodeH {
			log.Printf("ingest: at %d/%d %s", h, nodeH, b.Hash)
		}
	}
	return g.rescan(ctx, nodeH)
}

// wait is the pause before the next step: Poll, or less while rescan has work left.
func (g *Ingester) wait() time.Duration {
	if g.pause > 0 {
		return min(g.pause, g.Poll)
	}
	return g.Poll
}

// rescan reads again, lowest first, blocks that an older yindex stored without their Bonsai and
// multisig outputs (schema.sql, blocks.pqforms), for one rescanSlice. It returns at once when there
// are none. A block the node has replaced ends it: the next step rewinds.
func (g *Ingester) rescan(ctx context.Context, nodeH int64) error {
	start := time.Now()
	for time.Since(start) < rescanSlice {
		next, err := g.Store.NextRescan(ctx)
		if err != nil || next < 0 || next > nodeH {
			return err
		}
		blocks, err := g.fetch(ctx, next, min(next+rescanBatch-1, nodeH))
		if err != nil {
			return err
		}
		if err := g.Store.Rescan(ctx, blocks); errors.Is(err, store.ErrNotStored) {
			return nil
		} else if err != nil {
			return err
		}
		if last := next + int64(len(blocks)) - 1; last/10000 != (next-1)/10000 || last == nodeH {
			log.Printf("ingest: read block %d of %d again for Bonsai and multisig outputs", last, nodeH)
		}
	}
	duty := g.RescanDuty
	if duty < 1 || duty > 100 {
		duty = DefaultRescanDuty
	}
	g.pause = max(time.Since(start)*time.Duration(100-duty)/time.Duration(duty), time.Millisecond)
	return nil
}

// fetch gets the node's blocks from..to, a few at a time.
func (g *Ingester) fetch(ctx context.Context, from, to int64) ([]*rpc.Block, error) {
	n := g.RescanFetches
	if n < 1 {
		n = DefaultRescanFetches
	}
	ctx, cancel := context.WithCancelCause(ctx)
	defer cancel(nil)
	blocks := make([]*rpc.Block, to-from+1)
	slots := make(chan struct{}, n)
	var wg sync.WaitGroup
	for i := range blocks {
		slots <- struct{}{}
		if ctx.Err() != nil {
			break
		}
		wg.Add(1)
		go func() {
			defer func() { <-slots; wg.Done() }()
			hash, err := g.RPC.BlockHash(ctx, from+int64(i))
			if err == nil {
				blocks[i], err = g.RPC.Block(ctx, hash)
			}
			if err != nil {
				cancel(err)
			}
		}()
	}
	wg.Wait()
	return blocks, context.Cause(ctx)
}

func (g *Ingester) forkPoint(ctx context.Context, from int64) (int64, error) {
	for h := from - 1; h >= 0 && h > from-maxRewind; h-- {
		ours, err := g.Store.HashAt(ctx, h)
		if err != nil {
			return 0, err
		}
		theirs, err := g.RPC.BlockHash(ctx, h)
		if err != nil {
			return 0, err
		}
		if ours == theirs {
			return h, nil
		}
	}
	return max(from-maxRewind, -1), nil
}
