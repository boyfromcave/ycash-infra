package serve

import (
	"context"
	"errors"
	"os"
	"strings"
	"testing"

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
		return &Server{Store: st, KnowsAddress: func(_ context.Context, a string) (bool, error) {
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
	refused("no node configured", &Server{Store: st}, codes.InvalidArgument, rqb)
	for _, a := range []string{"yrb3TyEkrMhF4fVCkK9oypgvibHArobH7hMfN5LnNgiQDqkLjWJz7", "yrk4WoEvQujcPTjtg1S6oA64TFCHyLpJBFQsPB67rvmT9TfQgZPLz"} {
		refused("a YED form", server(), codes.InvalidArgument, a)
	}
}
