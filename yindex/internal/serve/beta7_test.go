package serve

import (
	"context"
	"errors"
	"math"
	"os"
	"strings"
	"sync"
	"sync/atomic"
	"testing"
	"time"

	"github.com/jackc/pgx/v5"
	"google.golang.org/grpc/codes"
	"google.golang.org/grpc/status"

	"github.com/boyfromcave/ycash-infra/yindex/internal/addr"
	"github.com/boyfromcave/ycash-infra/yindex/internal/store"
	"github.com/boyfromcave/ycash-infra/yindex/walletrpc"
)

const (
	rqb  = "rqb2f56XY1WHfWLDaGk7ros6HMDgMWUmpZMziUinmpqkctgh5Sz2X" // the vectors' hd-0
	rqb2 = "rqb1hNGCA2Mzo2RSbKBRLi5UFdUXMVYKfFBnoJ17Y7Cj4o9BXHUNt" // hd-0-custody
	rqk  = "rqk2kvsWXrv3nU5sc2LgTMT9eLn3boYLxB4BDc9AtbzioEiU8mDJT" // 1-of-1
	sqk  = "sqk2kgqdbA57tCmHvd5aZQhyAALCF8ERcNknoDL8SuSuwkqVwWMWM" // the same policy on mainnet
	old  = "smLnehwqrMSzBeBhChcnh6MDvaYJXFTuy13"
)

type txStream struct {
	walletrpc.CompactTxStreamer_GetTaddressTxidsServer
	n int
}

func (*txStream) Context() context.Context               { return context.Background() }
func (s *txStream) Send(*walletrpc.RawTransaction) error { s.n++; return nil }

