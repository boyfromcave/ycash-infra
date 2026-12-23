package store

import (
	"context"
	"encoding/binary"
	"encoding/hex"
	"encoding/json"
	"errors"
	"os"
	"testing"
	"time"

	"github.com/jackc/pgx/v5"
	"github.com/jackc/pgx/v5/pgconn"

	"github.com/boyfromcave/ycash-infra/yindex/internal/rpc"
)

const (
	bonsaiHash   = "bda93a634062abaa4d21388c94bf1264ff3c00eb1355c79a3d78f1997c136030"
	multisigHash = "545316678b49b66b01f99e158e52f51501cf5dbf4721c6536633d8c04f6dd7f3"
	bonsaiKey    = "bonsai:" + bonsaiHash
	multisigKey  = "multisig:" + multisigHash
)

// setOut makes output i of t the given script, printed by the node as address ("" = not printed, as
// a node before beta7 does for the two new forms).
func setOut(t *rpc.Tx, i int, script, address string) {
	t.Vout[i].ScriptPubKey.Hex, t.Vout[i].ScriptPubKey.Addresses = script, nil
	if address != "" {
		t.Vout[i].ScriptPubKey.Addresses = []string{address}
	}
}

func balance(t *testing.T, s *Store, a string) int64 {
	t.Helper()
	v, err := s.Balance(context.Background(), []string{a})
	if err != nil {
		t.Fatal(err)
	}
	return v
}

func txCount(t *testing.T, s *Store, a string) int {
	t.Helper()
	n := 0
	if err := s.AddressTxs(context.Background(), a, 0, 1000, func(RawTx) error { n++; return nil }); err != nil {
		t.Fatal(err)
	}
	return n
}

// TestSharedSpend (beta7): in a block with a shared post-quantum signature the inputs with an empty
// scriptSig spend their coins like the first one. The transactions are the nodes' shared vectors.
func TestSharedSpend(t *testing.T) {
	ctx := context.Background()
	data, err := os.ReadFile("../addr/testdata/beta7_address_vectors.json")
	if err != nil {
		t.Fatal(err)
	}
	var f struct {
		SharedSpends []struct {
			Name  string   `json:"name"`
			Tx    string   `json:"tx"`
			Roles []string `json:"roles"`
			Spent []struct {
				Value  int64  `json:"value"`
				Script string `json:"script"`
			} `json:"spent"`
		} `json:"shared_spends"`
	}
	if err := json.Unmarshal(data, &f); err != nil || len(f.SharedSpends) != 2 {
		t.Fatalf("%d shared spends, %v", len(f.SharedSpends), err)
	}
	for n, v := range f.SharedSpends {
		s, err := Open(ctx, freshDB(t).Config().ConnString()) // the vectors reuse prevouts
		if err != nil {
			t.Fatal(err)
		}
		defer s.Close()
		height := int64(1)
		raw, err := hex.DecodeString(v.Tx)
		if err != nil {
			t.Fatal(err)
		}
		// The inputs, read from the bytes: header 4, group id 4, count 1, then per input the
		// prevout 36, the scriptSig with its CompactSize length, the sequence 4.
		pos := 9
		members := 0
		spend := testTx(byte(0xe0+n), v.Tx, "", 0)
		spend.Vin = nil
		for i, role := range v.Roles {
			prev := append([]byte(nil), raw[pos:pos+32]...)
			for a, b := 0, 31; a < b; a, b = a+1, b-1 {
				prev[a], prev[b] = prev[b], prev[a]
			}
			vout := binary.LittleEndian.Uint32(raw[pos+32:])
			pos += 36
			sig := int(raw[pos])
			pos++
			if sig == 0xfd {
				sig = int(binary.LittleEndian.Uint16(raw[pos:]))
				pos += 2
			}
			if (sig == 0) != (role == "MEMBER") {
				t.Fatalf("%s input %d (%s): scriptSig of %d bytes", v.Name, i, role, sig)
			}
			if sig == 0 {
				members++
			}
			pos += sig + 4
			coin := testTx(1, spendHex(0xaa), "", int(vout)+1)
			coin.Txid = hex.EncodeToString(prev)
			for o := range coin.Vout {
				setOut(&coin, o, "6a", "")
			}
			coin.Vout[vout].ValueZat = v.Spent[i].Value
			setOut(&coin, int(vout), v.Spent[i].Script, "coins")
			if err := s.Apply(ctx, testBlock(height, coin)); err != nil {
				t.Fatal(err)
			}
			height++
			in := testTx(1, "", coin.Txid, 0).Vin[0]
			in.Vout = int32(vout) // #nosec G115 -- a vector's small output index
			spend.Vin = append(spend.Vin, in)
		}
		if members == 0 || balance(t, s, "coins") == 0 {
			t.Fatalf("%s: %d inputs without a scriptSig", v.Name, members)
		}
		if err := s.Apply(ctx, testBlock(height, spend)); err != nil {
			t.Fatal(err)
		}
		if b := balance(t, s, "coins"); b != 0 {
			t.Errorf("%s: %d zat still unspent after the block", v.Name, b)
		}
	}
}

