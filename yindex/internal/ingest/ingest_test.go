package ingest

import (
	"context"
	"fmt"
	"testing"
	"time"

	"github.com/boyfromcave/ycash-infra/yindex/internal/rpc"
	"github.com/boyfromcave/ycash-infra/yindex/internal/store"
)

// fakeNode is a chain of blocks the test rewrites to stage a reorg; the hashes name the branch.
type fakeNode struct{ chain []*rpc.Block }

func (n *fakeNode) BlockCount(context.Context) (int64, error) { return int64(len(n.chain) - 1), nil }
func (n *fakeNode) BlockHash(_ context.Context, h int64) (string, error) {
	if h < 0 || h >= int64(len(n.chain)) {
		return "", fmt.Errorf("getblockhash: rpc error -8: Block height out of range")
	}
	return n.chain[h].Hash, nil
}
func (n *fakeNode) Block(_ context.Context, hash string) (*rpc.Block, error) {
	for _, b := range n.chain {
		if b.Hash == hash {
			return b, nil
		}
	}
	return nil, fmt.Errorf("getblock: unknown %s", hash)
}

// extend appends blocks on branch tag from height `from` (dropping anything above from-1).
func (n *fakeNode) extend(from int64, tag string, count int) {
	n.chain = n.chain[:from]
	for i := 0; i < count; i++ {
		h := from + int64(i)
		n.chain = append(n.chain, &rpc.Block{Hash: fmt.Sprintf("%s%d", tag, h), Height: h, PreviousBlockHash: n.chain[h-1].Hash})
	}
}

// fakeIndex records every Apply and Rewind, and keeps the hash chain the store would hold.
type fakeIndex struct {
	hashes  []string
	log     []string
	waiting []int64 // blocks an older yindex stored, lowest first
}

func (s *fakeIndex) NextRescan(context.Context) (int64, error) {
	if len(s.waiting) == 0 {
		return -1, nil
	}
	return s.waiting[0], nil
}
func (s *fakeIndex) Rescan(_ context.Context, blocks []*rpc.Block) error {
	for i, b := range blocks {
		if b.Height != s.waiting[i] {
			return fmt.Errorf("rescan %s, want height %d", b.Hash, s.waiting[i])
		}
		if b.Hash != s.hashes[b.Height] {
			return store.ErrNotStored
		}
	}
	s.waiting = s.waiting[len(blocks):]
	for _, b := range blocks {
		s.log = append(s.log, "rescan "+b.Hash)
	}
	return nil
}

func (s *fakeIndex) Tip(context.Context) (int64, string, error) {
	if len(s.hashes) == 0 {
		return -1, "", nil
	}
	return int64(len(s.hashes) - 1), s.hashes[len(s.hashes)-1], nil
}
func (s *fakeIndex) HashAt(_ context.Context, h int64) (string, error) {
	if h < 0 || h >= int64(len(s.hashes)) {
		return "", nil
	}
	return s.hashes[h], nil
}
func (s *fakeIndex) Apply(_ context.Context, b *rpc.Block) error {
	if b.Height != int64(len(s.hashes)) {
		return fmt.Errorf("apply %d onto tip %d", b.Height, len(s.hashes)-1)
	}
	if b.Height > 0 && s.hashes[b.Height-1] != b.PreviousBlockHash {
		return fmt.Errorf("apply %s: prev %s is not our %d", b.Hash, b.PreviousBlockHash, b.Height-1)
	}
	s.hashes = append(s.hashes, b.Hash)
	s.log = append(s.log, "apply "+b.Hash)
	if len(s.waiting) > 0 { // as store.Apply: a new block waits while a lower one does
		s.waiting = append(s.waiting, b.Height)
	}
	return nil
}
func (s *fakeIndex) Rewind(_ context.Context, h int64) error {
	s.hashes = s.hashes[:h+1]
	s.log = append(s.log, fmt.Sprintf("rewind %d", h))
	return nil
}

func newChain(n int) *fakeNode {
	node := &fakeNode{chain: []*rpc.Block{{Hash: "genesis", Height: 0}}}
	node.extend(1, "a", n)
	return node
}

func sameChain(t *testing.T, node *fakeNode, idx *fakeIndex) {
	t.Helper()
	if len(idx.hashes) != len(node.chain) {
		t.Fatalf("index has %d blocks, node %d", len(idx.hashes), len(node.chain))
	}
	for h, b := range node.chain {
		if idx.hashes[h] != b.Hash {
			t.Fatalf("height %d: index %s, node %s", h, idx.hashes[h], b.Hash)
		}
	}
}

// A 3-deep reorg: the node replaces a4..a6 by b4..b7; the index rewinds to 3 (the fork point)
// once and applies the new branch, ending on the node's chain.
func TestReorgThreeDeep(t *testing.T) {
	node, idx := newChain(6), &fakeIndex{}
	g := &Ingester{RPC: node, Store: idx}
	if err := g.step(context.Background()); err != nil {
		t.Fatal(err)
	}
	sameChain(t, node, idx)
	idx.log = nil

	node.extend(4, "b", 4) // b4 b5 b6 b7 on top of a3
	if err := g.step(context.Background()); err != nil {
		t.Fatal(err)
	}
	sameChain(t, node, idx)
	want := []string{"rewind 3", "apply b4", "apply b5", "apply b6", "apply b7"}
	if fmt.Sprint(idx.log) != fmt.Sprint(want) {
		t.Fatalf("log %v, want %v", idx.log, want)
	}
	if g.Height != 7 {
		t.Fatalf("height %d", g.Height)
	}
}