// TestBeta7Lookups: a Bonsai or multisig address is answered only when the node knows it and every
// block was read for the two forms; otherwise the call fails, alone or in a list, and never says
// "no coins". Older forms are answered throughout and never ask the node. Needs a disposable
// Postgres (YINDEX_TEST_PG_URL).
func TestBeta7Lookups(t *testing.T) {
	url := os.Getenv("YINDEX_TEST_PG_URL")
	if url == "" {
		t.Skip("YINDEX_TEST_PG_URL not set")
	}
	ctx := context.Background()
	conn, err := pgx.Connect(ctx, url)
	if err != nil {
		t.Fatal(err)
	}
	defer conn.Close(ctx)
	if _, err := conn.Exec(ctx, "DROP SCHEMA public CASCADE; CREATE SCHEMA public"); err != nil {
		t.Fatal(err)
	}
	st, err := store.Open(ctx, url)
	if err != nil {
		t.Fatal(err)
	}
	defer st.Close()
	for i, a := range []string{rqb, rqk} {
		key, _, ok := addr.Key(a)
		if !ok {
			t.Fatal(a)
		}
		id := append([]byte{byte(i)}, make([]byte, 31)...)
		for _, q := range []string{
			`INSERT INTO outputs(address,txid,vout,script,value_zat,height,coinbase) VALUES ($1,$2,0,'\x00',7,1,false)`,
			`INSERT INTO address_txs(address,txid,height) VALUES ($1,$2,1)`,
		} {
			if _, err := conn.Exec(ctx, q, key, id); err != nil {
				t.Fatal(err)
			}
		}
		if _, err := conn.Exec(ctx, `INSERT INTO txs(txid,height,raw) VALUES ($1,1,'\x00')`, id); err != nil {
			t.Fatal(err)
		}
	}
	if _, err := conn.Exec(ctx, `INSERT INTO blocks(height,hash,time) VALUES (1,'a',0)`); err != nil {
		t.Fatal(err)
	}

	var asked []string
	answer := func(a string) (bool, error) { return a[0] == 'r', nil } // a regtest node of beta7
	server := func() *Server {
		asked = nil
		return &Server{Store: st, Tip: at(1), NodeTip: node(1), MaxLag: DefaultMaxLag, KnowsAddress: func(_ context.Context, a string) (bool, error) {
			asked = append(asked, a)
			return answer(a)
		}}
	}
	refused := func(what string, s *Server, code codes.Code, a string) {
		t.Helper()
		_, e1 := s.GetTaddressBalance(ctx, &walletrpc.AddressList{Addresses: []string{old, a}})
		_, e2 := s.GetAddressUtxos(ctx, &walletrpc.GetAddressUtxosArg{Addresses: []string{a}})
		e3 := s.GetTaddressTxids(&walletrpc.TransparentAddressBlockFilter{Address: a, Range: &walletrpc.BlockRange{End: &walletrpc.BlockID{Height: 9}}}, &txStream{})
		for i, e := range []error{e1, e2, e3} {
			if status.Code(e) != code {
				t.Errorf("%s, %s, method %d: %v, want %v", what, a, i, e, code)
			}
		}
	}

	// The index still waits for a rescan (the block above has no flag).
	for _, a := range []string{rqb, rqk} {
		refused("rescan pending", server(), codes.Unavailable, a)
	}
	s := server()
	if b, err := s.GetTaddressBalance(ctx, &walletrpc.AddressList{Addresses: []string{old}}); err != nil || b.ValueZat != 0 || len(asked) != 0 {
		t.Errorf("an old form during the rescan: %v %v, node asked %v", b, err, asked)
	}
	if _, err := conn.Exec(ctx, `UPDATE blocks SET pqforms=true`); err != nil {
		t.Fatal(err)
	}

	s = server()
	for _, a := range []string{rqb, rqk} {
		if b, err := s.GetTaddressBalance(ctx, &walletrpc.AddressList{Addresses: []string{old, a}}); err != nil || b.ValueZat != 7 {
			t.Errorf("%s: balance %v, %v", a, b, err)
		}
		r, err := s.GetAddressUtxos(ctx, &walletrpc.GetAddressUtxosArg{Addresses: []string{a}})
		if err != nil || len(r.AddressUtxos) != 1 || r.AddressUtxos[0].Address != a {
			t.Errorf("%s: utxos %v, %v", a, r, err)
		}
		txs := &txStream{}
		if err := s.GetTaddressTxids(&walletrpc.TransparentAddressBlockFilter{Address: a, Range: &walletrpc.BlockRange{End: &walletrpc.BlockID{Height: 9}}}, txs); err != nil || txs.n != 1 {
			t.Errorf("%s: %d transactions, %v", a, txs.n, err)
		}
	}
	// A long list costs one node call per address version.
	list := []string{}
	for i := 0; i < 1000; i++ {
		list = append(list, rqb, rqb2, rqk)
	}
	if _, err := s.GetTaddressBalance(ctx, &walletrpc.AddressList{Addresses: list}); err != nil || len(asked) != 2 {
		t.Errorf("%v; the node was asked %d times, want 2 (Bonsai, multisig)", err, len(asked))
	}

	refused("another network", server(), codes.InvalidArgument, sqk)
	answer = func(string) (bool, error) { return false, nil } // no Bonsai height, or a node before beta7
	refused("form unknown to the node", server(), codes.InvalidArgument, rqb)
	answer = func(string) (bool, error) { return false, errors.New("dial tcp backend.internal: refused") }
	refused("node down", server(), codes.Unavailable, rqk)
	if _, err := server().GetTaddressBalance(ctx, &walletrpc.AddressList{Addresses: []string{rqk}}); err == nil || strings.Contains(err.Error(), "internal") {
		t.Errorf("the client is told the node's host: %v", err)
	}
	refused("no node configured", &Server{Store: st, Tip: at(1), NodeTip: node(1)}, codes.InvalidArgument, rqb)
	for _, a := range []string{"yrb3TyEkrMhF4fVCkK9oypgvibHArobH7hMfN5LnNgiQDqkLjWJz7", "yrk4WoEvQujcPTjtg1S6oA64TFCHyLpJBFQsPB67rvmT9TfQgZPLz"} {
		refused("a YED form", server(), codes.InvalidArgument, a)
	}
}

func at(h int64) func(context.Context) (int64, error) {
	return func(context.Context) (int64, error) { return h, nil }
}
func node(h int64) func() (int64, time.Time) {
	return func() (int64, time.Time) { return h, time.Now() }
}