// TestBeta7Outputs: Bonsai and multisig outputs are indexed by their script, whether or not the node
// prints an address for them; an index an older yindex wrote is refused for the two forms until
// every block was read again, and then holds what a fresh index holds.
func TestBeta7Outputs(t *testing.T) {
	conn := freshDB(t)
	ctx := context.Background()
	s, err := Open(ctx, conn.Config().ConnString())
	if err != nil {
		t.Fatal(err)
	}
	defer s.Close()
	if ok, err := s.PQFormsIndexed(ctx); err != nil || ok {
		t.Fatalf("an empty index says it is complete: %v %v", ok, err)
	}
	// Block 1 creates a Bonsai coin (1000, not printed), a multisig coin (1001, printed) and an
	// ordinary one (1002); block 2 spends the Bonsai coin; block 3 makes another multisig coin (1000).
	make1 := testTx(1, spendHex(0xaa), "", 3)
	setOut(&make1, 0, "20"+bonsaiHash+"53c2", "")
	setOut(&make1, 1, "20"+multisigHash+"52c3", "rqk2kvsWXrv3nU5sc2LgTMT9eLn3boYLxB4BDc9AtbzioEiU8mDJT")
	spend := testTx(2, spendHex(1), make1.Txid, 0)
	make3 := testTx(3, spendHex(0xbb), "", 1)
	setOut(&make3, 0, "20"+multisigHash+"52c3", "")
	blocks := []*rpc.Block{testBlock(1, make1), testBlock(2, spend), testBlock(3, make3)}
	check := func(what string) {
		t.Helper()
		if ok, err := s.PQFormsIndexed(ctx); err != nil || !ok {
			t.Fatalf("%s: complete = %v, %v", what, ok, err)
		}
		if b, m, o := balance(t, s, bonsaiKey), balance(t, s, multisigKey), balance(t, s, cbAddr); b != 0 || m != 2001 || o != 1002 {
			t.Errorf("%s: balances bonsai %d, multisig %d, ordinary %d; want 0, 2001, 1002", what, b, m, o)
		}
		if b, m, o := txCount(t, s, bonsaiKey), txCount(t, s, multisigKey), txCount(t, s, cbAddr); b != 2 || m != 2 || o != 1 {
			t.Errorf("%s: transactions bonsai %d, multisig %d, ordinary %d; want 2, 2, 1", what, b, m, o)
		}
	}
	for _, b := range blocks {
		if err := s.Apply(ctx, b); err != nil {
			t.Fatal(err)
		}
	}
	check("fresh index")
	if h, err := s.NextRescan(ctx); err != nil || h != -1 {
		t.Fatalf("NextRescan = %d, %v on a complete index", h, err)
	}

	// What an older yindex left of blocks 1 and 2: no Bonsai row, the multisig coin under the
	// address the node printed, no flag. Block 3 came after the update.
	for _, q := range []string{
		`DELETE FROM outputs WHERE address LIKE 'bonsai:%' OR height = 3`,
		`UPDATE outputs SET address='rqk2kvsWXrv3nU5sc2LgTMT9eLn3boYLxB4BDc9AtbzioEiU8mDJT' WHERE address LIKE 'multisig:%'`,
		`DELETE FROM address_txs WHERE address LIKE '%:%'`,
		`DELETE FROM txs WHERE height > 1`,
		`DELETE FROM blocks WHERE height = 3`,
		`UPDATE blocks SET pqforms = false`,
	} {
		if _, err := conn.Exec(ctx, q); err != nil {
			t.Fatal(err)
		}
	}
	if err := s.Apply(ctx, blocks[2]); err != nil {
		t.Fatal(err)
	}
	if err := s.Rescan(ctx, []*rpc.Block{{Height: 1, Hash: "another"}}); !errors.Is(err, ErrNotStored) {
		t.Fatal("a block the index does not hold was accepted")
	}
	for want := int64(1); want <= 3; want++ { // block 3 waits too: it may spend a coin of block 1
		if ok, err := s.PQFormsIndexed(ctx); err != nil || ok {
			t.Fatalf("complete before block %d was read again: %v", want, err)
		}
		h, err := s.NextRescan(ctx)
		if err != nil || h != want {
			t.Fatalf("NextRescan = %d, %v; want %d", h, err, want)
		}
		if err := s.Rescan(ctx, blocks[h-1:h]); err != nil {
			t.Fatal(err)
		}
	}
	check("after the rescan")
}