// invalidateblock on the node: it drops to a3 (shorter than the index, same prefix) and the
// miner then extends it by two blocks only. The shorter node is not a reorg yet (the index
// keeps a4..a6 until contradicted); the two new blocks are, with the fork point found below
// the node's tip.
func TestReorgNodeShorter(t *testing.T) {
	node, idx := newChain(6), &fakeIndex{}
	g := &Ingester{RPC: node, Store: idx}
	if err := g.step(context.Background()); err != nil {
		t.Fatal(err)
	}
	idx.log = nil

	node.extend(4, "a", 0) // invalidateblock a4: the node is at a3
	if err := g.step(context.Background()); err != nil {
		t.Fatalf("a shorter node with our prefix is not an error: %v", err)
	}
	if len(idx.log) != 0 || len(idx.hashes) != 7 {
		t.Fatalf("nothing should change: log %v, %d blocks", idx.log, len(idx.hashes))
	}

	node.extend(4, "b", 2) // b4 b5: still shorter than our a6
	if err := g.step(context.Background()); err != nil {
		t.Fatal(err)
	}
	sameChain(t, node, idx)
	want := []string{"rewind 3", "apply b4", "apply b5"}
	if fmt.Sprint(idx.log) != fmt.Sprint(want) {
		t.Fatalf("log %v, want %v", idx.log, want)
	}
}

// A block whose previous hash is not our tip (the chain moved between getblockcount and
// getblock) is not applied: the step returns and the next one rewinds.
func TestMovedUnderUs(t *testing.T) {
	node, idx := newChain(6), &fakeIndex{}
	g := &Ingester{RPC: node, Store: idx}
	if err := g.step(context.Background()); err != nil {
		t.Fatal(err)
	}
	idx.log = nil
	// The node's hash at our tip still matches, but height 7 claims another parent.
	node.chain = append(node.chain, &rpc.Block{Hash: "b7", Height: 7, PreviousBlockHash: "b6"})
	if err := g.step(context.Background()); err != nil {
		t.Fatal(err)
	}
	if len(idx.log) != 0 {
		t.Fatalf("applied %v", idx.log)
	}
}

// TestRescan: the blocks an older yindex stored are read again after the tip is reached, lowest first
// and in order although they are fetched several at once; a batch with a block the node has replaced
// waits for the rewind; a failed fetch writes nothing.
func TestRescan(t *testing.T) {
	const top = 3*rescanBatch + 5
	node, idx := newChain(top), &fakeIndex{}
	g := &Ingester{RPC: node, Store: idx, Poll: time.Hour}
	if err := g.step(context.Background()); err != nil {
		t.Fatal(err)
	}
	for h := int64(0); h <= top; h++ {
		idx.waiting = append(idx.waiting, h)
	}
	idx.log = nil
	idx.hashes[2*rescanBatch+3] = "gone" // replaced on the node, below our tip
	node.extend(top+1, "a", 1)
	if err := g.step(context.Background()); err != nil {
		t.Fatal(err)
	}
	if len(idx.log) != 2*rescanBatch+1 || idx.log[0] != fmt.Sprintf("apply a%d", top+1) || idx.log[1] != "rescan genesis" ||
		idx.log[2*rescanBatch] != fmt.Sprintf("rescan a%d", 2*rescanBatch-1) || idx.waiting[0] != 2*rescanBatch {
		t.Fatalf("%d entries, next %d: %v", len(idx.log), idx.waiting[0], idx.log)
	}
	if _, err := g.fetch(context.Background(), top, top+5); err == nil {
		t.Fatal("blocks above the node's tip were fetched")
	}
	idx.hashes[2*rescanBatch+3] = node.chain[2*rescanBatch+3].Hash
	if err := g.step(context.Background()); err != nil || len(idx.waiting) != 0 || g.wait() != g.Poll {
		t.Fatalf("%v, %d waiting, next step in %v", err, len(idx.waiting), g.wait())
	}
}

// slowIndex never runs out of blocks to read again.
type slowIndex struct{ fakeIndex }

func (s *slowIndex) NextRescan(context.Context) (int64, error) { return 0, nil }
func (s *slowIndex) Rescan(context.Context, []*rpc.Block) error {
	time.Sleep(20 * time.Millisecond)
	return nil
}

// TestRescanPace: with more to do a step ends after about one slice, so a new block does not wait, and
// the pause follows the time the work took and the configured share.
func TestRescanPace(t *testing.T) {
	for _, c := range []struct {
		duty     int
		min, max time.Duration
	}{{100, 0, 2 * time.Millisecond}, {50, rescanSlice, 2 * rescanSlice}, {0, rescanSlice / 4, rescanSlice}} {
		g := &Ingester{RPC: newChain(5), Store: &slowIndex{}, Poll: time.Hour, RescanDuty: c.duty}
		start := time.Now()
		if err := g.step(context.Background()); err != nil {
			t.Fatal(err)
		}
		if took := time.Since(start); took < rescanSlice || took > 3*rescanSlice {
			t.Errorf("duty %d: a step of %v", c.duty, took)
		}
		if w := g.wait(); w < c.min || w > c.max {
			t.Errorf("duty %d: a pause of %v, want %v to %v", c.duty, w, c.min, c.max)
		}
	}
}