// TestLag: while the index is more than MaxLag behind the node, or the node's height was never seen,
// every address question of every form is refused; a new block, a short reorganisation, a slow poll and
// a node that is away change nothing. On a real store: a fresh database with block 0 only, and a backup
// in which a spent coin still looks unspent.
func TestLag(t *testing.T) {
	url := os.Getenv("YINDEX_TEST_PG_URL")
	if url == "" {
		t.Skip("YINDEX_TEST_PG_URL not set")
	}
	ctx := context.Background()
	conn, err := pgx.Connect(ctx, url)
	if err != nil {
		t.Fatal(err)
	}
	defer conn.Close(ctx)
	if _, err := conn.Exec(ctx, "DROP SCHEMA public CASCADE; CREATE SCHEMA public"); err != nil {
		t.Fatal(err)
	}
	st, err := store.Open(ctx, url)
	if err != nil {
		t.Fatal(err)
	}
	defer st.Close()
	tip := func(c context.Context) (int64, error) { h, _, err := st.Tip(c); return h, err }
	nodeTip := &NodeTip{}
	height, nodeErr := int64(1000), error(nil)
	poll := func() {
		_ = nodeTip.read(ctx, func(context.Context) (int64, error) { return height, nodeErr })
	}
	s := &Server{Store: st, Tip: tip, NodeTip: nodeTip.Get, MaxLag: DefaultMaxLag,
		KnowsAddress: func(context.Context, string) (bool, error) { return true, nil }}
	check := func(what string, want codes.Code) {
		t.Helper()
		for _, a := range []string{old, "yrECeEBFX2fNasJyBAYuCNJvsYwFnpWxLiL", "rqf2UsjFAdzsYwqphjSkcTigtzZv2jVWQc3F6XLvBUuVrY97KQTYq", rqb, rqk} {
			_, e1 := s.GetTaddressBalance(ctx, &walletrpc.AddressList{Addresses: []string{a}})
			_, e2 := s.GetAddressUtxos(ctx, &walletrpc.GetAddressUtxosArg{Addresses: []string{a}})
			e3 := s.GetTaddressTxids(&walletrpc.TransparentAddressBlockFilter{Address: a}, &txStream{})
			for i, e := range []error{e1, e2, e3} {
				if status.Code(e) != want {
					t.Errorf("%s, %s, method %d: %v, want %v", what, a, i, e, want)
				}
			}
		}
	}
	exec := func(q string) {
		t.Helper()
		if _, err := conn.Exec(ctx, q); err != nil {
			t.Fatal(err)
		}
	}
	nodeErr = errors.New("refused")
	poll()
	check("node never seen", codes.Unavailable)
	nodeErr = nil
	poll()
	check("empty database", codes.Unavailable)
	exec(`INSERT INTO blocks(height,hash,time,pqforms) VALUES (0,'g',0,true)`)
	check("block 0 only", codes.Unavailable)
	exec(`INSERT INTO blocks(height,hash,time,pqforms) VALUES (991,'b',0,true)`)
	exec(`INSERT INTO outputs(address,txid,vout,script,value_zat,height,coinbase) VALUES ('` + old + `','\x01',0,'\x00',7,1,false)`) // spent on the chain in block 995
	check("a restored backup, 9 behind", codes.Unavailable)
	exec(`UPDATE outputs SET spent_height=995, spent_txid='\x02'`)
	exec(`INSERT INTO blocks(height,hash,time,pqforms) VALUES (1000,'t',0,true)`)
	check("caught up", codes.OK)
	if b, err := s.GetTaddressBalance(ctx, &walletrpc.AddressList{Addresses: []string{old}}); err != nil || b.ValueZat != 0 {
		t.Errorf("the spent coin: %v, %v", b, err)
	}
	height = 1001
	poll()
	check("a new block", codes.OK)
	height = 1008
	poll()
	check("8 blocks at once, or a reorganisation of 7", codes.OK)
	nodeErr = errors.New("refused")
	poll()
	check("node away, its last height is near", codes.OK)
	silent := func(d time.Duration) { nodeTip.answered = time.Now().Add(-d) }
	silent(4 * time.Minute)
	poll()
	check("node away for 4 minutes, a restart", codes.OK)
	silent(maxNodeSilence + time.Second)
	poll()
	check("node away for more than 5 minutes", codes.Unavailable)
	nodeErr = nil
	poll()
	check("the node answers again, no new block", codes.OK)
	silent(maxNodeSilence - time.Second)
	poll()
	silent(time.Since(nodeTip.answered) + maxNodeSilence - time.Second)
	check("no new block for 10 minutes, the node answering", codes.OK)
	nodeErr = errors.New("refused")
	poll()
	height, nodeErr = 1009, nil
	poll()
	check("9 behind", codes.Unavailable)
	nodeErr = errors.New("refused")
	poll()
	check("node away, the index behind its last height", codes.Unavailable)
	height, nodeErr = 990, nil
	poll()
	check("a node behind the index", codes.OK)
	s.Tip = func(context.Context) (int64, error) { return 0, errors.New("no database") }
	check("no database", codes.Unavailable)
}