// TestPQFormsMigration: an index without the column gets it, false on every stored block.
func TestPQFormsMigration(t *testing.T) {
	conn := freshDB(t)
	ctx := context.Background()
	for _, q := range []string{
		`CREATE TABLE blocks (height BIGINT PRIMARY KEY, hash TEXT NOT NULL, time BIGINT NOT NULL)`,
		`INSERT INTO blocks VALUES (0,'a',0),(1,'b',1)`,
	} {
		if _, err := conn.Exec(ctx, q); err != nil {
			t.Fatal(err)
		}
	}
	for i := 0; i < 2; i++ { // the second start changes nothing
		s, err := Open(ctx, conn.Config().ConnString())
		if err != nil {
			t.Fatal(err)
		}
		if h, err := s.NextRescan(ctx); err != nil || h != 0 {
			t.Fatalf("NextRescan = %d, %v; want 0", h, err)
		}
		s.Close()
	}
}

// oldChain is six blocks an older yindex stored without their multisig outputs, and a third coin. Each
// block h makes a multisig coin of 1000 and spends the one of h-1; tag names the branch from block 4 on.
func oldChain(tag byte) []*rpc.Block {
	var blocks []*rpc.Block
	prev := ""
	for h := int64(1); h <= 6; h++ {
		id := byte(h)
		if h >= 4 {
			id += tag
		}
		tx := testTx(id, spendHex(id), prev, 2)
		setOut(&tx, 0, "20"+multisigHash+"52c3", "")
		b := testBlock(h, tx)
		if h >= 4 {
			b.Hash = string([]byte{tag}) + b.Hash
		}
		blocks, prev = append(blocks, b), tx.Txid
	}
	return blocks
}

// makeOld turns the index into what an older yindex would have left.
func makeOld(t *testing.T, conn *pgx.Conn) {
	t.Helper()
	for _, q := range []string{
		`DELETE FROM outputs WHERE address LIKE '%:%'`, `DELETE FROM address_txs WHERE address LIKE '%:%'`, `UPDATE blocks SET pqforms = false`,
	} {
		if _, err := conn.Exec(context.Background(), q); err != nil {
			t.Fatal(err)
		}
	}
}

func dump(t *testing.T, conn *pgx.Conn) string {
	t.Helper()
	var s string
	if err := conn.QueryRow(context.Background(), `SELECT
		(SELECT string_agg(o::text, E'\n' ORDER BY txid, vout) FROM outputs o) || E'\n' ||
		(SELECT string_agg(a::text, E'\n' ORDER BY address, txid) FROM address_txs a) || E'\n' ||
		(SELECT string_agg(b::text, E'\n' ORDER BY height) FROM blocks b)`).Scan(&s); err != nil {
		t.Fatal(err)
	}
	return s
}

// TestRescanCrash: the connection is lost in the middle of a batch, after rows of it were written.
// Nothing of the batch is kept, its blocks still wait, and the next try ends equal to a fresh index.
func TestRescanCrash(t *testing.T) {
	conn := freshDB(t)
	ctx := context.Background()
	s, err := Open(ctx, conn.Config().ConnString())
	if err != nil {
		t.Fatal(err)
	}
	defer s.Close()
	blocks := oldChain('a')
	for _, b := range blocks {
		if err := s.Apply(ctx, b); err != nil {
			t.Fatal(err)
		}
	}
	fresh := dump(t, conn)
	makeOld(t, conn)
	if err := s.Rescan(ctx, blocks[:2]); err != nil {
		t.Fatal(err)
	}
	before := dump(t, conn)
	for _, q := range []string{
		`CREATE FUNCTION crash() RETURNS trigger LANGUAGE plpgsql AS $$ BEGIN PERFORM pg_terminate_backend(pg_backend_pid()); RETURN NEW; END $$`,
		`CREATE TRIGGER crash BEFORE INSERT ON outputs FOR EACH ROW WHEN (NEW.height = 5) EXECUTE FUNCTION crash()`,
	} {
		if _, err := conn.Exec(ctx, q); err != nil {
			t.Fatal(err)
		}
	}
	if err := s.Rescan(ctx, blocks[2:]); err == nil {
		t.Fatal("the batch was written over a lost connection")
	}
	if got := dump(t, conn); got != before {
		t.Fatalf("a lost batch left something:\n%s\nwant\n%s", got, before)
	}
	if h, err := s.NextRescan(ctx); err != nil || h != 3 {
		t.Fatalf("NextRescan = %d, %v; want 3", h, err)
	}
	if ok, err := s.PQFormsIndexed(ctx); err != nil || ok {
		t.Fatalf("complete after a lost batch: %v %v", ok, err)
	}
	if _, err := conn.Exec(ctx, `DROP TRIGGER crash ON outputs`); err != nil {
		t.Fatal(err)
	}
	if err := s.Rescan(ctx, blocks[2:]); err != nil {
		t.Fatal(err)
	}
	if got := dump(t, conn); got != fresh {
		t.Fatalf("after the second try:\n%s\nwant\n%s", got, fresh)
	}
}

// TestRescanReorg: the chain changes at block 4 while the rescan is before, at and after the fork. A
// batch of the lost branch is refused whole, and the index ends equal to a fresh one of the new chain.
func TestRescanReorg(t *testing.T) {
	conn := freshDB(t)
	ctx := context.Background()
	fresh := ""
	for done := -1; done <= 6; done++ { // -1: the reference, a fresh index of the new chain
		s, err := Open(ctx, freshDB(t).Config().ConnString())
		if err != nil {
			t.Fatal(err)
		}
		defer s.Close()
		lost, chain := oldChain('a'), oldChain('b')
		if done < 0 {
			lost = chain
		}
		for _, b := range lost {
			if err := s.Apply(ctx, b); err != nil {
				t.Fatal(err)
			}
		}
		if done < 0 {
			fresh = dump(t, conn)
			continue
		}
		makeOld(t, conn)
		if err := s.Rescan(ctx, lost[:done]); err != nil {
			t.Fatal(err)
		}
		if done < 4 { // the node already serves the new branch, the index still holds the old one
			before := dump(t, conn)
			if err := s.Rescan(ctx, chain[done:]); !errors.Is(err, ErrNotStored) || dump(t, conn) != before {
				t.Fatalf("%d done: a batch across the fork: %v", done, err)
			}
		}
		if err := s.Rewind(ctx, 3); err != nil {
			t.Fatal(err)
		}
		for _, b := range chain[3:] {
			if err := s.Apply(ctx, b); err != nil {
				t.Fatal(err)
			}
		}
		for {
			h, err := s.NextRescan(ctx)
			if err != nil {
				t.Fatal(err)
			}
			if h < 0 {
				break
			}
			if ok, err := s.PQFormsIndexed(ctx); err != nil || ok {
				t.Fatalf("%d done, block %d waits, but the index says complete (%v)", done, h, err)
			}
			if err := s.Rescan(ctx, chain[h-1:h]); err != nil {
				t.Fatal(err)
			}
		}
		if got := dump(t, conn); got != fresh {
			t.Fatalf("%d blocks done at the reorg:\n%s\nwant\n%s", done, got, fresh)
		}
	}
}

// TestSchemaLock: a migration that finds a table in use lets go of it between its tries, so other queries
// go on; it succeeds once the table is free and gives up after the last try.
func TestSchemaLock(t *testing.T) {
	conn := freshDB(t)
	ctx, cancel := context.WithTimeout(context.Background(), 30*time.Second)
	defer cancel()
	wait, pause, tries := schemaLockWait, schemaPause, schemaTries
	defer func() { schemaLockWait, schemaPause, schemaTries = wait, pause, tries }()
	schemaLockWait, schemaPause, schemaTries = 100*time.Millisecond, 50*time.Millisecond, 3
	if _, err := conn.Exec(ctx, `CREATE TABLE blocks (height BIGINT PRIMARY KEY, hash TEXT NOT NULL, time BIGINT NOT NULL)`); err != nil {
		t.Fatal(err)
	}
	url := conn.Config().ConnString()
	reader, err := conn.Begin(ctx) // a slow client's query
	if err != nil {
		t.Fatal(err)
	}
	if _, err := reader.Exec(ctx, `SELECT * FROM blocks`); err != nil {
		t.Fatal(err)
	}
	var pg *pgconn.PgError
	if s, err := Open(ctx, url); err == nil {
		s.Close()
		t.Fatal("the migration did not wait for the reader")
	} else if !errors.As(err, &pg) || pg.Code != "55P03" {
		t.Fatalf("after the last try: %v, want lock_not_available", err)
	}

	schemaTries = 100
	opened := make(chan error, 1)
	go func() {
		s, err := Open(ctx, url)
		if err == nil {
			s.Close()
		}
		opened <- err
	}()
	other, err := pgx.Connect(ctx, url)
	if err != nil {
		t.Fatal(err)
	}
	defer other.Close(context.Background())
	for until := time.Now().Add(time.Second); time.Now().Before(until); time.Sleep(5 * time.Millisecond) {
		c, done := context.WithTimeout(ctx, 2*time.Second)
		_, err := other.Exec(c, `SELECT * FROM blocks`)
		done()
		if err != nil {
			t.Fatalf("another query during the migration: %v", err)
		}
	}
	select {
	case err := <-opened:
		t.Fatalf("the migration ended while the table was in use: %v", err)
	default:
	}
	if err := reader.Rollback(ctx); err != nil {
		t.Fatal(err)
	}
	if err := <-opened; err != nil {
		t.Fatalf("after the reader left: %v", err)
	}
}