// TestKnownSingleFlight: many requests at once cost one node call, an answer and a failure alike; the
// failure is kept a few seconds; and a client that leaves does not end the call the others wait for.
func TestKnownSingleFlight(t *testing.T) {
	_, version, _ := addr.Key(rqb)
	for _, fail := range []error{nil, errors.New("refused")} {
		var calls atomic.Int32
		release := make(chan struct{})
		s := &Server{KnowsAddress: func(ctx context.Context, _ string) (bool, error) {
			calls.Add(1)
			<-release
			if ctx.Err() != nil {
				t.Error("the call was cancelled")
			}
			return fail == nil, fail
		}}
		gone, leave := context.WithCancel(context.Background())
		first := make(chan error)
		go func() { _, err := s.known(gone, version, rqb); first <- err }()
		for calls.Load() == 0 {
			time.Sleep(time.Millisecond)
		}
		leave()
		if err := <-first; !errors.Is(err, context.Canceled) {
			t.Fatal(err)
		}
		var wg sync.WaitGroup
		for i := 0; i < 500; i++ {
			wg.Add(1)
			go func() {
				defer wg.Done()
				if ok, err := s.known(context.Background(), version, rqb2); ok != (fail == nil) || err != fail {
					t.Errorf("known = %v, %v", ok, err)
				}
			}()
		}
		time.Sleep(20 * time.Millisecond)
		close(release)
		wg.Wait()
		if _, err := s.known(context.Background(), version, rqb); err != fail || calls.Load() != 1 {
			t.Errorf("%v: %d calls, want 1", err, calls.Load())
		}
		if left := time.Until(s.verdicts[version].until); fail != nil && left > failureTTL {
			t.Errorf("a failure is kept %v", left)
		}
		s.verdicts[version].until = time.Now().Add(-time.Second)
		if _, err := s.known(context.Background(), version, rqb); err != fail || calls.Load() != 2 {
			t.Errorf("after it ran out: %v, %d calls, want 2", err, calls.Load())
		}
	}
}

// TestTxidsPastTheIndex: a history asked up to a block more than MaxLag above the index is refused, not
// answered without the blocks in between; the node's height as this pod saw it plays no part.
func TestTxidsPastTheIndex(t *testing.T) {
	url := os.Getenv("YINDEX_TEST_PG_URL")
	if url == "" {
		t.Skip("YINDEX_TEST_PG_URL not set")
	}
	st, err := store.Open(context.Background(), url)
	if err != nil {
		t.Fatal(err)
	}
	defer st.Close()
	s := &Server{Store: st, Tip: at(1000), NodeTip: node(1000), MaxLag: DefaultMaxLag}
	for end, want := range map[uint64]codes.Code{0: codes.OK, 900: codes.OK, 1000: codes.OK, 1008: codes.OK, 1009: codes.Unavailable, math.MaxUint64: codes.Unavailable} {
		for _, start := range []uint64{1, 1005} {
			err := s.GetTaddressTxids(&walletrpc.TransparentAddressBlockFilter{Address: old, Range: &walletrpc.BlockRange{
				Start: &walletrpc.BlockID{Height: start}, End: &walletrpc.BlockID{Height: end}}}, &txStream{})
			if status.Code(err) != want {
				t.Errorf("%d to %d with the index at 1000: %v, want %v", start, end, err, want)
			}
		}
	}
}
